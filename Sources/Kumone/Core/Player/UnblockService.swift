import Foundation
import os.log

#if canImport(UIKit)
import UIKit
#endif

/// Resolves gray tracks from the direct pyncmd source, then built-in search
/// providers when pyncmd cannot serve the original song ID.
enum UnblockService {
    private static let log = Logger(subsystem: "sb.moe.kumone", category: "audio-source")
    private static let httpClient = AudioSourceClient.shared
    private static let fallbackProviders: [any AudioSourceProvider] = [
        KugouAudioSourceProvider(),
        KuwoAudioSourceProvider(),
    ]

    /// Must stay identical to `SettingsManager.Keys.unblockFallback`.
    /// Read straight from UserDefaults because `SettingsManager` is @MainActor
    /// while this helper is not.
    static let fallbackDefaultsKey = "settings.enableUnblockFallback"

    struct Resolution {
        let source: ResolvedAudioSource?
        let attemptedSources: Set<AudioSourceID>
        /// 每个尝试过的源的失败原因（一行一条，无敏感值）。「源全空」时
        /// handleUnplayable 用它向用户说真话，不再把外部源故障报成 VIP 专属。
        var failureSummary: String? = nil
    }

    static func resolve(
        _ track: Track,
        enabledSources: Set<AudioSourceID>,
        excluding attemptedSources: Set<AudioSourceID>
    ) async -> Resolution {
        var newlyAttemptedSources = Set<AudioSourceID>()
        var failures: [String] = []
        guard !Task.isCancelled else { return Resolution(source: nil, attemptedSources: []) }
        if enabledSources.contains(.pyncmd), !attemptedSources.contains(.pyncmd) {
            newlyAttemptedSources.insert(.pyncmd)
            do {
                let resolved = try await pyncmd(track)
                recordUnblockDiag(track: track, source: "pyncmd", outcome: "ok")
                return Resolution(
                    source: resolved,
                    attemptedSources: newlyAttemptedSources
                )
            } catch {
                if Task.isCancelled { return Resolution(source: nil, attemptedSources: newlyAttemptedSources) }
                logFailure(source: .pyncmd, operation: "resolve", error: error)
                let reason = describe(error)
                failures.append("pyncmd:\(reason)")
                recordUnblockDiag(track: track, source: "pyncmd", outcome: "fail \(reason)")
            }
        }

        // The fuzzy providers stay behind the user's fallback switch: even with a
        // strict matcher they can hand back a live take, a cover or a promo clip
        // instead of the real recording. pyncmd above resolves by the original
        // NetEase id and is always an exact match.
        guard UserDefaults.standard.bool(forKey: fallbackDefaultsKey) else {
            if !newlyAttemptedSources.isEmpty {
                // pyncmd 试过且失败、酷狗/酷我兜底被用户关着——把这条边界也
                // 说出来，用户看得到「开开关就能多一路」。
                failures.append("fallback-off")
            }
            return Resolution(source: nil, attemptedSources: newlyAttemptedSources,
                              failureSummary: failures.isEmpty ? nil : failures.joined(separator: " "))
        }

        for provider in fallbackProviders where enabledSources.contains(provider.id)
            && !attemptedSources.contains(provider.id) {
            guard !Task.isCancelled else { break }
            newlyAttemptedSources.insert(provider.id)
            do {
                if let resolved = try await provider.resolve(track: track) {
                    recordUnblockDiag(track: track, source: provider.id.rawValue, outcome: "ok")
                    return Resolution(source: resolved, attemptedSources: newlyAttemptedSources)
                }
                let reason = "no-match"
                failures.append("\(provider.id.rawValue):\(reason)")
                recordUnblockDiag(track: track, source: provider.id.rawValue, outcome: "fail \(reason)")
            } catch {
                if Task.isCancelled { break }
                logFailure(source: provider.id, operation: "resolve", error: error)
                let reason = describe(error)
                failures.append("\(provider.id.rawValue):\(reason)")
                recordUnblockDiag(track: track, source: provider.id.rawValue, outcome: "fail \(reason)")
            }
        }
        return Resolution(source: nil, attemptedSources: newlyAttemptedSources,
                          failureSummary: failures.isEmpty ? nil : failures.joined(separator: " "))
    }

    /// 错误→短原因：httpStatus(N) 这类最有用的先出来，其余落类型名。
    private static func describe(_ error: Error) -> String {
        if let source = error as? AudioSourceError {
            switch source {
            case .httpStatus(let code): return "http\(code)"
            case .transport: return "neterr"
            default: return "badresponse"
            }
        }
        if error is URLError { return "neterr" }
        return String(describing: type(of: error))
    }

    /// 解灰尝试落进可导出的播放诊断（音乐侧借用短视频诊断通道，record 是
    /// 全局静态、只存元数据行）。仅 iOS 有导出视图；其他平台静默丢弃。
    private static func recordUnblockDiag(track: Track, source: String, outcome: String) {
        #if canImport(UIKit)
        ShortVideoPlaybackDiagnostics.record(
            "unblock song=\(track.id) source=\(source) \(outcome)")
        #endif
    }

    /// 单次 pyncmd 请求的超时（秒）。旧实现用会话默认 10s、失败不重试，撞上
    /// 间歇 503 就一首歌直接判死、撞上超时就干等 10s。降到 5s，「不要等半天」。
    private static let pyncmdRequestTimeout: TimeInterval = 5

    /// pyncmd 请求：短超时 + 有界重试 + http 兜底。
    ///
    /// 该服务是间歇性 503/超时（用户实测「时好时坏」）。这里先走 https；遇到
    /// 瞬时错误（5xx / 429 / 连接类网络错误 / 超时）就短暂退避后换 http 再试
    /// 一次——http 既能兜底也能当重试。两次都失败立刻抛出，交回酷狗/酷我/插件
    /// 兜底或换源，绝不再长时间白等。非瞬时错误（服务已应答但无流/解析失败）
    /// 说明这首确实拿不到，直接抛，不换 http。
    private static func pyncmd(_ track: Track) async throws -> ResolvedAudioSource {
        let base = "music-api.gdstudio.xyz/api.php?types=url&source=\(Upstream.tag)&id=\(track.id)&br=320"
        let candidates = ["https://\(base)", "http://\(base)"]
        var lastError: Error = AudioSourceProviderError.invalidResponse
        for (index, urlString) in candidates.enumerated() {
            if Task.isCancelled { throw CancellationError() }
            do {
                return try await fetchPyncmd(urlString)
            } catch {
                lastError = error
                // 只有「瞬时错误」才换 http 再试一次；首轮以外的失败直接抛。
                guard isTransient(error), index == 0 else { throw error }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
        throw lastError
    }

    /// 发一次 pyncmd 请求并解析成可播源；纯解析逻辑，重试/换协议交给 pyncmd。
    private static func fetchPyncmd(_ urlString: String) async throws -> ResolvedAudioSource {
        let data = try await httpClient.data(
            from: urlString,
            source: .pyncmd,
            operation: "resolve",
            timeout: pyncmdRequestTimeout
        )
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AudioSourceProviderError.invalidResponse
        }
        guard let bitrate = object["br"] as? Int, bitrate > 0 else {
            throw AudioSourceProviderError.missingBitrate
        }
        guard let urlValue = object["url"] as? String else {
            throw AudioSourceProviderError.missingStreamURL
        }
        guard let url = URL(string: urlValue.replacingOccurrences(of: "http://", with: "https://")) else {
            throw AudioSourceProviderError.invalidURL
        }
        return ResolvedAudioSource(id: .pyncmd, displayName: AudioSourceID.pyncmd.displayName, url: url)
    }

    /// 瞬时错误：值得换 http 再试一次。5xx / 429 / 连接类网络错误 / 超时。
    private static func isTransient(_ error: Error) -> Bool {
        if let source = error as? AudioSourceError {
            switch source {
            case .httpStatus(let code):
                return code >= 500 || code == 429
            case .transport(let code):
                switch code {
                case .timedOut, .cannotFindHost, .cannotConnectToHost,
                     .networkConnectionLost, .notConnectedToInternet, .dnsLookupFailed:
                    return true
                default:
                    return false
                }
            default:
                return false
            }
        }
        if error is URLError { return true }
        return false
    }

    private static func logFailure(source: AudioSourceID, operation: String, error: Error) {
        log.error(
            "source=\(source.rawValue, privacy: .public) operation=\(operation, privacy: .public) error=\(error.localizedDescription, privacy: .public)"
        )
    }
}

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

    private static func pyncmd(_ track: Track) async throws -> ResolvedAudioSource {
        let urlString = "https://music-api.gdstudio.xyz/api.php?types=url&source=\(Upstream.tag)&id=\(track.id)&br=320"
        let data = try await httpClient.data(
            from: urlString,
            source: .pyncmd,
            operation: "resolve"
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

    private static func logFailure(source: AudioSourceID, operation: String, error: Error) {
        log.error(
            "source=\(source.rawValue, privacy: .public) operation=\(operation, privacy: .public) error=\(error.localizedDescription, privacy: .public)"
        )
    }
}

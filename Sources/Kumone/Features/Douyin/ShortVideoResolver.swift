#if os(iOS)
import Foundation
import WebKit

/// 把「抓到的签名直链」换成「不会过期的地址」。
///
/// 抖音 / TikTok 网页里拿到的 `play_addr.url_list` 带 `expire` 签名，两小时左右
/// 就失效——放着不动的收藏会一条条变成「不能听」，同步到另一台手机更是全都不能听。
///
/// 站点自己还有一个只用 `video_id` 的老播放接口，它会 302 到一个新鲜的 CDN 地址，
/// 不带过期签名。我们先探一下它通不通：通就用它（长期有效、跨设备有效），
/// 不通再退回签名直链（至少当下能播）。
enum ShortVideoResolver {
    private final class Cache: @unchecked Sendable {
        private struct Entry {
            /// 空字符串表示「探过、不通」，别再试。
            let url: String
            let at: Date
        }

        private let lock = NSLock()
        private var entries: [String: Entry] = [:]

        func get(_ key: String) -> String? {
            lock.lock()
            defer { lock.unlock() }
            guard let entry = entries[key] else { return nil }
            let ttl: TimeInterval = entry.url.isEmpty ? 600 : 1800
            guard Date().timeIntervalSince(entry.at) < ttl else { return nil }
            return entry.url
        }

        func set(_ key: String, _ url: String) {
            lock.lock()
            entries[key] = Entry(url: url, at: Date())
            lock.unlock()
        }
    }

    private static let cache = Cache()

    /// 刚抓下来的签名直链最稳、也没有探测延迟，30 分钟内直接用它；
    /// 超过 30 分钟的（放久了 / 从别的手机同步过来的）才去要长期地址。
    private static let freshWindow: TimeInterval = 30 * 60

    static func resolve(platform: ShortVideoPlatform,
                        videoID: String?,
                        fallback: String,
                        capturedAt: Double) async -> URL? {
        await resolvedSource(platform: platform,
                             videoID: videoID,
                             fallback: fallback,
                             capturedAt: capturedAt).url
    }

    /// The resolved URL **plus the headers the player must send with it**.
    ///
    /// #388: probe 用 TikTok App UA 探测 `aweme/v1/play/` 长期地址（这个接口
    /// 只认 App UA），但 resolve 只返回 URL，播放器拿到的 headers 仍是桌面
    /// UA → 播放请求被 CDN 拒掉 →「不缓存就播不了」（缓存文件不走 CDN）。
    /// 长期地址必须连同 App UA 一起下发；签名直链（网页 CDN）继续用桌面 UA。
    static func resolvedSource(platform: ShortVideoPlatform,
                               videoID: String?,
                               fallback: String,
                               capturedAt: Double) async -> (url: URL?, headers: [String: String], failureReason: String?) {
        // #388b: TikTok 网页抓下来的 playAddr 有两种形态——`tiktokv.com/aweme/v1/play/`
        // （只认 App UA，桌面 UA 直接 403）与 CDN 签名直链（`*-webapp*.tiktok.com`，
        // 本质不看 UA）。真机上 probe 未必都成功，一旦回退直链，桌面 UA 那条路
        // 就又播不了。所以 TikTok 全程用 App UA（两种地址都吃），不再分「长期/直链」。
        let webHeaders: [String: String] = platform == .tiktok
            ? ["User-Agent": tiktokAppUserAgent, "Referer": platform.referer]
            : ["User-Agent": platform.userAgent, "Referer": platform.referer]
        // TikTok 长期地址要登录 Cookie（从采集用的同一个 WKWebsiteDataStore
        // 取，进程内缓存 5 分钟）；抖音不需要，保持原样。
        let stableCookie: String? = platform == .tiktok ? await tiktokCookieHeader() : nil
        // 先看直链自己的签名过期时间，最准；取不到才退回 capturedAt 窗口。
        //
        // capturedAt 是记录写入时间（同步/补封面都会刷新它），与签名何时失效
        // 无关。同步过来的条目它「看起来新鲜」，直链其实早过期了——这正是
        // 「不缓存就播不了」的一半来源。
        if let expires = expiresAt(of: fallback) {
            // 留 5 分钟余量：解析完到真正起播还要建 AVURLAsset。
            if expires - Date().timeIntervalSince1970 > 5 * 60 {
                ShortVideoPlaybackDiagnostics.record(
                    "resolve \(platform.rawValue) id=\(videoID ?? "-") src=signed:live ua=\(uaKind(platform))")
                return Self.safeResult(fallback, headers: webHeaders)
            }
            ShortVideoPlaybackDiagnostics.record(
                "resolve \(platform.rawValue) id=\(videoID ?? "-") src=signed:expired ua=\(uaKind(platform))")
            // 已经过期：不再走「直接用直链」这条路，落到下面重新取长期地址。
        } else if capturedAt > 0 {
            let age = Date().timeIntervalSince1970 - capturedAt
            if age >= 0, age < freshWindow {
                ShortVideoPlaybackDiagnostics.record(
                    "resolve \(platform.rawValue) id=\(videoID ?? "-") src=signed:fresh ua=\(uaKind(platform))")
                return Self.safeResult(fallback, headers: webHeaders)
            }
        }
        let trimmed = (videoID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let key = "\(platform.rawValue):\(trimmed)"
            if let cached = cache.get(key) {
                // 探过且不通：直接走直链，别再等一遍。
                ShortVideoPlaybackDiagnostics.record(
                    "resolve \(platform.rawValue) id=\(trimmed) src=\(cached.isEmpty ? "signed:probeFailCached" : "stable:cached") ua=\(uaKind(platform))")
                return cached.isEmpty
                    ? Self.safeResult(fallback, headers: webHeaders)
                    : Self.safeResult(cached, headers: stableHeaders(platform: platform, cookie: stableCookie))
            }
            var probed = 0
            for candidate in stableURLs(platform: platform, videoID: trimmed) {
                probed += 1
                let status = await probe(
                    candidate,
                    platform: platform,
                    headers: stableHeaders(platform: platform, cookie: stableCookie)
                )
                // 391 补强：每个候选都落一行（成败都记），对照 PiliPlus 186
                // 的七级逐一状态码——没有它，「403」分不清是拒 UA 还是拒签名链。
                ShortVideoPlaybackDiagnostics.record(
                    "probe \(platform.rawValue) id=\(trimmed) host=\(candidate.host ?? "-") status=\(status.map(String.init) ?? "neterr")")
                if playable(status) {
                    cache.set(key, candidate.absoluteString)
                    ShortVideoPlaybackDiagnostics.record(
                        "resolve \(platform.rawValue) id=\(trimmed) src=stable host=\(candidate.host ?? "-") probe=\(status.map(String.init) ?? "-") ua=\(uaKind(platform))")
                    return (candidate, stableHeaders(platform: platform, cookie: stableCookie), nil)
                }
            }
            cache.set(key, "")
            // 全部探测失败：把「最终地址 + 最终请求头」真实探测一次，把状态码
            // 记下来——下次真机反馈就能分清是「没找到长期地址」还是「直链本身也 403」。
            guard let fallbackURL = Self.safeURL(fallback) else {
                ShortVideoPlaybackDiagnostics.record(
                    "resolve \(platform.rawValue) id=\(trimmed) src=invalidFallback")
                return Self.safeResult(fallback, headers: webHeaders)
            }
            let finalStatus = await probe(fallbackURL, platform: platform,
                                          headers: webHeaders)
            // 391 补强：失败行带 uaKind + headers 键名清单 + Cookie 长度
            // （只记键名与长度，不记值）——区分「UA 问题」和「头不全问题」。
            ShortVideoPlaybackDiagnostics.record(
                "resolve \(platform.rawValue) id=\(trimmed) src=signed:fallback probed=\(probed) "
                + "final=\(finalStatus.map(String.init) ?? "neterr") ua=\(uaKind(platform)) "
                + "hdrs=[\(Self.headerKeys(webHeaders))] cookieLen=\(Self.cookieLength(webHeaders))")
            return Self.safeResult(fallback, headers: webHeaders)
        }
        ShortVideoPlaybackDiagnostics.record(
            "resolve \(platform.rawValue) id=- src=signed:noVideoID ua=\(uaKind(platform))")
        return Self.safeResult(fallback, headers: webHeaders)
    }

    /// `app` / `web`，写进诊断行一眼可核 UA 是否对着发。
    private static func uaKind(_ platform: ShortVideoPlatform) -> String {
        platform == .tiktok ? "app" : "web"
    }

    /// headers 键名清单（短名），不记值。
    private static func headerKeys(_ headers: [String: String]) -> String {
        headers.keys.map { field in
            switch field.lowercased() {
            case "user-agent": return "UA"
            case "referer": return "Referer"
            case "cookie": return "Cookie"
            default: return field
            }
        }.sorted().joined(separator: ",")
    }

    /// Cookie 头的长度；没有 Cookie 返回 0。
    private static func cookieLength(_ headers: [String: String]) -> Int {
        headers.first(where: { $0.key.lowercased() == "cookie" })?.value.count ?? 0
    }

    /// The long-lived `aweme/v1/play/` endpoint answers only to the TikTok
    /// app UA; the app's own downloader already uses it for these URLs.
    /// 长期地址的请求头。
    ///
    /// TikTok 的 `aweme/v1/play/` 除了认 App UA，还要带 WebView 的登录 Cookie
    /// 才肯下发 CDN 跳转（否则探不通，只能退回过期直链 → 播放器零字节）。
    /// Cookie 从 `WKWebsiteDataStore.default()` 里按 tiktok.com 取，和采集
    /// WebView 用的是同一个 store。抖音不需要 Cookie，保持原样。
    /// 进程内缓存（5 分钟）的 TikTok Cookie 头。
    private static var tiktokCookieCache: (value: String, at: Date)?

    /// TikTok 登录 Cookie 头（`name=value; …`）。
    ///
    /// 从采集 / 登录 WebView 用的同一个 `WKWebsiteDataStore.default()` 取，
    /// 只保留主站域、未过期的 cookie；进程内缓存 5 分钟，避免每条歌都读一次
    /// cookie store。日志只记**长度/条数**，绝不落 Cookie 值。取不到返回 nil，
    /// 调用方退回 App UA-only（与旧行为一致，不更坏）。
    private static func tiktokCookieHeader() async -> String? {
        if let cache = tiktokCookieCache,
           Date().timeIntervalSince(cache.at) < 300 {
            return cache.value.isEmpty ? nil : cache.value
        }
        // WebKit 的 cookie store 必须在主线程访问；本 resolver 是 nonisolated
        // async、跑在协作线程池，直接调会崩（「听 TikTok 闪退」的根因）。dispatch 到主线程。
        let cookies: [HTTPCookie] = await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                WKWebsiteDataStore.default().httpCookieStore.getAllCookies { all in
                    continuation.resume(returning: all)
                }
            }
        }
        let now = Date()
        let needle = ShortVideoPlatform.tiktok.cookieDomainNeedle
        let header = cookies
            .filter { ShortVideoLoginCookie.matchesDomain($0, needle: needle) }
            .filter { !ShortVideoLoginCookie.isExpired($0, now: now) }
            .map { "\($0.name)=\($0.value)" }
            .joined(separator: "; ")
        tiktokCookieCache = (header, now)
        ShortVideoPlaybackDiagnostics.record(
            "tiktok-cookie len=\(header.count) "
                + "items=\(header.isEmpty ? 0 : header.split(separator: ";").count)"
        )
        return header.isEmpty ? nil : header
    }

    private static func stableHeaders(
        platform: ShortVideoPlatform,
        cookie: String?
    ) -> [String: String] {
        switch platform {
        case .tiktok:
            var headers = ["User-Agent": tiktokAppUserAgent]
            if let cookie, !cookie.isEmpty { headers["Cookie"] = cookie }
            return headers
        case .douyin:
            return ["User-Agent": platform.userAgent, "Referer": platform.referer]
        }
    }

    /// 直链自己的过期时间（秒级时间戳）。取不到返回 nil。
    ///
    /// `capturedAt` 是「这条记录最后一次写入的时间」，同步/补封面都会改它，
    /// 跟 CDN 签名什么时候失效毫无关系：15PM 抓完同步到 6S 时它是同步那一刻，
    /// 直链却早就过期，于是被判成「30 分钟内新鲜」直接交给播放器 → 播不了。
    /// 现在优先看直链 query 里的 expire/x-expires，其次才退回 capturedAt。
    static func expiresAt(of urlString: String) -> TimeInterval? {
        guard let components = URLComponents(string: urlString),
              let items = components.queryItems else { return nil }
        let keys: Set<String> = ["expire", "x-expires", "Expires", "expires", "x-expire"]
        for item in items {
            guard let name = item.name as String?,
                  keys.contains(name),
                  let raw = item.value,
                  let value = Double(raw),
                  value > 0 else { continue }
            // 13 位以上是毫秒，10 位是秒。
            return value > 100_000_000_000 ? value / 1000 : value
        }
        return nil
    }

    /// TikTok 的 `aweme/v1/play/` 只认 App 的 UA，桌面 Safari 的 UA 会被直接拒掉，
    /// 探出来全是 403——以前同步过来的 TikTok 一条都播不了就是这个原因。
    static let tiktokAppUserAgent =
        "com.zhiliaoapp.musically/2022803040 (Linux; U; Android 12; en; "
        + "Pixel 6; Build/SQ3A.220705.004;tt-ok/3.12.13.4-tiktok) "
        + "AppleWebKit/537.36 (KHTML, like Gecko) Version/4.0 "
        + "Chrome/99.0.4844.88 Mobile Safari/537.36"

    /// 老播放接口，多个域名各试一次。
    static func stableURLs(platform: ShortVideoPlatform, videoID: String) -> [URL] {
        let encoded = videoID.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? videoID
        let hosts: [String]
        switch platform {
        case .douyin:
            hosts = [
                "https://www.iesdouyin.com/aweme/v1/play/",
                "https://aweme.snssdk.com/aweme/v1/play/",
            ]
        case .tiktok:
            hosts = [
                "https://api16-normal-c-useast1a.tiktokv.com/aweme/v1/play/",
                "https://api19-normal-c-useast1a.tiktokv.com/aweme/v1/play/",
                "https://api22-normal-c-useast1a.tiktokv.com/aweme/v1/play/",
                "https://api-h2.tiktokv.com/aweme/v1/play/",
                "https://api.tiktokv.com/aweme/v1/play/",
            ]
        }
        return hosts.compactMap {
            URL(string: $0 + "?video_id=\(encoded)&ratio=720p&line=0")
        }
    }

    /// 只取两个字节确认能播，别把整段视频拉下来。
    ///
    /// 返回 HTTP 状态码（探测用的就是最终要发给 CDN 的那套头）；连不上或被拒
    /// 返回 nil —— 真假要分清，「403」和「连不上」是两回事。
    private static func probe(_ url: URL,
                              platform: ShortVideoPlatform,
                              headers: [String: String]? = nil) async -> Int? {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("bytes=0-1", forHTTPHeaderField: "Range")
        if let headers {
            for (field, value) in headers {
                request.setValue(value, forHTTPHeaderField: field)
            }
        } else {
            request.setValue(
                platform == .tiktok ? tiktokAppUserAgent : platform.userAgent,
                forHTTPHeaderField: "User-Agent"
            )
            request.setValue(platform.referer, forHTTPHeaderField: "Referer")
        }
        request.timeoutInterval = 6

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 4
        configuration.timeoutIntervalForResource = 7
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }

        do {
            let (_, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return nil }
            // 失败也把真实状态码带出去（403/404 与「连不上」是两回事）；
            // 是否算「能播」由调用方按 200/206 + 视频类型判定。
            guard http.statusCode == 200 || http.statusCode == 206 else {
                return http.statusCode
            }
            let type = (http.mimeType ?? "").lowercased()
            guard type.isEmpty || type.contains("video") || type.contains("octet-stream") else {
                return -http.statusCode
            }
            return http.statusCode
        } catch {
            return nil
        }
    }

    /// 同步/导入过来的条目可能带空串或带空格的 playURL；URL(string:) 会返回 nil，
    /// 旧代码 6 处强制解包会直接闪退。这里统一安全构造，失败给可读原因让上层跳过该条。
    private static func safeURL(_ string: String) -> URL? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return URL(string: trimmed)
    }

    private static func safeResult(
        _ string: String,
        headers: [String: String]
    ) -> (url: URL?, headers: [String: String], failureReason: String?) {
        guard let url = safeURL(string) else {
            ShortVideoPlaybackDiagnostics.record("resolve invalidFallback urlLen=\(string.count)")
            return (nil, headers, "直链无效已跳过")
        }
        return (url, headers, nil)
    }

    /// 探测结果是否代表「这条地址现在能播」：2xx 且内容像视频。
    private static func playable(_ status: Int?) -> Bool {
        guard let status else { return false }
        return status == 200 || status == 206
    }
}
#endif
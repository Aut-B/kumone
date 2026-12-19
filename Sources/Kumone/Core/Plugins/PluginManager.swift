import CryptoKit
import Foundation
import SwiftUI

/// Manages the MusicFree-compatible plugin ecosystem: installation from URL,
/// persistence, mounting, search and media-source resolution.
@MainActor
final class PluginManager: ObservableObject {
    static let shared = PluginManager()

    struct InstalledPlugin: Codable, Identifiable, Hashable {
        var id: String { platform }
        var platform: String
        var name: String
        var version: String?
        var sourceURL: String?
        var enabled: Bool
        var fileName: String
        var hash: String
    }

    struct PresetSource: Identifiable, Hashable {
        let id = UUID()
        let name: String
        /// Ordered candidate URLs; the first reachable one wins.
        let mirrors: [String]
    }

    private static func githubMirrors(_ rawURL: String) -> [String] {
        [
            rawURL,
            rawURL.replacingOccurrences(of: "raw.githubusercontent.com/", with: "cdn.jsdelivr.net/gh/")
                .replacingOccurrences(of: "/refs/heads/", with: "@")
                .replacingOccurrences(of: "@main", with: "@main"),
            "https://ghfast.top/" + rawURL,
            "https://gh-proxy.com/" + rawURL,
        ]
    }

    /// Preset store — user-provided sources plus well-known community plugins.
    /// GitHub-hosted entries carry raw/jsdelivr/ghproxy mirrors so mainland
    /// networks that block raw.githubusercontent.com can still install.
    static let presetSources: [PresetSource] = [
        .init(name: "网易云音乐 (ThomasBy2025)", mirrors: githubMirrors("https://raw.githubusercontent.com/ThomasBy2025/musicfree/refs/heads/main/plugins/wy.js")),
        .init(name: "网易云音乐 (元力)", mirrors: ["https://13413.kstore.vip/yuanli/wy.js"]),
        .init(name: "QQ 音乐 (元力)", mirrors: ["https://13413.kstore.vip/yuanli/qq.js"]),
        .init(name: "酷我音乐 (元力)", mirrors: ["https://13413.kstore.vip/yuanli/kw.js"]),
        .init(name: "哔哩哔哩 (官方)", mirrors: githubMirrors("https://raw.githubusercontent.com/maotoumao/MusicFreePlugins/master/dist/bilibili/index.js")),
        .init(name: "哔哩哔哩 (zhuguibiao)", mirrors: githubMirrors("https://raw.githubusercontent.com/zhuguibiao/m-plugins/main/bilibili.js")),
        // From the user's MusicFree backup — the sources their playlists rely on.
        .init(name: "网易云音乐 (备份同款)", mirrors: githubMirrors("https://raw.githubusercontent.com/ThomasBy2025/musicfree/refs/heads/main/plugins/wy.js")),
        .init(name: "歌词千寻", mirrors: ["https://gitee.com/maotoumao/MusicFreePlugins/raw/v0.1/dist/geciqianxun/index.js"]),
        .init(name: "歌词王", mirrors: ["https://gitee.com/maotoumao/MusicFreePlugins/raw/v0.1/dist/geciwang/index.js"]),
        .init(name: "QQ (海棠)", mirrors: ["http://music.haitangw.net/cqapi/qq.js"]),
        .init(name: "酷狗 (海棠)", mirrors: ["http://music.haitangw.net/cqapi/kg.js"]),
        .init(name: "酷我 (海棠)", mirrors: ["http://music.haitangw.net/cqapi/kw.js"]),
        .init(name: "小米音乐 (海棠)", mirrors: ["http://music.haitangw.net/cqapi/xiaomi.js"]),
        .init(name: "小蜗音乐", mirrors: ["https://gitee.com/kevinr/tvbox/raw/master/musicfree/plugins/xiaowo.js"]),
        .init(name: "AT 音源", mirrors: ["https://gitee.com/kevinr/tvbox/raw/master/musicfree/plugins/at.js"]),
        .init(name: "酷狗 (teyonds)", mirrors: ["http://cdn.teyonds.com/music/kg"]),
        .init(name: "QQ (teyonds)", mirrors: ["http://cdn.teyonds.com/music/qq"]),
        .init(name: "酷我 (teyonds)", mirrors: ["http://cdn.teyonds.com/music/kw"]),
        .init(name: "网易云电台", mirrors: ["https://fastly.jsdelivr.net/gh/GuGuMur/MusicFreePlugin-NeteaseRadio@master/dist/plugin.js"]),
    ]

    @Published private(set) var plugins: [InstalledPlugin] = []
    @Published var lastError: String?
    @Published private(set) var isInstalling = false

    private let engine = PluginEngine.shared

    // MARK: - Storage

    private var baseDirectory: URL {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Plugins", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private var registryURL: URL { baseDirectory.appendingPathComponent("plugins.json") }
    private var variablesDirectory: URL {
        let dir = baseDirectory.appendingPathComponent("Variables", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private init() {
        engine.setVariablesDirectory(variablesDirectory)
        loadRegistry()
    }

    private func loadRegistry() {
        guard let data = try? Data(contentsOf: registryURL),
              let list = try? JSONDecoder().decode([InstalledPlugin].self, from: data) else { return }
        plugins = list
        Task { await mountEnabled() }
    }

    private func persistRegistry() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(plugins) {
            try? data.write(to: registryURL, options: .atomic)
        }
    }

    private func mountEnabled() async {
        var dirty = false
        for plugin in plugins where plugin.enabled {
            let codeURL = baseDirectory.appendingPathComponent(plugin.fileName)
            guard let code = try? String(contentsOf: codeURL, encoding: .utf8) else { continue }
            guard let mount = try? await engine.mount(code: code, installName: plugin.name) else { continue }
            // 早期版本装插件时 version 一律写 nil，备份里就只能填空串，而 MusicFree
            // 的 compare-versions 见到空串会直接抛异常。启动时补一次，把真版本号
            // 补进注册表，之后导出的备份才带得上。
            guard let version = mount.version,
                  let index = plugins.firstIndex(where: { $0.platform == plugin.platform }),
                  plugins[index].version == nil else { continue }
            plugins[index].version = version
            dirty = true
        }
        if dirty {
            persistRegistry()
        }
    }

    // MARK: - Install / remove / toggle

    /// Installs a plugin from a single URL.
    @discardableResult
    func install(from urlString: String) async throws -> InstalledPlugin {
        try await install(fromMirrors: [urlString])
    }

    /// Installs a plugin, trying each mirror URL in order until one works.
    @discardableResult
    func install(fromMirrors mirrors: [String]) async throws -> InstalledPlugin {
        guard !mirrors.isEmpty else {
            throw PluginEngineError.script(String(localized: "无效的插件地址"))
        }
        isInstalling = true
        defer { isInstalling = false }

        var lastError: Error = PluginEngineError.script(String(localized: "插件下载失败"))
        var failedCount = 0
        for urlString in mirrors {
            guard let url = URL(string: urlString), url.scheme != nil else { continue }
            var request = URLRequest(url: url)
            request.timeoutInterval = 12
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                guard (response as? HTTPURLResponse)?.statusCode == 200,
                      let code = String(data: data, encoding: .utf8), code.count > 100 else {
                    lastError = PluginEngineError.script(
                        String(localized: "下载失败（HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1)）：\(url.host ?? urlString)"))
                    failedCount += 1
                    continue
                }
                let installed = try await finishInstall(code: code, sourceURL: urlString, fallbackName: url.lastPathComponent)
                self.lastError = nil
                return installed
            } catch {
                lastError = error
                failedCount += 1
            }
        }
        let detail = failedCount > 1 ? String(localized: "已尝试 \(failedCount) 个下载地址") : ""
        throw PluginEngineError.script("\(lastError.localizedDescription) \(detail)")
    }

    private func finishInstall(code: String, sourceURL: String, fallbackName: String) async throws -> InstalledPlugin {
        // Mount to validate and learn its platform name.
        let mount = try await engine.mount(code: code, installName: fallbackName)
        let hash = SHA256.hash(data: Data(code.utf8)).map { String(format: "%02x", $0) }.joined()

        // Persist the code file.
        let fileName = mount.platform + ".js"
        try code.write(to: baseDirectory.appendingPathComponent(fileName), atomically: true, encoding: .utf8)

        // Initialize declared userVariables with their defaults.
        initializeVariables(mount.userVariables, platform: mount.platform)

        // Update registry (replace an existing plugin with the same platform).
        let installed = InstalledPlugin(
            platform: mount.platform,
            name: mount.platform,
            version: mount.version,
            sourceURL: sourceURL,
            enabled: true,
            fileName: fileName,
            hash: hash
        )
        plugins.removeAll { $0.platform == mount.platform }
        plugins.append(installed)
        persistRegistry()
        return installed
    }

    func remove(_ plugin: InstalledPlugin) {
        plugins.removeAll { $0.platform == plugin.platform }
        persistRegistry()
        try? FileManager.default.removeItem(at: baseDirectory.appendingPathComponent(plugin.fileName))
        try? FileManager.default.removeItem(at: variablesDirectory.appendingPathComponent(plugin.platform + ".json"))
    }

    func setEnabled(_ enabled: Bool, for plugin: InstalledPlugin) {
        guard let index = plugins.firstIndex(where: { $0.platform == plugin.platform }) else { return }
        plugins[index].enabled = enabled
        persistRegistry()
        if enabled {
            Task {
                let codeURL = baseDirectory.appendingPathComponent(plugin.fileName)
                guard let code = try? String(contentsOf: codeURL, encoding: .utf8) else { return }
                _ = try? await engine.mount(code: code, installName: plugin.name)
            }
        }
    }

    private func initializeVariables(_ declarations: [[String: Any]], platform: String) {
        var variables = [String: Any]()
        for declaration in declarations {
            guard let key = declaration["key"] as? String else { continue }
            if let current = storedVariables(platform: platform)[key] {
                variables[key] = current
            } else if let defaultValue = declaration["defaultValue"] {
                variables[key] = defaultValue
            }
        }
        guard !variables.isEmpty else { return }
        if let data = try? JSONSerialization.data(withJSONObject: variables, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: variablesDirectory.appendingPathComponent(platform + ".json"), options: .atomic)
        }
    }

    private func storedVariables(platform: String) -> [String: Any] {
        let url = variablesDirectory.appendingPathComponent(platform + ".json")
        guard let data = try? Data(contentsOf: url),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return [:]
        }
        return object
    }

    // MARK: - Search & playback resolution

    /// Installs plugin code directly (e.g. from a MusicFree backup file).
    func installFromCode(_ code: String, sourceName: String) async throws {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 100 else {
            throw PluginEngineError.script(String(localized: "插件代码无效"))
        }
        _ = try await finishInstall(code: trimmed, sourceURL: sourceName, fallbackName: sourceName)
        lastError = nil
    }

    /// Bilibili BV-id exact resolution: when the query IS a BV id, resolve the
    /// video directly via the `view` API instead of keyword search, so the
    /// result always matches the intended video.
    func resolveBilibiliBV(_ query: String, platform: String) async -> PluginMusicItem? {
        guard query.range(of: "^BV[0-9A-Za-z]{10}$", options: .regularExpression) != nil,
              platform.lowercased().contains("bili") else { return nil }
        guard let url = URL(string: "https://api.bilibili.com/x/web-interface/view?bvid=\(query)") else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.setValue(
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/89.0.4389.90 Safari/537.36",
            forHTTPHeaderField: "User-Agent")
        request.setValue("https://www.bilibili.com/", forHTTPHeaderField: "Referer")
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let detail = json["data"] as? [String: Any] else { return nil }
        let title = (detail["title"] as? String) ?? query
        let owner = ((detail["owner"] as? [String: Any])?["name"] as? String) ?? "哔哩哔哩"
        let pic = detail["pic"] as? String
        let durationSeconds = (detail["duration"] as? NSNumber)?.intValue ?? 0
        var itemDict: [String: Any] = [
            "id": query,
            "platform": platform,
            "bvid": query,
            "title": title,
            "artist": owner,
            "album": "哔哩哔哩",
            "duration": Double(durationSeconds),
        ]
        if let pic { itemDict["artwork"] = pic }
        return PluginMusicItem(normalizing: itemDict, platform: platform)
    }

    /// Searches a single plugin for music. `page` starts at 1.
    func search(platform: String, query: String, page: Int) async throws -> (isEnd: Bool, items: [PluginMusicItem]) {
        let value = try await engine.call(platform: platform, method: "search", args: [query, page, "music"])
        guard let result = value as? [String: Any] else {
            throw PluginEngineError.script(String(localized: "搜索返回格式异常"))
        }
        let isEnd = result["isEnd"] as? Bool ?? true
        let rawItems = result["data"] as? [[String: Any]] ?? []
        let items = rawItems.compactMap { PluginMusicItem(normalizing: $0, platform: platform) }
        return (isEnd, items)
    }

    /// Resolves a playable URL (+ optional headers) via the plugin's `getMediaSource`.
    func getMediaSource(platform: String, item: PluginMusicItem, quality: String) async -> PluginMediaSource {
        guard let itemData = item.rawJSON.data(using: .utf8),
              let itemObject = (try? JSONSerialization.jsonObject(with: itemData)) as? [String: Any] else {
            return PluginMediaSource(url: nil, headers: nil)
        }
        // Douyin / TikTok favourites carry their play URL straight from the
        // captured web response. There is no mounted plugin and nothing to
        // sign, so hand the URL to the player as-is (it plays the mp4's audio
        // track).
        if let shortVideo = ShortVideoPlatform(rawValue: platform.lowercased()),
           let direct = itemObject["url"] as? String,
           !direct.isEmpty {
            // 下到本地的最省事：文件在就永远能播，不受签名过期影响。
            if let local = ShortVideoMediaCache.localURL(platform: shortVideo, id: item.itemID) {
                return PluginMediaSource(url: local, headers: nil)
            }
            // 网页里抄到的直链带过期签名（两小时左右），放久了、同步到别的手机
            // 都会陆续播不了。优先换成只用 video_id 的长期地址；探测不通再退回直链。
            // #388：resolved 连同 headers 一起拿——长期地址必须带 App UA 下发，
            // 否则播放器裸用桌面 UA 会被 CDN 拒，表现为「不缓存就播不了」。
            let resolved = await ShortVideoResolver.resolvedSource(
                platform: shortVideo,
                videoID: itemObject["vid"] as? String,
                fallback: direct,
                capturedAt: (itemObject["updatedAt"] as? NSNumber)?.doubleValue ?? 0
            )
            // 空/非法直链不再强制解包：安全返回 nil + 原因，跳过该条并给可读提示
            guard let resolvedURL = resolved.url else {
                return PluginMediaSource(
                    url: nil,
                    headers: nil,
                    failureReason: resolved.failureReason ?? "直链无效已跳过"
                )
            }
            if ShortVideoCachePolicy.load(for: shortVideo).isCachingEnabled {
                ShortVideoMediaCache.shared.cacheOne(
                    platform: shortVideo,
                    id: item.itemID,
                    url: resolvedURL
                )
            }
            // #388b 取证：把「最终交给播放器的地址与请求头」落一行证据，
            // 真机再失败时能一眼分清是解析错了还是播放器没带上头。
            // 391 补强：ua= 改成 uaKind（app|web）+ 前 6 位，并补 hdrs 键名清单
            // 与 cookieLen，与 resolve 行同款（键名短化，只记不记值）。
            ShortVideoPlaybackDiagnostics.record(
                "play \(shortVideo.rawValue) id=\(item.itemID) host=\(resolvedURL.host ?? "-") "
                + "uaKind=\(shortVideo == .tiktok ? "app" : "web") ua=\(resolved.headers["User-Agent"]?.prefix(6) ?? "-") "
                + "keyCount=\(resolved.headers.count) hdrs=[\(Self.pluginHeaderKeys(resolved.headers))] "
                + "cookieLen=\(Self.pluginCookieLength(resolved.headers)) "
                + "cache=\(ShortVideoCachePolicy.load(for: shortVideo).isCachingEnabled ? "on" : "off")")
            // 回写：统一收藏读的是 ShortVideoStore 快照，不回写就永远是旧的
            // （过期直链 / 空 videoID）——这是「统一收藏播不了、普通页能播」的一半。
            ShortVideoStore.updateResolvedURL(
                platform: shortVideo,
                id: item.itemID,
                url: resolvedURL.absoluteString,
                videoID: itemObject["vid"] as? String
            )
            // 明确报：TikTok 长期地址没探通、只剩那条已过期的签名直链时，别把它
            // 交给播放器造成「零字节无声失败」，直接给可读原因。
            if shortVideo == .tiktok,
               let expire = ShortVideoResolver.expiresAt(of: resolvedURL.absoluteString),
               expire < Date().timeIntervalSince1970 {
                return PluginMediaSource(
                    url: nil,
                    headers: nil,
                    failureReason: String(localized: "TikTok 直链已过期，需重新同步或打开一次 TikTok")
                )
            }
            return PluginMediaSource(url: resolvedURL, headers: resolved.headers)
        }
        // Bilibili: resolve natively FIRST. The native path (view -> cid ->
        // playurl -> audio) is proven on-device independent of the JS engine;
        // the plugin's JS only handles search. Older saved playlists may lack
        // `bvid` — for BV ids the item id IS the bvid.
        let bvid = (itemObject["bvid"] as? String)
            ?? ((itemObject["id"] as? String).flatMap { $0.hasPrefix("BV") ? $0 : nil })
        if let bvid {
            let native = await Self.nativeBilibiliMediaURL(bvid: bvid)
            if let nativeURL = native.url {
                return PluginMediaSource(url: nativeURL, headers: native.headers)
            }
            // The video is gone or the resolution hiccupped; pass the real
            // reason up so the toast stops blaming NetEase (#6S 380).
            return PluginMediaSource(url: nil, headers: nil, failureReason: native.failureReason)
        }
        // Netease-family: resolve natively FIRST — fast and correct (the item
        // id IS the Netease song id); no JS involvement, no long waits.
        if isNeteasePlatform(platform) {
            if let nativeURL = await Self.nativeNeteaseURL(itemObject: itemObject, title: item.title, artist: item.artist) {
                return PluginMediaSource(url: nativeURL, headers: nil)
            }
        }
        // Other platforms: the item's OWN plugin only. Cross-plugin fallback
        // produced wrong-source audio (e.g. a 酷我 stream answering for a
        // different platform's item — the "flash of wrong music" bug).
        var result: [String: Any]?
        if let value = try? await engine.call(
            platform: platform, method: "getMediaSource", args: [itemObject, quality], timeout: 15
        ), let dict = value as? [String: Any],
        let urlString = dict["url"] as? String, !urlString.isEmpty {
            result = dict
        }
        var url: URL?
        if let result, let urlString = result["url"] as? String, !urlString.isEmpty {
            url = URL(string: urlString.replacingOccurrences(of: "http://", with: "https://"))
        }
        let headers = (result?["headers"] as? [String: Any])?.reduce(into: [String: String]()) { dict, pair in
            if let value = pair.value as? String { dict[pair.key] = value }
        }
        if let url {
            return PluginMediaSource(url: url, headers: headers)
        }
        return PluginMediaSource(
            url: nil, headers: nil,
            failureReason: String(localized: "插件未能取得播放地址"))
    }

    // MARK: - 391 诊断 helper：headers 键名清单与 Cookie 长度（与 Resolver 同款）

    /// headers 键名清单（短名），不记值——用来区分「UA 问题」和「头不全问题」。
    private static func pluginHeaderKeys(_ headers: [String: String]) -> String {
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
    private static func pluginCookieLength(_ headers: [String: String]) -> Int {
        headers.first(where: { $0.key.lowercased() == "cookie" })?.value.count ?? 0
    }

    /// Native Netease resolution: eapi songURL (valid levels) then unblock.
    private static func nativeNeteaseURL(itemObject: [String: Any], title: String, artist: String) async -> URL? {
        guard let songID = Int(itemObject["id"] as? String ?? "") else { return nil }
        let level = SettingsManager.shared.audioQuality.rawValue
        var data = try? await MusicAPI.songURL(ids: [songID], level: level).first
        if data?.url == nil {
            data = try? await MusicAPI.songURL(ids: [songID], level: "standard").first
        }
        if let urlString = data?.url, !urlString.isEmpty {
            return URL(string: urlString.replacingOccurrences(of: "http://", with: "https://"))
        }
        // Native only — the user is logged into Kumone's own Netease account;
        // third-party matching was a worse experience than the built-in one.
        return nil
    }

    private func isNeteasePlatform(_ platform: String) -> Bool {
        let lower = platform.lowercased()
        return lower.contains("网易") || lower.contains("netease") || lower.contains("163")
    }

    /// Direct B站 resolution: view → cid → playurl → first audio stream.
    /// `failureReason` tells the listener why nothing came back: a deleted
    /// video (the view API refuses) reads differently from a resolution
    /// hiccup, so the toast no longer guesses (#6S 380).
    static func nativeBilibiliMediaURL(bvid: String) async -> (url: URL?, headers: [String: String]?, failureReason: String?) {
        let browserHeaders = [
            "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/89.0.4389.90 Safari/537.36",
            "Referer": "https://www.bilibili.com/",
        ]
        let safeBVID = bvid.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? bvid
        guard let viewURL = URL(string: "https://api.bilibili.com/x/web-interface/view?bvid=\(safeBVID)") else {
            return (nil, nil, String(localized: "B站地址无效已跳过"))
        }
        var viewRequest = URLRequest(url: viewURL)
        viewRequest.timeoutInterval = 10
        browserHeaders.forEach { viewRequest.setValue($0.value, forHTTPHeaderField: $0.key) }
        let viewResult = try? await URLSession.shared.data(for: viewRequest)
        let viewResponse = viewResult?.1
        let viewJSON = (viewResult?.0).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        guard let viewJSON,
              let detail = viewJSON["data"] as? [String: Any],
              let cid = (detail["cid"] as? NSNumber)?.stringValue ?? detail["cid"] as? String else {
            // A refused view call with a bilibili code means the video is
            // gone (deleted or made private); anything else is transient.
            let gone = (viewResponse as? HTTPURLResponse).map { !(200..<300).contains($0.statusCode) } ?? false
                || ((viewJSON?["code"] as? Int) ?? 0) != 0
            return (nil, nil, gone
                ? String(localized: "B站视频已失效")
                : String(localized: "B站取播放地址失败"))
        }
        guard let playURL = URL(string: "https://api.bilibili.com/x/player/playurl?bvid=\(safeBVID)&cid=\(cid)&fnval=16&platform=html5") else {
            return (nil, nil, String(localized: "B站地址无效已跳过"))
        }
        var playRequest = URLRequest(url: playURL)
        playRequest.timeoutInterval = 10
        browserHeaders.forEach { playRequest.setValue($0.value, forHTTPHeaderField: $0.key) }
        guard let (playData, _) = try? await URLSession.shared.data(for: playRequest),
              let playJSON = (try? JSONSerialization.jsonObject(with: playData)) as? [String: Any],
              let data = playJSON["data"] as? [String: Any] else {
            return (nil, nil, String(localized: "B站取播放地址失败"))
        }
        // Prefer DASH audio (best quality), fall back to durl.
        var urlString: String?
        if let dash = data["dash"] as? [String: Any],
           let audios = dash["audio"] as? [[String: Any]],
           let first = audios.first {
            urlString = first["baseUrl"] as? String
        }
        if urlString == nil, let durl = data["durl"] as? [[String: Any]], let first = durl.first {
            urlString = first["url"] as? String
        }
        guard let urlString, !urlString.isEmpty,
              let url = URL(string: urlString.replacingOccurrences(of: "http://", with: "https://")) else {
            return (nil, nil, String(localized: "B站取播放地址失败"))
        }
        return (url, browserHeaders, nil)
    }

}

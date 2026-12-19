import Foundation

/// Rescues gray tracks by searching the user's installed MusicFree-style
/// plugins (strict title/artist/duration match) — a third-party source in
/// the AudioSourceProvider lineup.
struct PluginAudioSourceProvider: AudioSourceProvider {
    let quality: AudioQuality

    var id: AudioSourceID { AudioSourceID.custom("mf") }
    var displayName: String { String(localized: "已装插件") }

    func resolve(track: Track) async throws -> ResolvedAudioSource? {
        let keyword = AudioSourceTrackMatcher.keyword(for: track)
        let installed: [(platform: String, name: String)] = await MainActor.run {
            PluginManager.shared.plugins.filter { $0.enabled }.map { ($0.platform, $0.name) }
        }
        for plugin in installed {
            // 插件的 search page 从 1 起（0 在部分插件里返回异常/空），逐插件兜底不让单个插件拖垮整条链路
            let found = try? await PluginManager.shared.search(platform: plugin.platform, query: keyword, page: 1)
            guard let items = found?.items else { continue }
            for item in items {
                guard AudioSourceTrackMatcher.matches(track: track, title: item.title,
                                                      artist: item.artist, durationMS: item.durationMS) else { continue }
                let source = await PluginManager.shared.getMediaSource(platform: plugin.platform,
                                                                       item: item,
                                                                       quality: quality.pluginQuality)
                if let url = source.url {
                    return ResolvedAudioSource(id: id, displayName: plugin.name, url: url)
                }
            }
        }
        return nil
    }
}

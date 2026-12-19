import Foundation

extension Notification.Name {
    static let showDownloadedMusic = Notification.Name("Kumone.showDownloadedMusic")
}

enum SidebarItem: Hashable {
    case downloaded
    case home
    case explore
    case fm
    case search
    case likedSongs
    case daily
    case recents
    case collections
    /// 播客 (#133).
    case podcasts
    case cloud
    case playlist(Int)
}

enum Destination: Hashable {
    case downloaded, downloadTasks
    case playlist(Int)
    case radarPlaylist(Int)
    case album(Int)
    case artist(Int)
    case daily
    case toplists
    /// Every song by an artist, paged (#208); the name titles the page.
    case artistSongs(id: Int, name: String)
    case recents
    case collections
    case cloud
    case search(String)
    /// 播客: subscribed, recommended and popular podcasts (#133).
    case podcasts
    /// A podcast (电台) and its episodes (#133).
    case radio(Int)
    /// A local (imported plugin) playlist.
    case localPlaylist(ImportedPlaylist)
    /// MusicFree-style plugin manager.
    case plugins
    /// Unified short-video (Douyin + TikTok) favorites.
    case unifiedShortVideo
    /// Per-platform short-video favorites.
    case shortVideoFavorites(ShortVideoPlatform)
}

extension Array where Element == Destination {
    mutating func appendIfNotCurrent(_ destination: Destination) {
        guard last != destination else { return }
        append(destination)
    }
}

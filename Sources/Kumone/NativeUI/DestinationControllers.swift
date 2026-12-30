import Foundation
import SwiftUI

/// Maps a navigation destination to the page controller that shows it
/// (AppKit on macOS, UIKit on iOS).
@MainActor
enum DestinationControllers {
    static func make(_ destination: Destination) -> PlatformViewController {
        switch destination {
        case .downloaded:
            return DownloadedMusicViewController()
        case .downloadTasks:
            return DownloadTasksViewController()
        case .playlist(let id):
            return PlaylistDetailViewController(playlistID: id)
        case .radarPlaylist(let id):
            return PlaylistDetailViewController(playlistID: id, recommendationContext: .radar)
        case .album(let id):
            return AlbumDetailViewController(albumID: id)
        case .artist(let id):
            return ArtistDetailViewController(artistID: id)
        case .artistSongs(let id, let name):
            return ArtistSongsViewController(artistID: id, name: name)
        case .daily:
            return DailySongsViewController()
        case .toplists:
            return ToplistsViewController()
        case .recents:
            return RecentsViewController()
        case .collections:
            return CollectionsViewController()
        case .cloud:
            return CloudViewController()
        case .search(let query):
            return SearchViewController(query: query)
        case .podcasts:
            return PodcastsViewController()
        case .radio(let id):
            return PodcastRadioViewController(radioID: id)
        case .localPlaylist(let playlist):
            #if os(iOS)
            return UIHostingController(rootView: ImportedPlaylistDetailView(playlist: playlist)
                .environmentObject(PlayerService.shared)
                .environmentObject(AccountStore.shared))
            #else
            return NSHostingController(rootView: ImportedPlaylistDetailView(playlist: playlist)
                .environmentObject(PlayerService.shared)
                .environmentObject(AccountStore.shared))
            #endif
        case .plugins:
            #if os(iOS)
            return UIHostingController(rootView: PluginsRootView()
                .environmentObject(PlayerService.shared)
                .environmentObject(AccountStore.shared))
            #else
            return NSHostingController(rootView: PluginsRootView()
                .environmentObject(PlayerService.shared)
                .environmentObject(AccountStore.shared))
            #endif
        case .unifiedShortVideo:
            #if os(iOS)
            return UIHostingController(rootView: UnifiedShortVideoFavoritesView())
            #else
            return NSHostingController(rootView: UnifiedShortVideoFavoritesView())
            #endif
        case .shortVideoFavorites(let platform):
            #if os(iOS)
            return UIHostingController(rootView: ShortVideoFavoritesView(platform: platform))
            #else
            return NSHostingController(rootView: ShortVideoFavoritesView(platform: platform))
            #endif
        }
    }
}

import SwiftUI

/// Minimal iOS 15-safe stand-ins for fork-only SwiftUI helpers referenced by
/// the grafted plugin / unified-favorites views.

struct EmptyStateView: View {
    let icon: String
    let title: LocalizedStringKey
    var subtitle: LocalizedStringKey?

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 40))
                .foregroundStyle(.tertiary)
            Text(title)
                .font(.headline)
            if let subtitle {
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct MarqueeText: View {
    let text: String
    var fontSize: CGFloat = 13
    var fontWeight: Font.Weight = .medium
    var hugsText = false

    var body: some View {
        Text(text)
            .font(.system(size: fontSize, weight: fontWeight))
            .lineLimit(1)
    }
}

struct CachedAsyncImage<Placeholder: View>: View {
    let url: URL?
    var animated: Bool = true
    @ViewBuilder var placeholder: () -> Placeholder

    var body: some View {
        if let url {
            AsyncImage(url: url) { phase in
                if let image = phase.image {
                    image.resizable().scaledToFill()
                } else {
                    placeholder()
                }
            }
        } else {
            placeholder()
        }
    }
}

/// Value-based link fallback (iOS 15 has no NavigationLink(value:)).
struct DestinationLink<Label: View>: View {
    let value: Destination
    @ViewBuilder var label: () -> Label

    var body: some View {
        NavigationLink { destinationView } label: { label() }
    }

    @ViewBuilder private var destinationView: some View {
        if case .localPlaylist(let playlist) = value {
            // 崩溃栈定案：EnvironmentObject.error() → assertionFailure，正是这个
            // SwiftUI NavigationLink 目标缺 PlayerService 环境对象；UIKit 宿主
            // 的 DestinationControllers 里有注入，这条 graft 路径漏了，一进
            // 带 toolbar Menu 的详情页就闪退。
            ImportedPlaylistDetailView(playlist: playlist)
                .environmentObject(PlayerService.shared)
                .environmentObject(AccountStore.shared)
        } else {
            EmptyView()
        }
    }
}

private struct OpenDestinationKey: EnvironmentKey {
    static let defaultValue: (Destination) -> Void = { _ in }
}

extension EnvironmentValues {
    var openDestination: (Destination) -> Void {
        get { self[OpenDestinationKey.self] }
        set { self[OpenDestinationKey.self] = newValue }
    }
}

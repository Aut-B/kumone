import SwiftUI

/// The now-playing page's sheet: sound effects open from several places, so
/// they share a single presentation because iOS 15 only honours one `.sheet`
/// per view.
enum NowPlayingSheet: Identifiable {
    case soundEffects

    var id: String {
        switch self {
        case .soundEffects:
            return "soundEffects"
        }
    }
}

/// Immersive full-window now-playing page: artwork-tinted gradient backdrop,
/// large artwork on the left, big synced lyrics on the right.
struct NowPlayingView: View {
    let onOpenDestination: (Destination) -> Void

    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var lyricsCursor = PlayerService.shared.lyricsCursor
    @EnvironmentObject private var account: AccountStore
    @EnvironmentObject private var settings: SettingsManager
    #if os(macOS)
    @EnvironmentObject private var artworkStore: NowPlayingArtworkStore
    #endif
    #if os(iOS)
    @Environment(\.dismissNowPlayingAction) private var dismissNowPlayingAction
    @Environment(\.dismissNowPlayingDragAction) private var dismissNowPlayingDragAction
    #endif

    #if os(iOS)
    @State private var loadedArtwork = CachedImageState()
    @State private var loadedArtworkColors: ArtworkColors = .fallback
    #endif
    @State private var activeIndex: Int?
    @State private var isUserScrolling = false
    @State private var showLyricsOnMobile = false
    @State private var showQueueOnMobile = false
    /// Lyrics or comments in the regular page's right column (macOS, iPad).
    @State private var regularColumnPage = RegularColumnPage.lyrics
    #if os(iOS)
    @State private var activeSheet: NowPlayingSheet?
    /// Held here rather than by the controls so the panel can sit above the
    /// whole page, with a catcher that closes it on a tap anywhere else.
    @State private var showsVolumeControl = false
    #endif

    var body: some View {
        GeometryReader { geo in
            let isCompact = geo.size.width < 720
            ZStack {
                backdrop

                if isCompact {
                    compactLayout(size: geo.size)
                } else {
                    #if os(iOS)
                    switch settings.landscapeNowPlayingStyle {
                    case .classic:
                        iPadTwoPaneLayout(size: geo.size)
                    case .immersive:
                        landscapeImmersiveLayout(size: geo.size)
                    }
                    #else
                    regularLayout(size: geo.size)
                    #endif
                }
            }
            // Pin to the screen width so an intrinsically-wide child can never
            // stretch the ZStack and push the corner overlays off-screen.
            .frame(width: geo.size.width)
            #if os(iOS)
            .overlayPreferenceValue(CompactVolumeButtonAnchorKey.self) { anchor in
                volumeLayer(buttonAnchor: anchor)
            }
            #endif
            #if os(macOS)
            .overlay(alignment: .topTrailing) {
                // Toward the top-trailing corner, level with the window
                // buttons (#128): a 36pt bubble whose center matches the 14pt
                // traffic lights (y 19…33 inside the 52pt titlebar). Clear of
                // the leading corner, where the sidebar toggle sits on the
                // page below.
                collapseButton(diameter: 36, glyphSize: 14)
                    .padding(.top, 8)
                    .padding(.trailing, 24)
            }
            #else
            // iPhone（紧凑）：向下按钮留在左上角，那里没有系统窗口按钮。
            .overlay(alignment: .topLeading) {
                if isCompact, showsClassicChrome(isCompact: isCompact) {
                    collapseButton(diameter: 36, glyphSize: 14)
                        .padding(.top, 20)
                        .padding(.leading, 20)
                }
            }
            // iPad / 宽屏：左上角被 iPadOS 的窗口控制（关闭/缩放）占着，向下按钮
            // 与之重合会误触。挪到**底部右侧浮动**，避开顶部窗口按钮与底部中央
            // 的窗口控制点；不影响 iPhone（仍在左上）。纯位置调整、无动画/阴影。
            .overlay(alignment: .bottomTrailing) {
                if !isCompact, showsClassicChrome(isCompact: isCompact) {
                    collapseButton(diameter: 36, glyphSize: 14)
                        .padding(.trailing, 20)
                        .padding(.bottom, 20)
                }
            }
            #endif
            .overlay(alignment: .topTrailing) {
                if isCompact, showsClassicChrome(isCompact: isCompact) {
                    HStack(spacing: 8) {
                        #if os(iOS)
                        SoundEffectsButton(
                            action: { activeSheet = NowPlayingSheet.soundEffects },
                            diameter: 36,
                            glyphSize: 14
                        )
                        #endif

                        if !lyricsUnavailable {
                            Button {
                                withAnimation(AppAnimation.standard) {
                                    showLyricsOnMobile.toggle()
                                }
                            } label: {
                                Image(systemName: showLyricsOnMobile ? "music.note" : "quote.bubble")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(showLyricsOnMobile ? Theme.accent : .white.opacity(0.85))
                                    .frame(width: 36, height: 36)
                                    .background(.white.opacity(0.12), in: Circle())
                            }
                            .buttonStyle(.pressable)
                        }
                    }
                    .padding(.top, 20)
                    .padding(.trailing, 20)
                }
            }
            #if os(iOS)
            .overlay {
                if settings.nowPlayingMode == .minimal && showQueueOnMobile {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { showQueueOnMobile = false }
                        .accessibilityLabel("关闭播放列表")
                        .accessibilityAddTraits(.isButton)
                }
            }
            #endif
        }
        #if os(macOS)
        // The window toolbar is hidden while this page is up, but SwiftUI keeps
        // reserving its safe area, which pushed the whole immersive layout —
        // close button included — a toolbar's height down from the window top.
        // iOS keeps its safe area: there the inset is the status bar / notch.
        .ignoresSafeArea()
        #endif
        .preferredColorScheme(.dark)
        // A NetEase song's comments are one request; start it with the track so
        // opening the panel can reuse the page instead of waiting on the wire.
        // 单个 .task 承载两条评论预热线：iOS 15 对同一视图上的多个同 id
        // .task 调度不可靠（382 转圈回归的同类雷区），385 的双 .task 在
        // 6S 上把加载线带挂了（#386），合并成一个。
        .task(id: player.currentTrack?.id) {
            prefetchNeteaseComments()
            warmBilibiliCommentCaches()
        }
        #if os(iOS)
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .soundEffects:
                NavigationView {
                    SoundEffectsPage(initialSection: .equalizer)
                        .environmentObject(settings)
                        .toolbar {
                            ToolbarItem(placement: .topBarTrailing) {
                                Button("完成") { activeSheet = nil }
                                    .tint(Color.primary)
                            }
                        }
                }
                .navigationViewStyle(.stack)
            }
        }
        .modifier(OfflinePlaybackAlert(player: player, onDownloads: { onOpenDestination(.downloaded) },
            enabled: player.showNowPlaying && !(settings.nowPlayingMode == .minimal && showQueueOnMobile)))
        .modifier(MeteredDownloadAlert(enabled: player.showNowPlaying && !(settings.nowPlayingMode == .minimal && showQueueOnMobile)))
        #endif
        #if os(iOS)
        .task(id: currentArtworkURL) {
            await loadArtwork()
        }
        #endif
        #if os(iOS)
        .onAppear {
            showLyricsOnMobile = settings.nowPlayingMode == .immersive && canOpenLyricsPanel
            showQueueOnMobile = false
        }
        .onChange(of: settings.nowPlayingMode) { _ in
            showLyricsOnMobile = settings.nowPlayingMode == .immersive && canOpenLyricsPanel
            showQueueOnMobile = false
        }
        .onChange(of: player.currentTrack?.id) { _ in
            if showsCommentsWithoutLyrics {
                // Comments are this track's only panel, and the immersive
                // layout has no lyrics button to bring it back from the cover.
                if settings.nowPlayingMode == .immersive {
                    showLyricsOnMobile = true
                }
                return
            }
            if !canOpenLyricsPanel
                || settings.nowPlayingMode == .minimal
                || settings.nowPlayingMode == .vinyl {
                showLyricsOnMobile = false
            }
        }
        #endif
        #if os(macOS)
        .onExitCommand {
            close()
        }
        #endif
    }

    private var hasLyricsColumn: Bool {
        if lyricsUnavailable { return false }
        if let lyrics = player.lyrics, !lyrics.isEmpty { return true }
        return player.lyrics == nil // still loading — keep layout stable
    }

    /// Plugin tracks carry no lyric source. `hasNoLyrics` is only published by
    /// `startPlaying`, so a restored session must fall back to the track tag.
    private var lyricsUnavailable: Bool {
        #if os(iOS)
        return player.hasNoLyrics || player.currentTrack?.isPluginTrack == true
        #else
        return player.currentTrack?.isPluginTrack == true
        #endif
    }

    /// The lyrics panel is only worth opening when it has lyrics to show, or
    /// comments to swipe to. A short-video song has neither.
    private var canOpenLyricsPanel: Bool {
        !lyricsUnavailable || (settings.swipeToComments && commentsTrack != nil)
    }

    /// A plugin track with no lyrics has no lyrics button in the compact
    /// classic chrome. Keep its comments pager on screen so they stay reachable.
    private var showsCommentsWithoutLyrics: Bool {
        #if os(iOS)
        return lyricsUnavailable
            && commentsTrack != nil
            && settings.swipeToComments
        #else
        return false
        #endif
    }

    private func close() {
        #if os(iOS)
        if let dismissNowPlayingAction {
            dismissNowPlayingAction()
        } else {
            withAnimation(NowPlayingPresentationMetrics.presentationAnimation) {
                player.showNowPlaying = false
            }
        }
        #else
        player.showNowPlaying = false
        #endif
    }

    private func showsClassicChrome(isCompact: Bool) -> Bool {
        #if os(iOS)
        return !isCompact || settings.nowPlayingMode == .classic
        #else
        return true
        #endif
    }

    /// Collapse back to the browse UI. Shared by both platforms so the macOS
    /// layout can park it beside the window buttons (#128).
    private func collapseButton(diameter: CGFloat, glyphSize: CGFloat) -> some View {
        Button {
            close()
        } label: {
            Image(systemName: "chevron.down")
                .font(.system(size: glyphSize, weight: .semibold))
                .foregroundStyle(.white.opacity(0.85))
                .frame(width: diameter, height: diameter)
                .background(.white.opacity(0.12), in: Circle())
        }
        .buttonStyle(.pressable)
    }

    /// Jump straight to the line the song is on. Used when the view appears,
    /// where waiting for the next line change would leave the lyrics parked at
    /// the top. Scrolling is deferred a turn: the list has not laid out yet
    /// while `onAppear` runs, and `scrollTo` on an unlaid list does nothing.
    private func adoptCursor(proxy: ScrollViewProxy) {
        let index = lyricsCursor.activeIndex
        activeIndex = index
        guard let index else { return }
        DispatchQueue.main.async {
            proxy.scrollTo(index, anchor: .center)
        }
    }

    // MARK: - Backdrop

    private var artworkImage: PlatformImage? {
        #if os(macOS)
        artworkStore.artwork
        #else
        loadedArtwork.image(for: currentArtworkURL)
        #endif
    }

    private var colors: ArtworkColors {
        #if os(macOS)
        artworkStore.colors
        #else
        artworkImage == nil ? .fallback : loadedArtworkColors
        #endif
    }

    private var backdrop: some View {
        ZStack {
            LinearGradient(
                colors: [colors.primary, colors.secondary],
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
            RadialGradient(
                colors: [.white.opacity(0.12), .clear],
                center: .topLeading, startRadius: 0, endRadius: 700
            )
            PlayerAmbienceOverlay()
            LinearGradient(
                colors: [.clear, .black.opacity(0.35)],
                startPoint: .top, endPoint: .bottom
            )
        }
        .ignoresSafeArea()
        .animation(.easeInOut(duration: 0.8), value: colors)
    }

    #if os(iOS)
    private var currentArtworkURL: URL? {
        player.currentTrack?.album.picUrl?.resizedImageURL(768)
    }

    private func loadArtwork() async {
        loadedArtworkColors = .fallback
        guard let urlString = player.currentTrack?.album.picUrl,
              let url = currentArtworkURL else {
            loadedArtwork = CachedImageState()
            return
        }
        loadedArtwork = CachedImageState(url: url)
        let image = await ImageCache.shared.image(for: url) { preview in
            applyArtwork(preview, for: url, cacheKey: urlString)
        }
        if let image { applyArtwork(image, for: url, cacheKey: urlString) }
    }

    private func applyArtwork(_ image: PlatformImage, for url: URL, cacheKey: String) {
        guard !Task.isCancelled, currentArtworkURL == url else { return }
        loadedArtwork.finish(image, for: url)
        loadedArtworkColors = ArtworkPalette.extract(from: image, cacheKey: cacheKey)
    }
    #endif

    // MARK: - Layouts

    #if os(iOS)
    /// iPad **同屏双栏**：一屏里始终同时显示**两栏**，且**歌词常驻**。
    /// 默认 [歌词 | 评论]；右滑 → 评论向右滑退、封面从左滑入 → [封面 | 歌词]；
    /// 左滑回 [歌词 | 评论]。绝不做成“一块单独占一页”。
    @State private var iPadPaneIndex: Int = 1   // 1 = [歌词|评论]，0 = [封面|歌词]

    private func iPadTwoPaneLayout(size: CGSize) -> some View {
        VStack(spacing: 0) {
            if size.width >= 1000 {
                // 大 iPad（≈12"）：**三栏同屏** 封面 | 歌词 | 评论，都在一屏
                HStack(spacing: 0) {
                    iPadCoverPane(size: size)
                    Divider().opacity(0.12)
                    iPadLyricsPane
                    Divider().opacity(0.12)
                    iPadCommentsPane
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // 小 iPad：两栏同屏 + 横滑（默认[歌词|评论]，右滑→[封面|歌词]）
                ZStack {
                    HStack(spacing: 0) {
                        iPadLyricsPane
                        Divider().opacity(0.12)
                        iPadCommentsPane
                    }
                    .opacity(iPadPaneIndex == 1 ? 1 : 0)
                    .offset(x: iPadPaneIndex == 1 ? 0 : -size.width * 0.5)
                    .allowsHitTesting(iPadPaneIndex == 1)

                    HStack(spacing: 0) {
                        iPadCoverPane(size: size)
                        Divider().opacity(0.12)
                        iPadLyricsPane
                    }
                    .opacity(iPadPaneIndex == 0 ? 1 : 0)
                    .offset(x: iPadPaneIndex == 0 ? 0 : size.width * 0.5)
                    .allowsHitTesting(iPadPaneIndex == 0)
                }
                .animation(AppAnimation.standard, value: iPadPaneIndex)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                // simultaneous：内层歌词/评论仍可纵向滚动；只在明显横向拖动（|dx|>|dy|）
                // 时翻栏，解决「右滑/左滑被内层 ScrollView 吃掉、切不动」。
                .simultaneousGesture(
                    DragGesture(minimumDistance: 25)
                        .onEnded { value in
                            let dx = value.translation.width
                            let dy = value.translation.height
                            guard abs(dx) > abs(dy), abs(dx) > 60 else { return }
                            withAnimation(AppAnimation.standard) {
                                if dx > 0, iPadPaneIndex == 1 {
                                    iPadPaneIndex = 0
                                } else if dx < 0, iPadPaneIndex == 0 {
                                    iPadPaneIndex = 1
                                }
                            }
                        }
                )
            }

            VStack(spacing: 12) {
                NowPlayingScrubber()
                controls()
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 20)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func iPadCoverPane(size: CGSize) -> some View {
        VStack(spacing: 16) {
            Spacer(minLength: 0)
            artworkView(size: min(size.width * 0.24, 260))
            trackMetaView
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var iPadLyricsPane: some View {
        IOSImmersiveLyricsColumn()
            .padding(.leading, 22)
            .padding(.trailing, 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var iPadCommentsPane: some View {
        Group {
            if let track = commentsTrack {
                RegularCommentsPanel(track: track)
                    .id(track.id)
            } else {
                Text("这首歌暂无评论")
                    .foregroundStyle(.white.opacity(0.6))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
#endif

    private func regularLayout(size: CGSize) -> some View {
        // Everything below the artwork needs ~300pt; shrink the artwork on
        // short displays (iPhone landscape) instead of clipping it.
        let artworkSize = max(120, min(340, size.width * 0.32, size.height - 300))
        // Cap the two-column band and centre it. Spreading each column to
        // `.infinity` across an ultra-wide display (iPad landscape, ~1368pt)
        // left the left column's content floating in an oversized half and a
        // wide blank gutter on the right (#62).
        let maxBandWidth: CGFloat = hasRegularRightColumn ? 1040 : 560
        return HStack(spacing: 0) {
            leftColumn(artworkSize: artworkSize)
                .frame(maxWidth: .infinity)
            if hasRegularRightColumn {
                regularRightColumn
                    .frame(maxWidth: .infinity)
            }
        }
        .frame(maxWidth: maxBandWidth)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 48)
        .padding(.vertical, size.height < 500 ? 24 : 40)
    }

    #if os(iOS)
    /// Full-screen karaoke page for iPhone landscape / iPad. The scrubber is
    /// deliberately absent: the sung line and its wipe own the middle of the
    /// screen, the track sits at the bottom-left and the transport at the
    /// bottom-right, over a slowly drifting artwork backdrop.
    private func landscapeImmersiveLayout(size: CGSize) -> some View {
        ZStack {
            AnimatedKaraokeBackdrop(
                image: artworkImage, colors: colors,
                // A full-screen blur redrawn 24 times a second is not worth it
                // while nothing moves or the queue covers the lyrics.
                isPaused: !player.isPlaying || showQueueOnMobile
            )

            VStack(spacing: 0) {
                landscapeUtilityRow
                    .padding(.top, 18)
                    .padding(.trailing, 24)

                Group {
                    if showQueueOnMobile {
                        CompactQueueContent()
                            .transition(.opacity)
                    } else {
                        lyricsScroll(
                            topInset: max(12, size.height * 0.06),
                            bottomInset: max(20, size.height * 0.10),
                            horizontalPadding: 60,
                            karaoke: true
                        )
                        .transition(.opacity)
                    }
                }
                .frame(maxWidth: 1000)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .animation(.easeInOut(duration: 0.2), value: showQueueOnMobile)

                HStack(alignment: .center, spacing: 14) {
                    landscapeNowPlayingMetadata
                    Spacer(minLength: 12)
                    landscapeTransportRow
                }
                .padding(.horizontal, 28)
                .padding(.bottom, max(16, size.height * 0.03))
            }
        }
    }

    private var landscapeUtilityRow: some View {
        HStack(spacing: 10) {
            Spacer(minLength: 0)

            SoundEffectsButton(action: { activeSheet = NowPlayingSheet.soundEffects })

            circleButton(
                icon: "list.bullet", size: 15,
                tint: showQueueOnMobile ? Theme.accent : nil
            ) {
                withAnimation(AppAnimation.standard) {
                    showQueueOnMobile.toggle()
                }
            }
            .accessibilityLabel(showQueueOnMobile ? "关闭播放队列" : "显示播放队列")

            RoutePickerButton(diameter: 40, glyphSize: 16)
        }
    }

    private var landscapeNowPlayingMetadata: some View {
        HStack(spacing: 12) {
            artworkView(size: 52, shadowRadius: 10, cornerRadius: 12)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(player.currentTrack?.name ?? "")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if player.currentTrack?.fee == 1 {
                        VIPBadge()
                    }
                }
                if let track = player.currentTrack {
                    NowPlayingTrackDestinationLinks(
                        track: track,
                        font: .system(size: 12),
                        color: .white.opacity(0.62),
                        onOpenDestination: onOpenDestination
                    )
                    .lineLimit(1)
                }
            }
        }
        .frame(maxWidth: 360, alignment: .leading)
    }

    private var landscapeTransportRow: some View {
        HStack(spacing: 14) {
            circleButton(icon: "backward.fill", size: 18) {
                player.previous()
            }
            .accessibilityLabel("上一首")

            playPauseButton(diameter: 50, glyphSize: 20)

            circleButton(icon: "forward.fill", size: 18) {
                player.next()
            }
            .accessibilityLabel("下一首")

            if let track = player.currentTrack {
                let liked = account.isLiked(track.id)
                Button {
                    Task { await account.toggleLike(trackID: track.id) }
                } label: {
                    Image(systemName: liked ? "heart.fill" : "heart")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(liked ? Theme.accent : .white.opacity(0.85))
                        .frame(width: 40, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.pressable)
                .accessibilityLabel(liked ? "取消喜欢" : "喜欢")
            } else {
                // Keep the trailing slot so the transport never shifts.
                Color.clear.frame(width: 40, height: 40)
            }
        }
        .accessibilityIdentifier("landscapeTransportRow")
    }

    /// A continuously moving backdrop for the karaoke page: the blurred cover
    /// drifts and breathes while two artwork-tinted glows slide across it.
    ///
    /// `TimelineView` drives the phase rather than a `repeatForever`
    /// animation on `@State`: the artwork image arrives asynchronously, and an
    /// image inserted after the animation started inherited its end value and
    /// stayed still — the reported "动态背景不动".
    private struct AnimatedKaraokeBackdrop: View {
        let image: PlatformImage?
        let colors: ArtworkColors
        var isPaused = false

        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        private static let cycle: TimeInterval = 18

        var body: some View {
            // Reduce Motion holds the backdrop at its rest pose instead of
            // redrawing a full-screen blur 24 times a second.
            TimelineView(.animation(minimumInterval: 1.0 / 24.0, paused: reduceMotion || isPaused)) { context in
                let t = context.date.timeIntervalSinceReferenceDate
                let sway = reduceMotion ? 0 : sin(t * 2 * .pi / Self.cycle)
                let breathe = reduceMotion ? 0 : cos(t * 2 * .pi / (Self.cycle * 0.78))

                GeometryReader { geo in
                    ZStack {
                        LinearGradient(
                            colors: [colors.primary, colors.secondary],
                            startPoint: .topLeading, endPoint: .bottomTrailing
                        )

                        if let image {
                            Image(platformImage: image)
                                .resizable()
                                .scaledToFill()
                                .frame(
                                    width: geo.size.width * 1.5,
                                    height: geo.size.height * 1.5
                                )
                                .blur(radius: 70)
                                .drawingGroup()
                                .rotationEffect(.degrees(2.5 * sway))
                                .scaleEffect(1.02 + 0.08 * breathe)
                                .offset(
                                    x: geo.size.width * 0.06 * sway,
                                    y: geo.size.height * 0.05 * breathe
                                )
                                .opacity(0.62)
                        }

                        RadialGradient(
                            colors: [colors.primary.opacity(0.55), .clear],
                            center: .center, startRadius: 0,
                            endRadius: geo.size.width * 0.75
                        )
                        .frame(width: geo.size.width * 1.2, height: geo.size.width * 1.2)
                        .offset(
                            x: -geo.size.width * 0.28 + 60 * sway,
                            y: -geo.size.height * 0.22 + 40 * breathe
                        )
                        .blendMode(.plusLighter)
                        .drawingGroup()

                        RadialGradient(
                            colors: [colors.secondary.opacity(0.5), .clear],
                            center: .center, startRadius: 0,
                            endRadius: geo.size.width * 0.7
                        )
                        .frame(width: geo.size.width, height: geo.size.width)
                        .offset(
                            x: geo.size.width * 0.3 - 50 * breathe,
                            y: geo.size.height * 0.25 - 30 * sway
                        )
                        .blendMode(.plusLighter)
                        .drawingGroup()

                        LinearGradient(
                            colors: [.black.opacity(0.16), .black.opacity(0.5)],
                            startPoint: .top, endPoint: .bottom
                        )
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()
                }
            }
            .ignoresSafeArea()
            .accessibilityHidden(true)
        }
    }
    #endif

    @ViewBuilder
    private func compactLayout(size: CGSize) -> some View {
        #if os(iOS)
        switch settings.nowPlayingMode {
        case .vinyl:
            vinylCompactLayout(size: size)
        case .classic:
            classicCompactLayout(size: size)
        case .immersive:
            immersiveCompactLayout(size: size)
        case .minimal:
            minimalCompactLayout(size: size)
        }
        #else
        switch settings.nowPlayingMode {
        case .vinyl:
            vinylCompactLayout(size: size)
        default:
            classicCompactLayout(size: size)
        }
        #endif
    }

    private func vinylCompactLayout(size: CGSize) -> some View {
        let discDimension = min(size.width - 64, size.height * 0.42, 320)
        // The queue outranks the vinyl/lyrics surfaces: on a plugin track with
        // no lyrics and no comments `canOpenLyricsPanel` is false, and without
        // this precedence the queue button looks dead.
        let showsVinyl = !showQueueOnMobile && (!showLyricsOnMobile || !canOpenLyricsPanel)

        return VStack(spacing: 0) {
            #if os(iOS)
            Color.clear.frame(
                height: NowPlayingPresentationMetrics.immersiveHeaderTopInset
            )

            CompactTrackHeader(
                showsExpandedArtwork: showsVinyl,
                onOpenDestination: onOpenDestination
            )
                .padding(.bottom, 10)
            #else
            Spacer().frame(height: 30)
            trackMetaView
                .padding(.bottom, 10)
            #endif

            ZStack {
                if showsVinyl {
                    VStack(spacing: 12) {
                        Spacer(minLength: 4)

                        VinylTurntableView(
                            artworkImage: artworkImage,
                            isPlaying: player.isPlaying,
                            trackId: player.currentTrack?.id,
                            size: discDimension,
                            onTap: {
                                guard canOpenLyricsPanel else { return }
                                withAnimation(AppAnimation.standard) {
                                    showLyricsOnMobile = true
                                }
                            },
                            onNextTrack: {
                                player.next()
                            },
                            onPreviousTrack: {
                                player.previous()
                            }
                        )
                        .accessibilityIdentifier("vinylTurntable")

                        MiniLyricsView(onOpen: {
                            guard canOpenLyricsPanel else { return }
                            withAnimation(AppAnimation.standard) {
                                showLyricsOnMobile = true
                            }
                        })
                        .frame(maxWidth: .infinity, maxHeight: 70)

                        Spacer(minLength: 0)
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.95)))
                } else if showQueueOnMobile {
                    #if os(iOS)
                    CompactQueueContent()
                        .transition(.opacity)
                    #else
                    lyricsColumn
                        .transition(.opacity)
                    #endif
                } else {
                    #if os(iOS)
                    NowPlayingLyricsPager(
                        isShown: true,
                        horizontalInset: 32
                    ) {
                        IOSImmersiveLyricsColumn()
                            .contentShape(Rectangle())
                            .onTapGesture {
                                withAnimation(AppAnimation.standard) {
                                    showLyricsOnMobile = false
                                }
                            }
                    }
                    .transition(.opacity.combined(with: .scale(scale: 1.05)))
                    #else
                    lyricsColumn
                        .contentShape(Rectangle())
                        .onTapGesture {
                            withAnimation(AppAnimation.standard) {
                                showLyricsOnMobile = false
                            }
                        }
                        .transition(.opacity.combined(with: .scale(scale: 1.05)))
                    #endif
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            #if os(iOS)
            immersiveControls
            #else
            VStack(spacing: 12) {
                NowPlayingScrubber()
                    .padding(.horizontal, 24)
                controls()
            }
            .padding(.bottom, 24)
            #endif
        }
        .frame(width: max(size.width - 64, 0))
        .padding(.horizontal, 32)
    }

    private func classicCompactLayout(size: CGSize) -> some View {
        let artworkDim = min(size.width - 64, size.height * 0.38, 300)
        return VStack(spacing: 20) {
            Spacer().frame(height: 44)
            if (showLyricsOnMobile && canOpenLyricsPanel) || showsCommentsWithoutLyrics {
                #if os(iOS)
                NowPlayingLyricsPager(
                    isShown: true,
                    horizontalInset: 16
                ) {
                    lyricsColumn
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .transition(.opacity)
                #else
                lyricsColumn
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .transition(.opacity)
                #endif
            } else {
                VStack(spacing: 20) {
                    artworkView(size: artworkDim)
                    trackMetaView
                    MiniLyricsView {
                        guard canOpenLyricsPanel else { return }
                        withAnimation(AppAnimation.standard) {
                            showLyricsOnMobile = true
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .transition(.opacity)
            }
            VStack(spacing: 12) {
                NowPlayingScrubber()
                    .padding(.horizontal, 24)
                controls()
            }
            .padding(.bottom, 24)
        }
        .padding(.horizontal, 16)
    }

    #if os(iOS)
    private func immersiveCompactLayout(size: CGSize) -> some View {
        let artworkDimension = min(size.width - 112, size.height * 0.3, 250)
        // Queue precedence, same reason as `showsVinyl` above.
        let showsExpandedArtwork =
            !showQueueOnMobile && (!showLyricsOnMobile || !canOpenLyricsPanel)

        return VStack(spacing: 0) {
            Color.clear.frame(
                height: NowPlayingPresentationMetrics.immersiveHeaderTopInset
            )

            CompactTrackHeader(
                showsExpandedArtwork: showsExpandedArtwork,
                onOpenDestination: onOpenDestination,
                onTapArtwork: collapseImmersiveArtwork
            )
            .padding(.bottom, 14)

            ZStack {
                immersiveArtworkContent(artworkDimension: artworkDimension)
                    .opacity(showsExpandedArtwork ? 1 : 0)
                    .allowsHitTesting(showsExpandedArtwork)
                    .accessibilityHidden(!showsExpandedArtwork)

                if showQueueOnMobile {
                    CompactQueueContent()
                        .transition(.opacity)
                } else if canOpenLyricsPanel {
                    NowPlayingLyricsPager(
                        isShown: showLyricsOnMobile,
                        horizontalInset: 32
                    ) {
                        IOSImmersiveLyricsColumn()
                    }
                        .opacity(showLyricsOnMobile ? 1 : 0)
                        .allowsHitTesting(showLyricsOnMobile)
                        .accessibilityHidden(!showLyricsOnMobile)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            immersiveControls
        }
        .frame(width: max(size.width - 64, 0))
        .padding(.horizontal, 32)
        .overlayPreferenceValue(ImmersiveArtworkFramePreferenceKey.self) { frames in
            GeometryReader { proxy in
                if let compactAnchor = frames[.compact],
                   let expandedAnchor = frames[.expanded] {
                    let compactFrame = proxy[compactAnchor]
                    let expandedFrame = proxy[expandedAnchor]
                    let targetFrame = showsExpandedArtwork ? expandedFrame : compactFrame
                    let targetCenterX = showsExpandedArtwork
                        ? size.width / 2
                        : compactFrame.midX

                    immersiveArtworkSurface(isExpanded: showsExpandedArtwork)
                        .frame(width: targetFrame.width, height: targetFrame.height)
                        .position(x: targetCenterX, y: targetFrame.midY)
                        .accessibilityIdentifier("immersiveArtwork")
                }
            }
            .allowsHitTesting(false)
        }
    }

    /// The volume panel, above the button that opened it, over a clear
    /// catcher that covers the page: a tap anywhere else only closes it.
    @ViewBuilder
    private func volumeLayer(buttonAnchor: Anchor<CGRect>?) -> some View {
        if let buttonAnchor {
            GeometryReader { proxy in
                let button = proxy[buttonAnchor]
                ZStack(alignment: .topLeading) {
                    if showsVolumeControl {
                        Color.clear
                            .contentShape(Rectangle())
                            .ignoresSafeArea()
                            .onTapGesture(perform: closeVolumeControl)
                            .accessibilityHidden(true)
                    }

                    Color.clear
                        .frame(width: button.width, height: button.height)
                        .overlay(alignment: .bottom) {
                            if showsVolumeControl {
                                CompactVolumePopover()
                                    .offset(y: -button.height)
                                    .transition(.opacity.combined(with: .scale(scale: 0.9, anchor: .bottom)))
                            }
                        }
                        .position(x: button.midX, y: button.midY)
                }
            }
        }
    }

    private func closeVolumeControl() {
        withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
            showsVolumeControl = false
        }
    }

    private var immersiveControls: some View {
        VStack(spacing: 17) {
            NowPlayingScrubber()
            CompactTransportControls()
            CompactSecondaryControls(
                showsVolumeControl: $showsVolumeControl,
                showsLyrics: showLyricsOnMobile,
                showsLyricsButton: !lyricsUnavailable,
                showsQueue: showQueueOnMobile,
                onToggleLyrics: toggleImmersiveLyrics,
                onToggleQueue: toggleImmersiveQueue,
                onOpenSoundEffects: { activeSheet = NowPlayingSheet.soundEffects }
            )
        }
        .padding(.top, 14)
        .padding(.bottom, 10)
        .accessibilityIdentifier("immersiveControls")
    }

    private func immersiveArtworkContent(artworkDimension: CGFloat) -> some View {
        VStack(spacing: 18) {
            Spacer(minLength: 8)
            Color.clear
                .frame(width: artworkDimension, height: artworkDimension)
                .anchorPreference(
                    key: ImmersiveArtworkFramePreferenceKey.self,
                    value: .bounds
                ) { [.expanded: $0] }
            MiniLyricsView(onOpen: showImmersiveLyrics)
                .frame(maxWidth: .infinity, maxHeight: 96)
            Spacer(minLength: 0)
        }
    }

    private func immersiveArtworkSurface(isExpanded: Bool) -> some View {
        Group {
            if let artworkImage {
                Image(platformImage: artworkImage)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Rectangle()
                    .fill(.white.opacity(isExpanded ? 0.06 : 0.1))
                    .overlay {
                        Image(systemName: "music.note")
                            .font(.system(size: isExpanded ? 48 : 18, weight: .light))
                            .foregroundStyle(.white.opacity(isExpanded ? 0.3 : 0.45))
                    }
            }
        }
        .clipShape(
            RoundedRectangle(
                cornerRadius: isExpanded ? 18 : 12,
                style: .continuous
            )
        )
        .shadow(
            color: .black.opacity(isExpanded ? 0.45 : 0.22),
            radius: isExpanded ? 36 : 10,
            y: isExpanded ? 18 : 4
        )
    }

    private func toggleImmersiveLyrics() {
        guard canOpenLyricsPanel else { return }
        withAnimation(ImmersiveArtworkTransition.animation) {
            if showQueueOnMobile {
                showQueueOnMobile = false
                showLyricsOnMobile = true
            } else {
                showLyricsOnMobile.toggle()
            }
        }
    }

    private func showImmersiveLyrics() {
        guard canOpenLyricsPanel else { return }
        withAnimation(ImmersiveArtworkTransition.animation) {
            showQueueOnMobile = false
            showLyricsOnMobile = true
        }
    }

    /// Tapping the top-left cover while lyrics/queue are up returns to the
    /// expanded artwork — the Apple Music gesture requested in #50. Idempotent,
    /// so a tap while already expanded is a harmless no-op — except for a
    /// plugin track with comments only, where it reopens the comments page.
    private func collapseImmersiveArtwork() {
        withAnimation(ImmersiveArtworkTransition.animation) {
            if showLyricsOnMobile || showQueueOnMobile {
                showLyricsOnMobile = false
                showQueueOnMobile = false
            } else if showsCommentsWithoutLyrics {
                showLyricsOnMobile = true
            }
        }
    }

    private func toggleImmersiveQueue() {
        withAnimation(ImmersiveArtworkTransition.animation) {
            showQueueOnMobile.toggle()
        }
    }

    private func minimalCompactLayout(size: CGSize) -> some View {
        let contentWidth = max(size.width - 64, 0)
        let artworkDimension = min(contentWidth, size.height * 0.52, 378)

        return VStack(spacing: 0) {
            ZStack(alignment: .top) {
                Color.clear
                MinimalTrackInfoRow(
                    onOpenDestination: onOpenDestination,
                    onOpenSoundEffects: { activeSheet = NowPlayingSheet.soundEffects },
                    metadataOnly: true
                )
                    .padding(.top, NowPlayingPresentationMetrics.immersiveHeaderTopInset)
                    .opacity(showsMinimalLyrics ? 1 : 0)
                    .accessibilityHidden(!showsMinimalLyrics)
            }
            .frame(height: 90)

            ZStack(alignment: .top) {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture(perform: toggleMinimalLyrics)

                artworkView(size: artworkDimension)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: toggleMinimalLyrics)
                    .accessibilityIdentifier("immersiveArtwork")
                    .accessibilityLabel(canOpenLyricsPanel ? "显示歌词" : "封面")
                    .accessibilityAddTraits(canOpenLyricsPanel ? .isButton : [])
                    .accessibilityAction { toggleMinimalLyrics() }
                    .opacity(showsMinimalLyrics ? 0 : 1)
                    .allowsHitTesting(!showsMinimalLyrics)

                if canOpenLyricsPanel {
                    NowPlayingLyricsPager(
                        isShown: showLyricsOnMobile,
                        horizontalInset: 32
                    ) {
                        IOSMinimalLyricsColumn {
                            showLyricsOnMobile = false
                        }
                    }
                    .opacity(showsMinimalLyrics ? 1 : 0)
                    .allowsHitTesting(showsMinimalLyrics)
                    .accessibilityHidden(!showsMinimalLyrics)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .simultaneousGesture(
                minimalDismissGesture,
                including: showsMinimalLyrics ? .none : .all
            )
            .padding(.bottom, 20)

            minimalControls
        }
        .frame(width: contentWidth)
        .padding(.horizontal, 32)
        .padding(.bottom, 32)
        .animation(.easeInOut(duration: 0.22), value: showLyricsOnMobile)
    }

    private var minimalControls: some View {
        VStack(spacing: 22) {
            ZStack {
                MinimalTrackInfoRow(
                    onOpenDestination: onOpenDestination,
                    onOpenSoundEffects: { activeSheet = NowPlayingSheet.soundEffects }
                )
                    .opacity(showsMinimalLyrics ? 0 : 1)
                    .allowsHitTesting(!showsMinimalLyrics)
                    .accessibilityHidden(showsMinimalLyrics)
                MinimalTrackInfoRow(
                    onOpenDestination: onOpenDestination,
                    onOpenSoundEffects: { activeSheet = NowPlayingSheet.soundEffects },
                    actionsOnly: true
                )
                    .opacity(showsMinimalLyrics ? 1 : 0)
                    .allowsHitTesting(showsMinimalLyrics)
                    .accessibilityHidden(!showsMinimalLyrics)
            }
            .frame(height: 44)
            NowPlayingScrubber()
                .padding(.horizontal, 2)
                .padding(.top, 16)
            MinimalTransportControls(
                backdrop: colors,
                showQueue: $showQueueOnMobile,
                onOpenDestination: onOpenDestination
            )
                .padding(.horizontal, 2)
        }
        .accessibilityIdentifier("immersiveControls")
    }

    private func toggleMinimalLyrics() {
        guard canOpenLyricsPanel else { return }
        guard showLyricsOnMobile || player.lyrics?.isEmpty == false || commentsTrack != nil else { return }
        showLyricsOnMobile.toggle()
    }

    private var showsMinimalLyrics: Bool {
        showLyricsOnMobile && canOpenLyricsPanel
    }

    private var minimalDismissGesture: some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .global)
            .onChanged { value in
                guard let dismissNowPlayingDragAction else { return }
                let translation = value.translation
                let isDownward = translation.height > 0
                    && abs(translation.height) > abs(translation.width)
                dismissNowPlayingDragAction.onChanged(isDownward ? translation.height : 0)
            }
            .onEnded { value in
                guard let dismissNowPlayingDragAction else { return }
                let translation = value.translation
                let isDownward = translation.height > 0
                    && abs(translation.height) > abs(translation.width)
                dismissNowPlayingDragAction.onEnded(
                    isDownward ? translation.height : 0,
                    isDownward ? value.predictedEndTranslation.height : 0
                )
            }
    }
    #endif

    // MARK: - Views

    private func artworkView(
        size: CGFloat,
        shadowRadius: CGFloat = 36,
        cornerRadius: CGFloat = 18
    ) -> some View {
        Group {
            if settings.openAlbumOnArtworkClick,
               let album = player.currentTrack?.album, album.id > 0, !album.name.isEmpty {
                Button {
                    onOpenDestination(.album(album.id))
                } label: {
                    artworkSurface(size: size, shadowRadius: shadowRadius, cornerRadius: cornerRadius)
                }
                .buttonStyle(.plain)
                .noFocusRing()
                .accessibilityLabel("打开专辑：\(album.name)")
            } else {
                artworkSurface(size: size, shadowRadius: shadowRadius, cornerRadius: cornerRadius)
            }
        }
    }

    private func artworkSurface(
        size: CGFloat,
        shadowRadius: CGFloat = 36,
        cornerRadius: CGFloat = 18
    ) -> some View {
        ZStack {
            Rectangle()
                .fill(.white.opacity(0.06))
                .overlay(
                    Image(systemName: "music.note")
                        .font(.system(size: 48, weight: .light))
                        .foregroundStyle(.white.opacity(0.3))
                )
            if let artworkImage {
                if settings.circularCover && settings.circularCoverSpin {
                    TimelineView(.animation(paused: !player.isPlaying)) { timeline in
                        let degrees = timeline.date.timeIntervalSinceReferenceDate
                            .truncatingRemainder(dividingBy: 24) / 24 * 360
                        Image(platformImage: artworkImage)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .rotationEffect(.degrees(degrees))
                            .transition(.opacity)
                    }
                } else {
                    Image(platformImage: artworkImage)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .transition(.opacity)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .shadow(color: .black.opacity(0.45), radius: shadowRadius, y: shadowRadius * 0.5)
        .animation(.easeIn(duration: 0.25), value: artworkImage != nil)
        .scaleEffect(player.isPlaying ? 1 : 0.95)
        .animation(AppAnimation.bouncy, value: player.isPlaying)
    }

    private var trackMetaView: some View {
        VStack(spacing: 5) {
            HStack(spacing: 8) {
                Text(player.currentTrack?.name ?? "")
                    .font(.system(size: 21, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if player.currentTrack?.fee == 1 {
                    VIPBadge()
                }
            }
            if let track = player.currentTrack {
                NowPlayingTrackDestinationLinks(
                    track: track,
                    font: .system(size: 13.5),
                    color: .white.opacity(0.65),
                    onOpenDestination: onOpenDestination
                )
            }
        }
        .frame(maxWidth: 400)
    }

    private func leftColumn(artworkSize: CGFloat) -> some View {
        VStack(spacing: 26) {
            Spacer()

            if settings.nowPlayingMode == .vinyl {
                VinylTurntableView(
                    artworkImage: artworkImage,
                    isPlaying: player.isPlaying,
                    trackId: player.currentTrack?.id,
                    size: artworkSize,
                    onTap: {
                        player.togglePlayPause()
                    },
                    onNextTrack: {
                        player.next()
                    },
                    onPreviousTrack: {
                        player.previous()
                    }
                )
            } else {
                artworkView(size: artworkSize)
            }
            trackMetaView

            VStack(spacing: 14) {
                NowPlayingScrubber()
                    .frame(maxWidth: 380)
                controls(showsSoundEffects: true)
            }

            Spacer()
        }
        .padding(.trailing, hasLyricsColumn ? 30 : 0)
    }

    private func controls(showsSoundEffects: Bool = false) -> some View {
        // Equal-width slots so the row always fits the screen: fixed-size
        // buttons in a plain HStack summed wider than a phone (≈430pt with the
        // like button), overflowing the layout and shoving the overlays and
        // metadata off the right edge. `maxWidth: .infinity` per control makes
        // the row scale to any width instead.
        HStack(spacing: 0) {
            // The like slot stays even when the track is briefly unavailable:
            // adding or removing it re-divides the equal-width row, which made
            // every other control jump sideways during a track change.
            Group {
                if let track = player.currentTrack {
                    let liked = account.isLiked(track.id)
                    circleButton(
                        icon: liked ? "heart.fill" : "heart",
                        size: 15, tint: liked ? Theme.accent : nil
                    ) {
                        Task { await account.toggleLike(trackID: track.id) }
                    }
                    .accessibilityLabel(liked ? "取消喜欢" : "喜欢")
                } else {
                    Color.clear.frame(width: 40, height: 40)
                }
            }
            .frame(maxWidth: .infinity)

            if player.isFMMode {
                circleButton(icon: "trash", size: 14) {
                    player.fmTrash()
                }
                .accessibilityLabel("不喜欢")
                .frame(maxWidth: .infinity)
            } else {
                // All three queue orders on the one button; the cycle skips
                // AutoMix wherever it could do nothing (AutoMix off, order
                // off), so this row keeps its present width and its two-state
                // behaviour there — as it does on iOS, which has no AutoMix at
                // all. Only the three values below differ per platform.
                circleButton(
                    icon: queueOrderIcon, size: 14,
                    tint: queueOrderIsActive ? Theme.accent : nil,
                    action: cycleQueueOrder
                )
                #if os(macOS)
                .accessibilityLabel(player.queueOrder.controlHelp)
                #else
                .accessibilityLabel("随机播放")
                .accessibilityAddTraits(player.shuffleEnabled ? .isSelected : [])
                #endif
                .frame(maxWidth: .infinity)
                circleButton(icon: "backward.fill", size: 16) {
                    player.previous()
                }
                .accessibilityLabel("上一首")
                .frame(maxWidth: .infinity)
            }

            playPauseButton()
                .frame(maxWidth: .infinity)

            circleButton(icon: "forward.fill", size: 16) {
                player.next()
            }
            .accessibilityLabel("下一首")
            .frame(maxWidth: .infinity)

            RoutePickerButton(diameter: 40, glyphSize: 15)
                .frame(maxWidth: .infinity)

            #if os(iOS)
            if showsSoundEffects {
                SoundEffectsButton(
                    action: { activeSheet = NowPlayingSheet.soundEffects },
                    diameter: 40,
                    glyphSize: 15
                )
                .frame(maxWidth: .infinity)
            }
            #endif

            if player.isFMMode {
                Image(systemName: "wave.3.right.circle.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(.white.opacity(0.5))
                    .frame(width: 40, height: 40)
                    .frame(maxWidth: .infinity)
            } else {
                circleButton(
                    icon: player.repeatMode == .one ? "repeat.1" : "repeat",
                    size: 14,
                    tint: player.repeatMode != .off ? Theme.accent : nil
                ) {
                    player.cycleRepeatMode()
                }
                .accessibilityLabel("循环播放")
                .accessibilityValue(repeatModeAccessibilityValue)
                .frame(maxWidth: .infinity)
            }
        }
        .accessibilityIdentifier("nowPlayingTransport")
    }

    private func playPauseButton(diameter: CGFloat = 58, glyphSize: CGFloat = 21) -> some View {
        Button {
            player.togglePlayPause()
        } label: {
            ZStack {
                Circle()
                    .fill(.white)
                    .frame(width: diameter, height: diameter)
                    .shadow(color: .black.opacity(0.3), radius: 12, y: 4)
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: glyphSize, weight: .bold))
                    .foregroundStyle(.black.opacity(0.85))
                    .compatContentTransitionOpacity()
            }
        }
        .buttonStyle(.pressable)
        .accessibilityLabel(player.isPlaying ? "暂停" : "播放")
    }

    // MARK: - Queue-order control

    /// The queue-order button's three platform-dependent values. macOS cycles
    /// `listed → shuffled → autoMix`; iOS has no AutoMix and toggles shuffle.

    private var queueOrderIcon: String {
        #if os(macOS)
        player.queueOrder.symbolName
        #else
        "shuffle"
        #endif
    }

    /// Spoken state of the repeat button, which cycles three modes.
    private var repeatModeAccessibilityValue: Text {
        switch player.repeatMode {
        case .off: return Text("不循环")
        case .all: return Text("列表循环")
        case .one: return Text("单曲循环")
        }
    }

    private var queueOrderIsActive: Bool {
        #if os(macOS)
        player.queueOrder != .listed
        #else
        player.shuffleEnabled
        #endif
    }

    private func cycleQueueOrder() {
        #if os(macOS)
        player.cycleQueueOrder()
        #else
        player.toggleShuffle()
        #endif
    }

    private func circleButton(icon: String, size: CGFloat,
                              tint: Color? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: size, weight: .medium))
                .foregroundStyle(tint ?? .white.opacity(0.8))
                .frame(width: 40, height: 40)
                .background(.white.opacity(0.1), in: Circle())
        }
        .buttonStyle(.pressable)
    }

    // MARK: - Lyrics column

    @ViewBuilder
    private var lyricsColumn: some View {
        lyricsScroll(topInset: 200, bottomInset: 240, horizontalPadding: 24)
    }

    // MARK: - Regular right column

    /// The song's comments sit beside its lyrics, one switch away, so a song
    /// without lyrics still has a right column when it has comments.
    private var hasRegularRightColumn: Bool {
        hasLyricsColumn || commentsTrack != nil
    }

    private var commentsTrack: Track? {
        guard let track = player.currentTrack,
              SongCommentAvailability.isAvailable(for: track),
              !SongCommentAvailability.isShortVideoTrack(track) else { return nil }
        return track
    }

    /// Bilibili keeps its own first-page requests, and a hidden comment entry
    /// means there is nothing to open.
    private func prefetchNeteaseComments() {        let prefetcher = NeteaseCommentPrefetcher.shared
        #if os(iOS)
        guard settings.swipeToComments else {
            prefetcher.cancelAll()
            return
        }
        #endif
        guard let track = commentsTrack,
              SongCommentAvailability.source(for: track) == .netease else {
            // Moving to Bilibili, a short video or a song without comments
            // must not leave the previous song's prefetch running.
            prefetcher.cancelAll()
            return
        }
        prefetcher.prefetch(songID: track.id)
    }

    /// B站评论首屏的 aid + WBI 密钥预热：这两步是首屏取数链路里最慢的
    /// 两环（BV→aid 一次、ticket 签名一次），跟歌走提前做掉，用户翻到
    /// 评论页时 20s 看门狗内就只剩一次取评论请求——否则 6S 弱网上整条
    /// 链路超 20s，每次必吃「加载超时」（#384）。非结构化任务，换歌打断
    /// 不了它，失败也只是留冷缓存由首屏现取兜底。
    private func warmBilibiliCommentCaches() {
        guard let track = commentsTrack,
              SongCommentAvailability.source(for: track) == .bilibili else { return }
        let aid = BilibiliComments.aid(for: track)
        let bvid = aid == nil ? BilibiliComments.bvid(for: track) : nil
        guard aid != nil || bvid != nil else { return }
        Task { await BilibiliComments.warmup(aid: aid, bvid: bvid) }
    }

    private var regularRightColumn: some View {
        ZStack(alignment: .top) {
            Group {
                if regularColumnPage == .comments || !hasLyricsColumn,
                   let track = commentsTrack {
                    RegularCommentsPanel(track: track)
                        .id(track.id)
                        .padding(.top, 52)
                        .transition(.opacity)
                } else if hasLyricsColumn {
                    lyricsColumn
                        .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if commentsTrack != nil && hasLyricsColumn {
                RegularColumnSwitch(selection: $regularColumnPage)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 24)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: regularColumnPage)
    }

    /// The scrolling lyric list shared by the regular page and the
    /// landscape immersive page. Insets are the space parked above and below
    /// the lines so the active one can sit mid-viewport; the short landscape
    /// page needs them much smaller than a full-height window does.
    @ViewBuilder
    private func lyricsScroll(
        topInset: CGFloat,
        bottomInset: CGFloat,
        horizontalPadding: CGFloat,
        karaoke: Bool = false
    ) -> some View {
        if let lyrics = player.lyrics, !lyrics.isEmpty {
            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    LazyVStack(alignment: karaoke ? .center : .leading,
                               spacing: karaoke ? 20 : 26) {
                        Color.clear.frame(height: topInset)
                        ForEach(lyrics.lines) { line in
                            Group {
                                if karaoke {
                                    landscapeKaraokeLine(line, isActive: line.id == activeIndex)
                                } else {
                                    bigLyricLine(line, isActive: line.id == activeIndex)
                                }
                            }
                            .id(line.id)
                        }
                        Color.clear.frame(height: bottomInset)
                    }
                    .padding(.horizontal, horizontalPadding)
                }
                // Inside the per-track identity so a mid-flick track change
                // tears the tracking down with the list and clears the flag.
                .lyricsScrollTracking(isUserScrolling: $isUserScrolling)
                // A new track gets a fresh list: reusing the old scroll view
                // crossfaded the outgoing and incoming lines on top of each
                // other for one frame while `lyrics` reloaded.
                .id(player.currentTrack?.id)
                .mask(
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0),
                            .init(color: .black, location: 0.12),
                            .init(color: .black, location: 0.85),
                            .init(color: .clear, location: 1),
                        ],
                        startPoint: .top, endPoint: .bottom
                    )
                )
                .onChange(of: lyricsCursor.activeIndex) { index in
                    guard index != activeIndex else { return }
                    activeIndex = index
                    guard !isUserScrolling, let index else { return }
                    withAnimation(.compatSpring(response: 0.8, dampingFraction: 0.85)) {
                        proxy.scrollTo(index, anchor: .center)
                    }
                }
                .onAppear {
                    // The cursor only fires on a line change, which can be many
                    // seconds away — on re-entering the page, adopt where the
                    // song already is instead of waiting for the next line.
                    adoptCursor(proxy: proxy)
                }
                .onChange(of: player.currentTrack?.id) { _ in
                    activeIndex = nil
                    isUserScrolling = false
                }
            }
        } else if player.lyrics?.isInstrumental == true {
            VStack(spacing: 10) {
                Image(systemName: "music.quarternote.3")
                    .font(.system(size: 36, weight: .light))
                    .foregroundStyle(.white.opacity(0.4))
                Text("纯音乐，请欣赏")
                    .font(.system(size: 15))
                    .foregroundStyle(.white.opacity(0.6))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if lyricsUnavailable {
            // Plugin tracks have no lyric source. The surrounding layout hides
            // the lyrics area; if it is still on screen (a song with comments),
            // stay blank instead of spinning forever.
            Color.clear
        } else {
            ProgressView()
                .controlSize(.small)
                .tint(.white)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func bigLyricLine(_ line: LyricLine, isActive: Bool) -> some View {
        // A tap seeks; a drag belongs to the page swipe. A Button fires on
        // touch-up inside even after a page drag on iOS15, so the lyric line
        // seeks every time the listener swipes to the comments (#6S 380).
        VStack(alignment: .leading, spacing: 5) {
            if settings.lyricsAnnotation == .romaji, let romaji = line.romaji {
                Text(romaji)
                    .font(.system(size: isActive ? 15 : 13, weight: .medium))
                    .foregroundStyle(.white.opacity(isActive ? 0.7 : 0.35))
            }
            LyricMainText(
                line: line, isActive: isActive,
                size: isActive ? settings.lyricFontSize + 6 : settings.lyricFontSize,
                weight: isActive ? .bold : .semibold,
                verbatim: settings.verbatimLyrics
            )
            if settings.showLyricsTranslation, let translation = line.translation {
                Text(translation)
                    .font(.system(size: isActive ? 16 : 14, weight: .medium))
                    .foregroundStyle(.white.opacity(isActive ? 0.7 : 0.35))
            }
        }
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .blur(radius: isActive || isUserScrolling ? 0 : max(0.6, settings.lyricBlurAmount))
        .rotation3DEffect(
            .degrees(isActive ? settings.lyricTiltX : settings.lyricTiltX * 0.3),
            axis: (x: CGFloat(settings.lyricTiltY / 90), y: 1, z: 0),
            perspective: 0.4
        )
        .shadow(
            color: .white.opacity(isActive ? 0.06 * settings.lyricGlow : 0),
            radius: settings.lyricGlow * 4
        )
        .scaleEffect(isActive ? 1.02 : 1, anchor: .leading)
        .onTapGesture { player.seek(to: line.time) }
        .animation(.compatSpring(response: 0.4, dampingFraction: 0.8), value: isActive)
        .animation(.easeOut(duration: 0.25), value: isUserScrolling)
    }

    /// Centre-aligned karaoke line for the landscape page. The active line is
    /// large and carries the verbatim wipe like a KTV subtitle; the neighbours
    /// stay smaller and dimmer so the eye follows the sung line.
    private func landscapeKaraokeLine(_ line: LyricLine, isActive: Bool) -> some View {
        // Tap seeks, drag pages: same reasoning as `bigLyricLine` (#6S 380).
        VStack(spacing: 7) {
            if settings.lyricsAnnotation == .romaji, let romaji = line.romaji {
                Text(romaji)
                    .font(.system(size: isActive ? 16 : 13, weight: .medium))
                    .foregroundStyle(.white.opacity(isActive ? 0.7 : 0.3))
            }
            LyricMainText(
                line: line, isActive: isActive,
                size: isActive ? 32 : 21,
                weight: isActive ? .bold : .medium,
                verbatim: settings.verbatimLyrics,
                alignment: .center
            )
            if settings.showLyricsTranslation, let translation = line.translation {
                Text(translation)
                    .font(.system(size: isActive ? 17 : 14, weight: .medium))
                    .foregroundStyle(.white.opacity(isActive ? 0.72 : 0.3))
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity, alignment: .center)
        .contentShape(Rectangle())
        .opacity(isActive ? 1 : 0.6)
        .scaleEffect(isActive ? 1 : 0.97)
        .blur(radius: isActive || isUserScrolling ? 0 : 0.4)
        .shadow(color: .black.opacity(isActive ? 0.45 : 0),
                radius: isActive ? 18 : 0, y: isActive ? 6 : 0)
        .onTapGesture { player.seek(to: line.time) }
        .animation(.spring(response: 0.4, dampingFraction: 0.85), value: isActive)
        .animation(.easeOut(duration: 0.25), value: isUserScrolling)
    }
}


/// The main lyric line. Renders karaoke-style per-character highlighting from
/// verbatim (`yrc`) timings, driven live by the player, when the line is active
/// and verbatim data exists; otherwise a plain line.
///
/// Whether the line carries furigana is `LyricText`'s decision; the wipe is
/// handed down as per-character opacity so it reads the same either way.
struct LyricMainText: View {
    let line: LyricLine
    let isActive: Bool
    let size: CGFloat
    let weight: Font.Weight
    let verbatim: Bool
    var inactiveOpacity: Double = 0.45
    var alignment: NSTextAlignment = .left

    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var windowVisibility = MainWindowVisibility.shared

    var body: some View {
        if isActive, verbatim, let words = line.words, !words.isEmpty {
            #if os(macOS)
            // The wipe runs on a display link inside the host: a per-frame
            // SwiftUI value here re-measured the page's whole layout while a
            // verbatim line was up (see KaraokeLyricLine).
            KaraokeLyricLine(
                line: line,
                words: words,
                size: size,
                weight: weight,
                alignment: alignment,
                playing: player.isPlaying && windowVisibility.isVisible
            )
            #else
            TimelineView(.animation(
                minimumInterval: 1 / 30,
                paused: !player.isPlaying || !windowVisibility.isVisible
            )) { _ in
                LyricText(
                    line: line, size: size, weight: weight, color: .white,
                    alignment: alignment,
                    alphas: Self.alphas(for: line, words: words, at: player.livePlaybackTime)
                )
            }
            #endif
        } else {
            LyricText(
                line: line, size: size, weight: weight,
                color: .white.opacity(isActive ? 1 : inactiveOpacity),
                alignment: alignment
            )
        }
    }

    /// One opacity per character of `line.text`: sung characters are bright,
    /// the current one fades in, unsung stay dim. A word's time is shared by
    /// its letters; punctuation and spaces take none and light up with the
    /// character before them (or the first one, when they open the line).
    static func alphas(for line: LyricLine, words: [LyricWord], at time: TimeInterval) -> [Double] {
        let unsung = 0.28
        var out: [Double] = []
        for word in words {
            let chars = Array(word.text)
            guard !chars.isEmpty else { continue }
            let letters = chars.indices.filter { chars[$0].isLetter || chars[$0].isNumber }
            let slots = letters.isEmpty ? Array(chars.indices) : letters
            // A token the service timed at nothing still ramps, over 50 ms.
            let per = max(word.duration, 0.05) / Double(slots.count)
            var lit: [Int: Double] = [:]
            for (slot, index) in slots.enumerated() {
                let frac = min(max((time - (word.start + per * Double(slot))) / per, 0), 1)
                lit[index] = unsung + (1 - unsung) * frac
            }
            let opening = lit[slots[0]] ?? unsung
            for index in chars.indices {
                out.append(lit[index] ?? out.last ?? opening)
            }
        }
        // The words' text joined is the line's text; should they ever differ,
        // keep one opacity per character of the line.
        let joined = words.map(\.text).joined()
        guard joined.count != line.text.count else { return out }
        let leading = joined.count - joined.drop(while: \.isWhitespace).count
        return Array(out.dropFirst(leading).prefix(line.text.count))
    }
}

#if os(iOS)
private struct IOSImmersiveLyricsColumn: View {
    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var lyricsCursor = PlayerService.shared.lyricsCursor
    @EnvironmentObject private var settings: SettingsManager

    @State private var activeIndex: Int?
    @State private var isUserScrolling = false

    var body: some View {
        Group {
            if let lyrics = player.lyrics, !lyrics.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView(showsIndicators: false) {
                        LazyVStack(alignment: .leading, spacing: 22) {
                            Color.clear.frame(height: 72)
                            ForEach(lyrics.lines) { line in
                                lyricLine(
                                    line,
                                    isActive: line.id == activeIndex
                                )
                                .id(line.id)
                            }
                            Color.clear.frame(height: 96)
                        }
                        .padding(.horizontal, 4)
                    }
                    .mask(edgeMask)
                    .accessibilityIdentifier("syncedLyricsScroll")
                    .onChange(of: lyricsCursor.activeIndex) { index in
                        guard index != activeIndex else { return }
                        activeIndex = index
                        guard !isUserScrolling, let index else { return }
                        withAnimation(.timingCurve(0.22, 1, 0.36, 1, duration: 0.38)) {
                            proxy.scrollTo(index, anchor: .center)
                        }
                    }
                    .onAppear {
                        adoptCursor(proxy: proxy)
                    }
                    .onChange(of: player.currentTrack?.id) { _ in
                        activeIndex = nil
                    }
                    .lyricsScrollTracking(isUserScrolling: $isUserScrolling) {
                        guard let activeIndex else { return }
                        withAnimation(.compatSpring(response: 0.45, dampingFraction: 0.85)) {
                            proxy.scrollTo(activeIndex, anchor: .center)
                        }
                    }
                }
            } else if player.lyrics?.isInstrumental == true {
                VStack(spacing: 10) {
                    Image(systemName: "music.quarternote.3")
                        .font(.system(size: 36, weight: .light))
                        .foregroundStyle(.white.opacity(0.4))
                    Text("纯音乐，请欣赏")
                        .font(.system(size: 15))
                        .foregroundStyle(.white.opacity(0.6))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView()
                    .controlSize(.small)
                    .tint(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }


    /// Jump straight to the line the song is on. Used when the view appears,
    /// where waiting for the next line change would leave the lyrics parked at
    /// the top. Scrolling is deferred a turn: the list has not laid out yet
    /// while `onAppear` runs, and `scrollTo` on an unlaid list does nothing.
    private func adoptCursor(proxy: ScrollViewProxy) {
        let index = lyricsCursor.activeIndex
        activeIndex = index
        guard let index else { return }
        DispatchQueue.main.async {
            withAnimation(.compatSpring(response: 0.5, dampingFraction: 0.85)) {
                proxy.scrollTo(index, anchor: .center)
            }
        }
    }

    private var edgeMask: some View {
        LinearGradient(
            stops: [
                .init(color: .clear, location: 0),
                .init(color: .black, location: 0.12),
                .init(color: .black, location: 0.85),
                .init(color: .clear, location: 1),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    private func lyricLine(_ line: LyricLine, isActive: Bool) -> some View {
        // Tap seeks, drag pages: a Button fires on touch-up after a page drag
        // on iOS15, so every swipe to the comments seeked too (#6S 380).
        VStack(alignment: .leading, spacing: 5) {
            if settings.lyricsAnnotation == .romaji, let romaji = line.romaji {
                Text(romaji)
                    .font(.system(size: isActive ? 15 : 13, weight: .medium))
                    .foregroundStyle(.white.opacity(isActive ? 0.75 : 0.4))
            }

            LyricMainText(
                line: line,
                isActive: isActive,
                size: isActive ? 26 : 21,
                weight: isActive ? .bold : .semibold,
                verbatim: settings.verbatimLyrics
            )

            if settings.showLyricsTranslation, let translation = line.translation {
                Text(translation)
                    .font(.system(size: isActive ? 16 : 14, weight: .medium))
                    .foregroundStyle(.white.opacity(isActive ? 0.75 : 0.4))
            }
        }
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .blur(radius: isActive || isUserScrolling ? 0 : max(0.4, settings.lyricBlurAmount))
        .rotation3DEffect(
            .degrees(isActive ? settings.lyricTiltX : settings.lyricTiltX * 0.3),
            axis: (x: CGFloat(settings.lyricTiltY / 90), y: 1, z: 0),
            perspective: 0.4
        )
        .shadow(
            color: .white.opacity(isActive ? 0.06 * settings.lyricGlow : 0),
            radius: settings.lyricGlow * 4
        )
        .scaleEffect(isActive ? 1.07 : 0.82, anchor: .leading)
        .onTapGesture { player.seek(to: line.time) }
        .animation(.compatSpring(response: 0.35, dampingFraction: 0.85), value: isActive)
        .animation(.easeOut(duration: 0.25), value: isUserScrolling)
    }
}

// MARK: - Compact now-playing sections

private enum ImmersiveArtworkTransition {
    /// A time-based ease-out curve stays fluid at the display's native refresh rate.
    static let animation = Animation.timingCurve(
        0.16,
        1,
        0.3,
        1,
        duration: 0.42
    )
    static let compactArtworkDimension: CGFloat = 62
    static let compactHeaderSpacing: CGFloat = 13
    static let expandedMetadataOffset = -(
        compactArtworkDimension + compactHeaderSpacing
    )
}

private enum ImmersiveArtworkFrame: Hashable {
    case compact
    case expanded
}

private struct ImmersiveArtworkFramePreferenceKey: PreferenceKey {
    static var defaultValue: [ImmersiveArtworkFrame: Anchor<CGRect>] = [:]

    static func reduce(
        value: inout [ImmersiveArtworkFrame: Anchor<CGRect>],
        nextValue: () -> [ImmersiveArtworkFrame: Anchor<CGRect>]
    ) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

private struct CompactTrackHeader: View {
    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var account: AccountStore
    @State private var showAddToPlaylist = false

    /// One enum-driven sheet, so the local-playlist picker and the NetEase
    /// playlist picker don't compete for the same presentation slot.
    private enum HeaderSheet: Identifiable, Hashable {
        case neteasePlaylist
        case localPlaylist
        case switchSource

        var id: Int { hashValue }
    }

    @State private var activeSheet: HeaderSheet? = nil

    let showsExpandedArtwork: Bool
    let onOpenDestination: (Destination) -> Void
    /// Tap handler for the compact cover (used to collapse lyrics back to
    /// artwork). The real image floats above this placeholder with hit-testing
    /// disabled, so taps land here.
    var onTapArtwork: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: ImmersiveArtworkTransition.compactHeaderSpacing) {
            Color.clear
                .frame(
                    width: ImmersiveArtworkTransition.compactArtworkDimension,
                    height: ImmersiveArtworkTransition.compactArtworkDimension
                )
                .anchorPreference(
                    key: ImmersiveArtworkFramePreferenceKey.self,
                    value: .bounds
                ) { [.compact: $0] }
                .contentShape(Rectangle())
                .onTapGesture { onTapArtwork?() }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(player.currentTrack?.name ?? "")
                        .font(.headline.weight(.bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if player.currentTrack?.fee == 1 {
                        VIPBadge()
                    }
                }
                if let track = player.currentTrack {
                    NowPlayingTrackDestinationLinks(
                        track: track,
                        font: .subheadline,
                        color: .white.opacity(0.62),
                        onOpenDestination: onOpenDestination
                    )
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .offset(
                x: showsExpandedArtwork
                    ? ImmersiveArtworkTransition.expandedMetadataOffset
                    : 0
            )
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("immersiveTrackMetadata")

            if let track = player.currentTrack {
                let liked = account.isLiked(track.id)
                HStack(spacing: 0) {
                    // Plugin items have no NetEase id; the heart would post a
                    // hashed id to the NetEase API.
                    if track.plugin == nil {
                        Button {
                            Task { await account.toggleLike(trackID: track.id) }
                        } label: {
                            Image(systemName: liked ? "heart.fill" : "heart")
                                .font(.system(size: 21, weight: .medium))
                                .foregroundStyle(liked ? Theme.accent : .white.opacity(0.88))
                                .frame(width: 44, height: 44)
                        }
                        .buttonStyle(.pressable)
                        .accessibilityLabel(liked ? "取消收藏" : "收藏")
                        .accessibilityIdentifier("immersiveFavoriteButton")
                    }

                    Menu {
                        TrackDownloadActions(track: track, showsIcons: true)
                        TrackBlacklistMenu(track: track, showsIcons: true)
                        Divider()
                        Button {
                            player.addToPlayNext(track)
                        } label: {
                            Label("下一首播放", systemImage: "text.line.first.and.arrowtriangle.forward")
                        }

                        if track.plugin == nil {
                            Button {
                                activeSheet = .neteasePlaylist
                            } label: {
                                Label("加入网易云歌单…", systemImage: "music.note.list")
                            }
                        }

                        Button {
                            activeSheet = .switchSource
                        } label: {
                            Label("换源…", systemImage: "arrow.triangle.2.circlepath")
                        }

                        Button {
                            activeSheet = .localPlaylist
                        } label: {
                            Label("添加到歌单…", systemImage: "folder.badge.plus")
                        }

                        #if os(iOS)
                        SleepTimerMenu(player: player)

                        Divider()
                        #endif

                        Button {
                            Platform.copyToPasteboard(
                                string: Upstream.songPageURL(id: track.id)?.absoluteString ?? ""
                            )
                            ToastCenter.shared.show(String(localized: "链接已复制"))
                        } label: {
                            Label("复制链接", systemImage: "link")
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 21, weight: .medium))
                            .foregroundStyle(.white.opacity(0.88))
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.pressable)
                    .accessibilityLabel("更多操作")
                    .accessibilityIdentifier("immersiveMoreMenu")
                }
            }
        }
        .accessibilityElement(children: .contain)
        .sheet(item: $activeSheet) { sheet in
            if let track = player.currentTrack {
                switch sheet {
                case .neteasePlaylist:
                    AddToPlaylistSheet(track: track)
                case .localPlaylist:
                    AddTracksToPlaylistSheet(tracks: [track])
                case .switchSource:
                    SourceSwitchTargetSheet(track: track) { newTrack in
                        player.play(tracks: [newTrack], source: .none)
                        ToastCenter.shared.show(String(localized: "已换源，正在播放"))
                    }
                }
            }
        }
    }
}

private struct CompactTransportControls: View {
    @EnvironmentObject private var player: PlayerService

    var body: some View {
        HStack(spacing: 0) {
            Button(action: player.isFMMode ? player.fmTrash : player.previous) {
                Image(systemName: player.isFMMode ? "trash" : "backward.fill")
                    .font(.system(size: 25, weight: .semibold))
                    .frame(maxWidth: .infinity, minHeight: 58)
            }
            .accessibilityLabel(player.isFMMode ? "不喜欢" : "上一首")

            Button(action: player.togglePlayPause) {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 36, weight: .bold))
                    .compatContentTransitionOpacity()
                    .frame(maxWidth: .infinity, minHeight: 64)
            }
            .accessibilityLabel(player.isPlaying ? "暂停" : "播放")

            Button(action: player.next) {
                Image(systemName: "forward.fill")
                    .font(.system(size: 25, weight: .semibold))
                    .frame(maxWidth: .infinity, minHeight: 58)
            }
            .accessibilityLabel("下一首")
        }
        .foregroundStyle(.white)
        .buttonStyle(.pressable)
    }
}

#if os(iOS)
private struct CompactVolumePopover: View {
    @EnvironmentObject private var player: PlayerService
    @State private var isDragging = false

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "speaker.wave.3.fill")
                .font(.system(size: 16, weight: .medium))

            GeometryReader { geo in
                let height = geo.size.height
                let fraction = min(max(CGFloat(player.volume), 0), 1)
                ZStack(alignment: .bottom) {
                    Capsule().fill(.white.opacity(0.22))
                    Capsule().fill(.white.opacity(0.82))
                        .frame(height: height * fraction)
                }
                .frame(width: isDragging ? 12 : 8)
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            isDragging = true
                            updateVolume(at: value.location.y, height: height)
                        }
                        .onEnded { value in
                            updateVolume(at: value.location.y, height: height)
                            isDragging = false
                        }
                )
                .animation(.compatSpring(response: 0.24, dampingFraction: 0.82), value: isDragging)
            }
            .frame(width: 32, height: 132)
            .accessibilityElement()
            .accessibilityLabel("音量")
            .accessibilityValue("\(Int((player.volume * 100).rounded()))%")
            .accessibilityAdjustableAction(adjustVolume)

            Image(systemName: player.volume == 0 ? "speaker.slash.fill" : "speaker.fill")
                .font(.system(size: 14, weight: .medium))
        }
        .foregroundStyle(.white.opacity(0.85))
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(alignment: .bottom) {
            Triangle()
                .fill(.white.opacity(0.18))
                .frame(width: 16, height: 8)
                .offset(y: 8)
        }
    }

    private func updateVolume(at location: CGFloat, height: CGFloat) {
        guard height > 0 else { return }
        player.volume = Float(min(max(1 - location / height, 0), 1))
    }

    private func adjustVolume(_ direction: AccessibilityAdjustmentDirection) {
        let step: Float = 0.05
        switch direction {
        case .increment:
            player.volume = min(player.volume + step, 1)
        case .decrement:
            player.volume = max(player.volume - step, 0)
        @unknown default:
            break
        }
    }
}

private struct CompactVolumeButtonAnchorKey: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? = nil

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = value ?? nextValue()
    }
}

private struct CompactSecondaryControls: View {
    @EnvironmentObject private var player: PlayerService
    @Binding var showsVolumeControl: Bool
    let showsLyrics: Bool
    let showsLyricsButton: Bool
    let showsQueue: Bool
    let onToggleLyrics: () -> Void
    let onToggleQueue: () -> Void
    let onOpenSoundEffects: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            if showsLyricsButton {
                secondaryButton(
                    icon: showsLyrics && !showsQueue ? "quote.bubble.fill" : "quote.bubble",
                    label: showsLyrics ? "显示封面" : "显示歌词",
                    isActive: showsLyrics && !showsQueue
                ) { onToggleLyrics() }
            }

            RoutePickerButton(diameter: 44, glyphSize: 17)
                .frame(maxWidth: .infinity)

            SoundEffectsButton(
                action: onOpenSoundEffects,
                diameter: 44,
                glyphSize: 17
            )
            .frame(maxWidth: .infinity)

            secondaryButton(
                icon: volumeIcon,
                label: showsVolumeControl ? "关闭音量控制" : "显示音量控制",
                isActive: showsVolumeControl
            ) {
                withAnimation(.compatSpring(response: 0.28, dampingFraction: 0.82)) {
                    showsVolumeControl.toggle()
                }
            }
            // The panel itself is drawn by the page (`volumeLayer`), above
            // everything else, from this button's frame.
            .anchorPreference(key: CompactVolumeButtonAnchorKey.self, value: .bounds) { $0 }

            secondaryButton(
                icon: "list.bullet",
                label: showsQueue ? "关闭播放队列" : "显示播放队列",
                isActive: showsQueue
            ) { onToggleQueue() }
        }
    }

    private var volumeIcon: String {
        let volume = player.volume
        if volume == 0 { return "speaker.slash" }
        if volume < 0.5 { return "speaker.wave.1" }
        return "speaker.wave.2"
    }

    private func secondaryButton(
        icon: String,
        label: LocalizedStringKey,
        isActive: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(isActive ? Theme.accent : .white.opacity(0.72))
                .frame(width: 44, height: 44)
                .background(.white.opacity(0.08), in: Circle())
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.pressable)
        .accessibilityLabel(label)
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }
}

private struct Triangle: Shape {
    func path(in rect: CGRect) -> Path {
        Path { path in
            path.move(to: CGPoint(x: rect.midX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
            path.closeSubpath()
        }
    }
}
#endif

private struct CompactQueueContent: View {
    @EnvironmentObject private var player: PlayerService

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack(spacing: 10) {
                modeButton(
                    icon: "arrow.right",
                    label: "顺序播放",
                    isActive: !player.shuffleEnabled && player.repeatMode == .off,
                    action: enableSequentialPlayback
                )
                modeButton(
                    icon: "shuffle",
                    label: player.shuffleEnabled ? "关闭随机播放" : "随机播放",
                    isActive: player.shuffleEnabled,
                    action: player.toggleShuffle
                )
                modeButton(
                    icon: "repeat",
                    label: "列表循环",
                    isActive: player.repeatMode == .all
                ) {
                    player.repeatMode = player.repeatMode == .all ? .off : .all
                }
                modeButton(
                    icon: "repeat.1",
                    label: "单曲循环",
                    isActive: player.repeatMode == .one
                ) {
                    player.repeatMode = player.repeatMode == .one ? .off : .one
                }
            }

            HStack(alignment: .firstTextBaseline) {
                Text("继续播放")
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.white)
                Spacer()
                Text("\(player.upcomingTracks.count) 首")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.46))
            }

            if player.upcomingTracks.isEmpty {
                VStack(spacing: 8) {
                    PlaybackHandoffList()
                    Image(systemName: "list.bullet")
                        .font(.system(size: 28, weight: .light))
                    Text("播放队列是空的")
                        .font(.subheadline.weight(.semibold))
                }
                .foregroundStyle(.white.opacity(0.5))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(showsIndicators: false) {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        PlaybackHandoffList()
                            .padding(.bottom, 4)
                        if !player.queueSections.inserted.isEmpty {
                            compactSectionLabel("插播")
                            ForEach(
                                Array(player.queueSections.inserted.prefix(100).enumerated()),
                                id: \.offset
                            ) { _, track in
                                CompactQueueRow(track: track)
                            }
                        }
                        if !player.queueSections.upcoming.isEmpty {
                            compactSectionLabel("即将播放")
                            ForEach(
                                Array(player.queueSections.upcoming.prefix(100).enumerated()),
                                id: \.offset
                            ) { index, track in
                                CompactQueueRow(track: track, upcomingIndex: index)
                            }
                        }
                        if !player.queueSections.pending.isEmpty {
                            compactSectionLabel("稍后播放")
                            ForEach(
                                Array(player.queueSections.pending.prefix(100).enumerated()),
                                id: \.offset
                            ) { _, track in
                                CompactQueueRow(track: track)
                            }
                        }
                    }
                }
                .mask(
                    LinearGradient(
                        colors: [.black, .black, .clear],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
            }
        }
        .padding(.top, 6)
    }

    private func compactSectionLabel(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.white.opacity(0.5))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
    }

    private func modeButton(
        icon: String,
        label: LocalizedStringKey,
        isActive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(isActive ? Color.black.opacity(0.76) : .white.opacity(0.76))
                .frame(maxWidth: .infinity, minHeight: 42)
                .background(
                    isActive ? AnyShapeStyle(.white.opacity(0.66)) : AnyShapeStyle(.white.opacity(0.1)),
                    in: Capsule()
                )
        }
        .buttonStyle(.pressable)
        .accessibilityLabel(label)
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    private func enableSequentialPlayback() {
        if player.shuffleEnabled {
            player.toggleShuffle()
        }
        player.repeatMode = .off
    }
}

private struct CompactQueueRow: View {
    let track: Track
    /// Index within the "即将播放" section; nil for 插播/稍后播放 rows, which
    /// are matched by track instead of by position.
    var upcomingIndex: Int? = nil

    @EnvironmentObject private var player: PlayerService

    var body: some View {
        Button {
            if let upcomingIndex { player.jumpToUpcoming(at: upcomingIndex, matching: track.id) }
            else { player.jumpTo(track) }
        } label: {
            HStack(spacing: 11) {
                CachedAsyncImage(url: track.album.picUrl?.resizedImageURL(120), animated: false)
                    .frame(width: 46, height: 46)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                VStack(alignment: .leading, spacing: 3) {
                    Text(track.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.9))
                        .lineLimit(1)
                    Text(track.artistNames)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.48))
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Text(Formatters.duration(track.duration))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.36))
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(track.name)，\(track.artistNames)")
    }
}



private struct IOSMinimalLyricsColumn: View {
    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var clock = PlayerService.shared.clock
    @EnvironmentObject private var settings: SettingsManager

    let onClose: () -> Void

    @State private var activeIndex: Int?
    @State private var selectedIndex: Int?
    @State private var nearestIndex: Int?
    @State private var lineCenters: [Int: CGFloat] = [:]
    @State private var isDragging = false
    @State private var suppressesAutoScroll = false
    @State private var scrollSettleTask: Task<Void, Never>?
    @State private var selectionTimeoutTask: Task<Void, Never>?

    var body: some View {
        GeometryReader { geometry in
            Group {
                if let lyrics = player.lyrics, !lyrics.isEmpty {
                    ScrollViewReader { proxy in
                        ScrollView(showsIndicators: false) {
                            LazyVStack(alignment: .leading, spacing: 4) {
                                Color.clear.frame(height: geometry.size.height / 2)
                                ForEach(lyrics.lines) { line in
                                    lyricLine(
                                        line,
                                        isActive: line.id == activeIndex,
                                        isSelected: line.id == selectedIndex,
                                        availableWidth: geometry.size.width
                                    ) {
                                        guard let selectedIndex else {
                                            closeLyrics()
                                            return
                                        }
                                        guard selectedIndex == line.id else {
                                            returnToActiveLine(proxy: proxy)
                                            return
                                        }
                                        selectionTimeoutTask?.cancel()
                                        selectionTimeoutTask = nil
                                        suppressesAutoScroll = true
                                        player.seek(to: line.time) {
                                            suppressesAutoScroll = false
                                        }
                                        activeIndex = line.id
                                        self.selectedIndex = nil
                                        nearestIndex = nil
                                    }
                                    .id(line.id)
                                    .background {
                                        GeometryReader { lineGeometry in
                                            Color.clear.preference(
                                                key: MinimalLyricCentersKey.self,
                                                value: [
                                                    line.id: lineGeometry.frame(
                                                        in: .named("immersiveLyrics")
                                                    ).midY
                                                ]
                                            )
                                        }
                                    }
                                }
                                Color.clear.frame(height: geometry.size.height / 2)
                            }
                            .padding(.horizontal, 2)
                        }
                        .coordinateSpace(name: "immersiveLyrics")
                        .mask(edgeMask)
                        .contentShape(Rectangle())
                        .onTapGesture(perform: closeLyrics)
                        .accessibilityIdentifier("syncedLyricsScroll")
                        .onPreferenceChange(MinimalLyricCentersKey.self) { centers in
                            lineCenters = centers
                            guard isDragging || scrollSettleTask != nil else { return }
                            nearestIndex = nearestLine(
                                to: geometry.size.height / 2,
                                in: centers
                            )
                            guard !isDragging else { return }
                            scheduleScrollSelection(
                                guideY: geometry.size.height / 2,
                                proxy: proxy
                            )
                        }
                        .onAppear {
                            activeIndex = lyrics.activeIndex(at: clock.progress + 0.2)
                            if let activeIndex {
                                Task { @MainActor in
                                    await Task.yield()
                                    proxy.scrollTo(activeIndex, anchor: .center)
                                }
                            }
                        }
                        .onChange(of: clock.progress) { _ in
                            let index = lyrics.activeIndex(at: clock.progress + 0.2)
                            guard index != activeIndex else { return }
                            activeIndex = index
                            guard !suppressesAutoScroll,
                                  !isDragging, scrollSettleTask == nil,
                                  selectedIndex == nil, let index else { return }
                            withAnimation(.timingCurve(0.22, 1, 0.36, 1, duration: 0.38)) {
                                proxy.scrollTo(index, anchor: .center)
                            }
                        }
                        .onChange(of: player.currentTrack?.id) { _ in
                            activeIndex = nil
                            selectedIndex = nil
                            nearestIndex = nil
                            suppressesAutoScroll = false
                            scrollSettleTask?.cancel()
                            scrollSettleTask = nil
                            selectionTimeoutTask?.cancel()
                            selectionTimeoutTask = nil
                        }
                        .simultaneousGesture(
                            DragGesture()
                                .onChanged { _ in
                                    if !isDragging {
                                        scrollSettleTask?.cancel()
                                        scrollSettleTask = nil
                                        selectionTimeoutTask?.cancel()
                                        selectionTimeoutTask = nil
                                        selectedIndex = nil
                                        isDragging = true
                                    }
                                    nearestIndex = nearestLine(
                                        to: geometry.size.height / 2,
                                        in: lineCenters
                                    )
                                }
                                .onEnded { _ in
                                    isDragging = false
                                    scheduleScrollSelection(
                                        guideY: geometry.size.height / 2,
                                        proxy: proxy
                                    )
                                }
                        )
                        .overlay {
                            selectionGuide(lyrics: lyrics)
                        }
                    }
                } else if player.lyrics?.isInstrumental == true {
                    VStack(spacing: 10) {
                        Image(systemName: "music.quarternote.3")
                            .font(.system(size: 36, weight: .light))
                            .foregroundStyle(.white.opacity(0.4))
                        Text("纯音乐，请欣赏")
                            .font(.system(size: 15))
                            .foregroundStyle(.white.opacity(0.6))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: closeLyrics)
                } else {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .onDisappear {
            scrollSettleTask?.cancel()
            selectionTimeoutTask?.cancel()
        }
    }

    @ViewBuilder
    private func selectionGuide(lyrics: ParsedLyrics) -> some View {
        let isScrolling = isDragging || scrollSettleTask != nil
        if let index = isScrolling ? nearestIndex : selectedIndex,
           lyrics.lines.indices.contains(index) {
            HStack(spacing: 8) {
                if isScrolling {
                    Canvas { context, size in
                        var path = Path()
                        path.move(to: CGPoint(x: 0, y: size.height / 2))
                        path.addLine(to: CGPoint(x: size.width, y: size.height / 2))
                        context.stroke(
                            path,
                            with: .color(.white.opacity(0.45)),
                            style: StrokeStyle(lineWidth: 1, dash: [5, 4])
                        )
                    }
                    .frame(height: 1)
                } else {
                    Spacer()
                }

                Text(Formatters.duration(lyrics.lines[index].time))
                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.72))
                    .offset(x: 25)
            }
            .padding(.horizontal, 2)
            .allowsHitTesting(false)
        }
    }

    private func nearestLine(to guideY: CGFloat, in centers: [Int: CGFloat]) -> Int? {
        centers.min { abs($0.value - guideY) < abs($1.value - guideY) }?.key
    }

    private func scheduleScrollSelection(guideY: CGFloat, proxy: ScrollViewProxy) {
        scrollSettleTask?.cancel()
        // ponytail: iOS 16 has no scroll phase API; replace with onScrollPhaseChange
        // when the deployment target reaches iOS 18.
        scrollSettleTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(120 * 1_000_000))
            guard !Task.isCancelled else { return }
            let selection = nearestLine(to: guideY, in: lineCenters) ?? nearestIndex
            selectedIndex = selection
            nearestIndex = selection
            scrollSettleTask = nil
            guard let selection else { return }
            withAnimation(.compatSpring(response: 0.32, dampingFraction: 0.86)) {
                proxy.scrollTo(selection, anchor: .center)
            }
            scheduleSelectionTimeout(proxy: proxy)
        }
    }

    private func scheduleSelectionTimeout(proxy: ScrollViewProxy) {
        selectionTimeoutTask?.cancel()
        selectionTimeoutTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(5 * 1_000_000_000))
            guard !Task.isCancelled, selectedIndex != nil else { return }
            returnToActiveLine(proxy: proxy)
        }
    }

    private func returnToActiveLine(proxy: ScrollViewProxy) {
        selectionTimeoutTask?.cancel()
        selectionTimeoutTask = nil
        selectedIndex = nil
        nearestIndex = nil
        guard let activeIndex else { return }
        withAnimation(.compatSpring(response: 0.32, dampingFraction: 0.86)) {
            proxy.scrollTo(activeIndex, anchor: .center)
        }
    }

    private func closeLyrics() {
        scrollSettleTask?.cancel()
        scrollSettleTask = nil
        selectionTimeoutTask?.cancel()
        selectionTimeoutTask = nil
        selectedIndex = nil
        nearestIndex = nil
        isDragging = false
        onClose()
    }

    private var edgeMask: some View {
        LinearGradient(
            stops: [
                .init(color: .clear, location: 0),
                .init(color: .black, location: 0.12),
                .init(color: .black, location: 0.85),
                .init(color: .clear, location: 1),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    private func lyricLine(
        _ line: LyricLine,
        isActive: Bool,
        isSelected: Bool,
        availableWidth: CGFloat,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 3) {
                if settings.lyricsAnnotation == .romaji, let romaji = line.romaji {
                    Text(romaji)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white.opacity(isActive ? 0.7 : 0.35))
                        .fixedSize(horizontal: false, vertical: true)
                        .scaleEffect(isActive ? 1.02 : 12.0 / 13.0, anchor: .leading)
                }

                LyricMainText(
                    line: line, isActive: isActive,
                    size: 17, weight: .bold,
                    verbatim: settings.verbatimLyrics
                )
                    .fixedSize(horizontal: false, vertical: true)
                    .scaleEffect(isActive ? 1.02 : 16.0 / 17.0, anchor: .leading)

                if settings.showLyricsTranslation, let translation = line.translation {
                    Text(translation)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white.opacity(isActive ? 0.7 : 0.35))
                        .fixedSize(horizontal: false, vertical: true)
                        .scaleEffect(isActive ? 1.02 : 12.0 / 13.0, anchor: .leading)
                }
            }
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(.white.opacity(isSelected ? 0.14 : 0))
            )
            .contentShape(Rectangle())
            .padding(.trailing, availableWidth * (1 - 1 / 1.02))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .animation(.compatSpring(response: 0.28, dampingFraction: 0.9), value: isActive)
        .animation(.easeOut(duration: 0.18), value: isSelected)
    }
}

private struct MinimalLyricCentersKey: PreferenceKey {
    static var defaultValue: [Int: CGFloat] = [:]

    static func reduce(value: inout [Int: CGFloat], nextValue: () -> [Int: CGFloat]) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

// MARK: - Minimal track info row

private enum MoreSheet: Identifiable, Hashable {
    case neteasePlaylist
    case pluginPlaylist
    case localPlaylist
    case share
    case switchSource

    var id: Int { hashValue }
}

private struct MinimalTrackInfoRow: View {
    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var account: AccountStore
    @State private var showAddToPlaylist = false
    @State private var airPlayRequest = 0
    @State private var moreSheet: MoreSheet? = nil
    let onOpenDestination: (Destination) -> Void
    let onOpenSoundEffects: () -> Void
    var metadataOnly = false
    var actionsOnly = false

    var body: some View {
        Group {
            if metadataOnly {
                metadata(alignment: .center, textAlignment: .center)
                    .padding(.horizontal, 48)
            } else if actionsOnly {
                if let track = player.currentTrack {
                    HStack {
                        favoriteButton(for: track)
                        Spacer()
                        SoundEffectsButton(
                            action: onOpenSoundEffects,
                            diameter: 44,
                            glyphSize: 18,
                            showsBackground: false
                        )
                        moreMenu(for: track)
                    }
                }
            } else {
                HStack(spacing: 8) {
                    metadata(alignment: .leading, textAlignment: .leading)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if let track = player.currentTrack {
                        favoriteButton(for: track)
                        SoundEffectsButton(
                            action: onOpenSoundEffects,
                            diameter: 44,
                            glyphSize: 18,
                            showsBackground: false
                        )
                        moreMenu(for: track)
                    }
                }
            }
        }
        .sheet(item: $moreSheet) { sheet in
            if let track = player.currentTrack {
                switch sheet {
                case .neteasePlaylist:
                    AddToPlaylistSheet(track: track)
                case .pluginPlaylist:
                    LocalPlaylistPickerSheet(track: track)
                case .localPlaylist:
                    AddTracksToPlaylistSheet(tracks: [track])
                case .share:
                    ShareSheet(items: Self.shareItems(for: track))
                case .switchSource:
                    SourceSwitchTargetSheet(track: track) { newTrack in
                        player.play(tracks: [newTrack], source: .none)
                        ToastCenter.shared.show(String(localized: "已换源，正在播放"))
                    }
                }
            }
        }
    }

    private func metadata(
        alignment: HorizontalAlignment,
        textAlignment: TextAlignment
    ) -> some View {
        VStack(alignment: alignment, spacing: 4) {
            HStack(spacing: 6) {
                Text(player.currentTrack?.name ?? "")
                    .font(.body.weight(.bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if player.currentTrack?.fee == 1 {
                    VIPBadge()
                }
            }
            if let track = player.currentTrack {
                NowPlayingTrackDestinationLinks(
                    track: track,
                    font: .footnote,
                    color: .white.opacity(0.62),
                    onOpenDestination: onOpenDestination
                )
            }
        }
        .multilineTextAlignment(textAlignment)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("immersiveTrackMetadata")
    }

    @ViewBuilder
    private func favoriteButton(for track: Track) -> some View {
        // Plugin items have no NetEase id — favouriting one would post a hashed
        // id to the NetEase API, so the heart is hidden for them.
        if track.plugin == nil {
            let liked = account.isLiked(track.id)
            Button {
                Task { await account.toggleLike(trackID: track.id) }
            } label: {
                Image(systemName: liked ? "heart.fill" : "heart")
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(liked ? Theme.accent : .white.opacity(0.88))
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.pressable)
            .accessibilityLabel(liked ? "取消收藏" : "收藏")
            .accessibilityIdentifier("immersiveFavoriteButton")
        }
    }

    private func moreMenu(for track: Track) -> some View {
        Menu {
            TrackDownloadActions(track: track, showsIcons: true)
            TrackBlacklistMenu(track: track, showsIcons: true)
            Divider()
            Button {
                airPlayRequest += 1
            } label: {
                Label("AirPlay", systemImage: "airplayaudio")
            }

            Button {
                player.addToPlayNext(track)
            } label: {
                Label("下一首播放", systemImage: "text.line.first.and.arrowtriangle.forward")
            }

            Button {
                moreSheet = .switchSource
            } label: {
                Label("换源…", systemImage: "arrow.triangle.2.circlepath")
            }

            Menu {
                ForEach([0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0], id: \.self) { rateOption in
                    Button {
                        player.rate = rateOption
                    } label: {
                        if abs(player.rate - rateOption) < 0.01 {
                            Label(String(format: "%.2fx", rateOption), systemImage: "checkmark")
                        } else {
                            Text(String(format: "%.2fx", rateOption))
                        }
                    }
                }
            } label: {
                Label("倍速播放", systemImage: "speedometer")
            }

            if !track.isPluginTrack {
                Button {
                    moreSheet = .neteasePlaylist
                } label: {
                    Label("加入网易云歌单…", systemImage: "music.note.list")
                }
            }

            #if os(iOS)
            SleepTimerMenu(player: player)

            Divider()
            #endif

            Button {
                Platform.copyToPasteboard(
                    string: Upstream.songPageURL(id: track.id)?.absoluteString ?? ""
                )
                ToastCenter.shared.show(String(localized: "链接已复制"))
            } label: {
                Label("添加到歌单…", systemImage: "folder.badge.plus")
            }

            if track.isPluginTrack {
                Button {
                    moreSheet = .pluginPlaylist
                } label: {
                    Label("添加到插件歌单…", systemImage: "internaldrive")
                }
            }

            Button {
                moreSheet = .share
            } label: {
                Label("分享歌曲", systemImage: "square.and.arrow.up")
            }

            if !track.isPluginTrack {
                Divider()

                Button {
                    Platform.copyToPasteboard(
                        string: "https://music.163.com/#/song?id=\(track.id)"
                    )
                    ToastCenter.shared.show(String(localized: "链接已复制"))
                } label: {
                    Label("复制链接", systemImage: "link")
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(.white.opacity(0.88))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .accessibilityLabel("更多操作")
        .accessibilityIdentifier("immersiveMoreMenu")
        .background {
            RoutePickerButton(
                diameter: 1, glyphSize: 1, request: airPlayRequest,
                tint: .clear, background: .clear
            )
            .opacity(0.01)
        }
    }

    static func shareItems(for track: Track) -> [Any] {
        if track.isPluginTrack {
            return ["\(track.name) - \(track.artistNames)\n（Kumone 插件音源）"]
        }
        return [
            "\(track.name) - \(track.artistNames)",
            "https://music.163.com/#/song?id=\(track.id)",
        ]
    }
}

private struct MinimalTransportControls: View {
    @EnvironmentObject private var player: PlayerService
    let backdrop: ArtworkColors
    @Binding var showQueue: Bool
    let onOpenDestination: (Destination) -> Void

    var body: some View {
        HStack(spacing: 0) {
            Button {
                showQueue = true
            } label: {
                Image(systemName: "list.bullet")
                    .font(.system(size: 20, weight: .semibold))
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            }
            .accessibilityLabel("播放列表")
            .accessibilityIdentifier("immersivePlaylistButton")
                .frame(maxWidth: .infinity)

            Button(action: player.isFMMode ? player.fmTrash : player.previous) {
                Image(systemName: player.isFMMode ? "trash" : "backward.fill")
                    .font(.system(size: 25, weight: .semibold))
                    .frame(maxWidth: .infinity, minHeight: 58)
            }
            .accessibilityLabel(player.isFMMode ? "不喜欢" : "上一首")

            Button(action: player.togglePlayPause) {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 38, weight: .bold))
                    .compatContentTransitionOpacity()
                    .frame(maxWidth: .infinity, minHeight: 64)
            }
            .accessibilityLabel(player.isPlaying ? "暂停" : "播放")

            Button(action: player.next) {
                Image(systemName: "forward.fill")
                    .font(.system(size: 25, weight: .semibold))
                    .frame(maxWidth: .infinity, minHeight: 58)
            }
            .accessibilityLabel("下一首")

            playbackModeButton
                .frame(maxWidth: .infinity)
        }
        .foregroundStyle(.white)
        .buttonStyle(.pressable)
        .sheet(isPresented: $showQueue) {
            queueSheet
                .modifier(OfflinePlaybackAlert(player: player, onDownloads: {
                    showQueue = false
                    onOpenDestination(.downloaded)
                }, enabled: showQueue && player.showNowPlaying))
                .modifier(MeteredDownloadAlert(enabled: showQueue && player.showNowPlaying))
        }
    }

    @ViewBuilder
    private var queueSheet: some View {
        if #available(iOS 16.4, *) {
            IOSPlaybackQueueView(backdrop: backdrop)
                .compatPresentationDetentsFraction(0.5)
                .presentationBackgroundInteraction(.enabled)
        } else {
            IOSPlaybackQueueView(backdrop: backdrop)
                .compatPresentationDetentsFraction(0.5)
        }
    }

    @ViewBuilder
    private var playbackModeButton: some View {
        if player.isFMMode {
            Color.clear
                .frame(height: 44)
        } else {
            Button(action: player.cyclePlaybackMode) {
                Image(systemName: playbackModeIcon)
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(playbackModeTint)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .trailing)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(playbackModeLabel)
        }
    }

    private var playbackModeIcon: String {
        if player.shuffleEnabled { return "shuffle" }
        switch player.repeatMode {
        case .off: return "repeat"
        case .all: return "repeat"
        case .one: return "repeat.1"
        }
    }

    private var playbackModeTint: Color {
        (player.shuffleEnabled || player.repeatMode != .off)
            ? Theme.accent
            : .white.opacity(0.88)
    }

    private var playbackModeLabel: LocalizedStringKey {
        if player.shuffleEnabled { return "随机播放" }
        switch player.repeatMode {
        case .off: return "顺序播放"
        case .all: return "列表循环"
        case .one: return "单曲循环"
        }
    }
}


#endif


// MARK: - Scrubber (white-on-dark variant)

struct NowPlayingScrubber: View {
    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var settings: SettingsManager
    @ObservedObject private var clock = PlayerService.shared.clock

    @State private var isHovering = false
    @State private var isDragging = false
    @State private var dragProgress: Double = 0
    /// A drag that starts out vertical (or gets interrupted) is not a scrub:
    /// it belongs to the page swipe / dismiss gesture, so it must not seek.
    @State private var scrubCancelled = false

    private var fraction: Double {
        guard player.duration > 0 else { return 0 }
        let value = isDragging ? dragProgress : clock.progress
        return min(max(value / player.duration, 0), 1)
    }

    var body: some View {
        VStack(spacing: 5) {
            GeometryReader { geo in
                let width = geo.size.width
                ZStack {
                    switch settings.progressBarStyle {
                    case 1: glowTrack(width: width)
                    case 2: auroraTrack(width: width)
                    case 3: waveTrack(width: width)
                    default: flowingTrack(width: width)
                    }
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(scrubGesture(width: width))
            }
            .frame(height: 14)
            .onHover { hovering in
                withAnimation(AppAnimation.quick) { isHovering = hovering }
            }

            HStack {
                Text(Formatters.duration(isDragging ? dragProgress : clock.progress))
                Spacer()
                Text(Formatters.duration(player.duration))
            }
            .font(.system(size: 10.5).monospacedDigit())
            .foregroundStyle(.white.opacity(0.55))
        }
    }

    private func scrubGesture(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard player.duration > 0 else { return }
                guard !scrubCancelled else { return }
                let translation = value.translation
                // A stationary touch is a tap-seek; once the finger moves,
                // commit to scrubbing only while the motion stays horizontal.
                if abs(translation.width) + abs(translation.height) > 1,
                   abs(translation.height) > abs(translation.width) {
                    scrubCancelled = true
                    return
                }
                isDragging = true
                player.isScrubbing = true
                dragProgress = min(max(value.location.x / width, 0), 1) * player.duration
            }
            .onEnded { _ in
                if !scrubCancelled {
                    player.seek(to: dragProgress)
                }
                isDragging = false
                player.isScrubbing = false
                scrubCancelled = false
            }
    }

    private var thumbDiameter: CGFloat {
        isDragging ? 13 : (isHovering ? 11 : 9)
    }

    /// Progress color: custom setting or white on the player backdrop.
    private var accent: Color {
        Color(hex: settings.progressAccentHex) ?? .white
    }

    /// 0 流光: slim bar with a bright top highlight and a travelling spark.
    @ViewBuilder
    private func flowingTrack(width: CGFloat) -> some View {
        ZStack(alignment: .leading) {
            Capsule().fill(.white.opacity(0.25)).frame(height: 4)
            Capsule().fill(accent).frame(width: max(4, width * fraction), height: 4)
            Capsule()
                .fill(LinearGradient(colors: [.white.opacity(0.9), .clear], startPoint: .top, endPoint: .bottom))
                .frame(width: max(4, width * fraction), height: 2)
                .offset(y: -1.5)
            if fraction > 0.02 {
                Circle()
                    .fill(.white)
                    .frame(width: 3.5, height: 3.5)
                    .shadow(color: .white, radius: 4)
                    .offset(x: width * fraction - 2)
            }
            thumb(width: width)
        }
    }

    /// 1 辉光: full-width gradient rail with a soft glow under the fill.
    @ViewBuilder
    private func glowTrack(width: CGFloat) -> some View {
        ZStack(alignment: .leading) {
            Capsule()
                .fill(LinearGradient(colors: [.white.opacity(0.3), .white.opacity(0.1)], startPoint: .leading, endPoint: .trailing))
                .frame(height: 5)
            Capsule()
                .fill(accent)
                .frame(width: max(4, width * fraction), height: 5)
                .shadow(color: accent.opacity(0.8), radius: 5)
            Capsule()
                .fill(.white.opacity(0.35))
                .blur(radius: 6)
                .frame(width: max(4, width * fraction), height: 8)
                .offset(y: 5)
            thumb(width: width)
        }
    }

    /// 2 极光: hairline with an oversized soft knob.
    @ViewBuilder
    private func auroraTrack(width: CGFloat) -> some View {
        ZStack(alignment: .leading) {
            Capsule().fill(.white.opacity(0.15)).frame(height: 1.5)
            Capsule().fill(accent).frame(width: max(2, width * fraction), height: 1.5)
            Circle()
                .fill(.white)
                .frame(width: isDragging ? 15 : 11, height: isDragging ? 15 : 11)
                .shadow(color: .white.opacity(0.6), radius: 6)
                .offset(x: width * fraction - (isDragging ? 7.5 : 5.5))
        }
    }

    /// 3 波浪: a sine-wave ribbon filling with progress.
    @ViewBuilder
    private func waveTrack(width: CGFloat) -> some View {
        Canvas { context, size in
            let midY = size.height / 2
            let fillX = size.width * fraction
            let amplitude: CGFloat = 2.2
            let wavelength: CGFloat = 26
            var path = Path()
            path.move(to: CGPoint(x: 0, y: midY))
            for x in stride(from: CGFloat(0), through: fillX + 1, by: 1) {
                let y = midY + sin(x / wavelength * .pi * 2) * amplitude
                path.addLine(to: CGPoint(x: x, y: y))
            }
            var dimPath = Path()
            dimPath.move(to: CGPoint(x: 0, y: midY))
            for x in stride(from: CGFloat(0), through: size.width, by: 2) {
                let y = midY + sin(x / wavelength * .pi * 2) * amplitude
                dimPath.addLine(to: CGPoint(x: x, y: y))
            }
            context.stroke(dimPath, with: .color(.white.opacity(0.2)), lineWidth: 1.5)
            context.stroke(path, with: .color(accent), lineWidth: 2)
        }
        .overlay(alignment: .leading) {
            if fraction > 0 {
                Circle()
                    .fill(.white)
                    .frame(width: 6, height: 6)
                    .shadow(color: .white, radius: 3)
                    .offset(x: width * fraction - 3)
            }
        }
    }

    private func thumb(width: CGFloat) -> some View {
        Circle()
            .fill(accent)
            .frame(width: thumbDiameter, height: thumbDiameter)
            .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
            .offset(x: width * fraction - thumbDiameter / 2)
            .opacity(isHovering || isDragging ? 1 : 0)
    }
}

// MARK: - Mini lyrics (compact now-playing)

/// Three synced lyric lines (previous / current / next) filling the gap
/// between the track meta and the transport controls on compact layouts.
/// Tapping opens the full lyrics page.
struct MiniLyricsView: View {
    let onOpen: () -> Void

    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var lyricsCursor = PlayerService.shared.lyricsCursor

    private var lines: (previous: LyricLine?, current: LyricLine?, next: LyricLine?) {
        guard let lyrics = player.lyrics, !lyrics.isEmpty else { return (nil, nil, nil) }
        guard let index = lyricsCursor.activeIndex else {
            return (nil, nil, lyrics.lines.first)
        }
        let all = lyrics.lines
        return (
            index > 0 ? all[index - 1] : nil,
            all[index],
            index + 1 < all.count ? all[index + 1] : nil
        )
    }

    var body: some View {
        let (previous, current, next) = lines
        Group {
            if current != nil || next != nil {
                VStack(spacing: 12) {
                    line(previous, emphasized: false)
                    line(current, emphasized: true)
                    line(next, emphasized: false)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .onTapGesture(perform: onOpen)
                .animation(.compatSpring(response: 0.4, dampingFraction: 0.85), value: current?.id)
            } else {
                Color.clear
            }
        }
    }

    @ViewBuilder
    private func line(_ line: LyricLine?, emphasized: Bool) -> some View {
        Text(line?.text.isEmpty == false ? line!.text : " ")
            .font(.system(size: emphasized ? 17 : 14, weight: emphasized ? .bold : .medium))
            .foregroundStyle(.white.opacity(emphasized ? 1 : 0.45))
            .lineLimit(1)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 28)
            .id(line?.id)
            .transition(.opacity.combined(with: .move(edge: .bottom)))
    }
}

// MARK: - Ambient glow / DJ pulse (ported from Beans-Music)

/// Breathing radial glow + optional DJ beat rings, painted behind the player
/// content. Time-driven and cheap (single Canvas per frame, paused with music).
struct PlayerAmbienceOverlay: View {
    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var settings: SettingsManager

    var body: some View {
        if settings.playerBreath > 0.01 || settings.djVisual {
            TimelineView(.animation(paused: !player.isPlaying)) { timeline in
                let t = timeline.date.timeIntervalSinceReferenceDate
                Canvas { context, size in
                    let center = CGPoint(x: size.width * 0.5, y: size.height * 0.32)
                    if settings.playerBreath > 0.01 {
                        let breathe = 0.85 + 0.15 * sin(t * 1.1)
                        let strength = CGFloat(breathe * settings.playerBreath)
                        let radius = size.width * 0.55 * strength
                        let secondaryCenter = CGPoint(x: size.width * 0.72, y: size.height * 0.22)
                        let secondaryRadius = size.width * 0.3 * strength
                        context.fill(
                            Path(ellipseIn: CGRect(
                                x: center.x - radius, y: center.y - radius,
                                width: radius * 2, height: radius * 2
                            )),
                            with: .radialGradient(
                                Gradient(colors: [.white.opacity(0.34), .white.opacity(0.09), .clear]),
                                center: center, startRadius: 0, endRadius: radius
                            )
                        )
                        context.fill(
                            Path(ellipseIn: CGRect(
                                x: secondaryCenter.x - secondaryRadius, y: secondaryCenter.y - secondaryRadius,
                                width: secondaryRadius * 2, height: secondaryRadius * 2
                            )),
                            with: .radialGradient(
                                Gradient(colors: [.white.opacity(0.18), .clear]),
                                center: secondaryCenter, startRadius: 0, endRadius: secondaryRadius
                            )
                        )
                    }
                    if settings.djVisual {
                        let beat = (t.truncatingRemainder(dividingBy: 0.55)) / 0.55
                        let eased = 1 - pow(1 - beat, 2)
                        let ringRadius = size.width * 0.28 * (0.2 + 0.8 * eased)
                        let alpha = (1 - beat) * settings.djIntensity
                        let ring = Path(ellipseIn: CGRect(
                            x: center.x - ringRadius, y: center.y - ringRadius,
                            width: ringRadius * 2, height: ringRadius * 2
                        ))
                        context.stroke(ring, with: .color(.white.opacity(0.6 * alpha)), lineWidth: 3)
                        let inner = ringRadius * 0.55
                        let ring2 = Path(ellipseIn: CGRect(
                            x: center.x - inner, y: center.y - inner,
                            width: inner * 2, height: inner * 2
                        ))
                        context.stroke(ring2, with: .color(.white.opacity(0.4 * alpha)), lineWidth: 2)
                    }
                    // Floating dust particles (Beans-style), 22 of them.
                    for i in 0..<22 {
                        let fi = CGFloat(i)
                        let px = size.width * (0.1 + 0.8 * ((fi * 37).truncatingRemainder(dividingBy: 100) / 100))
                        let py = size.height * (0.15 + 0.7 * ((fi * 61).truncatingRemainder(dividingBy: 100) / 100))
                        let driftX = sin(t * 0.4 + fi * 1.7) * 18
                        let driftY = cos(t * 0.3 + fi * 2.3) * 24
                        let radius = 1.2 + (fi.truncatingRemainder(dividingBy: 3)) * 0.8
                        let twinkle = 0.25 + 0.2 * sin(t * 0.9 + fi)
                        let dot = Path(ellipseIn: CGRect(
                            x: px + driftX - radius, y: py + driftY - radius,
                            width: radius * 2, height: radius * 2
                        ))
                        context.fill(dot, with: .color(.white.opacity(twinkle)))
                    }
                }
            }
            .allowsHitTesting(false)
            .ignoresSafeArea()
        }
    }
}

// MARK: - Share sheet

#if os(iOS)
/// UIActivityViewController wrapper for sharing track info.
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
#endif

// MARK: - Local playlist picker (plugin tracks)

/// Picks (or creates) a local playlist to append the current plugin track to.
struct LocalPlaylistPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    let track: Track

    @State private var newPlaylistName = ""
    @State private var showCreate = false

    var body: some View {
        AppNavStack {
            Form {
                Section {
                    ForEach(ImportedPlaylistStore.shared.playlists) { playlist in
                        Button {
                            add(to: playlist)
                        } label: {
                            HStack {
                                Image(systemName: "music.note.list")
                                    .foregroundStyle(Theme.accent)
                                Text(playlist.name)
                                Spacer()
                                Text("\(playlist.itemCount)")
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                } header: {
                    Text("选择插件歌单")
                } footer: {
                    Text("本地歌单两种音源的歌都能放，新添加的歌会排在最前面。")
                }
                Section {
                    Button {
                        showCreate = true
                    } label: {
                        Label("新建歌单", systemImage: "plus")
                    }
                }
            }
            .navigationTitle("添加到插件歌单")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("取消") { dismiss() }
                }
            }
            .sheet(isPresented: $showCreate) {
                // alert-with-TextField needs iOS 16 (the field is dropped on
                // 15), so the prompt is a sheet instead.
                NamePromptSheet(
                    title: "新建歌单",
                    placeholder: "歌单名称",
                    submitLabel: "创建并添加"
                ) { name in
                    newPlaylistName = name
                    createAndAdd()
                }
            }
        }
    }

    private func add(to playlist: ImportedPlaylist) {
        guard let entry = LocalTrackEntry(track: track) else { return }
        let added = ImportedPlaylistStore.shared.addEntries([entry], to: playlist)
        guard added > 0 else {
            ToastCenter.shared.show(String(localized: "这首歌已经在歌单里了"))
            return
        }
        ToastCenter.shared.show(String(localized: "已添加到「\(playlist.name)」，放在最前面"))
        dismiss()
    }

    private func createAndAdd() {
        let name = newPlaylistName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        do {
            let playlist = try ImportedPlaylistStore.shared.createPlaylist(name: name)
            add(to: playlist)
        } catch {
            ToastCenter.shared.show(String(localized: "创建歌单失败"))
        }
    }
}

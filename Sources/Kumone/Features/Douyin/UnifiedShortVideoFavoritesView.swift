#if os(iOS)
import SwiftUI

/// 统一收藏夹：抖音 + TikTok 一页看两边。
///
/// 数据 = 两个平台本地 store（`douyin.json` + `tiktok.json`）的并集，
/// 按 `updatedAt` 倒序；WebDAV 同步仍走 `ShortVideoSyncService.synchronize()`
/// （它本来就是双平台取并集再写回）。抓取/登录仍在各自平台的收藏页里，
/// 这里只管浏览和播。
///
/// 6S 硬约束（用户定）：A 版纯文本行、不加载封面图（省内存最狠）、
/// List 复用、无模糊/渐变/阴影等重效果，平台身份只用一个小色点。
struct UnifiedShortVideoFavoritesView: View {
    /// 行/页形态，留给 B（封面网格）、C（时间线分组）切换用。
    /// 用户改口选别的版时只换这里的分支，页面骨架不动。
    enum UnifiedFavoritesLayout: String, CaseIterable {
        case denseList   // A：密集列表 + 平台筛选
        case coverGrid   // B：封面网格（待用户选定后展开）
        case timeline    // C：时间线分组（待用户选定后展开）
    }

    private enum UnifiedFilter: String, CaseIterable, Identifiable {
        case all, douyin, tiktok

        var id: String { rawValue }

        var title: String {
            switch self {
            case .all: return "全部"
            case .douyin: return "抖音"
            case .tiktok: return "TikTok"
            }
        }

        /// douyin/tiktok 档对应的平台；`all` 档不会用到。
        var filterPlatform: ShortVideoPlatform {
            self == .tiktok ? .tiktok : .douyin
        }

        func matches(_ video: ShortVideo) -> Bool {
            switch self {
            case .all: return true
            case .douyin: return video.platformKind == .douyin
            case .tiktok: return video.platformKind == .tiktok
            }
        }
    }

    private enum UnifiedSheet: String, Identifiable {
        case syncSettings, diagnostics, newFolder, addToFolder
        var id: String { rawValue }
    }

    private enum SyncState: Equatable {
        case idle
        case needsConfig
        case syncing
        case done(Date, Int)
        case failed(String)
    }

    private static let lastSyncKey = "shortVideoUnifiedLastSyncAt"

    @State private var videos: [ShortVideo] = []
    @State private var filter: UnifiedFilter = .all
    @State private var folderFilter: String? = nil
    @State private var layout: UnifiedFavoritesLayout = .denseList
    @State private var syncState: SyncState = .idle
    @State private var lastSyncAt: Date?
    @State private var activeSheet: UnifiedSheet?
    // 多选批量（照音乐歌单 ImportedPlaylistDetailView 同款交互）。
    @State private var multiSelectMode = false
    @State private var selectedKeys: Set<String> = []
    @State private var showDeleteConfirm = false

    /// 当前平台筛选下的收藏夹名（取自现列表，出现过的才显示）。
    private var folderNames: [String] {
        var seen: Set<String> = []
        var ordered: [String] = []
        for video in videos where filter.matches(video) {
            let name = video.folderName
            if seen.insert(name).inserted { ordered.append(name) }
        }
        return ordered
    }

    private var filteredVideos: [ShortVideo] {
        videos.filter { filter.matches($0) }
            .filter { folderFilter == nil || $0.folderName == folderFilter }
    }

    var body: some View {
        // 391 修：之前 body 直接是 List，没有 NavigationStack/NavigationView
        // 包着，.toolbar 不会被渲染——统一收藏页右上角就什么都没有（390 的
        // 🔍 诊断入口因此不可见）。按旧收藏页 ShortVideoFavoritesView 的做法
        // 包上 AppNavStack（iOS16 是 NavigationStack，iOS15 退 NavigationView），
        // toolbar 才会真正出现。
        AppNavStack {
            unifiedList
        }
    }

    private var unifiedList: some View {
        List {
            Section {
                filterBar
                if !folderNames.isEmpty {
                    folderBar
                }
                ForEach(filteredVideos, id: \.key) { video in
                    Button {
                        if multiSelectMode {
                            toggleSelect(video.key)
                        } else {
                            play(video)
                        }
                    } label: {
                        HStack(spacing: 10) {
                            if multiSelectMode {
                                SelectionCheckmark(isSelected: selectedKeys.contains(video.key))
                            }
                            UnifiedFavoriteRow(video: video, layout: layout)
                        }
                    }
                    .buttonStyle(.plain)
                }
            } header: {
                Text("\(filteredVideos.count) 条 · 抖音 \(count(.douyin)) / TikTok \(count(.tiktok))")
            }
        }
        .listStyle(.plain)
        .navigationTitle("统一收藏")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // iOS15（6S）的导航栏只认一个 primaryAction 槽位，三个独立的
            // .primaryAction 会被整组丢弃（15PM 的 iOS16+ NavigationStack 能并排
            // 显示三个）。合并成一个 ToolbarItemGroup（与旧收藏页
            // ShortVideoFavoritesView 同款结构）后，两端都能显示，功能一个不丢。
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    toggleMultiSelect()
                } label: {
                    Image(systemName: multiSelectMode ? "xmark.circle" : "checklist")
                }
                .accessibilityLabel(multiSelectMode ? "退出多选" : "多选")

                Button {
                    activeSheet = .syncSettings
                } label: {
                    Image(systemName: "arrow.triangle.2.circlepath.icloud")
                }
                .accessibilityLabel("收藏同步设置")

                Button {
                    activeSheet = .diagnostics
                } label: {
                    Image(systemName: "doc.text.magnifyingglass")
                }
                .accessibilityLabel("诊断日志")

                // 自建分收藏夹：可混放 B站/抖音/TikTok 任意视频
                Button {
                    activeSheet = .newFolder
                } label: {
                    Image(systemName: "folder.badge.plus")
                }
                .accessibilityLabel("新建分收藏夹")
            }
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 8) {
                if multiSelectMode {
                    PlaylistSelectionSummaryBar(
                        selectedCount: selectedKeys.count,
                        totalCount: filteredVideos.count,
                        onToggleAll: toggleSelectAll
                    )
                    PlaylistSelectionActionBar(
                        selectedCount: selectedKeys.count,
                        onPlayNext: playSelectedNext,
                        onQueueEnd: queueSelectedAtEnd,
                        onCache: cacheSelected,
                        onCollect: { activeSheet = .addToFolder },
                        onDelete: { showDeleteConfirm = true }
                    )
                } else {
                    syncStatusRow
                    HStack(spacing: 12) {
                        Button {
                            playAll(shuffled: false)
                        } label: {
                            Label("全部播放", systemImage: "play.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .disabled(filteredVideos.isEmpty)

                        Button {
                            playAll(shuffled: true)
                        } label: {
                            Label("随机播放", systemImage: "shuffle")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .disabled(filteredVideos.isEmpty)
                    }
                }
            }
            .padding(12)
            .background(.bar)
        }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .syncSettings:
                ShortVideoSyncSettingsView()
            case .diagnostics:
                ShortVideoDiagnosticsExportView()
            case .newFolder:
                NamePromptSheet(
                    title: "新建分收藏夹",
                    placeholder: "如：伤感版（可混放 B站/抖音/TikTok）",
                    submitLabel: "创建"
                ) { name in
                    do {
                        _ = try ImportedPlaylistStore.shared.createPlaylist(name: name)
                        ToastCenter.shared.show("分收藏夹「\(name)」已创建")
                    } catch {
                        ToastCenter.shared.show(error.localizedDescription)
                    }
                }
            case .addToFolder:
                let items = videos.filter { selectedKeys.contains($0.key) }.compactMap { $0.pluginItem }
                List {
                    if ImportedPlaylistStore.shared.playlists.isEmpty {
                        Text("还没有分收藏夹，请先点右上角「新建分收藏夹」")
                    }
                    ForEach(ImportedPlaylistStore.shared.playlists) { playlist in
                        Button {
                            let added = ImportedPlaylistStore.shared.addEntries(
                                items.map { .plugin($0) }, to: playlist)
                            ToastCenter.shared.show("已加入「\(playlist.name)」\(added) 首")
                            activeSheet = nil
                        } label: {
                            HStack {
                                Text(playlist.name)
                                Spacer()
                                Text("\(playlist.itemCount) 首")
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
        .confirmationDialog(
            "删除 \(selectedKeys.count) 条？删除会同步到云端，另一台设备同步后也会移除。",
            isPresented: $showDeleteConfirm,
            titleVisibility: .visible
        ) {
            Button("删除", role: .destructive) {
                deleteSelected()
            }
            Button("取消", role: .cancel) {}
        }
        .onAppear {
            lastSyncAt = lastSyncDate()
            reload()
            Task { await syncNow() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .shortVideoDidSync)) { _ in
            reload()
        }
    }

    // MARK: - 统一收藏列表（body 里包进 AppNavStack 的部分）

    // MARK: - 平台筛选

    private var filterBar: some View {
        HStack(spacing: 8) {
            ForEach(UnifiedFilter.allCases) { f in
                let isSelected = filter == f
                Button {
                    filter = f
                    // 平台切换后收藏夹集合会变，当前选中的分组可能不存在了。
                    folderFilter = nil
                } label: {
                    Text("\(f.title) \(f == .all ? videos.count : count(f.filterPlatform))")
                        .font(.subheadline.weight(isSelected ? .semibold : .regular))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(
                            Capsule().fill(isSelected
                                           ? Color.accentColor.opacity(0.16)
                                           : Color.secondary.opacity(0.08))
                        )
                        .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
    }

    /// 收藏夹分组 chips：只在列表里真的出现多个分组时才显示。
    /// 轻量文本 chip，同平台筛选条样式；6S 不加任何重效果。
    private var folderBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Button {
                    folderFilter = nil
                } label: {
                    Text(folderFilter == nil ? "全部" : "全部 \(videos.filter { filter.matches($0) }.count)")
                        .font(.subheadline.weight(folderFilter == nil ? .semibold : .regular))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(folderFilter == nil
                                                   ? Color.accentColor.opacity(0.16)
                                                   : Color.secondary.opacity(0.08)))
                        .foregroundStyle(folderFilter == nil ? Color.accentColor : Color.primary)
                }
                .buttonStyle(.plain)
                ForEach(folderNames, id: \.self) { name in
                    let isSelected = folderFilter == name
                    Button {
                        folderFilter = isSelected ? nil : name
                    } label: {
                        Text("\(name) \(videos.filter { filter.matches($0) && $0.folderName == name }.count)")
                            .font(.subheadline.weight(isSelected ? .semibold : .regular))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(
                                Capsule().fill(isSelected
                                               ? Color.accentColor.opacity(0.16)
                                               : Color.secondary.opacity(0.08))
                            )
                            .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 1)
        }
        .padding(.vertical, 2)
    }

    private var syncStatusRow: some View {
        HStack(spacing: 8) {
            switch syncState {
            case .idle:
                if let lastSyncAt {
                    Text("上次同步 \(Self.monthDay(of: lastSyncAt))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else {
                    Text("尚未同步")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            case .needsConfig:
                // 中性提示，不刷红条：没配置不是失败，一键进配置页。
                Text("未配置 WebDAV")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Button("去配置") {
                    activeSheet = .syncSettings
                }
                .font(.caption2)
            case .syncing:
                ProgressView()
                    .controlSize(.mini)
                Text("正在同步…")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            case .done(let date, let count):
                Text("已同步 \(count) 条 · \(Self.monthDay(of: date))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            case .failed(let message):
                Text("同步失败：\(message)")
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .lineLimit(1)
                Button("重试") {
                    Task { await syncNow() }
                }
                .font(.caption2)
            }
            Spacer(minLength: 0)
            Button("同步") {
                Task { await syncNow() }
            }
            .font(.caption2)
            .disabled(syncState == .syncing)
        }
    }

    // MARK: - 数据

    /// 两个平台本地 store 取并集（键 `platform:id`），按 updatedAt 倒序。
    private func reload() {
        var seen = Set<String>()
        var merged: [ShortVideo] = []
        for video in ShortVideoPlatform.allCases.flatMap({ ShortVideoStore.load($0) }) {
            if seen.insert(video.key).inserted { merged.append(video) }
        }
        videos = merged.sorted { $0.touch > $1.touch }
    }

    private func count(_ kind: ShortVideoPlatform) -> Int {
        videos.filter { $0.platformKind == kind }.count
    }

    private func lastSyncDate() -> Date? {
        let t = UserDefaults.standard.double(forKey: Self.lastSyncKey)
        return t > 0 ? Date(timeIntervalSince1970: t) : nil
    }

    private static func monthDay(of date: Date) -> String {
        let cal = Calendar.current
        return String(
            format: "%02d-%02d",
            cal.component(.month, from: date),
            cal.component(.day, from: date)
        )
    }

    // MARK: - 播放（复用现有插件播放链路）

    private var filteredTracks: [Track] {
        filteredVideos.compactMap { $0.pluginItem }.map { Track(pluginItem: $0) }
    }

    private func track(for video: ShortVideo) -> Track? {
        video.pluginItem.map { Track(pluginItem: $0) }
    }

    /// 点单条：整份筛选后的队列入队，从这条起播，后面自动连播。
    private func play(_ video: ShortVideo) {
        // 0.4.2 UIKit 外壳承载 SwiftUI：按钮回调不保证在主线程，PlayerService 是 @MainActor
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.play(video) }
            return
        }
        let tracks = filteredTracks
        guard !tracks.isEmpty, let start = track(for: video) else { return }
        PlayerService.shared.repeatMode = .all
        PlayerService.shared.play(
            tracks: tracks,
            source: .plugins,
            startAt: start,
            context: .plugins(name: "统一收藏")
        )
    }

    /// 全部/随机播放：随机用标准洗牌（Fisher–Yates），不碰播放器全局随机
    /// 开关（queueOrder 是用户的全局设置，这里不该替他改）。
    private func playAll(shuffled: Bool) {
        var tracks = filteredTracks
        guard !tracks.isEmpty else { return }
        if shuffled { tracks.shuffle() }
        PlayerService.shared.repeatMode = .all
        PlayerService.shared.play(
            tracks: tracks,
            source: .plugins,
            context: .plugins(name: "统一收藏")
        )
    }

    // MARK: - 多选批量（照音乐歌单同款）

    private func toggleMultiSelect() {
        multiSelectMode.toggle()
        selectedKeys.removeAll()
    }

    private func toggleSelect(_ key: String) {
        if selectedKeys.contains(key) {
            selectedKeys.remove(key)
        } else {
            selectedKeys.insert(key)
        }
    }

    private func toggleSelectAll() {
        let keys = Set(filteredVideos.map(\.key))
        if selectedKeys.count == keys.count && !keys.isEmpty {
            selectedKeys.removeAll()
        } else {
            selectedKeys = keys
        }
    }

    /// 批量操作四样之二：下一首播放 / 排到队尾，直接复用 PlayerService 现成 API。
    private func playSelectedNext() {
        let tracks = selectedTracks
        guard !tracks.isEmpty else { return }
        PlayerService.shared.addToPlayNext(tracks)
        selectedKeys.removeAll()
        multiSelectMode = false
    }

    private func queueSelectedAtEnd() {
        let tracks = selectedTracks
        guard !tracks.isEmpty else { return }
        PlayerService.shared.addToQueueEnd(tracks)
        selectedKeys.removeAll()
        multiSelectMode = false
    }

    /// 批量缓存：逐条把播放地址交给 ShortVideoMediaCache（已存在/在下的自动跳过）。
    /// 不阻塞 UI，完成与否在旧收藏页的缓存日志里可查。
    private func cacheSelected() {
        let targets = filteredVideos.filter { selectedKeys.contains($0.key) }
        guard !targets.isEmpty else { return }
        var queued = 0
        for video in targets {
            guard let url = URL(string: video.playURL), !video.playURL.isEmpty else { continue }
            ShortVideoMediaCache.shared.cacheOne(platform: video.platformKind, id: video.id, url: url)
            queued += 1
        }
        ToastCenter.shared.show("已加入缓存队列 \(queued) 条")
        selectedKeys.removeAll()
        multiSelectMode = false
    }

    /// 批量删除：先写本地两个平台 store，再立即用删除后的列表 upload 覆盖远端——
    /// 防止下一次 synchronize() 的 merge 把远端旧条目复活回来。
    private func deleteSelected() {
        let doomed = Set(selectedKeys)
        var removed = 0
        for platform in ShortVideoPlatform.allCases {
            var list = ShortVideoStore.load(platform)
            let before = list.count
            list.removeAll { doomed.contains($0.key) }
            removed += before - list.count
            ShortVideoStore.save(list, for: platform)
        }
        selectedKeys.removeAll()
        multiSelectMode = false
        reload()
        ToastCenter.shared.show("已删除 \(removed) 条，正在同步云端…")
        Task { await pushAfterDelete() }
    }

    /// 删除后的云端覆盖：直接以本地现状为准上传，不走 merge。
    /// 上传失败不打断（本地已删成，下次同步 merge 时远端比本地多出的条目
    /// 会回来——所以失败时要明确提示重试）。
    private func pushAfterDelete() async {
        let config = ShortVideoSyncConfig.load()
        guard config.isValid else { return }
        let local = ShortVideoPlatform.allCases.flatMap { ShortVideoStore.load($0) }
        var document = ShortVideoSyncDocument()
        document.items = local
        document.updatedAt = Date().timeIntervalSince1970
        do {
            try await ShortVideoSyncService.upload(document, config: config)
        } catch {
            await MainActor.run {
                ToastCenter.shared.show("云端同步失败：\(error.localizedDescription)，重试请点同步")
            }
        }
    }

    private var selectedTracks: [Track] {
        videos.filter { selectedKeys.contains($0.key) }.compactMap { $0.pluginItem }.map { Track(pluginItem: $0) }
    }

    // MARK: - 同步

    private func syncNow() async {
        guard syncState != .syncing else { return }
        let config = ShortVideoSyncConfig.load()
        guard config.isValid else {
            // 「未配置」和「连接失败」分开报：没配置是中性状态，不是错误。
            syncState = .needsConfig
            return
        }
        syncState = .syncing
        do {
            let count = try await ShortVideoSyncService.synchronize(config)
            let date = Date()
            UserDefaults.standard.set(date.timeIntervalSince1970, forKey: Self.lastSyncKey)
            lastSyncAt = date
            syncState = .done(date, count)
            reload()
        } catch {
            syncState = .failed(error.localizedDescription)
        }
    }
}

/// 统一收藏的行。形态由 `UnifiedFavoritesLayout` 决定：
/// A = 纯文本密集行（当前实现，6S 零封面解码）；B/C 的行形态待用户选定后
/// 只展开对应 case，页面骨架与数据链路不动。
struct UnifiedFavoriteRow: View {
    let video: ShortVideo
    let layout: UnifiedShortVideoFavoritesView.UnifiedFavoritesLayout

    /// 平台小色点：抖音 #FE2C55 / TikTok #25F4EE（只点色，不整行铺色）。
    private var platformTint: Color {
        switch video.platformKind {
        case .douyin: return Color(red: 0.996, green: 0.173, blue: 0.333)
        case .tiktok: return Color(red: 0.145, green: 0.957, blue: 0.933)
        }
    }

    var body: some View {
        switch layout {
        case .denseList:
            denseRow
        // B（封面网格）/ C（时间线分组）的行形态待用户选定后展开；
        // 在此之前先按 A 的密集行呈现，避免 6S 上偷偷加载封面。
        case .coverGrid, .timeline:
            denseRow
        }
    }

    private var denseRow: some View {
        HStack(spacing: 12) {
            Circle()
                .fill(platformTint)
                .frame(width: 8, height: 8)

            VStack(alignment: .leading, spacing: 3) {
                Text(video.title)
                    .font(.subheadline)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text("\(video.author.isEmpty ? video.platformKind.albumName : video.author) · \(Self.durationText(video.durationMS))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 0)

            if let dateText = Self.monthDayText(video.updatedAt) {
                Text(dateText)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            Image(systemName: "play.circle.fill")
                .font(.body)
                .foregroundStyle(.tint)
        }
        .contentShape(Rectangle())
        .padding(.vertical, 1)
    }

    private static func durationText(_ milliseconds: Int) -> String {
        guard milliseconds > 0 else { return "--:--" }
        let total = milliseconds / 1000
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    private static func monthDayText(_ timestamp: Double?) -> String? {
        guard let timestamp, timestamp > 0 else { return nil }
        let date = Date(timeIntervalSince1970: timestamp)
        let cal = Calendar.current
        return String(
            format: "%02d-%02d",
            cal.component(.month, from: date),
            cal.component(.day, from: date)
        )
    }
}

/// 统一收藏页的「诊断日志」导出页（PiliPlus 式诊断包）。
///
/// 一次装包拿到全部取证，不再让用户复制粘贴半截文本：
/// 顶部固定环境快照（App 版本/build/机型/系统——播放问题里 UA 和系统版本
/// 经常是决定因素），中部播放诊断（解析来源/UA/最终状态码/分组探测），
/// 「导出诊断包」生成一个 txt 弹系统分享面板，可直接发 TG 群；「复制文本」
/// 兜底给不便发文件的场景。诊断数据只存元数据（最近 60 条），无 cookie 无正文。
struct ShortVideoDiagnosticsExportView: View {
    @Environment(\.dismiss) private var dismiss
    /// 播放链路取证行（解析来源/UA/最终状态码）+ 分组探测行。
    @State private var playback: [String] = ShortVideoPlaybackDiagnostics.snapshot
    /// 导出的 txt 写到临时目录后，交给 UIActivityViewController 分享。
    @State private var exportURL: URL?
    @State private var showingShare = false
    @State private var copied = false

    private var reportText: String {
        """
        === Kumone 播放诊断包 ===
        App: \(Self.appVersion) (build \(Self.buildNumber))
        设备: \(Self.deviceModel) / iOS \(Self.osVersion)
        导出时间: \(Self.exportStamp)
        收藏条数: 抖音 \(Self.storeCount(.douyin)) + TikTok \(Self.storeCount(.tiktok))

        === 播放诊断 ===
        \(playback.isEmpty ? "（无记录——先播一条 TikTok 5 秒再回来导出）" : playback.joined(separator: "\n"))
        """
    }

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text("环境信息")
                        .font(.caption).bold()
                    Text("App \(Self.appVersion) build \(Self.buildNumber) · \(Self.deviceModel) · iOS \(Self.osVersion)")
                        .font(.system(.caption2, design: .monospaced))
                        .textSelection(.enabled)
                    Text("收藏：抖音 \(Self.storeCount(.douyin)) 条 + TikTok \(Self.storeCount(.tiktok)) 条")
                        .font(.caption2)
                        .foregroundStyle(.secondary)

                    Divider().padding(.vertical, 4)
                    Text("播放诊断（TikTok 不缓存播不了，看这里）")
                        .font(.caption).bold()
                    if playback.isEmpty {
                        Text("还没有播放记录：回列表播一条没缓存过的 TikTok（5 秒即可），再回来导出。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(playback.indices, id: \.self) { index in
                        Text(playback[index])
                            .font(.system(.caption2, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(14)
            }
            .navigationTitle("诊断日志")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("复制文本") {
                        UIPasteboard.general.string = reportText
                        copied = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { copied = false }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("导出诊断包") { exportPackage() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .onAppear { playback = ShortVideoPlaybackDiagnostics.snapshot }
            .sheet(isPresented: $showingShare) {
                if let exportURL {
                    ActivityView(activityItems: [exportURL])
                }
            }
        }
    }

    /// 写临时 txt（文件名带 build 号，群里一眼认出版本），弹分享面板。
    private func exportPackage() {
        playback = ShortVideoPlaybackDiagnostics.snapshot
        let dir = FileManager.default.temporaryDirectory
        let fileURL = dir.appendingPathComponent("kumone-diag-\(Self.buildNumber)-\(Self.exportStamp).txt")
        do {
            try reportText.write(to: fileURL, atomically: true, encoding: .utf8)
            exportURL = fileURL
            showingShare = true
        } catch {
            UIPasteboard.general.string = reportText
            copied = true
        }
    }

    // MARK: - 环境快照

    private static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
    }

    private static var buildNumber: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
    }

    private static var deviceModel: String {
        var systemInfo = utsname()
        uname(&systemInfo)
        return withUnsafeBytes(of: &systemInfo.machine) { raw in
            String(cString: raw.baseAddress!.assumingMemoryBound(to: CChar.self))
        }
    }

    private static var osVersion: String {
        "\(UIDevice.current.systemVersion)"
    }

    private static var exportStamp: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "MMdd-HHmmss"
        return formatter.string(from: Date())
    }

    private static func storeCount(_ platform: ShortVideoPlatform) -> Int {
        ShortVideoStore.load(platform).count
    }
}

/// iOS15 兼容的分享面板包装（ShareLink 是 iOS16+，这里不用）。
struct ActivityView: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
#endif

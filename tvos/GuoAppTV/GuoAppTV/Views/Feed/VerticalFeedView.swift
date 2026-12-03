import Combine
import SwiftUI

// MARK: - 数据模型

/// 抖音式竖切换推荐流的数据层：红果真实推荐池（核心 bookmall 签名接口 home_feed），
/// 按上下切换维护「当前第几部」，接近末尾自动往后取（FeedLoader / FeedPaging 复用）。
@MainActor
final class VerticalFeedModel: ObservableObject {
    enum LoadState: Equatable {
        case loading
        case loaded
        case empty
        case failed(String)
    }

    /// 首批至少凑够的条数（与原 hero 一致）。
    static let targetCount = 11

    @Published private(set) var dramas: [Drama] = []
    @Published private(set) var index = 0
    @Published private(set) var state: LoadState = .loading

    private var hasMore = false
    private var loadingMore = false
    private var emptyBatches = 0
    private var source = ""
    private var nextCatalogPage = 2

    /// 当前这部。
    var current: Drama? {
        dramas.indices.contains(index) ? dramas[index] : nil
    }

    /// 首次加载：先显示核心存着的推荐（立刻有内容），再取一份新的接到后面。
    func load(source: String, force: Bool = false) async {
        if self.source != source {
            dramas = []
            index = 0
        }
        self.source = source
        state = dramas.isEmpty ? .loading : .loaded
        do {
            if dramas.isEmpty {
                let cached = await FeedLoader.cached(source: source)
                if !cached.isEmpty { apply(cached) }
            }
            let batch = try await FeedLoader.dramas(source: source, target: Self.targetCount, force: force)
            guard source == self.source else { return }
            if dramas.isEmpty {
                apply(batch.dramas)
            } else {
                dramas = FeedPaging.merge(existing: dramas, incoming: batch.dramas, id: \.id)
            }
            hasMore = batch.hasMore
            emptyBatches = 0
            nextCatalogPage = 2
            loadMoreIfNeeded()
        } catch is CancellationError {
            return
        } catch {
            guard source == self.source else { return }
            if dramas.isEmpty { state = .failed(UserFacingError.message(for: error)) }
        }
    }

    /// 上一部 / 下一部。返回是否真的移动了（false = 已经在顶 / 等下一批 / 到底绕回）。
    @discardableResult
    func move(_ delta: Int) -> Bool {
        guard !dramas.isEmpty else { return false }
        let next = index + delta
        if dramas.indices.contains(next) {
            index = next
            loadMoreIfNeeded()
            return true
        }
        if delta > 0 {
            // 往下到头：还有更多就先取一批（取完用户再按），取不到就绕回开头。
            if hasMore {
                loadMoreIfNeeded()
                return false
            }
            index = 0
            return true
        }
        return false
    }

    /// 把某部剧变成当前（暂未用，保留给详情返回定位）。
    func select(_ drama: Drama) {
        guard let i = dramas.firstIndex(where: { $0.id == drama.id }) else { return }
        index = i
        loadMoreIfNeeded()
    }

    private func apply(_ unique: [Drama]) {
        dramas = unique
        index = 0
        state = unique.isEmpty ? .empty : .loaded
    }

    private func loadMoreIfNeeded() {
        guard FeedPaging.shouldLoadMore(currentIndex: index, count: dramas.count, hasMore: hasMore, loading: loadingMore)
        else { return }
        loadingMore = true
        let source = source
        let page = nextCatalogPage
        Task {
            defer { loadingMore = false }
            guard let batch = try? await FeedLoader.more(source: source, page: page), source == self.source else {
                if source == self.source { hasMore = false }
                return
            }
            let merged = FeedPaging.merge(existing: dramas, incoming: batch.dramas, id: \.id)
            let progress = FeedPaging.afterBatch(hasMore: batch.hasMore, grew: merged.count > dramas.count, emptyBatches: emptyBatches)
            dramas = merged
            hasMore = progress.hasMore
            emptyBatches = progress.emptyBatches
            nextCatalogPage = page + 1
        }
    }
}

// MARK: - 播放槽

/// 全屏竖切换流的播放槽：一屏一部剧，整剧集内连播，播完换下一部。
/// 与推荐页 hero 同一套底层（PlaybackSession + PlayerController），区别只在：
/// 不设 framing（mpv 等比铺满整屏图层，与 HGTV 的 resizeAspect 一致）、不关弹幕、亮屏。
@MainActor
final class FeedPlaybackSlot: ObservableObject {
    struct Status: Equatable {
        /// 已出画面（时长已知）。
        var showsVideo = false
        var paused = false
        var episode: Int?
        var totalEpisodes = 0
        var fraction: Double?
        var error: String?
    }

    @Published private(set) var session: PlaybackSession?
    @Published private(set) var status = Status()

    /// 本剧最后一集播完：换下一部剧。
    var onReachedEnd: (() -> Void)?

    /// 正在播（或正在加载）的剧；换剧时用它认出是不是同一部。
    private(set) var dramaID: String?
    private var wantsPaused = false
    private var loadError: String?
    private var subscriptions: Set<AnyCancellable> = []

    var isPaused: Bool { wantsPaused || (session?.controller.isPaused ?? false) }

    func pause() { setPaused(true) }
    func resume() { setPaused(false) }

    /// 播这部剧：停掉旧的，取详情、按观看记录定起点，新建会话起播。
    func play(_ drama: Drama, store: Store) async {
        stop()
        dramaID = drama.id
        wantsPaused = false
        refreshStatus()
        do {
            let detail = try await CoreClient.shared.detail(drama: drama)
            guard !Task.isCancelled, dramaID == drama.id else { return }
            let latest = store.latestProgress(for: drama.id)
            guard let target = ResumeTarget.playbackStart(
                episodeNumbers: detail.episodes.map(\.number),
                latestEpisode: latest?.episode,
                position: latest?.position ?? 0,
                duration: latest?.duration ?? 0,
                releaseStatus: detail.drama.releaseStatus
            ) else {
                fail("暂无可播放的分集")
                return
            }
            let resolved = PlaybackLauncher.withEpisodeCount(
                detail.drama.id.isEmpty ? drama : detail.drama, detail.episodes.count
            )
            let controller = PlayerController()
            // 整屏都是视频画面，播放中不让屏保出现（与全屏播放页一致）。
            controller.keepsScreenAwake = true
            // 不设 framing：图层全屏，mpv 默认等比适配（等价 AVPlayerLayer 的 resizeAspect）。
            let session = PlaybackSession(
                drama: resolved,
                episodes: detail.episodes,
                startIndex: target.index,
                startPosition: target.position,
                store: store,
                controller: controller
            )
            // 与推荐页 hero 一致：推荐流里的播放不记入观看记录（「继续观看」只算全屏播放真正看过的）。
            session.saveGate = { _ in false }
            session.onReachedEnd = { [weak self] in self?.onReachedEnd?() }
            self.session = session
            bind(session)
            session.start()
            refreshStatus()
        } catch {
            guard !Task.isCancelled, dramaID == drama.id else { return }
            fail(UserFacingError.message(for: error))
        }
    }

    /// 停掉：先暂停再销毁（避免 Apple TV 上 mpv 的音频缓冲把声音多放两秒）。
    func stop() {
        subscriptions.removeAll()
        session?.controller.pause()
        session?.stop()
        session = nil
        dramaID = nil
        wantsPaused = false
        loadError = nil
        refreshStatus()
    }

    private func setPaused(_ paused: Bool) {
        wantsPaused = paused
        if let controller = session?.controller {
            controller.startsPaused = paused
            if paused {
                controller.pause()
            } else {
                controller.resume()
            }
        }
        refreshStatus()
    }

    private func fail(_ message: String) {
        loadError = message
        refreshStatus()
    }

    /// 播放器的 @Published 在 willSet 时发出，统一下一轮主队列再读状态（与 HeroSlot 一致）。
    private func bind(_ session: PlaybackSession) {
        let controller = session.controller
        controller.$progress
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] value in self?.progressed(value) }
            .store(in: &subscriptions)
        controller.$endedToken
            .dropFirst()
            .removeDuplicates()
            .filter { $0 > 0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak session] _ in session?.handleEnded() }
            .store(in: &subscriptions)
        controller.$failedToken
            .dropFirst()
            .removeDuplicates()
            .filter { $0 > 0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak session] _ in
                Task { await session?.handleFailed() }
            }
            .store(in: &subscriptions)
        controller.objectWillChange
            .merge(with: session.objectWillChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshStatus() }
            .store(in: &subscriptions)
    }

    private func progressed(_ progress: PlaybackProgress) {
        guard let session else { return }
        session.handleProgress(position: progress.position, duration: progress.duration)
    }

    private func refreshStatus() {
        var next = Status()
        if let session {
            let progress = session.controller.progress
            let hasDuration = progress.duration > 0
            next.showsVideo = hasDuration
            next.paused = isPaused
            next.episode = session.episodes.indices.contains(session.currentIndex) ? session.episodes[session.currentIndex].number : nil
            next.totalEpisodes = session.episodes.count
            next.fraction = hasDuration ? min(max(progress.position / progress.duration, 0), 1) : nil
            next.error = session.error.map { UserFacingError.message(for: $0) }
        } else {
            next.paused = wantsPaused
            next.error = loadError
        }
        guard next != status else { return }
        status = next
    }
}

// MARK: - 视图

/// 推荐页（抖音式，与 HGTV-tvos 一致）：整屏视频流，
/// 遥控器 ↓ / ↑ 在不同短剧间上下切换；一部剧播完自动切下一部；
/// OK 键进详情；播放键暂停 / 继续。数据走核心签名的红果 home_feed 推荐池。
/// （替换原 hero 左栏 + 海报行设计；hero 相关文件保留未删。）
struct VerticalFeedView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var store: Store
    @Environment(\.displayScale) private var displayScale
    @AppStorage("autoAdvance") private var autoAdvance = true
    /// 「我的」→ 进入推荐页自动播放；关掉时先停在封面，按播放键才开始。
    @AppStorage("heroAutoplay") private var heroAutoplay = true
    /// 自动播放关着时，这次进入推荐页是否已按过播放键。
    @State private var userStarted = false

    @StateObject private var model = VerticalFeedModel()
    @StateObject private var slot = FeedPlaybackSlot()

    @State private var path: [Drama] = []
    @State private var isVisible = false
    @State private var loadedSource: String?
    @State private var playTask: Task<Void, Never>?
    /// 底部信息条是否可见（换剧重置，5 秒后淡出，不遮画面）。
    @State private var infoVisible = true
    /// 上一次切换的方向（封面转场动画用）。
    @State private var lastDirectionDown = true

    var body: some View {
        NavigationStack(path: $path) {
            screen
                .navigationDestination(for: Drama.self) { drama in
                    DetailView(drama: drama)
                }
                .navigationDestination(for: ProducerRoute.self) { route in
                    ProducerView(drama: route.drama)
                }
        }
        .onAppear {
            isVisible = true
            slot.onReachedEnd = { model.move(1) }
            playCurrentIfNeeded()
        }
        .onDisappear {
            isVisible = false
            userStarted = false
            stopPlayback()
        }
        .task(id: appState.selectedSource) {
            await loadFeed(force: false)
        }
        .onChange(of: model.index) { _ in
            playCurrentIfNeeded()
        }
        // 换剧 / 换集：信息条重现 5 秒 → 淡出（task(id:) 自动重置计时）。
        .task(id: feedItemID) {
            infoVisible = true
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.4)) { infoVisible = false }
        }
        // 居中即预取后几部的详情与封面，切过去几乎即开。
        .task(id: model.current?.id) {
            guard let drama = model.current else { return }
            DetailPrefetch.shared.focused(
                drama,
                nearby: PosterPrefetchPlan.items(after: drama.id, in: model.dramas, id: \.id),
                scale: displayScale
            )
        }
        .onReceive(NotificationCenter.default.publisher(for: .tabSelectionChanged)) { note in
            guard let tabIndex = note.object as? Int else { return }
            if tabIndex == KeepAliveTabBarController.feedTabIndex {
                playCurrentIfNeeded()
            } else {
                stopPlayback()
            }
        }
        // 焦点在标签栏时 SwiftUI 收不到播放键，由标签栏容器转发（KeepAliveTabBarController）。
        .onReceive(NotificationCenter.default.publisher(for: .feedHeroTogglePlayback)) { _ in
            if isVisible { togglePlayback() }
        }
    }

    /// 换剧 / 换集都要重置的key：信息条计时与转场。
    private var feedItemID: String { "\(model.index)\0\(slot.status.episode ?? 0)" }

    // MARK: - 画面

    private var screen: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            switch model.state {
            case .loading:
                ProgressView("正在加载推荐…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .empty:
                emptyState
            case .failed(let message):
                TVFailureView(message: message) {
                    Task { await loadFeed(force: true) }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .loaded:
                if let drama = model.current {
                    feedPage(drama)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
        // 整页是一个焦点区：从标签栏按 ↓ 进入，遥控器上下切换短剧。
        .focusSection()
    }

    @ViewBuilder
    private func feedPage(_ drama: Drama) -> some View {
        ZStack {
            // 氛围底：当前剧封面放大模糊压暗（视频黑边区域的底）。
            HeroCoverImage(drama: drama, maxPointSize: 540)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .blur(radius: 60)
                .overlay(Color.black.opacity(0.45))
                .clipped()

            // 视频层：铺满整屏；出画面后才显示。
            if let controller = slot.session?.controller {
                PlayerHostView(controller: controller)
                    .id(ObjectIdentifier(controller))
                    .ignoresSafeArea()
                    .opacity(slot.status.showsVideo ? 1 : 0)
                    .animation(.easeOut(duration: 0.35), value: slot.status.showsVideo)
            }

            // 换剧瞬间：先给封面（等取详情 / 起播），到点淡出。
            if !slot.status.showsVideo, slot.status.error == nil {
                coverPlaceholder(drama)
                    .transition(coverTransition)
            }

            infoOverlay(drama)

            if slot.status.paused, slot.status.showsVideo {
                pausedChip
            }

            if let error = slot.status.error {
                errorPage(error)
            }

            // 底部极细播放进度。
            if let fraction = slot.status.fraction, slot.status.showsVideo {
                GeometryReader { geo in
                    Rectangle()
                        .fill(TVTheme.accent)
                        .frame(width: geo.size.width * fraction, height: 4)
                }
                .frame(height: 4)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                .allowsHitTesting(false)
            }
        }
        // 焦点锚点：一个不可见的大按钮，承载方向键 / OK / 播放键。
        .overlay {
            if slot.status.error == nil {
                anchor
            }
        }
        .animation(.easeInOut(duration: 0.3), value: model.index)
    }

    /// OK 看详情、↑↓ 切剧、播放键暂停 / 继续。
    private var anchor: some View {
        Button {
            if let drama = model.current { path.append(drama) }
        } label: {
            Rectangle()
                .fill(Color.clear)
                .contentShape(Rectangle())
        }
        .buttonStyle(TVPressButtonStyle())
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onMoveCommand { direction in
            handleMove(direction)
        }
        .onPlayPauseCommand {
            togglePlayback()
        }
    }

    private func handleMove(_ direction: MoveCommandDirection) {
        switch direction {
        case .down:
            lastDirectionDown = true
            model.move(1)
        case .up:
            lastDirectionDown = false
            // 在第一部再按 ↑：不消费，让焦点回到标签栏。
            if model.index > 0 { model.move(-1) }
        default:
            break
        }
    }

    /// 封面兜底：竖屏海报居中 + 轻微阴影（等比缩放，不铺满，与视频出现后的构图呼应）。
    private func coverPlaceholder(_ drama: Drama) -> some View {
        VStack(spacing: 22) {
            HeroCoverImage(drama: drama, maxPointSize: 780)
                .frame(width: 460, height: 690)
                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                .shadow(color: .black.opacity(0.6), radius: 34, y: 18)
            HStack(spacing: 14) {
                ProgressView()
                Text(slot.session == nil ? "正在准备播放…" : "正在加载第一集")
                    .font(.system(size: TVTheme.TextSize.caption))
                    .foregroundColor(TVTheme.textSecondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.opacity(0.001))
    }

    /// 抖音式左下角信息条：剧名 /meta/ 简介 + 操作提示，5 秒自动隐藏。
    private func infoOverlay(_ drama: Drama) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 16) {
                Text(drama.title)
                    .font(.system(size: TVTheme.TextSize.headline, weight: .bold))
                    .lineLimit(1)
                if let ep = slot.status.episode {
                    Text(slot.status.totalEpisodes > 0 ? "第 \(ep) 集 · 共 \(slot.status.totalEpisodes) 集" : "第 \(ep) 集")
                        .font(.system(size: TVTheme.TextSize.caption, weight: .semibold))
                        .foregroundColor(TVTheme.accent)
                }
            }
            .foregroundColor(.white)
            .shadow(color: .black.opacity(0.65), radius: 4, x: 0, y: 1)
            if !drama.description.isEmpty {
                Text(drama.description)
                    .font(.system(size: TVTheme.TextSize.caption))
                    .lineLimit(2)
                    .lineSpacing(4)
                    .foregroundColor(.white.opacity(0.9))
                    .shadow(color: .black.opacity(0.6), radius: 3, x: 0, y: 1)
            }
            Text("遥控器 ↑↓ 切换短剧 · OK 看详情 · 播放键 暂停 / 继续")
                .font(.system(size: TVTheme.TextSize.caption2))
                .foregroundColor(.white.opacity(0.62))
                .shadow(color: .black.opacity(0.5), radius: 2, x: 0, y: 1)
        }
        .padding(.horizontal, 84)
        .padding(.bottom, 64)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        .background(alignment: .bottom) {
            LinearGradient(
                colors: [.black.opacity(0), .black.opacity(0.62)],
                startPoint: .top, endPoint: .bottom
            )
            .frame(height: 420)
            .allowsHitTesting(false)
        }
        .opacity(infoVisible ? 1 : 0)
        .animation(.easeOut(duration: 0.4), value: infoVisible)
        .allowsHitTesting(false)
    }

    private var pausedChip: some View {
        VStack {
            Spacer()
            HStack(spacing: 12) {
                Image(systemName: "pause.fill")
                Text("已暂停 · 按播放键继续")
            }
            .font(.system(size: TVTheme.TextSize.caption, weight: .semibold))
            .foregroundColor(.white)
            .padding(.horizontal, 30)
            .padding(.vertical, 16)
            .background(Capsule().fill(.black.opacity(0.55)))
            .padding(.bottom, 140)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
    }

    private var emptyState: some View {
        VStack(spacing: 28) {
            TVStatusView(icon: "sparkles", title: "暂时没有可播放的短剧", message: "稍后再来看看吧", expands: false)
            TVPrimaryButton(title: "重试", icon: "arrow.clockwise") {
                Task { await loadFeed(force: true) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func errorPage(_ message: String) -> some View {
        VStack(spacing: 26) {
            TVStatusView(icon: "exclamationmark.triangle", title: "这一部播放失败", message: message, expands: false)
            HStack(spacing: 24) {
                TVPrimaryButton(title: "重试本部", icon: "arrow.clockwise") {
                    if let drama = model.current {
                        playTask?.cancel()
                        playTask = Task { await slot.play(drama, store: store) }
                    }
                }
                TVSecondaryButton(title: "切换下一部", icon: "arrow.down") {
                    model.move(1)
                }
            }
        }
        .padding(48)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.opacity(0.55).ignoresSafeArea())
    }

    /// 封面转场：顺着切换方向轻移 + 淡入。
    private var coverTransition: AnyTransition {
        let edge: Edge = lastDirectionDown ? .bottom : .top
        return .move(edge: edge).combined(with: .opacity)
    }

    // MARK: - 状态

    private var isIdle: Bool { !heroAutoplay && !userStarted }

    private func loadFeed(force: Bool) async {
        let source = appState.selectedSource
        guard force || loadedSource != source || model.dramas.isEmpty else { return }
        await model.load(source: source, force: force || loadedSource != source)
        loadedSource = source
        playCurrentIfNeeded()
    }

    /// 应该在播：页面可见 + 自动播放开着（或用户已按过播放）+ 有剧可播。
    private func playCurrentIfNeeded() {
        guard isVisible, model.state == .loaded, let drama = model.current else { return }
        guard !isIdle else { return }
        guard slot.dramaID != drama.id else { return }
        playTask?.cancel()
        playTask = Task { await slot.play(drama, store: store) }
    }

    private func stopPlayback() {
        playTask?.cancel()
        playTask = nil
        slot.stop()
    }

    private func togglePlayback() {
        if isIdle {
            userStarted = true
            playCurrentIfNeeded()
        } else if slot.isPaused {
            slot.resume()
        } else {
            slot.pause()
        }
    }
}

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
    /// 缓存上屏后，后台取新推荐的任务（不阻塞首播）。
    private var freshTask: Task<Void, Never>?

    /// 当前这部。
    var current: Drama? {
        dramas.indices.contains(index) ? dramas[index] : nil
    }

    /// 首次加载：核心存着的推荐立刻上屏开播（不等网络），新的一份后台取回接到尾部。
    /// 首批目标降到 6：少串 1~3 次「more」请求，把起播前的网络等待压到一次请求。
    func load(source: String, force: Bool = false) async {
        if self.source != source {
            dramas = []
            index = 0
        }
        self.source = source
        state = dramas.isEmpty ? .loading : .loaded
        if dramas.isEmpty {
            let cached = await FeedLoader.cached(source: source)
            guard source == self.source else { return }
            if !cached.isEmpty {
                apply(cached)
                freshTask?.cancel()
                freshTask = Task { [weak self] in await self?.fetchFresh(force: force) }
                return
            }
        }
        await fetchFresh(force: force)
    }

    /// 新推荐接到剧单尾部（不影响正在播的）。只有当本地剧单为空时它才决定首屏。
    private func fetchFresh(force: Bool) async {
        do {
            let batch = try await FeedLoader.dramas(source: source, target: 6, force: force)
            guard !Task.isCancelled, source == self.source else { return }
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
            guard !Task.isCancelled, source == self.source else { return }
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

    // MARK: 下一部剧预热（详情 + 首个分集播放计划）
    /// 提前把「下一部剧」的详情和首个分集的播放计划解析好，命中后换剧只剩 mpv 起播。
    /// 最多缓存一部；未消费的计划由这里负责 release（核心的播放计划占一个会话）。
    private var warmDramaID: String?
    private var warmDetail: DramaDetail?
    private var warmPlan: PlaybackPlan?
    /// 预热计划对应的分集号（consume 时与请求的分集精确匹配）。
    private var warmEpisodeNumber: Int?
    private var warmTask: Task<Void, Never>?

    init() {
        // 把本槽挂到 PlaybackSession 的预热查询点：任何会话（含全屏播放页）以
        // 同剧同集起播时，先吃掉这里预热好的计划（弱引用，槽释放后查询自然失效）。
        PlaybackSession.warmupLookup = { [weak self] drama, episode in
            self?.consumeWarm(drama: drama, episode: episode)
        }
    }

    var isPaused: Bool { wantsPaused || (session?.controller.isPaused ?? false) }

    func pause() { setPaused(true) }
    func resume() { setPaused(false) }

    /// 播这部剧：停掉旧的，取详情（预热过则秒回）、按观看记录定起点，新建会话起播。
    /// 播放计划优先吃预热缓存（PlaybackSession.load 内部查 warmupLookup）。
    func play(_ drama: Drama, store: Store) async {
        stop()
        dramaID = drama.id
        wantsPaused = false
        refreshStatus()
        do {
            let detail: DramaDetail
            if warmDramaID == drama.id {
                // 预热命中路径：详情已在手；若计划仍在解析中，等预热任务完成再进
                // （PlaybackSession.load 会再查一次 warmupLookup，拿到计划）。
                if let warmed = warmDetail {
                    detail = warmed
                } else {
                    await warmTask?.value
                    guard !Task.isCancelled, dramaID == drama.id else { return }
                    if let warmed = warmDetail {
                        detail = warmed
                    } else {
                        detail = try await DetailPrefetch.shared.detail(for: drama)
                    }
                }
            } else {
                // 走 DetailPrefetch 的缓存通道：同剧 3 分钟内取过（封面预取 / 详情页 /
                // 上次预热）直接复用，不重复发详情请求。
                detail = try await DetailPrefetch.shared.detail(for: drama)
            }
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
    /// 注意：不清理预热内容——预热对象是"下一部"，正在播的这部剧 stop 后
    /// 下一次 play(drama) 若正中预热目标可直接命中；进详情/切标签等场景同理。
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

    // MARK: 预热实现

    /// 预热下一部剧：详情 + 起播分集的播放计划（起播分集按观看记录算，与正式播放同一规则）。
    func warm(_ drama: Drama?, store: Store) {
        warmTask?.cancel()
        warmTask = nil
        guard let drama, drama.id != dramaID, drama.id != warmDramaID else {
            // 没有下一部 / 与当前播放相同 / 已在预热：保留现有预热内容。
            return
        }
        // 换了新的预热目标：旧的未消费计划释放掉（占核心会话）。
        discardWarm(release: true)
        warmDramaID = drama.id
        let target = drama
        warmTask = Task { [weak self] in
            do {
                // 与正式播放同一缓存通道：预热取过的详情，正式播放直接命中。
                let detail = try await DetailPrefetch.shared.detail(for: target)
                guard let self, !Task.isCancelled, self.warmDramaID == target.id else { return }
                let latest = store.latestProgress(for: target.id)
                let episodes = detail.episodes
                let resume = ResumeTarget.playbackStart(
                    episodeNumbers: episodes.map(\.number),
                    latestEpisode: latest?.episode,
                    position: latest?.position ?? 0,
                    duration: latest?.duration ?? 0,
                    releaseStatus: detail.drama.releaseStatus
                )
                guard let resume, episodes.indices.contains(resume.index) else { return }
                let plan = try await CoreClient.shared.resolve(
                    drama: target, episode: episodes[resume.index], quality: 0
                )
                guard !Task.isCancelled, self.warmDramaID == target.id else {
                    // 预热目标已被换掉：把刚建好的会话释放，不留悬空会话。
                    try? await CoreClient.shared.release(session: plan.session)
                    return
                }
                self.warmDetail = detail
                self.warmPlan = plan
                self.warmEpisodeNumber = episodes[resume.index].number
                // 跨剧媒体预热：换剧时 mpv 打开的是这个地址，先把 DNS / CDN 边缘 /
                // 本地代理的上游连接热起来（与同剧下一集的 warmUpNextMedia 同一逻辑），
                // mpv loadfile 后不再等首分片回源。
                let urlString = plan.url
                let headers = plan.local ? [:] : plan.headers
                Task.detached(priority: .utility) {
                    await PlaybackSession.warmMedia(urlString: urlString, headers: headers)
                }
            } catch is CancellationError {
            } catch {
                // 预热失败静默：正式播放时会走正常路径并给出错误提示。
            }
        }
    }

    /// PlaybackSession.load 的查询点：命中即消费（移除），调用方接管计划。
    private func consumeWarm(drama: Drama, episode: Episode) -> PlaybackPlan? {
        guard warmDramaID == drama.id, let plan = warmPlan, warmEpisodeNumber == episode.number else { return nil }
        warmPlan = nil
        warmDetail = nil
        warmDramaID = nil
        warmEpisodeNumber = nil
        return plan
    }

    private func discardWarm(release: Bool) {
        warmTask?.cancel()
        warmTask = nil
        if release, let plan = warmPlan {
            Task { try? await CoreClient.shared.release(session: plan.session) }
        }
        warmPlan = nil
        warmDetail = nil
        warmDramaID = nil
        warmEpisodeNumber = nil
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
    /// 上一次切换的方向（翻页转场动画用）。
    @State private var lastDirectionDown = true
    /// 同一部剧连着播完的「最后一集」次数：达到 2 触发自动追剧。
    @State private var consecutiveEpisodesEnded = 0
    /// 连看自动追剧针对的剧（换剧清零计数）。
    @State private var followTrackingDramaID: String?
    /// 上一次计数的集号：同剧只在集号前进时计数（避免 nil→1 起播被算作看完一集）。
    @State private var lastCountedEpisode = 0
    /// 顶部标签栏当前是否隐藏（避免重复发通知）。
    @State private var tabBarHidden = false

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
            slot.onReachedEnd = {
                lastDirectionDown = true
                model.move(1)
            }
            playCurrentIfNeeded()
            syncFeedTabBar()
        }
        .onDisappear {
            isVisible = false
            userStarted = false
            stopPlayback()
            setFeedTabBar(hidden: false)
        }
        .task(id: appState.selectedSource) {
            await loadFeed(force: false)
        }
        .onChange(of: model.index) { _ in
            playCurrentIfNeeded()
        }
        .onChange(of: model.state) { _ in
            // 缓存先上屏（state 变 loaded）即起播：不等新推荐的后台拉取。
            playCurrentIfNeeded()
        }
        // 预热时机：当前剧出画面（第一帧渲染完）后才开始预热下一部，
        // 避免与当前剧的取流抢带宽；关掉自动连播时不预热（不会自动切剧）。
        .onChange(of: slot.status.showsVideo) { showsVideo in
            if showsVideo && autoAdvance { warmNextDrama() }
            syncFeedTabBar()
        }
        // 暂停 / 出错时唤出标签栏（出错页要能看到顶部导航）。
        .onChange(of: slot.status.paused) { _ in syncFeedTabBar() }
        .onChange(of: slot.status.error) { _ in syncFeedTabBar() }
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
        // 连看自动追剧：同一部剧每播完一集计数 +1（剧集内换集、整剧播完都算），
        // 换剧清零，累计到 2 集自动加入追剧（只加入不取消）。换集 / 播完都会推进 episode。
        .onChange(of: followEpisodeKey) { _ in
            recordEpisodeEnded()
        }
    }

    /// 连看计数用的键：当前剧 ID + 当前集号。任一变化都代表「又看完了一集」。
    private var followEpisodeKey: String { "\(model.current?.id ?? "")\0\(slot.status.episode ?? 0)" }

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
            // 翻页内容层：氛围底 + 封面兜底 + 信息条。以 model.index 为身份，
            // 切换时旧页向反方向整页滑出、新页从切换方向整页滑入（HGTV 分页观感）。
            pageContent(drama)
                .id(model.index)
                .transition(pageSlideTransition)

            // 视频层：身份稳定不参与转场（不重建 metal 图层）；出画面后淡入。
            // 转场期间新 session 还没起播，视频隐藏，露出滑动中的两页封面兜底。
            if let controller = slot.session?.controller {
                PlayerHostView(controller: controller)
                    .id(ObjectIdentifier(controller))
                    .ignoresSafeArea()
                    .opacity(slot.status.showsVideo ? 1 : 0)
                    .animation(.easeOut(duration: 0.35), value: slot.status.showsVideo)
            }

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
        // 翻页转场动画：HGTV 式整页 spring 滑动，↓ 新页从下滑入旧页向上滑出。
        .animation(.spring(response: 0.35, dampingFraction: 0.9), value: model.index)
    }

    /// 单页内容（随翻页滑动）：氛围底 + 封面兜底 + 信息条。
    @ViewBuilder
    private func pageContent(_ drama: Drama) -> some View {
        ZStack {
            // 氛围底：当前剧封面放大模糊压暗（视频黑边区域的底）。
            HeroCoverImage(drama: drama, maxPointSize: 540)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .blur(radius: 60)
                .overlay(Color.black.opacity(0.45))
                .clipped()

            // 换剧瞬间：先给封面（等取详情 / 起播），到点淡出。
            if !slot.status.showsVideo, slot.status.error == nil {
                coverPlaceholder(drama)
            }

            infoOverlay(drama)
        }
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
            noteKeyActivity()
            handleMove(direction)
        }
        .onPlayPauseCommand {
            noteKeyActivity()
            togglePlayback()
        }
    }

    private func handleMove(_ direction: MoveCommandDirection) {
        switch direction {
        case .down:
            // 到底且有更多时 move(1) 返回 false（先去取下一批）——此时不做翻页动画。
            lastDirectionDown = true
            _ = model.move(1)
        case .up:
            // 在第一部再按 ↑：不消费，让焦点回到标签栏。
            guard model.index > 0 else { return }
            lastDirectionDown = false
            model.move(-1)
        default:
            break
        }
    }

    /// HGTV 式翻页转场：↓ 时新页从底部滑入、旧页向顶部滑出；↑ 反向。
    /// 旧页与新页都以 model.index 为身份，由 SwiftUI 的插入/移除转场同时播放。
    private var pageSlideTransition: AnyTransition {
        .asymmetric(
            insertion: .move(edge: lastDirectionDown ? .bottom : .top),
            removal: .move(edge: lastDirectionDown ? .top : .bottom)
        )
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
                    lastDirectionDown = true
                    model.move(1)
                }
            }
        }
        .padding(48)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.opacity(0.55).ignoresSafeArea())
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

    /// 预热下一部剧的详情与播放计划（当前剧第一帧出来后开始，切换即播）。
    private func warmNextDrama() {
        guard model.dramas.indices.contains(model.index + 1) else { return }
        slot.warm(model.dramas[model.index + 1], store: store)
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

    // MARK: - 顶部标签栏（播放时隐藏，有按键唤出）

    /// 根据播放状态同步标签栏：正在出画面、没暂停、没出错才隐藏，其余一律唤出。
    /// 只发通知，焦点交给系统（标签栏 frame 平移而非 isHidden，焦点项不消失）。
    private func syncFeedTabBar() {
        guard isVisible else {
            setFeedTabBar(hidden: false)
            return
        }
        let hide = slot.status.showsVideo && !slot.status.paused && slot.status.error == nil
        setFeedTabBar(hidden: hide)
    }

    private func setFeedTabBar(hidden: Bool) {
        guard hidden != tabBarHidden else { return }
        tabBarHidden = hidden
        NotificationCenter.default.post(name: .feedTabBarVisibility, object: hidden)
    }

    /// 任意按键：唤出标签栏（不打断播放）。方向键在 onMoveCommand、播放键在 onPlayPauseCommand 各自调用。
    private func noteKeyActivity() {
        if isVisible, tabBarHidden { setFeedTabBar(hidden: false) }
    }

    // MARK: - 连看两集自动追剧

    /// 每播完一集（剧集内换集、整剧播完都算）调用：同一部剧连着看完 2 集就自动加入追剧。
    /// 换剧清零；同剧只在集号前进时计数（nil→1 的起播不算一集）。
    /// 已在追剧列表则什么都不做（followIfNeeded 只加入不取消）。
    private func recordEpisodeEnded() {
        guard let drama = model.current else { return }
        let episode = slot.status.episode ?? 0
        if followTrackingDramaID != drama.id {
            followTrackingDramaID = drama.id
            consecutiveEpisodesEnded = 0
            lastCountedEpisode = episode
            return
        }
        guard episode > 0, episode > lastCountedEpisode else { return }
        lastCountedEpisode = episode
        consecutiveEpisodesEnded += 1
        if consecutiveEpisodesEnded >= 2 {
            consecutiveEpisodesEnded = 0
            store.followIfNeeded(drama)
        }
    }
}

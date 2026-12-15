@preconcurrency import AppKit
import Combine
import Foundation
import KongshanCore
import MediaPlayer
import SwiftUI
import UniformTypeIdentifiers

/// 封面飞行的坐标空间：主页黑胶与唱片架卡片都在 root 的这个名字下上报 frame。
enum CoverFlightSpace {
    static let name = "kongshanFlight"
    /// 有歌词时主页黑胶左移的距离。NowPlayingView 的 offset 与飞行终点预判共用，
    /// 保持一致，避免两处硬编码各自漂移。
    static let lyricsShift: CGFloat = 250
}

/// 一次封面飞行：从唱片架卡片封面飞到主页黑胶封面。坐标均在 root 坐标系。
struct CoverFlight: Equatable {
    let id = UUID()
    let from: CGRect
    let to: CGRect
    let coverURL: URL?
    /// 点选瞬间从 NSCache 取出的已解码图，飞行期间强持有。这样缓存即使因上限
    /// 驱逐了这张图，飞行也有画面——不必等到飞行途中按新档位重新解码。
    let image: NSImage?
}

/// 空山 的全部状态。刻意比空山的 AppModel 小得多：只有「听」和
/// 「选一张唱片」两件事。扫描/元数据/转码全部交给 KongshanCore。
@MainActor
final class KongshanModel: ObservableObject {
    let library: LibraryStore
    let engine: PlayerEngine

    @Published private(set) var tracks: [Track] = []
    @Published private(set) var currentTrack: Track?
    @Published private(set) var isPlaying = false
    /// 引擎里没有文件时才用得到的位置：会话恢复写入，引擎未加载时拖进度条写入。
    /// 播放 tick 不回写到这里——那会让所有观察 model 的视图以 10Hz 重算 body，
    /// 时间 / 进度 / 歌词由视图直接观察 engine 刷新（见 NowPlayingView）。
    @Published private(set) var position: TimeInterval = 0
    @Published private(set) var duration: TimeInterval = 0
    @Published private(set) var queue = PlaybackQueue(trackIDs: [])
    @Published private(set) var ambientColor: Color = KongshanTheme.glow
    @Published private(set) var isScanning = false
    /// 音量 0...1，改动时同步到引擎并持久化到 settings。
    @Published private(set) var volume: Double = 0.8
    @Published var shelfQuery = ""
    @Published var showsShelf = false
    /// 唱片架的浏览模式与进入的分组提升到 model：浮层关闭时视图会销毁，
    /// 状态留在 @State 里会丢失。当前固定按专辑展示（唱片架本义），歌曲 /
    /// 歌手视图的代码保留在 RecordShelfView 备用。
    @Published var shelfMode: ShelfBrowseMode = .albums
    @Published var shelfGroupID: String?
    /// 首次导入后唱片架要揭示的第一首 id。currentTrack 为 nil 时用它定位，
    /// 用户一旦选歌就改认 currentTrack，见 RecordShelfView.currentCardID。
    @Published var shelfRevealTrackID: String?
    @Published var statusMessage: String?
    /// 当前曲目的歌词。只解析本地同名 .lrc / 手动导入，不联网。
    @Published private(set) var activeLyrics: Lyrics?
    /// 唱片架选歌后的封面飞行；非 nil 时根视图叠一层临时封面从起点飞到黑胶。
    @Published var coverFlight: CoverFlight?
    /// 主页黑胶中心的封面在 root 坐标系里的 frame，由 VinylView 持续上报。
    /// 飞行终点在点选瞬间读取它并一次性锁定（见 selectFromShelf）；飞行途中
    /// 黑胶因歌词异步解析而移动，但飞行不跟随，否则整条轨迹会被拉偏。
    /// 只在点选时同步读取，没有视图渲染它，所以不发布：黑胶左移的 0.55s 里它
    /// 每帧都变，一旦发布会让所有观察 model 的视图每帧重算。
    var vinylCoverFrame: CGRect = .zero
    /// 设置的镜像：Settings 面板绑定这些值，改动由 setXXX 写回 library 并持久化。
    @Published private(set) var miniAlwaysOnTop: Bool = true
    @Published private(set) var appLanguage: String = "system"
    /// 曲库文件夹（已导入）。从 index 读，删除/添加后刷新。
    @Published private(set) var folders: [URL] = []
    /// 单独导入的文件（拖入单曲 / ⌘O 选文件），从 index 读。
    @Published private(set) var files: [URL] = []

    /// 音频引擎只认原生格式；FLAC/APE 等交给空山已有的转码队列。
    private let transcode: TranscodeQueue
    private let lyricsService: LyricsService
    private var lyricsTask: Task<Void, Never>?
    private var lyricsTrackID: UUID?
    /// 封面取色的后台任务，见 refreshAmbient。
    private var ambientTask: Task<Void, Never>?
    private var preparingID: UUID?
    /// 正在（或排队）转码的非原生曲目。切歌时对它调用 cancel，把没人等的
    /// 转码停掉，把 ffmpeg 让给新歌。
    private var pendingTranscode: Track?
    private var cancellables = Set<AnyCancellable>()
    /// 唱片架收起后延迟清理封面缓存的任务；重新打开唱片架时取消，见 observeShelf。
    private var coverPurgeTask: Task<Void, Never>?
    /// 扫描期间的导入先排队，扫完自动接续（否则启动重扫的窗口里拖入/⌘O
    /// 完全没反应，像坏了）。
    private var pendingImportURLs: [URL] = []
    private var statusTask: Task<Void, Never>?
    /// 设置的延迟落盘任务，见 updateSettings。
    private var settingsSaveTask: Task<Void, Never>?
    private var keyMonitor: Any?
    private var didStart = false
    /// 系统媒体层桥接（控制中心、耳机线控、键盘媒体键）。懒加载以便持有 self。
    private lazy var mediaSession = SystemMediaSession(model: self)

    /// 供 App/窗口控制器回调：展开主窗口、显示 Mini 卡片、退出。
    var onShowMainWindow: (() -> Void)?
    var onShowMiniCard: (() -> Void)?
    /// Mini 置顶开关变化时通知窗口控制器更新 NSPanel.level。
    var onMiniAlwaysOnTopChanged: ((Bool) -> Void)?
    /// 语言热切换后通知 App 重装菜单栏——AppKit 菜单标题不会自己跟着变。
    var onLanguageChanged: (() -> Void)?

    init(directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let library = LibraryStore(directory: directory)
        library.load()
        self.library = library
        self.engine = PlayerEngine()

        let transcodeRoot = directory.appendingPathComponent("transcode", isDirectory: true)
        try? FileManager.default.createDirectory(at: transcodeRoot, withIntermediateDirectories: true)
        self.transcode = TranscodeQueue(
            cacheRoot: transcodeRoot,
            ffmpeg: FFmpegLocator.find(customPath: library.settings.ffmpegPath)
        )
        let lyricsRoot = directory.appendingPathComponent("lyrics", isDirectory: true)
        try? FileManager.default.createDirectory(at: lyricsRoot, withIntermediateDirectories: true)
        self.lyricsService = LyricsService(cache: LyricsCache(directory: lyricsRoot))

        restoreSession()
        volume = library.settings.volume
        miniAlwaysOnTop = library.settings.miniAlwaysOnTop
        appLanguage = library.settings.appLanguage
        // 必须在任何视图读 L() 之前定好表，否则首帧会先显示中文再跳成英文。
        Localization.apply(AppLanguage(rawValue: library.settings.appLanguage) ?? .system)
        folders = library.index.folders
        files = library.index.files
        engine.setVolume(Float(volume))
        observeEngine()
        observeShelf()
        installKeyMonitor()
        mediaSession.activate()
    }

    deinit {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
    }

    /// App 退出时把播放位置落盘，再清掉系统媒体信息，避免控制中心残留空山的播放卡片。
    func shutdown() {
        saveSession()
        flushSettings()
        mediaSession.deactivate()
    }

    static func production() -> KongshanModel {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        return KongshanModel(directory: base.appendingPathComponent("Kongshan", isDirectory: true))
    }

    /// 首帧后再增量扫描，避免启动阻塞。
    func start() {
        guard !didStart else { return }
        didStart = true
        // 恢复的曲目也要出现在控制中心，哪怕还没开始播放。
        mediaSession.sync()
        // 会话恢复只设置了界面上的唱片，这里把引擎也预载到同一首（不自动播放）。
        Task { @MainActor [weak self] in self?.prepareRestoredTrack() }
        guard !library.index.folders.isEmpty else { return }
        Task { await rescan() }
    }

    /// 让引擎加载的曲目与唱片架高亮的唱片始终是同一张。
    /// 非原生格式且没有现成缓存时不阻塞启动，点播放时走 start() 转码。
    private func prepareRestoredTrack() {
        guard let track = currentTrack, !track.isMissing else { return }
        let url: URL?
        if AudioFormatSupport.isNative(track.url) {
            url = track.url
        } else {
            url = transcode.cachedURL(for: track)
        }
        guard let url else {
            unloadEngine()
            return
        }
        // 加载前先把会话里保存的位置取出来：load() 会把引擎进度归零，失败
        // 路径上的 unloadEngine() 还会把 position 清掉。
        let savedPosition = position
        do {
            try engine.load(url: url)
            if savedPosition > 0 { engine.seek(to: savedPosition) }
        } catch {
            unloadEngine()
        }
    }

    // MARK: - Derived

    var displayPosition: TimeInterval { engine.duration > 0 ? engine.position : position }
    var displayDuration: TimeInterval {
        engine.duration > 0 ? engine.duration : (currentTrack?.duration ?? 0)
    }
    var progress: Double {
        guard displayDuration > 0 else { return 0 }
        return min(max(displayPosition / displayDuration, 0), 1)
    }

    /// 只有解析出非空歌词才切成左右分栏；其余曲目一律保持居中现状。
    var hasLyrics: Bool {
        guard let lyrics = activeLyrics, !lyrics.lines.isEmpty else { return false }
        return lyrics.isSynced || displayDuration > 0
    }

    /// 当前句及其上下文，最多 6 行：上一句、当前句、其后四句。
    /// 无时间戳的纯文本歌词按播放比例推进。
    var lyricWindow: [(text: String, style: Int)] {
        guard let lyrics = activeLyrics, hasLyrics else { return [] }
        let lines = lyrics.lines
        let current: Int
        if lyrics.isSynced {
            current = lyrics.index(at: displayPosition).map { max(0, $0) } ?? 0
        } else {
            current = min(lines.count - 1, Int(progress * Double(lines.count)))
        }
        // 固定 6 个槽位：上一句 / 当前句 / 其后四句。
        // 当前句永远落在第 2 行，不会因切到开头几行而上下跳动；
        // 新增的两行加在下方，只做预告，当前句的屏幕位置保持不变。
        return (0..<6).map { slot in
            let index = current - 1 + slot
            let text = index >= 0 && index < lines.count ? lines[index].text : ""
            return (text: text, style: slot)
        }
    }

    /// 唱片架展示的唱片。搜索为空时全部；命中后按曲名/艺人/专辑过滤。
    var shelfTracks: [Track] {
        let query = shelfQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return tracks }
        return tracks.filter {
            $0.title.localizedCaseInsensitiveContains(query)
                || $0.artist.localizedCaseInsensitiveContains(query)
                || $0.album.localizedCaseInsensitiveContains(query)
        }
    }

    // MARK: - Import

    func promptImport() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.prompt = L("导入")
        panel.message = L("选择音乐文件或包含音乐的文件夹")
        panel.begin { [weak self] response in
            guard response == .OK else { return }
            Task { @MainActor [weak self] in
                await self?.importSelections(panel.urls)
            }
        }
    }

    /// Finder 拖入：文件夹整夹导入，单个文件只导入它自己。
    func importDropped(_ urls: [URL]) {
        Task { await importSelections(urls) }
    }

    /// 把一批选择按「文件夹 / 单曲」分流导入。先在 model 里判断文件是否已被
    /// 文件夹覆盖或已在曲库（同步、便宜），这样"已经存在"的提示不依赖扫描。
    private func importSelections(_ urls: [URL]) async {
        guard !isScanning else {
            pendingImportURLs.append(contentsOf: urls)
            return
        }
        let wasEmpty = tracks.isEmpty
        let manager = FileManager.default
        var folders: [URL] = []
        var singleFiles: [URL] = []
        for url in urls {
            var isDirectory: ObjCBool = false
            guard manager.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
            if isDirectory.boolValue {
                folders.append(url.standardizedFileURL)
            } else if AudioFormatSupport.supportedExtensions.contains(url.pathExtension.lowercased()) {
                singleFiles.append(url.standardizedFileURL)
            }
        }
        folders = Array(Set(folders))
        guard !folders.isEmpty || !singleFiles.isEmpty else { return }

        isScanning = true
        defer { isScanning = false }

        var added = 0
        var duplicates = 0
        // 先登记文件夹，再导入单曲：这样紧随其后的单曲会被识别为
        // "已被文件夹覆盖"而跳过，不会在文件管理里重复出现。
        for url in folders {
            added += (await library.addFolder(url)).added
        }
        if !singleFiles.isEmpty {
            let report = await library.addFiles(singleFiles)
            added += report.added
            duplicates += report.duplicates
        }
        refreshLibrary()

        var parts: [String] = []
        if added > 0 { parts.append(Lf("已放入 %d 首", added)) }
        if duplicates > 0 { parts.append(Lf("%d 首已存在", duplicates)) }
        say(parts.isEmpty ? L("没有发现新的音乐") : parts.joined(separator: L("，")))

        // 首次导入（曲库从空到有）自动展开唱片架，让用户亲眼看到刚放进去的
        // 唱片——否则主页几乎无变化，只有一行一闪而过的状态文字，难以确认成功。
        // 定位到第一首：借 shelfRevealTrackID 指路，不改 currentTrack（不会误标
        // 「正在播放」）；用户之后选歌即让位给唱片架的正常定位逻辑。
        if wasEmpty && added > 0 {
            shelfMode = .albums
            shelfGroupID = nil
            shelfQuery = ""
            shelfRevealTrackID = tracks.first?.id.uuidString
            withAnimation(.easeOut(duration: 0.22)) { showsShelf = true }
        }
        drainPendingImport()
    }

    func importFolders(_ urls: [URL]) async {
        await importSelections(urls)
    }

    func rescan() async {
        guard !isScanning else { return }
        isScanning = true
        defer { isScanning = false }
        let report = await library.rescan()
        refreshLibrary()
        if report.added > 0 { say(Lf("已放入 %d 首", report.added)) }
        drainPendingImport()
    }

    /// 扫描结束后接手排队中的导入。直接转给 importSelections：若此刻仍在
    /// 扫描（比如两次导入叠加），它会再排回队列，不会丢。
    private func drainPendingImport() {
        guard !pendingImportURLs.isEmpty else { return }
        let urls = pendingImportURLs
        pendingImportURLs = []
        Task { await self.importSelections(urls) }
    }

    func trackCount(in folder: URL) -> Int {
        // 热路径：设置面板每个文件夹行渲染一次。索引 URL 已在 load() 时
        // 标准化（normalizeIndexURLs），直接比 path，不再逐首标准化。
        let prefix = folder.path + "/"
        return library.index.tracks.lazy.filter {
            $0.url.path.hasPrefix(prefix)
        }.count
    }

    /// 从曲库移除一个导入文件夹。当前曲目若在其中则停止播放，播放队列里
    /// 对应的 ID 一并剔除，避免下次点「下一首」跳到已经不在曲库的歌。
    func removeFolder(_ url: URL) {
        let folder = url.standardizedFileURL
        let prefix = folder.path + "/"
        let removedIDs = Set(library.index.tracks.filter {
            $0.url.path.hasPrefix(prefix)
        }.map(\.id))

        // 移除的曲目若正在转码 / 排队，停掉并清掉准备标记——否则转码完成后
        // preparingID 还指着它，会把刚移除的歌播出来。
        if let pending = pendingTranscode, removedIDs.contains(pending.id) {
            transcode.cancel(pending)
            pendingTranscode = nil
        }
        if let prep = preparingID, removedIDs.contains(prep) {
            preparingID = nil
        }

        library.removeFolder(folder)
        refreshLibrary()

        if let current = currentTrack, removedIDs.contains(current.id) {
            unloadEngine()
            currentTrack = nil
            activeLyrics = nil
            mediaSession.sync()
        }
        if !removedIDs.isEmpty {
            let remaining = queue.trackIDs.filter { !removedIDs.contains($0) }
            // 游标留在当前曲目（若它还在），避免「下一首」跳回列表开头。
            let cursor = currentTrack.flatMap { current in
                remaining.firstIndex(of: current.id)
            } ?? 0
            queue.replace(with: remaining, startAt: cursor)
            saveSession()
        }
        say(Lf("已移除文件夹及其中的 %d 首", removedIDs.count))
    }

    /// 设置面板「文件管理」里列出的单曲：只显示没被任何导入文件夹覆盖的，
    /// 被覆盖的单曲归文件夹管理，这里不重复出现。
    var managedFiles: [URL] {
        files.filter { !library.isCoveredByFolder($0) }
    }

    /// 从单曲管理移除一个文件。当前曲目若正是它则停播，播放队列里对应的
    /// ID 一并剔除，行为与 removeFolder 一致。
    func removeFile(_ url: URL) {
        let file = url.standardizedFileURL
        let removedIDs = Set(library.index.tracks.filter {
            $0.url.path == file.path
        }.map(\.id))

        // 与 removeFolder 相同：停掉被移除曲目的转码，清掉准备标记。
        if let pending = pendingTranscode, removedIDs.contains(pending.id) {
            transcode.cancel(pending)
            pendingTranscode = nil
        }
        if let prep = preparingID, removedIDs.contains(prep) {
            preparingID = nil
        }

        library.removeFile(file)
        refreshLibrary()

        if let current = currentTrack, removedIDs.contains(current.id) {
            unloadEngine()
            currentTrack = nil
            activeLyrics = nil
            mediaSession.sync()
        }
        if !removedIDs.isEmpty {
            let remaining = queue.trackIDs.filter { !removedIDs.contains($0) }
            let cursor = currentTrack.flatMap { current in
                remaining.firstIndex(of: current.id)
            } ?? 0
            queue.replace(with: remaining, startAt: cursor)
            saveSession()
        }
        say(L("已移除单曲"))
    }

    private func refreshLibrary() {
        tracks = library.index.tracks
        // 导入（拖入 / ⌘O）与重新扫描也会改变 index.folders / files，必须
        // 同步镜像到 @Published 属性，否则设置面板看不到新导入的内容。
        folders = library.index.folders
        files = library.index.files
        guard let id = currentTrack?.id,
              let updated = tracks.first(where: { $0.id == id }) else { return }
        currentTrack = updated
    }

    // MARK: - Settings

    /// 设置只改内存，落盘延后 0.5s 并合并成一次：拖音量时每秒几十次改动不再
    /// 各写一遍盘（每次写要 JSON 编码、备份轮换、原子替换，单次 0.7~2ms）。
    /// 退出时由 flushSettings() 立即补写。
    private func updateSettings(_ change: (inout AppSettings) -> Void) {
        var settings = library.settings
        change(&settings)
        library.settings = settings
        settingsSaveTask?.cancel()
        settingsSaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard let self, !Task.isCancelled else { return }
            self.library.saveSettings()
        }
    }

    /// 把还没落盘的设置立刻写下去。
    private func flushSettings() {
        settingsSaveTask?.cancel()
        settingsSaveTask = nil
        library.saveSettings()
    }

    func setMiniAlwaysOnTop(_ value: Bool) {
        guard miniAlwaysOnTop != value else { return }
        updateSettings { $0.miniAlwaysOnTop = value }
        // 设置的 Binding setter 在 SwiftUI 视图更新期间调用，@Published 赋值要错开这一帧。
        Task { @MainActor [weak self] in
            guard let self, self.miniAlwaysOnTop != value else { return }
            self.miniAlwaysOnTop = value
            self.onMiniAlwaysOnTopChanged?(value)
        }
    }

    /// 切换界面语言，**立即生效**：`Localization.apply` 换掉 `L()` 读的表，
    /// `appLanguage` 变化让所有观察 model 的视图重算 body。
    ///
    /// 仍然写 `AppleLanguages`：系统级 UI（NSOpenPanel、alert 按钮）读它，
    /// 当前进程不会跟着变，但下次启动时能对齐。
    func setAppLanguage(_ language: String) {
        guard let choice = AppLanguage(rawValue: language),
              appLanguage != language else { return }
        updateSettings { $0.appLanguage = language }
        // Picker 的 Binding setter 在视图更新期间调用，@Published 赋值推迟到下一帧。
        Task { @MainActor [weak self] in
            guard let self, self.appLanguage != language else { return }
            Localization.apply(choice)
            self.appLanguage = language
            self.applySystemLanguage(choice)
            self.onLanguageChanged?()
        }
    }

    private func applySystemLanguage(_ choice: AppLanguage) {
        switch choice {
        case .zh: UserDefaults.standard.set(["zh-Hans"], forKey: "AppleLanguages")
        case .en: UserDefaults.standard.set(["en"], forKey: "AppleLanguages")
        case .system: UserDefaults.standard.removeObject(forKey: "AppleLanguages")
        }
    }

    // MARK: - Playback

    func play(track: Track) {
        guard !track.isMissing else { say(Lf("《%@》文件缺失", track.title)); return }
        if currentTrack?.id == track.id {
            togglePlayPause()
            return
        }
        if let index = tracks.firstIndex(where: { $0.id == track.id }) {
            var updated = queue
            updated.replace(with: tracks.map(\.id), startAt: index)
            queue = updated
        }
        start(track)
        saveSession()
    }

    /// 唱片架点选：先起播，再让封面从点中的位置飞到主页黑胶，最后收起浮层。
    /// - parameter originFrame: 被点卡片封面在 root 坐标系里的 frame，nil 时不做飞行动画。
    func selectFromShelf(_ track: Track, originFrame: CGRect? = nil) {
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !reduceMotion, let from = originFrame, from != .zero, vinylCoverFrame != .zero {
            // 飞行终点必须一次性锁定为「新歌播放后黑胶的最终位置」，不能每帧跟随
            // vinylCoverFrame：歌词异步解析完黑胶会走 0.55s 的左移/右移动画，target
            // 一动就把整条轨迹（连起飞段）拉偏，表现为「有歌词时起飞位置不对」。
            //
            // 当前 vinylCoverFrame 还是旧歌状态，且已含旧歌的歌词偏移（有歌词时
            // 黑胶左移 lyricsShift，x 更小）。主页 offset 是 -lyricsShift，方向是「左」。
            // 先把当前位置按旧歌偏移还原到无歌词基准，再按新歌状态施加左移：
            //   oldShift = 旧歌已经左移的量，newShift = 新歌需要左移的量。
            //   target.x = 当前.x + oldShift - newShift
            // 之前写成 newShift - oldShift 符号相反，导致「无→有」「有→无」两种
            // 歌词状态切换时终点错开 2×lyricsShift（有→有 / 无→无 不变，所以没暴露）。
            let oldShift: CGFloat = hasLyrics ? CoverFlightSpace.lyricsShift : 0
            let newShift: CGFloat = lyricsService.hasLyricsSync(for: track)
                ? CoverFlightSpace.lyricsShift : 0
            let target = vinylCoverFrame.offsetBy(dx: oldShift - newShift, dy: 0)
            let url = artworkURL(for: track)
            // 卡片此刻可见，其封面必已在缓存（缓存键只有 URL，与卡片加载的
            // 是同一份）。取出来交给飞行层强持有，飞行全程不再依赖缓存命中。
            let image = KongshanCover.cachedImage(for: url)
            coverFlight = CoverFlight(from: from, to: target,
                                      coverURL: url, image: image)
        } else {
            coverFlight = nil
        }
        play(track: track)
        withAnimation(.easeOut(duration: 0.22)) { showsShelf = false }
    }

    /// 飞行落位后由视图回调清除临时层。
    func finishCoverFlight(_ id: UUID) {
        guard coverFlight?.id == id else { return }
        coverFlight = nil
    }

    /// 供系统媒体命令使用：只启动播放，不切换当前曲目。
    func play() {
        if engine.isPlaying { return }
        togglePlayPause()
    }

    /// 供系统媒体命令使用：只暂停。
    func pause() {
        if engine.isPlaying { engine.pause() }
    }

    func togglePlayPause() {
        if engine.isPlaying { engine.pause(); return }
        guard let track = currentTrack else {
            if let first = tracks.first { play(track: first) }
            return
        }
        // 引擎里已经有文件才续播；否则完整加载当前这张唱片，
        // 避免界面显示 A、引擎却空着或还是上一首 B。
        if engine.hasLoadedFile { engine.play() }
        else { start(track) }
    }

    func next() {
        var updated = queue
        var attempts = 0
        while attempts < max(updated.trackIDs.count, 1) {
            guard let id = updated.next() else { break }
            attempts += 1
            guard let track = tracks.first(where: { $0.id == id }) else { continue }
            if !track.isMissing { queue = updated; start(track); saveSession(); return }
        }
    }

    func previous() {
        // 播放超过 3 秒时，上一首先回到本曲开头（播放器惯例）。
        if displayPosition > 3 {
            seek(to: 0)
            return
        }
        var updated = queue
        var attempts = 0
        while attempts < max(updated.trackIDs.count, 1) {
            guard let id = updated.previous() else { break }
            attempts += 1
            guard let track = tracks.first(where: { $0.id == id }) else { continue }
            if !track.isMissing { queue = updated; start(track); saveSession(); return }
        }
    }

    func seek(to time: TimeInterval) {
        let clamped = min(max(time, 0), displayDuration)
        if engine.duration > 0 {
            engine.seek(to: clamped)
        } else {
            position = clamped
        }
        mediaSession.sync()
    }

    func setVolume(_ value: Double) {
        let clamped = min(max(value, 0), 1)
        volume = clamped
        engine.setVolume(Float(clamped))
        updateSettings { $0.volume = clamped }
    }

    /// 一个按钮循环三态：列表循环 → 单曲循环 → 随机 → 回到列表循环（同原空山）。
    /// 旧设置里残留的 .sequential 直接落到列表循环。
    func toggleMode() {
        let order: [PlaybackMode] = [.repeatAll, .repeatOne, .shuffle]
        let next = order.firstIndex(of: queue.mode).map { order[($0 + 1) % order.count] } ?? .repeatAll
        var updated = queue
        updated.setMode(next)
        queue = updated
        saveSession()
    }

    private func start(_ track: Track) {
        preparingID = track.id
        // 上一首非原生曲目的转码已没人等：排队中的直接摘除，正在跑的被抢占
        // （后台预热立即让路），ffmpeg 马上交给新歌。
        if let pending = pendingTranscode, pending.id != track.id {
            transcode.cancel(pending)
        }
        pendingTranscode = AudioFormatSupport.isNative(track.url) ? nil : track
        currentTrack = track
        refreshAmbient(for: track)
        resolveLyrics(for: track)
        // 切歌立刻换掉控制中心的曲目信息，不等引擎加载完成。
        mediaSession.sync()

        if AudioFormatSupport.isNative(track.url) {
            prepareAndPlay(track, url: track.url)
            return
        }
        if let cached = transcode.cachedURL(for: track) {
            prepareAndPlay(track, url: cached)
            return
        }
        guard let ffmpeg = FFmpegLocator.find(customPath: library.settings.ffmpegPath) else {
            say(Lf("需要 FFmpeg 才能播放《%@》", track.title))
            return
        }
        transcode.updateFFmpeg(ffmpeg)
        unloadEngine()
        say(Lf("正在准备《%@》…", track.title))
        Task { [weak self] in
            guard let self else { return }
            do {
                let url = try await self.transcode.ensureCached(track)
                guard self.preparingID == track.id else { return }
                self.prepareAndPlay(track, url: url)
            } catch {
                // 切歌取消的旧转码静默丢弃，不弹「无法准备」。
                guard self.preparingID == track.id else { return }
                self.say(Lf("无法准备《%@》", track.title))
            }
        }
    }

    private func prepareAndPlay(_ track: Track, url: URL) {
        preparingID = nil
        do {
            try engine.load(url: url)
        } catch {
            // load 可能在停掉旧播放之前就抛出：失败时统一卸载，否则界面显示
            // 新歌、声音还是上一首，播放/暂停键操作的都是旧歌。
            unloadEngine()
            say(Lf("无法播放《%@》", track.title))
            return
        }
        engine.play()
        prewarmUpcoming(after: track)
    }

    /// 有限预热：把播放队列里接下来的几首非原生曲目排进后台转码，按收听
    /// 顺序提前准备，到这首播放时大概率已在缓存。最多 3 首，量有界；缓存
    /// 的磁盘总量由 TranscodeCache.trim 的自动上限兜底。被新点播抢占的
    /// 预热不重排，之后播到那首时这里会再次排上。
    private func prewarmUpcoming(after track: Track) {
        let ids = queue.trackIDs
        guard let index = ids.firstIndex(of: track.id) else { return }
        for id in ids.dropFirst(index + 1).prefix(3) {
            guard let next = tracks.first(where: { $0.id == id }),
                  !next.isMissing,
                  !AudioFormatSupport.isNative(next.url),
                  transcode.cachedURL(for: next) == nil else { continue }
            transcode.enqueue(next, priority: false)
        }
    }

    /// 引擎清空后界面不该再留着旧进度：model.position 一并归零。position 不再
    /// 跟随播放 tick 回写，所以卸载要显式清。
    private func unloadEngine() {
        engine.unload()
        position = 0
    }

    // MARK: - Ambient

    /// 环境光跟随封面主色。解码 + 采样在后台做，回来时核对还是不是当前曲目
    /// 再发布，旧结果不能盖到新歌上（与歌词解析同一模式）。无封面直接落
    /// 默认琥珀，不等后台。
    private func refreshAmbient(for track: Track) {
        ambientTask?.cancel()
        guard let url = library.artworkURL(for: track) else {
            ambientColor = KongshanTheme.glow
            return
        }
        let token = track.id
        ambientTask = Task { [weak self] in
            let color = await KongshanAmbient.color(for: url)
            guard !Task.isCancelled, let self, self.currentTrack?.id == token else { return }
            self.ambientColor = color
        }
    }

    func artworkURL(for track: Track) -> URL? { library.artworkURL(for: track) }

    // MARK: - Lyrics

    /// 切歌先同步清空上一首的歌词，再异步找本地 .lrc / 手动导入。
    /// 解析慢也不能让旧歌的词挂在新歌上；同曲目重复调用则保留现有歌词。
    private func resolveLyrics(for track: Track) {
        if lyricsTrackID != track.id {
            activeLyrics = nil
            lyricsTrackID = track.id
        }
        lyricsTask?.cancel()
        let id = track.id
        lyricsTask = Task { [weak self] in
            let resolved = await self?.lyricsService.resolve(for: track)
            guard let self, !Task.isCancelled else { return }
            guard self.currentTrack?.id == id else { return }
            self.activeLyrics = resolved?.lyrics
        }
    }

    // MARK: - Observations

    private func observeEngine() {
        // dropFirst：订阅时的初始值不算状态变化，免得启动时白写一次盘。
        engine.$isPlaying
            .dropFirst()
            .sink { [weak self] playing in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.isPlaying = playing
                    self.mediaSession.sync()
                    // 停下来时存一次位置：暂停后被强制结束也能从原处续播。
                    if !playing { self.saveSession() }
                }
            }
            .store(in: &cancellables)
        // 进度不再周期性推给系统媒体中心：系统会按 playbackRate 自己插值
        // elapsed time，播放/暂停/seek/切歌/时长变化时各自 sync() 一次就够。
        // （旧写法在这里订阅 engine.$position，每 0.1s 起一个 Task 跳回主线程，
        //  再用 1 秒闸门节流——播放期间平白多出每秒 10 次 Task 和 1 次跨进程 IPC。）
        engine.$duration
            .sink { [weak self] value in
                Task { @MainActor [weak self] in
                    self?.duration = value
                    self?.mediaSession.sync()
                }
            }
            .store(in: &cancellables)
        engine.onFinish = { [weak self] in
            Task { @MainActor [weak self] in self?.next() }
        }
    }

    /// 唱片架收起后把封面缓存清到只剩当前曲目那一张：滚动时填满的几十张封面回到
    /// 播放界面就没人用了，留着只是白占内存（实测稳态能再降 30MB 左右）。
    ///
    /// 延迟 1.6s 再清：唱片架淡出 0.22s、封面飞行 1.2s，期间卡片和飞行层都可能
    /// 还在取图；清早了那几张会被重新解码又塞回缓存，等于白清。期间若又打开了
    /// 唱片架就取消这次清理。
    private func observeShelf() {
        $showsShelf
            .dropFirst()
            .sink { [weak self] shown in
                guard let self else { return }
                self.coverPurgeTask?.cancel()
                guard !shown else { return }
                self.coverPurgeTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 1_600_000_000)
                    guard let self, !Task.isCancelled, !self.showsShelf else { return }
                    let keep = self.currentTrack.flatMap { self.artworkURL(for: $0) }
                    KongshanCover.purge(keeping: [keep])
                }
            }
            .store(in: &cancellables)
    }

    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            // NSEvent 不可跨 actor 传递，先拆成值类型。
            let keyCode = event.keyCode
            let characters = event.characters
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).rawValue
            let consumed = MainActor.assumeIsolated {
                self.handle(keyCode: keyCode, characters: characters, flags: flags)
            }
            return consumed ? nil : event
        }
    }

    /// 返回 true 表示快捷键已消费（不继续派发）。
    private func handle(keyCode: UInt16, characters: String?, flags: UInt) -> Bool {
        let modifiers = NSEvent.ModifierFlags(rawValue: flags)

        // ⌘K / ⌘O 是全局呼出，搜索框聚焦时也要生效（否则唱片架收不掉）。
        if modifiers.contains(.command) && characters == "k" {
            showsShelf.toggle()
            return true
        }
        if modifiers.contains(.command) && characters == "o" {
            promptImport()
            return true
        }
        // 其余按键不打扰文本输入。
        if let field = NSApp.keyWindow?.firstResponder,
           field is NSTextField || field is NSTextView { return false }
        if modifiers.contains(.command) && characters == "k" {
            showsShelf.toggle()
            return true
        }
        if modifiers.contains(.command) && characters == "o" {
            promptImport()
            return true
        }
        if keyCode == 53 { // Esc
            if showsShelf { showsShelf = false; return true }
        }
        if keyCode == 49 { // Space
            togglePlayPause()
            return true
        }
        if modifiers.contains(.command) && keyCode == 123 { previous(); return true }
        if modifiers.contains(.command) && keyCode == 124 { next(); return true }
        return false
    }

    // MARK: - Session & status

    private func restoreSession() {
        tracks = library.index.tracks
        let settings = library.settings
        var ids = settings.lastQueue.filter { id in tracks.contains { $0.id == id } }
        if let id = settings.lastTrackID,
           tracks.contains(where: { $0.id == id }), !ids.contains(id) {
            ids.insert(id, at: 0)
        }
        let mode = PlaybackMode(rawValue: settings.playbackMode) ?? .repeatAll
        let currentIndex = settings.lastTrackID.flatMap { ids.firstIndex(of: $0) } ?? 0
        queue = PlaybackQueue(trackIDs: ids, currentIndex: currentIndex, mode: mode)
        if let id = settings.lastTrackID, let track = tracks.first(where: { $0.id == id }) {
            currentTrack = track
            position = max(0, settings.lastPosition)
            refreshAmbient(for: track)
            resolveLyrics(for: track)
        }
    }

    /// 保存队列、当前曲目和播放位置。只在起播 / 切歌 / 停止 / 退出时调用，
    /// 平时的进度 tick 不写盘。
    private func saveSession() {
        updateSettings {
            $0.lastQueue = queue.trackIDs
            $0.lastTrackID = currentTrack?.id
            $0.lastPosition = max(0, displayPosition)
            $0.playbackMode = queue.mode.rawValue
        }
    }

    private func say(_ text: String) {
        statusMessage = text
        statusTask?.cancel()
        statusTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_400_000_000)
            guard !Task.isCancelled else { return }
            self?.statusMessage = nil
        }
    }
}

/// 把空山接到 macOS 系统媒体层：
/// - 往 Now Playing 中心写歌名/封面/进度，控制中心与锁屏就能显示；
/// - 从 Remote Command 中心收媒体键、耳机线控、Siri 的播放指令。
///
/// 命令回调可能不在主线程，统一切回 MainActor 再调用 model。
@MainActor
final class SystemMediaSession {
    private weak var model: KongshanModel?
    /// addTarget 返回的 token 必须保留，deactivate 时要逐个移除。
    private var targets: [(command: MPRemoteCommand, token: Any)] = []
    /// 封面没在共享缓存里时的后台加载任务，见 scheduleArtworkLoad。
    private var artworkTask: Task<Void, Never>?

    init(model: KongshanModel) { self.model = model }

    // MARK: - 系统命令注册

    func activate() {
        guard targets.isEmpty else { return }
        let center = MPRemoteCommandCenter.shared()

        let play = center.playCommand
        targets.append((play, play.addTarget { [weak self] _ in
            self?.dispatch { $0.play() }
            return .success
        }))
        let pause = center.pauseCommand
        targets.append((pause, pause.addTarget { [weak self] _ in
            self?.dispatch { $0.pause() }
            return .success
        }))
        let toggle = center.togglePlayPauseCommand
        targets.append((toggle, toggle.addTarget { [weak self] _ in
            self?.dispatch { $0.togglePlayPause() }
            return .success
        }))
        let next = center.nextTrackCommand
        targets.append((next, next.addTarget { [weak self] _ in
            self?.dispatch { $0.next() }
            return .success
        }))
        let previous = center.previousTrackCommand
        targets.append((previous, previous.addTarget { [weak self] _ in
            self?.dispatch { $0.previous() }
            return .success
        }))
        let seek = center.changePlaybackPositionCommand
        // 系统默认禁用拖动进度，必须显式开启，控制中心才接受拖动。
        seek.isEnabled = true
        targets.append((seek, seek.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let time = event.positionTime
            self?.dispatch { $0.seek(to: time) }
            return .success
        }))
    }

    func deactivate() {
        artworkTask?.cancel()
        for target in targets { target.command.removeTarget(target.token) }
        targets.removeAll()
        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = nil
        center.playbackState = .stopped
    }

    /// 命令 handler 不保证在主线程，切回 MainActor 再操作 model。
    nonisolated private func dispatch(_ action: @escaping @MainActor (KongshanModel) -> Void) {
        Task { @MainActor [weak self] in
            guard let self, let model = self.model else { return }
            action(model)
        }
    }

    // MARK: - 信息同步

    /// 切歌、播放状态、进度拖动后立刻同步。
    /// 系统按 playbackRate 自己插值进度，所以只在状态变化时推，不做周期推送。
    func sync() { pushInfo() }

    private func pushInfo() {
        guard let model, let track = model.currentTrack, !track.isMissing else {
            let center = MPNowPlayingInfoCenter.default()
            center.nowPlayingInfo = nil
            center.playbackState = .stopped
            return
        }

        var info: [String: Any] = [
            MPMediaItemPropertyTitle: track.title,
            MPMediaItemPropertyArtist: track.artist.isEmpty ? L("未知艺人") : track.artist,
            MPMediaItemPropertyAlbumTitle: track.album,
            MPMediaItemPropertyMediaType: NSNumber(value: MPMediaType.anyAudio.rawValue),
            MPMediaItemPropertyPlaybackDuration: NSNumber(value: model.displayDuration),
            MPNowPlayingInfoPropertyElapsedPlaybackTime: NSNumber(value: model.displayPosition),
            MPNowPlayingInfoPropertyPlaybackRate: NSNumber(value: model.isPlaying ? 1.0 : 0.0),
        ]
        // 封面走 KongshanCover 的共享缓存：命中就一并推；没命中先推文本信息
        // 不阻塞，后台解完再补一次（现在拿到的也是降采样图，不再存原图）。
        if let url = model.artworkURL(for: track) {
            if let artwork = KongshanCover.cachedImage(for: url) {
                info[MPMediaItemPropertyArtwork] = Self.artworkItem(artwork)
            } else {
                scheduleArtworkLoad(trackID: track.id, url: url)
            }
        }

        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = info
        center.playbackState = model.isPlaying ? .playing : .paused
    }

    /// 后台补封面：解完核对还是不是这首，切了歌就丢弃——切歌的 pushInfo 会
    /// 带上新封面，旧结果不能盖回去。
    private func scheduleArtworkLoad(trackID: UUID, url: URL) {
        artworkTask?.cancel()
        artworkTask = Task { [weak self] in
            guard let image = await KongshanCover.loadImage(for: url) else { return }
            guard let self, !Task.isCancelled else { return }
            guard self.model?.currentTrack?.id == trackID else { return }
            var center = MPNowPlayingInfoCenter.default()
            if var info = center.nowPlayingInfo {
                info[MPMediaItemPropertyArtwork] = Self.artworkItem(image)
                center.nowPlayingInfo = info
            }
        }
    }

    private static func artworkItem(_ image: NSImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }
}

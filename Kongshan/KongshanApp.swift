import AppKit
import KongshanCore
import SwiftUI

@main
struct KongshanApp: App {
    @NSApplicationDelegateAdaptor(KongshanDelegate.self) private var delegate

    var body: some Scene {
        WindowGroup(L("空山")) {
            KongshanRootView(model: delegate.model)
                .frame(width: 1080, height: 660)
        }
        .windowStyle(.hiddenTitleBar)
        .windowToolbarStyle(.unified)
        .defaultSize(width: 1080, height: 660)
        .windowResizability(.contentSize)
        .commands {
            CommandGroup(replacing: .newItem) {}
            // 播放器没有帮助文档，也没有可撤销的编辑操作，去掉这两个菜单的内容。
            CommandGroup(replacing: .help) {}
            CommandGroup(replacing: .undoRedo) {}
            CommandMenu(L("播放")) {
                Button(L("播放 / 暂停")) { delegate.model.togglePlayPause() }
                    .keyboardShortcut(" ", modifiers: [])
                Button(L("上一首")) { delegate.model.previous() }
                    .keyboardShortcut(.leftArrow, modifiers: .command)
                Button(L("下一首")) { delegate.model.next() }
                    .keyboardShortcut(.rightArrow, modifiers: .command)
                Button(L("唱片架")) { delegate.model.showsShelf = true }
                    .keyboardShortcut("k", modifiers: .command)
                Button(L("导入音乐…")) { delegate.model.promptImport() }
                    .keyboardShortcut("o", modifiers: .command)
            }
        }
        Settings {
            SettingsView(model: delegate.model)
        }
    }
}

/// 持有全局唯一的状态与 Mini 悬浮窗。主窗口关闭后 App 继续在后台播放。
@MainActor
final class KongshanDelegate: NSObject, NSApplicationDelegate {
    let model = KongshanModel.production()
    private var miniPanel: MiniCardWindowController?
    private var statusBar: StatusBarController?
    /// 记住 WindowGroup 创建的主窗口。Mini 模式只是 orderOut，窗口对象还在。
    private weak var mainWindow: NSWindow?
    /// Mini 模式标记：此时 Dock 点击不应让 SwiftUI 的 WindowGroup 复活主窗口。
    private var isMiniMode = false
    /// 当前开着的设置窗口（关掉后清空）。打开期间主窗口不接收鼠标、焦点也不放过去。
    private weak var settingsWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        model.start()
        model.onShowMainWindow = { [weak self] in self?.showMainWindow() }
        model.onShowMiniCard = { [weak self] in self?.showMiniCard() }
        model.onMiniAlwaysOnTopChanged = { [weak self] in self?.miniPanel?.setAlwaysOnTop($0) }
        // 菜单栏标题在启动时定死，语言热切换后要重装一遍。
        model.onLanguageChanged = { [weak self] in self?.configureMenus() }
        miniPanel = MiniCardWindowController(model: model) { [weak self] in
            self?.showMainWindow()
        }
        miniPanel?.setAlwaysOnTop(model.miniAlwaysOnTop)
        statusBar = StatusBarController(model: model)
        // 等首帧渲染后主动激活并把主窗口置前，避免窗口停在后台。
        DispatchQueue.main.async { [weak self] in
            self?.bringToFront()
        }
        // SwiftUI 首帧稍后才装配菜单栏，延后一拍再裁剪。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.configureMenus()
        }
        // Settings scene 的窗口标题由系统按「App 名 + 设置」拼出来（空山设置），
        // 场景声明里改不了，只能在窗口出现后覆写；同时设置打开期间要把焦点留在设置里。
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidBecomeKey(_:)),
            name: NSWindow.didBecomeKeyNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowWillClose(_:)),
            name: NSWindow.willCloseNotification,
            object: nil
        )
    }

    @objc private func windowDidBecomeKey(_ note: Notification) {
        guard let window = note.object as? NSWindow else { return }
        if normalizeSettingsTitle(window) {
            // 设置打开：主窗口和 Mini 卡片都不接收鼠标。点它们既不会误触播放/选歌，
            // 焦点也过不去，要回主页面得先把设置关掉。
            settingsWindow = window
            resolveMainWindow()?.ignoresMouseEvents = true
            miniPanel?.setMouseBlocked(true)
            return
        }
        // 主窗口在设置开着时抢到焦点（Dock、窗口菜单等路径）：立刻还给设置。
        // 它也可能是设置打开之后才被创建的，这里补一次鼠标拦截。
        if let settings = settingsWindow, settings.isVisible, window !== settings {
            resolveMainWindow()?.ignoresMouseEvents = true
            miniPanel?.setMouseBlocked(true)
            settings.makeKeyAndOrderFront(nil)
        }
    }

    @objc private func windowWillClose(_ note: Notification) {
        guard let window = note.object as? NSWindow, window === settingsWindow else { return }
        settingsWindow = nil
        resolveMainWindow()?.ignoresMouseEvents = false
        miniPanel?.setMouseBlocked(false)
    }

    /// 把设置窗口标题从系统拼的「空山设置 / Kongshan Settings」改成「设置」。
    /// 按标题特征识别（比主窗口窄、不是 NSPanel），幂等：改完再触发也仍是「设置」。
    /// 返回是否命中设置窗口，命中才需要处理焦点。
    @discardableResult
    private func normalizeSettingsTitle(_ window: NSWindow) -> Bool {
        guard !(window is NSPanel), window.frame.width < 1000 else { return false }
        let title = window.title
        guard title.contains("设置") || title.contains("Settings") || title.contains("Preferences") else { return false }
        let wanted = L("设置")
        if window.title != wanted { window.title = wanted }
        return true
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        // SwiftUI/AppKit 可能在启动后重新装配默认菜单，激活时再裁一次，防止帮助菜单复活。
        configureMenus()
    }

    /// 系统默认菜单里很多项对本地播放器没有意义（显示、帮助、查找、拼写检查等）。
    /// SwiftUI 只能按 CommandGroupPlacement 增删，整菜单删除要在 AppKit 层处理。
    ///
    /// AppKit 的系统菜单标题在启动时按 `AppleLanguages` 定死，热切换语言不会跟着变，
    /// 所以这里做**双向**改名：中文模式把英文系统标题改成中文，英文模式反过来。
    /// 空山自己的「播放」菜单同理——Scene body 不会因语言变化重新求值。
    private func configureMenus() {
        guard let mainMenu = NSApp.mainMenu else { return }

        // 整菜单删除：显示（全屏对固定尺寸窗口无意义）/ 帮助（没有帮助文档）
        let removableMenus: Set<String> = ["View", "显示", "视图", "Help", "帮助"]
        for item in mainMenu.items where removableMenus.contains(item.title) {
            mainMenu.removeItem(item)
        }

        // 编辑菜单只保留剪切/拷贝/粘贴/全选——唱片架的搜索框需要这些快捷键。
        if let edit = mainMenu.items.first(where: { $0.title == "Edit" || $0.title == "编辑" })?.submenu {
            let junk: Set<String> = [
                "Find", "查找",
                "Spelling and Grammar", "拼写与语法检查", "Spelling", "拼写",
                "Substitutions", "替换", "Auto Fill", "自动填充", "自动填充…",
                "Speech", "语音", "Start Speaking", "开始朗读", "Stop Speaking", "停止朗读",
                "Start Dictation", "开始听写", "开始听写…", "Emoji & Symbols", "表情与符号",
                "Translate", "翻译"
            ]
            for item in edit.items where junk.contains(item.title) {
                edit.removeItem(item)
            }
        }

        // (英文标题, 中文标题)。按当前语言决定往哪个方向改。
        let titlePairs: [(en: String, zh: String)] = [
            // 系统菜单
            ("File", "文件"), ("Edit", "编辑"), ("Window", "窗口"),
            ("Open…", "打开…"), ("Close", "关闭"), ("Minimize", "最小化"), ("Zoom", "缩放"),
            ("Bring All to Front", "全部置于前台"),
            ("Cut", "剪切"), ("Copy", "拷贝"), ("Paste", "粘贴"), ("Select All", "全选"),
            ("Undo", "撤销"), ("Redo", "重做"),
            ("Hide", "隐藏"), ("Hide Others", "隐藏其他"), ("Show All", "显示全部"),
            ("Quit", "退出"),
            ("About Kongshan", "关于空山"), ("Settings…", "设置…"),
            ("Minimize All", "最小化全部"), ("Close All", "关闭全部"),
            // 空山自己的播放菜单
            ("Playback", "播放"), ("Play / Pause", "播放 / 暂停"),
            ("Previous Track", "上一首"), ("Next Track", "下一首"),
            ("Record Shelf", "唱片架"), ("Import Music…", "导入音乐…")
        ]
        let toChinese = Localization.language.rendersChinese
        var renames: [String: String] = [:]
        for pair in titlePairs {
            if toChinese {
                renames[pair.en] = pair.zh
            } else {
                renames[pair.zh] = pair.en
            }
        }
        func localize(_ menu: NSMenu) {
            for item in menu.items {
                if let title = renames[item.title] { item.title = title }
                if let submenu = item.submenu { localize(submenu) }
            }
        }
        localize(mainMenu)

        // 语言热切换后设置窗口标题也要跟着走（窗口可能已经开着）。
        for window in NSApp.windows { normalizeSettingsTitle(window) }
    }

    /// 把 App 与主窗口带到前台。Mini 模式下主窗口本就隐藏，置前也无害。
    private func bringToFront() {
        NSApp.activate(ignoringOtherApps: true)
        guard let window = resolveMainWindow() else { return }
        mainWindow = window
        // 隐藏标题栏文字但让原生红黄绿按钮浮在内容上，替代原先手画的假按钮。
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        // defaultSize 只在窗口首次创建时生效；Xcode Run 复用旧窗口时会保留旧的 820 高度，
        // 而内容已固定 660，导致底部空出一大截。启动时强制把 contentSize 校正到当前设计尺寸。
        window.setContentSize(NSSize(width: 1080, height: 660))
        window.makeKeyAndOrderFront(nil)
    }

    /// SwiftUI WindowGroup 的 contentView 不是 NSHostingView<KongshanRootView>，
    /// 按视图类型查找必然落空（旧代码因此误弹「关于」面板）。按窗口特征定位。
    private func resolveMainWindow() -> NSWindow? {
        if let mainWindow, mainWindow.frame.width >= 1000 { return mainWindow }
        return NSApp.windows.first { window in
            !(window is NSPanel) && window.canBecomeKey && window.frame.width >= 1000
        }
    }

    /// 点击 Dock 图标时 AppKit 会问是否要重新打开窗口。
    /// Mini 模式下主窗口是 orderOut 隐藏的，若返回 true，SwiftUI WindowGroup 会把它再显示出来，
    /// 于是 Mini 卡片和主窗口同时存在。这里拦住并保持 Mini 卡片在前。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if isMiniMode {
            miniPanel?.show()
            return false
        }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        model.shutdown()
    }

    private func showMainWindow() {
        isMiniMode = false
        NSApp.activate(ignoringOtherApps: true)
        miniPanel?.hide()
        guard let window = resolveMainWindow() else { return }
        mainWindow = window
        window.makeKeyAndOrderFront(nil)
    }

    private func showMiniCard() {
        isMiniMode = true
        mainWindow = resolveMainWindow()  // 隐藏前先记下来
        // 设置开着时不能把它一起收掉：焦点要留在设置里，等用户关掉设置再回到 Mini。
        for window in NSApp.windows where !(window is NSPanel) && window !== settingsWindow {
            window.orderOut(nil)
        }
        miniPanel?.show()
        // 刚显示出来的 Mini 卡片同样要锁住，否则设置期间点它又能抢走焦点。
        if settingsWindow != nil { miniPanel?.setMouseBlocked(true) }
    }
}

/// 内容视图 + 唱片架浮层。主窗口隐藏时（Mini 模式）唱片架也随主窗口收起。
struct KongshanRootView: View {
    @ObservedObject var model: KongshanModel
    var body: some View {
        ZStack {
            NowPlayingView(model: model)
            if model.showsShelf {
                RecordShelfView(model: model)
                    .transition(.opacity.combined(with: .scale(scale: 0.98)))
                    .zIndex(10)
            }
            // 飞行封面盖在最上层；起点/终点 frame 都在下面这个坐标系里度量。
            if let flight = model.coverFlight {
                CoverFlightView(model: model, flight: flight)
                    // 连续选歌时强制重建：否则 @State progress 停在上一次的 1，
                    // 新飞行不播动画、直接出现在终点。
                    .id(flight.id)
                    .zIndex(20)
            }
        }
        .coordinateSpace(name: CoverFlightSpace.name)
        .animation(.easeOut(duration: 0.22), value: model.showsShelf)
        .onAppear { model.start() }
    }
}

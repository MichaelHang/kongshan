import AppKit
import KongshanCore
import SwiftUI

@main
struct KongshanApp: App {
    @NSApplicationDelegateAdaptor(KongshanDelegate.self) private var delegate

    var body: some Scene {
        WindowGroup("空山") {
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
            CommandMenu("播放") {
                Button("播放 / 暂停") { delegate.model.togglePlayPause() }
                    .keyboardShortcut(" ", modifiers: [])
                Button("上一首") { delegate.model.previous() }
                    .keyboardShortcut(.leftArrow, modifiers: .command)
                Button("下一首") { delegate.model.next() }
                    .keyboardShortcut(.rightArrow, modifiers: .command)
                Button("唱片架") { delegate.model.showsShelf = true }
                    .keyboardShortcut("k", modifiers: .command)
                Button("导入音乐…") { delegate.model.promptImport() }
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

    func applicationDidFinishLaunching(_ notification: Notification) {
        model.start()
        model.onShowMainWindow = { [weak self] in self?.showMainWindow() }
        model.onShowMiniCard = { [weak self] in self?.showMiniCard() }
        model.onMiniAlwaysOnTopChanged = { [weak self] in self?.miniPanel?.setAlwaysOnTop($0) }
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
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        // SwiftUI/AppKit 可能在启动后重新装配默认菜单，激活时再裁一次，防止帮助菜单复活。
        configureMenus()
    }

    /// 系统默认菜单里很多项对本地播放器没有意义（显示、帮助、查找、拼写检查等）。
    /// SwiftUI 只能按 CommandGroupPlacement 增删，整菜单删除要在 AppKit 层处理。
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

        // 兜底：若某些菜单项仍是英文（AppKit 默认菜单没走本地化），就地改成中文。
        let zhTitles: [String: String] = [
            "File": "文件", "Edit": "编辑", "Window": "窗口",
            "Open…": "打开…", "Close": "关闭", "Minimize": "最小化", "Zoom": "缩放",
            "Bring All to Front": "全部置于前台",
            "Cut": "剪切", "Copy": "拷贝", "Paste": "粘贴", "Select All": "全选",
            "Undo": "撤销", "Redo": "重做",
            "Hide": "隐藏", "Quit": "退出"
        ]
        func localize(_ menu: NSMenu) {
            for item in menu.items {
                if let title = zhTitles[item.title] { item.title = title }
                if let submenu = item.submenu { localize(submenu) }
            }
        }
        localize(mainMenu)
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
        for window in NSApp.windows where !(window is NSPanel) { window.orderOut(nil) }
        miniPanel?.show()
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

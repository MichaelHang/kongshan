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
    }
}

/// 持有全局唯一的状态与 Mini 悬浮窗。主窗口关闭后 App 继续在后台播放。
@MainActor
final class KongshanDelegate: NSObject, NSApplicationDelegate {
    let model = KongshanModel.production()
    private var miniPanel: MiniCardWindowController?
    /// 记住 WindowGroup 创建的主窗口。Mini 模式只是 orderOut，窗口对象还在。
    private weak var mainWindow: NSWindow?
    /// Mini 模式标记：此时 Dock 点击不应让 SwiftUI 的 WindowGroup 复活主窗口。
    private var isMiniMode = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        model.start()
        model.onShowMainWindow = { [weak self] in self?.showMainWindow() }
        model.onShowMiniCard = { [weak self] in self?.showMiniCard() }
        miniPanel = MiniCardWindowController(model: model) { [weak self] in
            self?.showMainWindow()
        }
        // 等首帧渲染后主动激活并把主窗口置前，避免窗口停在后台。
        DispatchQueue.main.async { [weak self] in
            self?.bringToFront()
        }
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
                    .zIndex(20)
            }
        }
        .coordinateSpace(name: CoverFlightSpace.name)
        .animation(.easeOut(duration: 0.22), value: model.showsShelf)
        .onAppear { model.start() }
    }
}

import AppKit
import Combine
import KongshanCore

/// macOS 顶部菜单栏常驻入口：封面 + 歌名，点击弹出操作菜单。
///
/// 刻意不隐藏 Dock：状态栏是补充入口，不接管窗口管理。
/// 所有 UI 都在 MainActor 上更新，避免后台线程碰 NSStatusItem。
@MainActor
final class StatusBarController: NSObject, NSMenuDelegate {
    private let item: NSStatusItem
    private let menu = NSMenu()
    private weak var model: KongshanModel?
    private var cancellables = Set<AnyCancellable>()
    /// 封面异步加载时用来丢弃过期结果（快速切歌时旧图不能盖回新图）。
    private var requestedTrackID: UUID?

    init(model: KongshanModel) {
        self.model = model
        self.item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        menu.delegate = self
        item.menu = menu
        configureButton()
        observe(model)
        refresh()
    }

    deinit {
        NSStatusBar.system.removeStatusItem(item)
    }

    private func configureButton() {
        guard let button = item.button else { return }
        button.imagePosition = .imageLeft
        button.font = .systemFont(ofSize: 13)
        button.lineBreakMode = .byTruncatingTail
        button.toolTip = L("空山")
    }

    private func observe(_ model: KongshanModel) {
        model.$currentTrack
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &cancellables)
        model.$isPlaying
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &cancellables)
        // 语言热切换：按钮标题/tooltip 要重取一次。菜单项在 menuNeedsUpdate 里
        // 每次重建，天然跟随，不需要额外订阅。
        model.$appLanguage
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &cancellables)
    }

    // MARK: - 按钮内容

    private func refresh() {
        guard let model else { return }
        let track = model.currentTrack
        let button = item.button

        // 歌名限宽：中文按两个单位算，英文按一个，总宽不超过 14 个单位。
        button?.title = Self.trimmedTitle(track?.title ?? L("空山"), limit: 14)
        button?.toolTip = track.map { "\($0.title)\($0.artist.isEmpty ? "" : " — \($0.artist)")" } ?? L("空山")

        guard let track, let url = model.artworkURL(for: track) else {
            requestedTrackID = nil
            button?.image = Self.placeholder
            return
        }
        let id = track.id
        requestedTrackID = id
        if let cached = KongshanCover.cachedImage(for: url) {
            button?.image = Self.squareCover(cached)
        } else {
            button?.image = Self.placeholder
            Task { @MainActor [weak self] in
                guard let self else { return }
                let image = await KongshanCover.loadImage(for: url)
                // 先等解码完成，再核对是不是还是这首歌：快速切歌时先完成的
                // 旧解码不能盖回新封面。
                guard self.requestedTrackID == id, let image else { return }
                self.item.button?.image = Self.squareCover(image)
            }
        }
    }

    private static func trimmedTitle(_ title: String, limit: Int) -> String {
        var width = 0
        var result = ""
        for character in title {
            let charWidth = character.unicodeScalars.contains { $0.value > 0x2E80 } ? 2 : 1
            if width + charWidth > limit { return result + "…" }
            result.append(character)
            width += charWidth
        }
        return result
    }

    /// 状态栏按钮高约 22pt，封面压到 16pt 正方形并切圆角，避免拉伸变形。
    private static func squareCover(_ image: NSImage) -> NSImage {
        let side: CGFloat = 16
        let result = NSImage(size: NSSize(width: side, height: side))
        result.lockFocus()
        let rect = NSRect(x: 0, y: 0, width: side, height: side)
        NSBezierPath(roundedRect: rect, xRadius: 3, yRadius: 3).addClip()
        image.draw(in: rect)
        result.unlockFocus()
        return result
    }

    private static var placeholder: NSImage = {
        guard let image = NSImage(systemSymbolName: "music.note",
                                  accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .light)) else {
            return NSImage()
        }
        image.isTemplate = true
        return image
    }()

    // MARK: - 菜单

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let model else { return }
        let hasTrack = model.currentTrack != nil

        let playItem = NSMenuItem(title: model.isPlaying ? L("暂停") : L("播放"),
                                  action: #selector(togglePlayPause), keyEquivalent: " ")
        playItem.target = self
        playItem.isEnabled = hasTrack
        menu.addItem(playItem)

        let previous = NSMenuItem(title: L("上一首"), action: #selector(previousTrack), keyEquivalent: "")
        previous.target = self
        previous.isEnabled = hasTrack
        menu.addItem(previous)
        let next = NSMenuItem(title: L("下一首"), action: #selector(nextTrack), keyEquivalent: "")
        next.target = self
        next.isEnabled = hasTrack
        menu.addItem(next)

        menu.addItem(.separator())
        let shelf = NSMenuItem(title: L("唱片架"), action: #selector(showShelf), keyEquivalent: "")
        shelf.target = self
        menu.addItem(shelf)
        let main = NSMenuItem(title: L("回到主窗口"), action: #selector(showMainWindow), keyEquivalent: "")
        main.target = self
        menu.addItem(main)
        let mini = NSMenuItem(title: L("Mini 窗口"), action: #selector(showMiniCard), keyEquivalent: "")
        mini.target = self
        menu.addItem(mini)

        menu.addItem(.separator())
        let settings = NSMenuItem(title: L("设置…"), action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self
        settings.keyEquivalentModifierMask = .command
        menu.addItem(settings)
        let quitItem = NSMenuItem(title: L("退出空山"), action: #selector(quit), keyEquivalent: "")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    @objc private func togglePlayPause() { model?.togglePlayPause() }
    @objc private func previousTrack() { model?.previous() }
    @objc private func nextTrack() { model?.next() }

    @objc private func showShelf() {
        model?.showsShelf = true
        model?.onShowMainWindow?()
    }

    @objc private func showMainWindow() { model?.onShowMainWindow?() }
    @objc private func showMiniCard() { model?.onShowMiniCard?() }

    @objc private func openSettings() {
        // 复用 SwiftUI Settings scene 注入到「空山」菜单里的设置项，
        // 不猜 selector 名（不同 macOS 版本可能是 showSettingsWindow / showPreferencesWindow）。
        guard let appMenu = NSApp.mainMenu?.items.first?.submenu,
              let item = appMenu.items.first(where: { $0.title.contains("设置") || $0.title.contains("Settings") }),
              let action = item.action else {
            _ = NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
            return
        }
        NSApp.sendAction(action, to: item.target, from: nil)
    }

    @objc private func quit() { NSApp.terminate(nil) }
}

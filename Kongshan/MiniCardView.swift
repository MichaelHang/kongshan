import AppKit
import KongshanCore
import SwiftUI

/// 悬浮小卡片 · 420×78。毛玻璃 + 封面缩略 + 曲名 + 播放键 + 模式键 + 贴底进度。
/// 这是唯一的 Mini 形态：不做音量键，也不做展开态那种多按钮。
struct MiniCardView: View {
    @ObservedObject var model: KongshanModel
    let onExpand: () -> Void
    /// 卡片隐藏时为 false：不挂进度线，也就没有视图订阅 engine 的 tick。
    var isLive = true

    var body: some View {
        ZStack {
            // 毛玻璃底
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(Color(hex: "#292421").opacity(0.72))
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
                )
                .overlay(alignment: .top) {
                    Rectangle().fill(Color.white.opacity(0.16)).frame(height: 1)
                        .padding(.horizontal, 24)
                }

            // 封面溢出的暖光：从左侧封面漫向右边，中心落在卡片内而非框外。
            RadialGradient(
                colors: [model.ambientColor.opacity(0.35), model.ambientColor.opacity(0)],
                center: UnitPoint(x: 0.1, y: 0.5), startRadius: 0, endRadius: 240
            )
            .frame(width: 420, height: 78)
            .allowsHitTesting(false)

            HStack(spacing: 12) {
                KongshanCover(url: model.currentTrack.flatMap(model.artworkURL(for:)), size: 62, cornerRadius: 12)
                    .frame(width: 62, height: 62)
                    .shadow(color: .black.opacity(0.4), radius: 10, y: 4)
                    .onTapGesture(perform: onExpand)

                VStack(alignment: .leading, spacing: 7) {
                    Text(model.currentTrack?.title ?? L("没有唱片"))
                        .font(KongshanTheme.title(16))
                        .foregroundColor(.white).lineLimit(1)
                    Text(subtitle)
                        .font(KongshanTheme.body(12))
                        .foregroundColor(Color(hex: "#A9A19B")).lineLimit(1)
                }
                .frame(width: 176, alignment: .leading)
                .allowsHitTesting(false)

                Spacer(minLength: 0)

                KongshanIconButton(icon: KIcon.symbol(modeIcon, size: 16), size: 30) {
                    model.toggleMode()
                }
                .help(modeHelp)

                KongshanIconButton(
                    icon: KIcon.symbol(model.isPlaying ? "pause.fill" : "play.fill", size: 16),
                    size: 30, tint: KongshanTheme.cream
                ) { model.togglePlayPause() }
                .help(model.isPlaying ? L("暂停") : L("播放"))
            }
            .padding(.horizontal, 14)
        }
        .frame(width: 420, height: 78)
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .onTapGesture(perform: onExpand)
        // 进度条贴在 clipShape 之后：原写法贴最底边，正好落进 20pt 圆角里被裁掉。
        // 左右各留 20pt、离底 6pt，落在圆角的直边段内；不响应点击，避免挡住展开手势。
        .overlay(alignment: .bottom) {
            if isLive { MiniProgressBar(model: model) }
        }
    }

    private var subtitle: String {
        guard let track = model.currentTrack else { return L("选一张唱片") }
        return track.artist.isEmpty ? L("未知艺人") : track.artist
    }

    /// 与主页同一个循环三态：列表循环 → 单曲循环 → 随机。
    private var modeIcon: String {
        switch model.queue.mode {
        case .sequential: return "arrow.right"
        case .repeatAll: return "repeat"
        case .repeatOne: return "repeat.1"
        case .shuffle: return "shuffle"
        }
    }

    private var modeHelp: String {
        switch model.queue.mode {
        case .sequential: return L("顺序播放")
        case .repeatAll: return L("列表循环 · 点击切单曲循环")
        case .repeatOne: return L("单曲循环 · 点击切随机播放")
        case .shuffle: return L("随机播放 · 点击切列表循环")
        }
    }
}

/// Mini 贴底进度线：引擎照常 10Hz 发，但这里只需 1Hz——整秒变化才重算 body。
/// 2pt 高的装饰线，每秒挪 1~2pt 肉眼无感；卡片其余部分本就不订阅 engine。
private struct MiniProgressBar: View {
    @ObservedObject var model: KongshanModel
    @State private var shownProgress: Double
    @State private var lastSecond: Int

    init(model: KongshanModel) {
        self.model = model
        // 同 KongshanProgress：初始值取当前真实进度，恢复会话时若 seek 早于
        // 视图创建，onReceive 收不到那次写入。
        _shownProgress = State(initialValue: model.progress)
        _lastSecond = State(initialValue: Int(model.displayPosition))
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.16))
                Capsule().fill(KongshanTheme.amberBright)
                    .frame(width: geo.size.width * shownProgress)
            }
        }
        .frame(height: 2)
        .padding(.horizontal, 20)
        .padding(.bottom, 2)
        .allowsHitTesting(false)
        .onReceive(model.engine.positionSubject) { _ in
            let second = Int(model.displayPosition)
            let next = model.progress
            if second != lastSecond || abs(next - shownProgress) > 0.05 {
                lastSecond = second
                shownProgress = next
            }
        }
    }
}

/// 承载小卡片的无边悬浮窗：非激活、可拖、始终在其他窗口之上。
@MainActor
final class MiniCardWindowController {
    static let size = NSSize(width: 420, height: 78)
    private let panel: NSPanel
    private let hosting: NSHostingView<MiniCardView>
    private let model: KongshanModel
    private let onExpand: () -> Void

    init(model: KongshanModel, onExpand: @escaping () -> Void) {
        self.model = model
        self.onExpand = onExpand
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: Self.size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        self.panel = panel
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.level = .floating

        // 初始是隐藏状态：不挂进度线，卡片在后台不跟着 engine tick 刷新。
        let hosting = NSHostingView(
            rootView: MiniCardView(model: model, onExpand: onExpand, isLive: false))
        self.hosting = hosting
        hosting.frame = NSRect(origin: .zero, size: Self.size)
        hosting.autoresizingMask = [.width, .height]
        panel.contentView = hosting
    }

    func show() {
        // 显示时才挂上进度线。
        hosting.rootView = MiniCardView(model: model, onExpand: onExpand, isLive: true)
        if !panel.isVisible {
            if let frame = NSScreen.main?.visibleFrame {
                panel.setFrameOrigin(NSPoint(
                    x: frame.maxX - Self.size.width - 20,
                    y: frame.maxY - Self.size.height - 20
                ))
            }
            panel.orderFront(nil)
        } else {
            panel.orderFront(nil)
        }
    }

    /// 设置里可关掉置顶：关掉后 Mini 卡片退到普通窗口层级，会被其他 App 盖住。
    func setAlwaysOnTop(_ value: Bool) {
        panel.level = value ? .floating : .normal
    }

    /// 设置窗口打开期间锁住 Mini 卡片：不接收鼠标（点击穿过到下面的窗口），
    /// 焦点留在设置里，也不会误触播放/展开。
    func setMouseBlocked(_ blocked: Bool) {
        panel.ignoresMouseEvents = blocked
    }

    func hide() {
        panel.orderOut(nil)
        // 隐藏后摘掉进度线，卡片不再跟着 tick 刷新。
        hosting.rootView = MiniCardView(model: model, onExpand: onExpand, isLive: false)
    }
    var isVisible: Bool { panel.isVisible }
}

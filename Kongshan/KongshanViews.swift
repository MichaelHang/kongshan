import AppKit
import SwiftUI

/// 从 KongshanCore 缓存目录读封面，后台按需降采样并缓存，失败时留一块柔和的暗色底。
///
/// 与原空山的 ArtworkImage 同一套策略：一张封面只解码一次（全 App 共享 NSCache），
/// 目标像素按显示尺寸的 2× 计算（Retina），而不是一律按最大尺寸解码。
/// 少了这三层，上千张封面的唱片架会在打开的瞬间打满磁盘 I/O 和线程池。
struct KongshanCover: View {
    /// 按「封面 URL + 像素档位」索引；一张封面在不同尺寸下各缓存一份。
    /// 1547 首曲目全有封面，不限上限会一路涨到数百 MB（实测 877MB）。
    /// 双保险：张数上限 320 + 总字节上限 160MB，超出由 NSCache 按 LRU 自动驱逐。
    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 320
        cache.totalCostLimit = 160 * 1024 * 1024
        return cache
    }()

    let url: URL?
    /// 最大显示边长（pt）。解码目标 = max(size, 24) × 2。
    var size: CGFloat = 48
    var cornerRadius: CGFloat = 6

    @State private var image: NSImage?

    /// 同步取已解码的缓存图。飞行层用它复用卡片刚加载的那张，避免飞行途中才
    /// 按新尺寸异步解码——那正是「第一次点没图、第二次点才有」的原因。
    static func cachedImage(for url: URL?, displayedSize: CGFloat) -> NSImage? {
        guard let url else { return nil }
        let key = "\(url.absoluteString)#\(Int(max(displayedSize, 24) * 2))" as NSString
        return cache.object(forKey: key)
    }

    /// 与视图共用同一份 NSCache：状态栏等 AppKit 组件也走这里取图，
    /// 避免同一张封面在菜单里重复解码一次。
    static func loadImage(for url: URL?, displayedSize: CGFloat) async -> NSImage? {
        guard let url else { return nil }
        let pixelSize = max(displayedSize, 24) * 2
        let key = "\(url.absoluteString)#\(Int(pixelSize))" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        let decoded: NSImage? = await Task.detached(priority: .userInitiated) { () -> NSImage? in
            Self.downsample(url: url, maxPixelSize: pixelSize) ?? NSImage(contentsOf: url)
        }.value
        guard let decoded else { return nil }
        // 传 cost 才能让 totalCostLimit 生效；按 RGBA 像素字节记账。
        let cost = Int(pixelSize * pixelSize) * 4
        cache.setObject(decoded, forKey: key, cost: cost)
        return decoded
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(LinearGradient(
                    colors: [KongshanTheme.surface, KongshanTheme.track],
                    startPoint: .topLeading, endPoint: .bottomTrailing))
            if let image {
                // scaledToFill 单独放在 ZStack 里、外层又有 aspectRatio 时，嵌套容器
                // 会把它的理想尺寸当成 NSImage 的原始长宽比（竖封面被拉成 196×257）。
                // 给图片本身 frame + clipped，强制按正方形裁切后再交给外层。
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipped()
            } else {
                Image(systemName: "music.note")
                    .font(.system(size: 22, weight: .light))
                    .foregroundColor(.white.opacity(0.25))
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .task(id: url) { await load() }
    }

    private func load() async {
        image = await Self.loadImage(for: url, displayedSize: size)
    }

    /// CGImageSource 直接解到目标尺寸，不先载入全尺寸图再缩放。
    private nonisolated static func downsample(url: URL, maxPixelSize: CGFloat) -> NSImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { return nil }
        return NSImage(cgImage: thumb, size: NSSize(width: thumb.width, height: thumb.height))
    }
}

/// 上报黑胶中心封面在 root 坐标系里的 frame，供飞行落点使用。
private struct VinylFrameKey: PreferenceKey {
    static var defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next != .zero { value = next }
    }
}

/// 中心一张缓缓旋转的黑胶唱片：外圈纹路用同心描边，封面随当前曲目变化。
struct VinylView: View {
    @ObservedObject var model: KongshanModel
    @State private var angle: Double = 0

    var body: some View {
        ZStack {
            // 唱片本体
            Circle()
                .fill(LinearGradient(
                    colors: [Color(hex: "#292929"), Color(hex: "#0A0A0A")],
                    startPoint: .topLeading, endPoint: .bottomTrailing))
                .shadow(color: .black.opacity(0.6), radius: 50, y: 30)

            // 纹路随唱片一起转
            ZStack {
                ForEach([154.0, 134.0, 110.0], id: \.self) { radius in
                    Circle()
                        .stroke(Color.white.opacity(radius == 154 ? 0.07 : 0.05), lineWidth: 1)
                        .frame(width: radius * 2, height: radius * 2)
                }
            }
            .rotationEffect(.degrees(angle))

            // 封面不转（唱针下的唱片转，封面是静止的视觉锚）
            KongshanCover(url: model.currentTrack.flatMap(model.artworkURL(for:)), size: 196, cornerRadius: 6)
                .frame(width: 196, height: 196)
                .shadow(color: .black.opacity(0.35), radius: 12, y: 6)
                // 飞行途中先藏起终点封面：否则新曲封面会在飞行还没落位时就出现，
                // 等于提前剧透，飞行也失去意义。落位销毁飞行层后自然接管。
                .opacity(model.coverFlight == nil ? 1 : 0)
                // 上报封面在 root 坐标系里的位置，作为唱片架飞行的落点。
                .background(GeometryReader { geo in
                    Color.clear.preference(key: VinylFrameKey.self,
                                           value: geo.frame(in: .named(CoverFlightSpace.name)))
                })
                .onPreferenceChange(VinylFrameKey.self) { model.vinylCoverFrame = $0 }

            Circle()
                .fill(KongshanTheme.background)
                .frame(width: 14, height: 14)
                .overlay(Circle().stroke(Color.white.opacity(0.3), lineWidth: 1))
        }
        .frame(width: 340, height: 340)
        .onAppear {
            guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
            withAnimation(.linear(duration: 18).repeatForever(autoreverses: false)) {
                angle = 360
            }
        }
    }
}

/// 一条细进度：轨道 + 已播放 + 圆点滑块，可点击/拖动跳转。
struct KongshanProgress: View {
    @ObservedObject var model: KongshanModel
    var width: CGFloat = 600
    var body: some View {
        GeometryReader { geo in
            let progress = model.progress
            ZStack(alignment: .leading) {
                Capsule().fill(KongshanTheme.track).frame(height: 3)
                Capsule().fill(KongshanTheme.amber).frame(width: geo.size.width * progress, height: 3)
                Circle()
                    .fill(KongshanTheme.amberBright)
                    .frame(width: 11, height: 11)
                    .shadow(color: KongshanTheme.amber.opacity(0.5), radius: 8)
                    .offset(x: geo.size.width * progress - 5.5)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                let ratio = min(max(value.location.x / geo.size.width, 0), 1)
                model.seek(to: ratio * model.displayDuration)
            })
        }
        .frame(width: width, height: 16)
    }
}

/// 图标渲染统一入口。用 NSImage 的 SymbolConfiguration 固定 pointSize，
/// 避免不同 SF Symbol 在相同 font size 下视觉大小不一（上一版 13 vs 22 就乱在这）。
enum KIcon {
    static func symbol(_ name: String, size: CGFloat, weight: NSFont.Weight = .regular) -> Image {
        let config = NSImage.SymbolConfiguration(pointSize: size, weight: weight)
        guard let ns = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(config) else { return Image(systemName: name) }
        return Image(nsImage: ns).renderingMode(.template)
    }
}

/// 统一的播放区图标按钮：frame 尺寸 = 视觉尺寸，hover 浮现底色，active 用琥珀。
/// 对标原空山的 PlayerIconButton，改掉上一版 20/26/64 三种尺寸的杂乱感。
struct KongshanIconButton: View {
    let icon: Image
    let size: CGFloat
    var isActive = false
    var tint: Color = .white
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            icon
                .foregroundColor(
                    isActive ? KongshanTheme.amber : (hovering ? tint : tint.opacity(0.82)))
                .frame(width: size, height: size)
                .background {
                    if isActive {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(KongshanTheme.amber.opacity(0.15))
                    } else if hovering {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(KongshanTheme.surface)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

/// 播放控制。布局照搬原空山 PlayerBarView：主控三键 34/38/34 一排，
/// 音量 / 模式一排 30，全部走同一组件，间距对齐（16 / 10）。
struct KongshanTransport: View {
    @ObservedObject var model: KongshanModel
    var body: some View {
        HStack(spacing: 20) {
            KongshanIconButton(icon: KIcon.symbol("backward.end", size: 20), size: 34) {
                model.previous()
            }
            .help("上一首（⌘←）")
            KongshanIconButton(
                icon: KIcon.symbol(model.isPlaying ? "pause.fill" : "play.fill", size: 22),
                size: 38, tint: KongshanTheme.cream
            ) { model.togglePlayPause() }
            .help(model.isPlaying ? "暂停（空格）" : "播放（空格）")
            KongshanIconButton(icon: KIcon.symbol("forward.end", size: 20), size: 34) {
                model.next()
            }
            .help("下一首（⌘→）")
            // 一个按钮循环三态，图标随模式变化（同原空山）。
            KongshanIconButton(icon: KIcon.symbol(modeIcon, size: 16), size: 30) {
                model.toggleMode()
            }
            .help(modeHelp)
            KongshanVolumeButton(model: model)
        }
        .frame(width: 330, height: 44)
    }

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
        case .sequential: return "顺序播放"
        case .repeatAll: return "列表循环 · 点击切单曲循环"
        case .repeatOne: return "单曲循环 · 点击切随机播放"
        case .shuffle: return "随机播放 · 点击切列表循环"
        }
    }
}

/// 音量按钮：speaker 图标点击弹出竖滑块 + 静音 + 百分比，复刻原空山 VolumeButton。
private struct KongshanVolumeButton: View {
    @ObservedObject var model: KongshanModel
    @State private var presented = false
    @State private var hovering = false
    @State private var lastVolume = 0.8

    private var isMuted: Bool { model.volume <= 0.0001 }
    private var iconName: String {
        isMuted ? "speaker.slash" : (model.volume < 0.34 ? "speaker.wave.1" : "speaker.wave.2")
    }

    var body: some View {
        Button { presented.toggle() } label: {
            KIcon.symbol(iconName, size: 18)
                .foregroundColor((hovering || presented) ? .white : .white.opacity(0.82))
                .frame(width: 30, height: 30)
                .background {
                    if hovering || presented {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(KongshanTheme.surface)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(isMuted ? "取消静音" : "音量")
        .popover(isPresented: $presented, arrowEdge: .bottom) {
            VStack(spacing: 10) {
                KVerticalVolume(value: Binding(get: { model.volume }, set: { model.setVolume($0) }))
                    .frame(width: 18, height: 108)
                Button {
                    if isMuted { model.setVolume(lastVolume > 0.0001 ? lastVolume : 0.8) }
                    else { lastVolume = model.volume; model.setVolume(0) }
                } label: {
                    KIcon.symbol(isMuted ? "speaker.slash" : "speaker.wave.2", size: 14)
                        .foregroundColor(.white.opacity(0.82))
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(isMuted ? "取消静音" : "静音")
                Text("\(Int((model.volume * 100).rounded()))%")
                    .font(KongshanTheme.body(11))
                    .monospacedDigit()
                    .foregroundColor(KongshanTheme.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
    }
}

private struct KVerticalVolume: View {
    @Binding var value: Double
    var body: some View {
        GeometryReader { geo in
            let height = max(geo.size.height, 1)
            let progress = min(max(value, 0), 1)
            ZStack(alignment: .bottom) {
                Capsule().fill(KongshanTheme.track).frame(width: 4, height: height)
                Capsule().fill(KongshanTheme.cream.opacity(0.7))
                    .frame(width: 4, height: height * progress)
                Circle().fill(Color.white).frame(width: 10, height: 10)
                    .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
                    .offset(y: -(height - 10) * progress)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { gesture in
                value = min(max(Double(1 - gesture.location.y / height), 0), 1)
            })
        }
    }
}

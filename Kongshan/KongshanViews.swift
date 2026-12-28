import AppKit
import CryptoKit
import KongshanCore
import SwiftUI

/// 从 KongshanCore 缓存目录读封面，后台按需降采样并缓存，失败时留一块柔和的暗色底。
///
/// 一张封面全 App 只解码一次、只存一份：固定解到 300px、无 alpha（约 264KB）。
/// 小图位置（状态栏 16pt / Mini 卡 62pt）只显示当前曲目，与黑胶（196pt）共用
/// 同一张缓存图；唱片架 156/190pt 与飞行层也一样。
/// 少了这层共享 + 上限，上千张封面的唱片架会在打开的瞬间打满磁盘 I/O 和线程池，
/// 内存一路涨到数百 MB（实测 877MB）。
struct KongshanCover: View {
    /// 张数上限 120 + 总字节上限 48MB，超出由 NSCache 按 LRU 自动驱逐。
    /// 缓存键是封面**内容的指纹**而不是文件 URL：封面按 track.id 落盘，同一张
    /// 专辑的十几首歌就是十几个文件、十几个 URL，内容却逐字节相同。按 URL 建键
    /// 会让同一张图解码十几次、存十几份——实测 1598 个封面文件只有 311 张不同
    /// 的图，单张最多重复 56 次。上限被重复图占满，滚动唱片架时反复解码几 MB 的
    /// 大 JPEG，内存峰值冲到 327MB。改用内容指纹后同一张图全 App 只存一份。
    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 120
        cache.totalCostLimit = 48 * 1024 * 1024
        return cache
    }()

    /// 全 App 统一的解码目标像素。黑胶显示需要 392px，300px 是 1.3 倍放大，
    /// Retina 上基本无感；换来单张 264KB，120 张不同封面约 32MB。
    private static let maxPixelSize: CGFloat = 300

    /// 指纹采样字节数：文件头尾各取这么多，足够区分不同封面，又不必读整个文件
    /// （covers 目录里单张最大 6MB，整读会让滚动唱片架的磁盘 I/O 明显变差）。
    private static let fingerprintBytes = 4096

    /// URL → 内容指纹。`cachedImage(for:)` 是同步接口（飞行起点、状态栏、系统
    /// 媒体中心都要立刻拿图），不能在里面读文件算指纹，所以指纹由 `loadImage`
    /// 的后台任务算好后存进来，同步查询只查这张表、不碰磁盘。
    ///
    /// 用字典 + 锁而不是 NSCache：条目只有路径和哈希两段字符串，几千条也才几百
    /// KB，但 NSCache 会在内存压力下任意驱逐，一旦把当前曲目的映射挤掉，同步取图
    /// 就误判成「没缓存」——飞行封面会退回「第一次点没图、第二次点才有」。
    private final class URLKeyMap {
        private let lock = NSLock()
        private var storage: [String: NSString] = [:]

        func key(for url: URL) -> NSString? {
            lock.lock(); defer { lock.unlock() }
            return storage[url.absoluteString]
        }

        func set(_ key: NSString, for url: URL) {
            lock.lock(); defer { lock.unlock() }
            // 曲库再大也不会超过这个量级；真到了就整体清一次，比 LRU 简单可靠。
            if storage.count >= 8192 { storage.removeAll(keepingCapacity: true) }
            storage[url.absoluteString] = key
        }

        /// 目前已知的所有指纹（去重）。清缓存时按它逐个删——NSCache 只能按 key
        /// 单删，没有遍历接口。
        func allKeys() -> [String] {
            lock.lock(); defer { lock.unlock() }
            return Array(Set(storage.values.map { $0 as String }))
        }
    }

    private static let urlKeys = URLKeyMap()

    /// 清掉缓存里除 keep 之外的所有封面。唱片架关闭后调用：滚动时填满的封面回到
    /// 播放界面就没人用了，只留当前曲目那一张（黑胶 / Mini / 状态栏 / 系统媒体
    /// 中心都只显示当前曲目）。
    ///
    /// 只删图、不清 urlKeys 映射：留着指纹，下次开唱片架时快路径不用再读磁盘算
    /// 哈希，只是缓存未命中要重新解码一次。
    static func purge(keeping keep: [URL?]) {
        let kept = Set(keep.compactMap { $0 }.compactMap { urlKeys.key(for: $0) as String? })
        for key in urlKeys.allKeys() where !kept.contains(key) {
            cache.removeObject(forKey: key as NSString)
        }
    }

    /// 同步取已解码的缓存图。飞行层用它复用卡片刚加载的那张，避免飞行途中才
    /// 异步解码——那正是「第一次点没图、第二次点才有」的原因。卡片加载时已经把
    /// 这个 URL 的指纹存进 urlKeys，所以这里查得到、且必然是同一份图。
    static func cachedImage(for url: URL?) -> NSImage? {
        guard let url, let key = urlKeys.key(for: url) else { return nil }
        return cache.object(forKey: key)
    }

    /// 内容指纹：文件大小 + 头尾各 4KB 的 SHA256。
    /// 同一张专辑的不同曲目落盘成不同文件但内容相同，指纹必然一致；两张不同的
    /// 封面恰好大小相同且头尾 4KB 都一样，现实中不会发生。
    /// 读不到文件（或空文件）时返回 nil，调用方退回按 URL 建键，不会误命中。
    private nonisolated static func fingerprint(for url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd(), size > 0 else { return nil }
        var hasher = SHA256()
        hasher.update(data: Data("\(size)".utf8))
        try? handle.seek(toOffset: 0)
        if let head = try? handle.read(upToCount: fingerprintBytes) { hasher.update(data: head) }
        if size > UInt64(fingerprintBytes) {
            try? handle.seek(toOffset: size - UInt64(fingerprintBytes))
            if let tail = try? handle.read(upToCount: fingerprintBytes) { hasher.update(data: tail) }
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return "c:\(size):\(digest)"
    }

    /// 与视图共用同一份 NSCache：状态栏、Mini 卡、系统媒体中心都走这里取图，
    /// 一张封面在任何地方都只有一份解码结果。
    static func loadImage(for url: URL?) async -> NSImage? {
        guard let url else { return nil }
        // 快路径：指纹已知就直接查缓存，不进后台任务、不碰磁盘。
        if let key = urlKeys.key(for: url), let cached = cache.object(forKey: key) { return cached }
        // 传 cost 才能让 totalCostLimit 生效：downsample 产物无 alpha（3 字节/像素），
        // 兜底原图按实际像素 × 4 记账，特大图会很快被 LRU 挤掉。
        // cost 为 0 表示命中了别的 URL 已经解好的同内容图，不用再存。
        let decoded: (image: NSImage, key: NSString, cost: Int)? =
            await Task.detached(priority: .userInitiated) { () -> (NSImage, NSString, Int)? in
                let key = (Self.fingerprint(for: url) ?? "u:\(url.absoluteString)") as NSString
                // 指纹算完再查一次：同一张图可能已被别的 URL 解过，直接复用那一份。
                if let cached = Self.cache.object(forKey: key) { return (cached, key, 0) }
                if let image = Self.downsample(url: url) {
                    return (image, key, Int(image.size.width) * Int(image.size.height) * 3)
                }
                guard let image = NSImage(contentsOf: url) else { return nil }
                let rep = image.representations.first
                let width = rep?.pixelsWide ?? max(Int(image.size.width), 1)
                let height = rep?.pixelsHigh ?? max(Int(image.size.height), 1)
                return (image, key, width * height * 4)
            }.value
        guard let decoded else { return nil }
        urlKeys.set(decoded.key, for: url)
        if decoded.cost > 0 { cache.setObject(decoded.image, forKey: decoded.key, cost: decoded.cost) }
        return decoded.image
    }

    let url: URL?
    /// 显示边长（pt），只管布局；解码尺寸固定，不进缓存键。
    var size: CGFloat = 48
    var cornerRadius: CGFloat = 6

    @State private var image: NSImage?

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
        image = await Self.loadImage(for: url)
    }

    /// CGImageSource 直接解到统一目标尺寸，不先载入全尺寸图再缩放。解完重画
    /// 进无 alpha 的 RGB 位图：封面用不到透明通道，每像素 4 字节 → 3 字节。
    /// 缓冲由 context 持有，makeImage 拷出独立的图，context 随即释放。
    /// ShouldCache=false：不让 ImageIO 再留一份解码结果——留存由上面那个
    /// 有界 NSCache 负责，ImageIO 自己的缓存不设限，扫一遍千张封面的唱片架
    /// 就能顶到它约 128MB 的内部上限（实测 122MB dirty）。
    private nonisolated static func downsample(url: URL) -> NSImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCache: false,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              thumb.width > 0, thumb.height > 0,
              let context = CGContext(
                data: nil, width: thumb.width, height: thumb.height,
                bitsPerComponent: 8, bytesPerRow: thumb.width * 3,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return nil }
        context.draw(thumb, in: CGRect(x: 0, y: 0, width: thumb.width, height: thumb.height))
        guard let rgb = context.makeImage() else { return nil }
        return NSImage(cgImage: rgb, size: NSSize(width: rgb.width, height: rgb.height))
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

/// 中心一张黑胶唱片：外圈纹路用同心描边，封面随当前曲目变化。
struct VinylView: View {
    @ObservedObject var model: KongshanModel

    var body: some View {
        ZStack {
            // 唱片本体
            Circle()
                .fill(LinearGradient(
                    colors: [Color(hex: "#292929"), Color(hex: "#0A0A0A")],
                    startPoint: .topLeading, endPoint: .bottomTrailing))
                .shadow(color: .black.opacity(0.6), radius: 50, y: 30)

            // 纹路只静态渲染：同心圆转到任何角度都看不出变化，加旋转动画
            // 只会让界面每帧重渲染。
            ZStack {
                ForEach([154.0, 134.0, 110.0], id: \.self) { radius in
                    Circle()
                        .stroke(Color.white.opacity(radius == 154 ? 0.07 : 0.05), lineWidth: 1)
                        .frame(width: radius * 2, height: radius * 2)
                }
            }

            // 封面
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
    }
}

/// 一条细进度：轨道 + 已播放 + 圆点滑块，可点击/拖动跳转。
struct KongshanProgress: View {
    @ObservedObject var model: KongshanModel
    var width: CGFloat
    /// 1Hz 节流后的进度值：body 直接读它。之前只在 onReceive 里写闸门 @State、
    /// body 却读 model.progress 计算属性，闸门变化没有可靠地反映到画面。
    @State private var shownProgress: Double
    @State private var lastSecond: Int
    /// 拖动时走本地比例，保证 100% 跟手；松手即落到 seek 后的真实进度。
    @State private var dragRatio: CGFloat?

    init(model: KongshanModel, width: CGFloat = 600) {
        self.model = model
        self.width = width
        // 初始值取当前真实进度：恢复会话时 seek 发生在视图创建之前的话，
        // onReceive 收不到那次写入，停在 0 就再也等不到下一拍来纠正。
        _shownProgress = State(initialValue: model.progress)
        _lastSecond = State(initialValue: Int(model.displayPosition))
    }

    var body: some View {
        GeometryReader { geo in
            // 显式标注 CGFloat + 显式转换：`??` 有两个重载（T? ?? T -> T 与
            // T? ?? T? -> T?），dragRatio 是 CGFloat?、shownProgress 是 Double，
            // 靠隐式转换时两个都成立，选哪个由编译器版本决定——本机 Xcode 27 选前者，
            // runner 上 Xcode 16.4 选后者，progress 变成 CGFloat?，下面
            // geo.size.width * progress 直接编译失败。写死结果类型就没有歧义。
            let progress: CGFloat = dragRatio ?? CGFloat(shownProgress)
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
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { value in
                    // 拖动只更新本地比例，不碰引擎：每次 seek 都要停播放节点、
                    // 重新调度、移动文件读位置，一秒几十次既费主线程又让音频断续。
                    // 音频照常播放，松手才真正跳一次。
                    dragRatio = min(max(value.location.x / geo.size.width, 0), 1)
                }
                .onEnded { _ in
                    guard let ratio = dragRatio else { return }
                    model.seek(to: Double(ratio) * model.displayDuration)
                    shownProgress = model.progress
                    dragRatio = nil
                }
            )
        }
        .frame(width: width, height: 16)
        .onReceive(model.engine.positionSubject) { _ in
            let second = Int(model.displayPosition)
            let next = model.progress
            // 正常播放每秒跨一格；seek / 切歌的大跳变立即跟过去。
            if second != lastSecond || abs(next - shownProgress) > 0.05 {
                lastSecond = second
                shownProgress = next
            }
        }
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
            .help(L("上一首（⌘←）"))
            KongshanIconButton(
                icon: KIcon.symbol(model.isPlaying ? "pause.fill" : "play.fill", size: 22),
                size: 38, tint: KongshanTheme.cream
            ) { model.togglePlayPause() }
            .help(model.isPlaying ? L("暂停（空格）") : L("播放（空格）"))
            KongshanIconButton(icon: KIcon.symbol("forward.end", size: 20), size: 34) {
                model.next()
            }
            .help(L("下一首（⌘→）"))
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
        case .sequential: return L("顺序播放")
        case .repeatAll: return L("列表循环 · 点击切单曲循环")
        case .repeatOne: return L("单曲循环 · 点击切随机播放")
        case .shuffle: return L("随机播放 · 点击切列表循环")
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
        .help(isMuted ? L("取消静音") : L("音量"))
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
                .help(isMuted ? L("取消静音") : L("静音"))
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

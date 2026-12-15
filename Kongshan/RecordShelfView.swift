import AppKit
import KongshanCore
import SwiftUI

/// 唱片架的三种平级视图。切换控件是标题下方的 segmented，常驻一级/二级。
enum ShelfBrowseMode: String, CaseIterable, Identifiable {
    case songs, albums, artists

    var id: String { rawValue }
    var label: String {
        switch self {
        case .songs: return L("歌曲")
        case .albums: return L("专辑")
        case .artists: return L("歌手")
        }
    }
    var hint: String {
        switch self {
        case .songs: return L("选一张唱片，让音乐继续")
        case .albums: return L("选一张专辑，进入曲目")
        case .artists: return L("选一位歌手，进入作品")
        }
    }
    var searchPlaceholder: String {
        switch self {
        case .songs: return L("搜索唱片、艺人")
        case .albums: return L("搜索专辑或歌曲")
        case .artists: return L("搜索歌手")
        }
    }
}

/// 一级的专辑/歌手分组，点进去后二级直接用它的 tracks。
private struct ShelfGroup: Identifiable {
    let id: String
    let title: String
    let subtitle: String
    let tracks: [Track]
    let cover: Track?
}

/// 唱片架里的一张卡片。三种模式共用同一个渲染函数，保证视觉完全一致。
private struct ShelfCard: Identifiable {
    let id: String
    let title: String
    let subtitle: String
    let coverURL: URL?
    let isCurrent: Bool
    /// 点选即播时传入封面在 root 坐标系的 frame，供飞行动画用；进二级页时忽略。
    let action: (CGRect) -> Void
}

/// 单张卡片。独立成 View 才有自己的 @State 存封面实时 frame——点击瞬间用它
/// 做飞行起点。之前用全局 preference 字典，滚动后靠左卡片拿到的是旧坐标。
private struct ShelfCardView: View {
    let card: ShelfCard
    @State private var coverFrame: CGRect = .zero

    var body: some View {
        let coverSize: CGFloat = card.isCurrent ? 190 : 156
        // 中心聚焦衰减：以封面中心到视口中心（root 坐标 x=540）的水平距离为驱动。
        // 用 midX 反推焦点——缩放锚点 .bottom 是水平居中，不改变 midX，因此不会
        // 形成「缩放→frame 变→再缩放」的震荡。全部是滚动位置的纯函数、无时间动画，
        // tap 瞬间 frame 稳定；GeometryReader 读缩放后的所见矩形，飞行起点所见即所得。
        let distance = coverFrame == .zero ? 0 : abs(coverFrame.midX - 540)
        let focus = Self.focusFactor(distance)
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        // 当前播放卡已有 156→190 的放大，不参与二次缩放（避免两种缩放叠加）。
        let focusScale: CGFloat = (card.isCurrent || reduceMotion) ? 1 : 1 - 0.10 * focus
        let dim: Double = reduceMotion ? 0.10 * focus : 0.16 * focus
        let shadowRadius: CGFloat = card.isCurrent ? 30 : 18 - 10 * focus
        let shadowAlpha: Double = card.isCurrent ? 0.55 : 0.4 - 0.30 * focus
        let shadowY: CGFloat = card.isCurrent ? 18 : 10 - 6 * focus

        Button {
            // 上报的 frame 已是 root 坐标系下、含 offset 与聚焦缩放的封面最终位置。
            card.action(coverFrame == .zero
                        ? CGRect(x: 0, y: 0, width: coverSize, height: coverSize)
                        : coverFrame)
        } label: {
            VStack(spacing: 14) {
                ZStack(alignment: .topLeading) {
                    KongshanCover(url: card.coverURL,
                                  size: coverSize,
                                  cornerRadius: card.isCurrent ? 6 : 5)
                        .frame(width: coverSize, height: coverSize)
                        // 边缘遮罩叠在封面上、随封面一起缩放；文字不受影响。不吃点击。
                        .overlay {
                            if dim > 0 { Color.black.opacity(dim) }
                        }
                        .scaleEffect(focusScale, anchor: .bottom)
                        .shadow(color: .black.opacity(shadowAlpha),
                                radius: shadowRadius, y: shadowY)
                        .background(GeometryReader { geo in
                            Color.clear.preference(key: SelfCoverFrameKey.self,
                                                   value: geo.frame(in: .named(CoverFlightSpace.name)))
                        })
                        .onPreferenceChange(SelfCoverFrameKey.self) { coverFrame = $0 }
                        .overlay {
                            if card.isCurrent {
                                RadialGradient(
                                    colors: [KongshanTheme.amber.opacity(0.5), KongshanTheme.amber.opacity(0)],
                                    center: .center, startRadius: 0, endRadius: 150
                                )
                                .allowsHitTesting(false)
                            }
                        }
                    if card.isCurrent {
                        Text(L("正在播放"))
                            .font(KongshanTheme.body(11, weight: .medium))
                            .foregroundColor(KongshanTheme.ink)
                            .padding(.horizontal, 10).frame(height: 22)
                            .background(Capsule().fill(KongshanTheme.amber))
                            .offset(x: 14, y: 14)
                    }
                }
                VStack(spacing: 3) {
                    Text(card.title)
                        .font(KongshanTheme.body(13, weight: .medium))
                        .foregroundColor(card.isCurrent ? .white : Color(hex: "#DCD5CF"))
                    Text(card.subtitle)
                        .font(KongshanTheme.body(11))
                        .foregroundColor(card.isCurrent ? KongshanTheme.amber : KongshanTheme.tertiary)
                }
                .frame(width: coverSize)
                .lineLimit(1)
            }
            .offset(y: card.isCurrent ? -44 : 0)
            .animation(.easeInOut(duration: 0.2), value: card.isCurrent)
        }
        .buttonStyle(.plain)
    }

    /// 到视口中心的距离 → 聚焦衰减因子。中心 ±120pt 为满亮平台，之后用
    /// smoothstep 平滑衰减到 ±376pt（约第二邻居位置）饱和，避免阈值跳变闪烁。
    private static func focusFactor(_ distance: CGFloat) -> CGFloat {
        guard distance > 120 else { return 0 }
        let t = min(max((distance - 120) / (376 - 120), 0), 1)
        return t * t * (3 - 2 * t)
    }
}

/// 单张卡片自己上报的封面 frame（root 坐标系），不与其他卡片合并。
private struct SelfCoverFrameKey: PreferenceKey {
    static var defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next != .zero { value = next }
    }
}

/// 唱片架 · 呼出浮层（1080×660）。唱片像实体唱片脊一样竖立摆放，
/// 正在播放的那张被「抽出」抬高，带琥珀光晕和「正在播放」角标。
///
/// 三种浏览模式：歌曲（默认，点选即播）、专辑 / 歌手（左右滑选，点进去进入
/// 二级曲目页）。二级页的 segmented 常驻，可一键跳回任一顶层模式。
struct RecordShelfView: View {
    @ObservedObject var model: KongshanModel
    @FocusState private var searchFocused: Bool

    /// 浏览模式与二级分组放在 model 上：浮层关闭时视图销毁，@State 会归零，
    /// 重开就退回「歌曲」。这样从专辑点歌回到主界面后，再开唱片架仍停在那张专辑。
    private var mode: ShelfBrowseMode { model.shelfMode }
    /// 非 nil 时显示专辑/歌手的二级曲目页；segmented 切换会清空它回到一级。
    private var selectedGroup: ShelfGroup? {
        guard let id = model.shelfGroupID else { return nil }
        switch mode {
        case .songs: return nil
        case .albums: return albumGroups("").first { $0.id == id }
        case .artists: return artistGroups("").first { $0.id == id }
        }
    }

    var body: some View {
        // 分组要对全库排序，一次几毫秒。整个 body 只在这里求值一遍再往下传：
        // 之前 selectedGroup / cards 是计算属性，header、cards、scrollScope 各查
        // 一次，二级页一次 body 要分组 6 次。
        let group = selectedGroup
        let list = cards(in: group)
        ZStack {
            KongshanTheme.background

            RadialGradient(
                colors: [KongshanTheme.glow.opacity(0.26), KongshanTheme.glow.opacity(0)],
                center: UnitPoint(x: 0.5, y: 0.1),
                startRadius: 0, endRadius: 520
            )
            .frame(width: 900, height: 700)
            .offset(x: 220, y: -200)
            .allowsHitTesting(false)

            VStack(spacing: 0) {
                header(group)

                // 唱片 + 隔板合成一组，在标题下方的剩余空间里垂直居中。
                VStack(spacing: 0) {
                    shelfContent(list, group: group)

                    Rectangle()
                        .fill(LinearGradient(
                            colors: [KongshanTheme.track.opacity(0), Color(hex: "#594F47"), KongshanTheme.track.opacity(0)],
                            startPoint: .leading, endPoint: .trailing))
                        .frame(height: 2)
                        .padding(.horizontal, 48)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            }
        }
        .frame(width: 1080, height: 660)
        .clipped()
        .onAppear { searchFocused = true }
        .onExitCommand { model.showsShelf = false }
    }

    // MARK: - 头部：标题 / segmented / 副标题 / 搜索

    private func header(_ group: ShelfGroup?) -> some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 8) {
                if let group {
                    // 二级页不额外加返回按钮，标题本身就是返回入口。
                    Button { model.shelfGroupID = nil } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 17, weight: .medium))
                            Text(group.title)
                        }
                    }
                    .buttonStyle(.plain)
                    .font(KongshanTheme.title(30)).kerning(-0.8)
                    .foregroundColor(.white)
                    .help(L("返回唱片架"))
                } else {
                    Text(L("唱片架"))
                        .font(KongshanTheme.title(30)).kerning(-0.8)
                        .foregroundColor(.white)
                }

                // 歌曲 / 专辑 / 歌手的切换控件已摘除（唱片架固定按专辑展示），
                // 控件本体保留在下方 modeSwitcher，以后要恢复多模式插回这里。
                Text(group?.subtitle ?? mode.hint)
                    .font(KongshanTheme.body(13))
                    .foregroundColor(KongshanTheme.secondary)
            }

            Spacer()

            HStack(spacing: 16) {
                HStack(spacing: 12) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 14))
                        .foregroundColor(.white.opacity(0.6))
                    TextField(group == nil ? mode.searchPlaceholder : L("搜索歌曲"), text: $model.shelfQuery)
                        .textFieldStyle(.plain)
                        .font(KongshanTheme.body(13))
                        .foregroundColor(.white)
                        .focused($searchFocused)
                    Text("⌘K")
                        .font(KongshanTheme.body(12, weight: .medium))
                        .foregroundColor(KongshanTheme.tertiary)
                }
                .padding(.horizontal, 18)
                .frame(width: 300, height: 44)
                .background(KongshanTheme.surface)
                .clipShape(Capsule())
                .overlay(Capsule().stroke(Color.white.opacity(0.08), lineWidth: 1))

                Button { model.showsShelf = false } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(.white.opacity(0.6))
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(KongshanTheme.surface))
                }
                .buttonStyle(.plain)
                .help(L("收起（Esc）"))
            }
            .padding(.top, 4)
        }
        .padding(.horizontal, 48)
        .padding(.top, 30)
    }

    /// 歌曲 / 专辑 / 歌手切换控件：当前界面只保留专辑模式（唱片架本义），
    /// 控件先摘出视图树；以后根据需求恢复多模式时，把它插回 header 标题
    /// 下方即可，cards(in:) / currentCardID(in:) 的分支都还在。
    @ViewBuilder
    private var modeSwitcher: some View {
        HStack(spacing: 16) {
            // 自绘 segmented：macOS 的 Picker 即使 labelsHidden，
            // 仍会给空 label 预留宽度，把控件整体往右推，无法与标题左对齐。
            HStack(spacing: 0) {
                ForEach(ShelfBrowseMode.allCases) { item in
                    Button {
                        model.shelfMode = item
                        model.shelfGroupID = nil
                    } label: {
                        Text(item.label)
                            .font(KongshanTheme.body(13, weight: .medium))
                            .foregroundColor(mode == item ? .white : KongshanTheme.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .background(
                        RoundedRectangle(cornerRadius: 5)
                            .fill(mode == item ? Color(hex: "#0A84FF") : Color.clear)
                            .padding(2)
                    )
                }
            }
            .frame(width: 240, height: 30)
            .background(KongshanTheme.surface)
            .clipShape(RoundedRectangle(cornerRadius: 7))

            Text(selectedGroup?.subtitle ?? mode.hint)
                .font(KongshanTheme.body(13))
                .foregroundColor(KongshanTheme.secondary)
        }
    }

    // MARK: - 列表

    /// `list` / `group` 由 body 求值一次后传入，这里不再自己分组。
    @ViewBuilder
    private func shelfContent(_ list: [ShelfCard], group: ShelfGroup?) -> some View {
        if list.isEmpty {
            emptyView(inGroup: group != nil)
        } else {
            // 与下方 .id / .task(id:) 的标识同源：切换模式、进出二级时都会变。
            let scrollScope = group?.id ?? mode.rawValue
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    // 所有模式统一懒加载：专辑有 287 组、歌手 154 组，用普通 HStack
                    // 会一次性实例化全部卡片并同时解码封面，CPU/磁盘/内存瞬时冲高。
                    // 定位交给下方 .task(id: scrollScope) 延时完成，不依赖预先实例化。
                    LazyHStack(alignment: .bottom, spacing: 32) {
                        shelfCards(list)
                    }
                    .padding(.horizontal, 64)
                    .padding(.bottom, 20)
                }
                .frame(width: 1080, height: 300)
                // 静态光场：两端压暗、中央透亮，把视线导向中间的唱片。0 时长、
                // 纯合成、不吃点击，也不触碰任何卡片几何——懒加载与飞行坐标都不受影响。
                .overlay {
                    ZStack {
                        // 两端压暗：压暗区往中心移，覆盖到实际可见的左右邻卡，
                        // 只留中间 ±120pt 透亮。0 时长、纯合成。
                        LinearGradient(
                            stops: [
                                .init(color: .black.opacity(0.34), location: 0),
                                .init(color: .black.opacity(0.26), location: 0.10),
                                .init(color: .black.opacity(0.14), location: 0.24),
                                .init(color: .black.opacity(0.03), location: 0.39),
                                .init(color: .clear, location: 0.45),
                                .init(color: .clear, location: 0.55),
                                .init(color: .black.opacity(0.03), location: 0.61),
                                .init(color: .black.opacity(0.14), location: 0.76),
                                .init(color: .black.opacity(0.26), location: 0.90),
                                .init(color: .black.opacity(0.34), location: 1)
                            ],
                            startPoint: .leading, endPoint: .trailing
                        )
                        // 中央暖光：淡琥珀聚光，强化「视线落在中央」的引导。
                        RadialGradient(
                            colors: [KongshanTheme.amber.opacity(0.04), KongshanTheme.amber.opacity(0)],
                            center: .center, startRadius: 40, endRadius: 240
                        )
                    }
                    // 垂直两端渐隐：光场只覆盖 300pt 滚动区，若上下边缘硬切，
                    // 底边会形成一条可见的亮度分割线。
                    .mask(
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0),
                                .init(color: .black, location: 0.16),
                                .init(color: .black, location: 0.80),
                                .init(color: .clear, location: 1)
                            ],
                            startPoint: .top, endPoint: .bottom
                        )
                    )
                    .allowsHitTesting(false)
                }
                // 注：光场层上下边缘必须渐隐，否则 300pt 滚动区底边会出现亮度硬切分割线。
                // 切换模式/进入二级时重建滚动容器，确保下面的定位能重新触发。
                .id(scrollScope)
                // 定位绑在 scrollScope 上：随模式/二级页切换重新执行，且拿到的
                // 是当前这一帧的 proxy 和 currentCardID。之前用 .onAppear +
                // DispatchQueue.main.async，重建 scrollScope 时闭包可能捕获旧
                // proxy / 旧 id，scrollTo 被忽略，表现为切模式不跳到当前分组。
                //
                // 懒加载下 scrollTo 的目标可能尚未实例化：SwiftUI 的 ScrollViewReader
                // 对 LazyHStack 仍会按 id 计算偏移（ForEach 的数据源已知全部 id），
                // 只要容器已有 content size。这里打三拍（即时 + 80ms + 220ms）覆盖
                // 不同 layout 时机：首帧已有尺寸就直接落位，晚到的懒加载视图由后两拍
                // 修正。三拍都在 220ms 内，用户几乎无感。
                .task(id: scrollScope) {
                    guard let id = currentCardID(in: group) else { return }
                    proxy.scrollTo(id, anchor: .center)
                    try? await Task.sleep(nanoseconds: 80_000_000)
                    proxy.scrollTo(id, anchor: .center)
                    try? await Task.sleep(nanoseconds: 140_000_000)
                    proxy.scrollTo(id, anchor: .center)
                }
            }
        }
    }

    private func emptyView(inGroup: Bool) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "opticaldisc")
                .font(.system(size: 46, weight: .light))
                .foregroundColor(KongshanTheme.amber.opacity(0.55))
            Text(emptyMessage(inGroup: inGroup))
                .font(KongshanTheme.body(14, weight: .medium))
                .foregroundColor(KongshanTheme.text)
            if model.tracks.isEmpty {
                Text(L("把音乐拖进窗口，或按 ⌘O 选择文件夹"))
                    .font(KongshanTheme.body(12))
                    .foregroundColor(KongshanTheme.secondary)
            }
        }
        .multilineTextAlignment(.center)
        .frame(width: 1080, height: 280)
    }

    private func emptyMessage(inGroup: Bool) -> String {
        if model.tracks.isEmpty { return L("唱片架是空的，先导入音乐") }
        if inGroup { return L("没有匹配的歌曲") }
        switch mode {
        case .songs: return L("没有匹配的唱片")
        case .albums: return L("没有匹配的专辑")
        case .artists: return L("没有匹配的歌手")
        }
    }

    /// 打开/切换时滚动到的目标：歌曲模式是当前曲目，专辑/歌手模式是它所属的分组。
    /// 没有当前曲目时（首次导入自动展开的场景）回退到揭示目标，定位到第一首。
    private func currentCardID(in group: ShelfGroup?) -> String? {
        guard let track = model.currentTrack else { return model.shelfRevealTrackID }
        if group != nil || mode == .songs { return track.id.uuidString }
        switch mode {
        case .albums: return albumKey(track)
        case .artists: return artistKey(track)
        case .songs: return nil
        }
    }

    private func cards(in group: ShelfGroup?) -> [ShelfCard] {
        let query = model.shelfQuery.trimmingCharacters(in: .whitespacesAndNewlines)

        // 二级：列出该专辑/歌手的全部歌曲，点选即播并收起浮层。
        if let group {
            let tracks = group.tracks.filter { query.isEmpty || matches($0, query) }
            return tracks.map { track in
                ShelfCard(
                    id: track.id.uuidString,
                    title: track.title,
                    subtitle: KongshanTime.string(track.duration),
                    coverURL: model.artworkURL(for: track),
                    isCurrent: track.id == model.currentTrack?.id
                ) { frame in
                    model.selectFromShelf(track, originFrame: frame)
                }
            }
        }

        switch mode {
        case .songs:
            return model.shelfTracks.map { track in
                ShelfCard(
                    id: track.id.uuidString,
                    title: track.title,
                    subtitle: track.artist.isEmpty ? L("未知艺人") : track.artist,
                    coverURL: model.artworkURL(for: track),
                    isCurrent: track.id == model.currentTrack?.id
                ) { frame in
                    model.selectFromShelf(track, originFrame: frame)
                }
            }

        case .albums:
            return albumGroups(query).map { group in
                ShelfCard(
                    id: group.id,
                    title: group.title,
                    subtitle: group.subtitle,
                    coverURL: group.cover.flatMap { model.artworkURL(for: $0) },
                    isCurrent: group.tracks.contains { $0.id == model.currentTrack?.id }
                ) { _ in
                    model.shelfGroupID = group.id
                }
            }

        case .artists:
            return artistGroups(query).map { group in
                ShelfCard(
                    id: group.id,
                    title: group.title,
                    subtitle: group.subtitle,
                    coverURL: group.cover.flatMap { model.artworkURL(for: $0) },
                    isCurrent: group.tracks.contains { $0.id == model.currentTrack?.id }
                ) { _ in
                    model.shelfGroupID = group.id
                }
            }
        }
    }

    private func shelfCard(_ card: ShelfCard) -> some View {
        ShelfCardView(card: card)
    }

    @ViewBuilder
    private func shelfCards(_ cards: [ShelfCard]) -> some View {
        ForEach(cards) { card in
            shelfCard(card)
                .id(card.id)
        }
    }

    // MARK: - 分组

    /// 元数据缺失时的归组 ID。专辑/歌手各用一个，切换模式时 scrollScope 才会变化。
    private static let uncategorizedAlbumID = "__album__uncategorized"
    private static let uncategorizedArtistID = "__artist__uncategorized"

    private var usableTracks: [Track] { model.tracks.filter { !$0.isMissing } }

    private func matches(_ track: Track, _ query: String) -> Bool {
        track.title.localizedCaseInsensitiveContains(query)
            || track.artist.localizedCaseInsensitiveContains(query)
            || track.album.localizedCaseInsensitiveContains(query)
    }

    /// 专辑只按名称归组：合唱曲目常把 artist 写成合作者（如「只因喜欢Faye」
    /// 标成「軟硬」），拼进 key 会把同一张专辑拆成两张。
    private func albumKey(_ track: Track) -> String {
        let album = track.album.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !album.isEmpty else { return Self.uncategorizedAlbumID }
        return album
    }

    /// 专辑副标题的艺人取组内多数派；合唱歌手各占少数时显示「群星」。
    private func albumArtistLabel(for tracks: [Track], fallback: Track?) -> String {
        var counts: [String: Int] = [:]
        for track in tracks {
            let name = track.artist.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            counts[name, default: 0] += 1
        }
        guard let top = counts.max(by: {
            $0.value == $1.value ? $0.key > $1.key : $0.value < $1.value
        }) else { return fallback?.albumArtist ?? L("未知艺人") }
        return top.value * 2 >= tracks.count ? top.key : L("群星")
    }

    private func artistKey(_ track: Track) -> String {
        let artist = track.artist.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !artist.isEmpty else { return Self.uncategorizedArtistID }
        return artist
    }

    private func albumGroups(_ query: String) -> [ShelfGroup] {
        var buckets: [String: [Track]] = [:]
        for track in usableTracks {
            buckets[albumKey(track), default: []].append(track)
        }
        return buckets.compactMap { key, tracks in
            guard let first = tracks.first else { return nil }
            let isUncategorized = key == Self.uncategorizedAlbumID
            let title = isUncategorized ? L("未分类") : first.album
            let artist = albumArtistLabel(for: tracks, fallback: first)
            let subtitle = isUncategorized
                ? Lf("%d 首", tracks.count)
                : Lf("%@ · %d 首", artist, tracks.count)
            // 搜索命中专辑名、副标题（艺人 · 数量），或专辑内任意一首歌 /
            // 艺人——歌名和专辑都能搜到，点进专辑后曲目列表会按同一关键词
            // 过滤（cards(in:) 的二级分支）。
            guard query.isEmpty
                    || title.localizedCaseInsensitiveContains(query)
                    || subtitle.localizedCaseInsensitiveContains(query)
                    || tracks.contains(where: { matches($0, query) }) else { return nil }
            let ordered = tracks.sorted { ($0.trackNumber ?? Int.max) < ($1.trackNumber ?? Int.max) }
            let cover = ordered.first { $0.artworkFileName != nil } ?? ordered.first
            return ShelfGroup(id: key, title: title, subtitle: subtitle,
                              tracks: ordered, cover: cover)
        }
        .sorted { lhs, rhs in
            // 「未分类」固定排在末尾，不跟正常专辑混在一起。
            if lhs.id == Self.uncategorizedAlbumID { return false }
            if rhs.id == Self.uncategorizedAlbumID { return true }
            return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
        }
    }

    private func artistGroups(_ query: String) -> [ShelfGroup] {
        var buckets: [String: [Track]] = [:]
        for track in usableTracks {
            buckets[artistKey(track), default: []].append(track)
        }
        return buckets.compactMap { key, tracks in
            guard let first = tracks.first else { return nil }
            let isUncategorized = key == Self.uncategorizedArtistID
            let title = isUncategorized ? L("未分类") : first.artist
            let albumCount = Set(tracks.map { albumKey($0) }).count
            let subtitle = isUncategorized
                ? Lf("歌曲 %d", tracks.count)
                : Lf("专辑 %d · 歌曲 %d", albumCount, tracks.count)
            guard query.isEmpty
                    || title.localizedCaseInsensitiveContains(query) else { return nil }
            let ordered = tracks.sorted {
                $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
            }
            // 隐藏的小设计：封面从这位歌手的歌里按名字稳定取一张。同一个歌手
            // 每次都是同一张（不会一进一出就变），但不需要用户做任何选择。
            let withArt = ordered.filter { $0.artworkFileName != nil }
            let pool = withArt.isEmpty ? ordered : withArt
            let cover = pool[Self.stableIndex(key, count: pool.count)]
            return ShelfGroup(id: key, title: title, subtitle: subtitle,
                              tracks: ordered, cover: cover)
        }
        .sorted { lhs, rhs in
            // 「未分类」固定排在末尾，不跟正常歌手混在一起。
            if lhs.id == Self.uncategorizedArtistID { return false }
            if rhs.id == Self.uncategorizedArtistID { return true }
            return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
        }
    }

    /// FNV-1a：不用 String.hashValue（每次进程启动会变），保证跨启动同一封面。
    private static func stableIndex(_ key: String, count: Int) -> Int {
        guard count > 0 else { return 0 }
        var hash: UInt64 = 1_469_598_103_934_665_603_7
        for byte in key.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1_099_511_628_211
        }
        return Int(hash % UInt64(count))
    }
}

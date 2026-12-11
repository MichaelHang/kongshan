import AppKit
import KongshanCore
import SwiftUI

/// 主播放界面 · 1080×660。一整台黑胶唱机：唱片、环境光、曲名、一条进度、
/// 一组控制。没有侧边栏，没有列表。点唱片或 ⌘K 呼出唱片架。
struct NowPlayingView: View {
    @ObservedObject var model: KongshanModel

    var body: some View {
        ZStack {
            KongshanTheme.background

            // 环境光：封面主色从页面上方漫下来
            RadialGradient(
                colors: [model.ambientColor.opacity(0.38), model.ambientColor.opacity(0)],
                center: UnitPoint(x: 0.5, y: 0.42),
                startRadius: 0, endRadius: 520
            )
            .frame(width: 1040, height: 900)
            .offset(y: -140)
            .allowsHitTesting(false)
            .animation(.easeInOut(duration: 1.2), value: model.ambientColor)

            // 顶栏：只保留右上操作，红黄绿交通灯交给原生窗口
            HStack {
                Spacer()
                topActions
            }
            .padding(.horizontal, 28)
            .frame(height: 64)
            .frame(maxWidth: .infinity, alignment: .top)
            .offset(y: 0)
            .zIndex(2)

            VStack(spacing: 0) {
                // 用 Color.clear 做固定占位：Spacer 在 VStack 里是弹性视图，
                // frame(height:) 会被布局压缩，导致唱片贴顶、底部空一大截。
                Color.clear.frame(height: 92)

                // 上半区：有歌词时黑胶与曲名一起左移，右侧让位给歌词；
                // 无歌词时黑胶回到居中，和以前一模一样。下半区不参与动画。
                ZStack {
                    VStack(spacing: 0) {
                        Button { model.showsShelf = true } label: {
                            VinylView(model: model)
                                .overlay(alignment: .bottom) {
                                    Text("点唱片选歌")
                                        .font(KongshanTheme.body(11))
                                        .foregroundColor(.white.opacity(0.0))
                                }
                        }
                        .buttonStyle(.plain)
                        .help("点按呼出唱片架（⌘K）")

                        Color.clear.frame(height: 18)

                        VStack(spacing: 8) {
                            Text(model.currentTrack?.title ?? "还没有唱片")
                                .font(KongshanTheme.title(model.hasLyrics ? 34 : 42))
                                .kerning(-1.2)
                                .foregroundColor(KongshanTheme.text)
                            Text(subtitle)
                                .font(KongshanTheme.body(model.hasLyrics ? 14 : 15))
                                .foregroundColor(KongshanTheme.secondary)
                        }
                        .frame(width: model.hasLyrics ? 420 : 600, height: 66)
                    }
                    .offset(x: model.hasLyrics ? -CoverFlightSpace.lyricsShift : 0)
                    .animation(.spring(response: 0.55, dampingFraction: 0.82), value: model.hasLyrics)

                    if model.hasLyrics {
                        LyricsPanel(model: model)
                            .frame(width: 440, height: 424)
                            // 从 4 行扩到 6 行后内容顶部上移 42pt；这里补回 42，
                            // 让当前句仍停在原来的屏幕位置，只往下长两行预告。
                            .offset(x: 200, y: -36)
                            .transition(.opacity.animation(.easeInOut(duration: 0.45)))
                    }
                }
                .frame(width: 1080, height: 424)
                // 只做视觉上移，不参与布局：进度条与控制栏留在原位。
                .offset(y: -20)

                Color.clear.frame(height: 18)

                VStack(spacing: 0) {
                    HStack {
                        ElapsedTimeText(model: model)
                        Spacer()
                        Text(KongshanTime.string(model.displayDuration))
                            .font(KongshanTheme.body(11, weight: .medium))
                            .foregroundColor(KongshanTheme.tertiary)
                    }
                    KongshanProgress(model: model, width: 600)
                        .padding(.top, 8)
                }
                .frame(width: 600, height: 34)

                Color.clear.frame(height: 16)

                KongshanTransport(model: model)

                // 唯一的弹性段，吸收剩余高度，把内容自然落在窗口中下部。
                Spacer(minLength: 0)
            }
            .frame(width: 1080, height: 660)

            // 右下：导入 + 迷你卡片
            HStack(spacing: 16) {
                Button { model.promptImport() } label: {
                    Image(systemName: "folder.badge.plus")
                        .font(.system(size: 14))
                        .foregroundColor(KongshanTheme.tertiary)
                }
                .buttonStyle(.plain)
                .help("导入音乐（⌘O）")
                Button { model.onShowMiniCard?() } label: {
                    Image(systemName: "pip")
                        .font(.system(size: 14))
                        .foregroundColor(KongshanTheme.tertiary)
                }
                .buttonStyle(.plain)
                .help("收起为悬浮小卡片")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            .padding(.trailing, 28).padding(.bottom, 21)

            // 空曲库邀请：不是错误提示，是「放上第一张唱片」
            if model.tracks.isEmpty && !model.isScanning {
                dropZone
            }
        }
        .frame(width: 1080, height: 660)
        .clipped()
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            var urls: [URL] = []
            for provider in providers {
                let semaphore = DispatchSemaphore(value: 0)
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    if let url { urls.append(url) }
                    semaphore.signal()
                }
                semaphore.wait()
            }
            model.importDropped(urls)
            return !urls.isEmpty
        }
    }

    /// 左侧已播时间：engine 照常 10Hz 发，但只有显示的秒数变了才重算 body。
    /// body 直接读节流后的 shown——只写闸门、body 另读计算属性是拿不到更新的。
    private struct ElapsedTimeText: View {
        @ObservedObject var model: KongshanModel
        @State private var shown: String

        init(model: KongshanModel) {
            self.model = model
            _shown = State(initialValue: KongshanTime.string(model.displayPosition))
        }

        var body: some View {
            Text(shown)
                .font(KongshanTheme.body(11, weight: .medium))
                .foregroundColor(KongshanTheme.time)
                .onReceive(model.engine.$position) { _ in
                    let next = KongshanTime.string(model.displayPosition)
                    if next != shown { shown = next }
                }
        }
    }

    /// 右侧歌词：6 行固定位置，当前句琥珀高亮，越往后越淡。
    /// engine 照常 10Hz 发，但只有当前句换了才重算 body——一首歌通常几十次，
    /// 而不是每秒十次。body 直接读节流后的 rows。
    private struct LyricsPanel: View {
        @ObservedObject var model: KongshanModel
        @State private var rows: [(text: String, style: Int)]

        init(model: KongshanModel) {
            self.model = model
            _rows = State(initialValue: model.lyricWindow)
        }

        var body: some View {
            VStack(alignment: .center, spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    Text(row.text.isEmpty ? " " : row.text)
                        .font(font(for: row.style))
                        .foregroundColor(color(for: row.style))
                        .lineLimit(1)
                        .frame(width: 440, height: 42, alignment: .center)
                }
            }
            .frame(width: 440, height: 252, alignment: .center)
            .onReceive(model.engine.$position) { _ in
                // 闭包里读最新的 lyricWindow，不能拿 rows 当比较基准；
                // 只要这 6 行真的变了就替换 rows，body 才会跟着更新。
                let next = model.lyricWindow
                let nextKey = next.map(\.text).joined(separator: "|")
                let oldKey = rows.map(\.text).joined(separator: "|")
                if nextKey != oldKey { rows = next }
            }
        }

        private func font(for style: Int) -> Font {
            switch style {
            case 1: return KongshanTheme.title(26)   // 当前句
            case 2: return KongshanTheme.body(19)    // 下一句
            case 3: return KongshanTheme.body(17)
            case 4: return KongshanTheme.body(16)
            case 5: return KongshanTheme.body(15)
            default: return KongshanTheme.body(18)   // 上一句
            }
        }

        private func color(for style: Int) -> Color {
            switch style {
            case 1: return KongshanTheme.amberBright
            case 2: return Color.white.opacity(0.5)
            case 3: return Color.white.opacity(0.22)
            case 4: return Color.white.opacity(0.16)
            case 5: return Color.white.opacity(0.12)
            default: return Color.white.opacity(0.25)
            }
        }
    }

    private var subtitle: String {
        guard let track = model.currentTrack else { return "把音乐放上来吧" }
        let artist = track.artist.isEmpty ? "未知艺人" : track.artist
        return track.album.isEmpty ? artist : "\(artist)   ·   \(track.album)"
    }

    private var topActions: some View {
        HStack(spacing: 20) {
            Button { model.showsShelf = true } label: {
                Image(systemName: "square.grid.2x2")
                    .font(.system(size: 15))
                    .foregroundColor(.white.opacity(0.75))
            }
            .buttonStyle(.plain)
            .help("唱片架（⌘K）")
            Button { model.onShowMiniCard?() } label: {
                Image(systemName: "pip")
                    .font(.system(size: 15))
                    .foregroundColor(.white.opacity(0.75))
            }
            .buttonStyle(.plain)
            .help("收起为悬浮小卡片")
        }
    }

    private var dropZone: some View {
        VStack(spacing: 14) {
            Image(systemName: "opticaldisc")
                .font(.system(size: 46, weight: .light))
                .foregroundColor(KongshanTheme.amber.opacity(0.45))
            Text("把音乐放上来吧")
                .font(KongshanTheme.title(20))
                .foregroundColor(.white.opacity(0.75))
            Text("拖入文件或文件夹，或按 ⌘O")
                .font(KongshanTheme.body(12))
                .foregroundColor(KongshanTheme.tertiary)
                .offset(y: 12)
        }
        .offset(y: -44)
    }
}

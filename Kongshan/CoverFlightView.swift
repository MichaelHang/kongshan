import SwiftUI

/// 唱片架选歌后的临时飞行封面：盖在浮层之上，从点中的卡片封面飞到主页黑胶的
/// 位置并淡出，落位后回调 model 清除自己。只做这一个动作，不拦截任何点击。
struct CoverFlightView: View {
    /// 飞行时长与清除延迟必须同步：清除要晚于动画结束，否则会中途消失。
    private static let duration: Double = 1.20
    private static let clearDelay: Double = 1.30

    @ObservedObject var model: KongshanModel
    let flight: CoverFlight
    /// 0 → 1 的进度，由 onAppear 里的 withAnimation 驱动。
    @State private var progress: CGFloat = 0

    var body: some View {
        // 终点取黑胶的实时位置，不用点选瞬间的快照：歌词异步解析完成后黑胶会
        // 左移/右移 250pt，固定在旧坐标会在「有歌词↔无歌词」切换时飞错地方。
        let target = model.vinylCoverFrame == .zero ? flight.to : model.vinylCoverFrame
        let rect = interpolated(flight.from, target, progress)
        // 优先复用卡片按起点尺寸已解码的那张图：飞行一开始就有画面，不必等到
        // 飞行途中才按 196 的新档位异步解码（「第一次点没图」的根因）。
        let cached = KongshanCover.cachedImage(for: flight.coverURL,
                                               displayedSize: flight.from.width)
        Group {
            if let cached {
                Image(nsImage: cached)
                    .resizable()
                    .scaledToFill()
                    .frame(width: rect.width, height: rect.height)
                    .clipped()
            } else {
                KongshanCover(url: flight.coverURL, size: flight.from.width, cornerRadius: 6)
                    .frame(width: rect.width, height: rect.height)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .position(x: rect.midX, y: rect.midY)
        .shadow(color: .black.opacity(0.5), radius: 24, y: 12)
        // 主页黑胶封面在飞行期间已隐藏，实心飞到落位即可，无需淡出。
        .allowsHitTesting(false)
        .onAppear {
                withAnimation(.easeInOut(duration: Self.duration)) { progress = 1 }
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.clearDelay) {
                    model.finishCoverFlight(flight.id)
                }
            }
    }

    /// 位置与尺寸同时插值：卡片上的 156/190 平滑放大到黑胶的 196。
    private func interpolated(_ from: CGRect, _ to: CGRect, _ t: CGFloat) -> CGRect {
        CGRect(x: from.minX + (to.minX - from.minX) * t,
               y: from.minY + (to.minY - from.minY) * t,
               width: from.width + (to.width - from.width) * t,
               height: from.height + (to.height - from.height) * t)
    }
}

import AppKit
import SwiftUI

/// 空山 的视觉 token。数字全部取自设计稿节点，不引用空山的主题色——
/// 这套界面是近黑 + 封面驱动的暖琥珀，两者刻意不同。
enum KongshanTheme {
    static let background = Color(hex: "#151413")
    static let surface = Color(hex: "#211F1C")
    static let text = Color.white
    static let secondary = Color(hex: "#B4ACA6")
    static let tertiary = Color(hex: "#7C746E")
    static let time = Color(hex: "#C7BFB8")
    static let track = Color(hex: "#3A3531")
    static let amber = Color(hex: "#E9A56B")
    static let amberBright = Color(hex: "#F2B77F")
    static let cream = Color(hex: "#F5EFE9")
    static let ink = Color(hex: "#1A1714")
    /// 设计稿环境光的基色（radial gradient 中心 #D9783D）。
    static let glow = Color(hex: "#D9783D")

    static let titleFont = "Inter Tight"
    static let bodyFont = "Inter"

    static func title(_ size: CGFloat) -> Font {
        font(titleFont, size: size, weight: .semibold, fallback: .title)
    }
    static func body(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        font(bodyFont, size: size, weight: weight, fallback: .body)
    }
    /// 系统没有 Inter 时退回 SF Pro，字重与字号保持一致。
    private static func font(
        _ name: String,
        size: CGFloat,
        weight: Font.Weight,
        fallback: Font.TextStyle
    ) -> Font {
        if NSFont(name: "\(name)-\(postscript(weight))", size: size) != nil {
            return .custom("\(name)-\(postscript(weight))", size: size)
        }
        return .system(size: size, weight: weight, design: .default)
    }
    private static func postscript(_ weight: Font.Weight) -> String {
        switch weight {
        case .semibold: return "SemiBold"
        case .medium: return "Medium"
        case .bold: return "Bold"
        default: return "Regular"
        }
    }
}

extension Color {
    init(hex: String) {
        let raw = hex.trimmingCharacters(in: .init(charactersIn: "#"))
        var value: UInt64 = 0
        Scanner(string: raw).scanHexInt64(&value)
        let r = Double((value >> 16) & 0xFF) / 255
        let g = Double((value >> 8) & 0xFF) / 255
        let b = Double(value & 0xFF) / 255
        self.init(.sRGB, red: r, green: g, blue: b, opacity: 1)
    }
}

/// 从封面取环境光基色：复用空山的取色思路，结果向暖色收敛以贴合设计稿，
/// 取不到（无封面/灰图）时退回设计稿默认琥珀。
enum KongshanAmbient {
    static func color(for coverURL: URL?) -> Color {
        guard let coverURL, let rgb = dominantRGB(from: coverURL) else { return KongshanTheme.glow }
        let (h, s, v) = rgbToHSV(r: rgb.r, g: rgb.g, b: rgb.b)
        // 低饱和的封面不出彩色，保持克制。
        guard s >= 0.15 else { return KongshanTheme.glow }
        let (r, g, b) = hsvToRGB(h: h, s: min(max(s, 0.35), 0.75), v: min(max(v, 0.55), 0.85))
        return Color(.sRGB, red: r, green: g, blue: b, opacity: 1)
    }

    private static func dominantRGB(from url: URL) -> (r: Double, g: Double, b: Double)? {
        guard let image = NSImage(contentsOf: url) else { return nil }
        let sample: CGFloat = 24
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(sample), pixelsHigh: Int(sample),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else { return nil }
        bitmap.size = NSSize(width: sample, height: sample)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        image.draw(in: NSRect(x: 0, y: 0, width: sample, height: sample),
                   from: NSRect(x: 0, y: 0, width: image.size.width, height: image.size.height),
                   operation: .copy, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        guard let pointer = bitmap.bitmapData else { return nil }
        let buffer = Array(UnsafeBufferPointer(start: pointer, count: Int(sample) * Int(sample) * 4))
        return dominantColor(in: buffer, width: Int(sample), height: Int(sample))
    }

    private static func dominantColor(
        in rgba: [UInt8], width: Int, height: Int
    ) -> (r: Double, g: Double, b: Double)? {
        var buckets: [[(r: Double, g: Double, b: Double)]] = .init(repeating: [], count: 12)
        let count = min(width * height, rgba.count / 4)
        for index in 0..<count {
            let offset = index * 4
            let r = Double(rgba[offset]) / 255
            let g = Double(rgba[offset + 1]) / 255
            let b = Double(rgba[offset + 2]) / 255
            let (hue, saturation, value) = rgbToHSV(r: r, g: g, b: b)
            guard saturation >= 0.15, value >= 0.10, value <= 0.96 else { continue }
            buckets[min(Int(hue * 12), 11)].append((r, g, b))
        }
        guard let best = buckets.max(by: { $0.count < $1.count }), best.count >= 2 else { return nil }
        return (
            best.map(\.r).reduce(0, +) / Double(best.count),
            best.map(\.g).reduce(0, +) / Double(best.count),
            best.map(\.b).reduce(0, +) / Double(best.count)
        )
    }

    private static func rgbToHSV(r: Double, g: Double, b: Double) -> (h: Double, s: Double, v: Double) {
        let maxV = max(r, g, b), minV = min(r, g, b), delta = maxV - minV
        guard delta > 0 else { return (0, 0, maxV) }
        var hue: Double
        if maxV == r { hue = (g - b) / delta }
        else if maxV == g { hue = 2 + (b - r) / delta }
        else { hue = 4 + (r - g) / delta }
        hue /= 6
        if hue < 0 { hue += 1 }
        return (hue, delta / maxV, maxV)
    }

    private static func hsvToRGB(h: Double, s: Double, v: Double) -> (Double, Double, Double) {
        let i = Int(h * 6) % 6
        let f = h * 6 - Double(Int(h * 6))
        let p = v * (1 - s), q = v * (1 - f * s), t = v * (1 - (1 - f) * s)
        switch i {
        case 0: return (v, t, p)
        case 1: return (q, v, p)
        case 2: return (p, v, t)
        case 3: return (p, q, v)
        case 4: return (t, p, v)
        default: return (v, p, q)
        }
    }
}

enum KongshanTime {
    static func string(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0:00" }
        let total = Int(seconds.rounded())
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let remaining = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, remaining)
        }
        return String(format: "%d:%02d", minutes, remaining)
    }
}

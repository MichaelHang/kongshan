import Foundation

/// Where the displayed lyrics came from. `none` is the "暂无歌词" state.
public enum LyricsOrigin: String, Codable, Equatable {
    case override
    case sidecar
    case online
    case none
}

public struct ResolvedLyrics {
    public var lyrics: Lyrics
    public var origin: LyricsOrigin
    public var sourceURL: URL?

    public init(lyrics: Lyrics, origin: LyricsOrigin, sourceURL: URL? = nil) {
        self.lyrics = lyrics
        self.origin = origin
        self.sourceURL = sourceURL
    }
}

/// Display-side lyrics state, kept in core so the track-change transition is
/// testable without the app target.
///
/// `beginLoading(trackID:)` clears the previous track's lyrics synchronously.
/// A slow network lookup therefore cannot leave the old song's lines and
/// highlighted line on screen while the new track resolves. Same-track
/// retries/restores keep the current lyrics until the new result arrives.
public struct LyricsDisplayState: Equatable {
    public private(set) var trackID: UUID?
    public private(set) var lyrics: Lyrics?
    public private(set) var origin: LyricsOrigin
    public private(set) var isResolving: Bool

    public init() {
        trackID = nil
        lyrics = nil
        origin = .none
        isResolving = false
    }

    /// Starts resolution for `trackID`. Returns `true` when lyrics from a
    /// different track were cleared.
    @discardableResult
    public mutating func beginLoading(trackID: UUID?) -> Bool {
        guard let trackID else {
            let cleared = lyrics != nil
            self.trackID = nil
            lyrics = nil
            origin = .none
            isResolving = false
            return cleared
        }

        let trackChanged = self.trackID != trackID
        let cleared = trackChanged && lyrics != nil
        if trackChanged {
            self.trackID = trackID
            lyrics = nil
            origin = .none
        }
        isResolving = true
        return cleared
    }

    /// Applies an async result only when it belongs to the selected track, so
    /// a cancelled lookup that finishes late cannot overwrite newer lyrics.
    public mutating func finish(_ resolved: ResolvedLyrics?, for trackID: UUID) {
        guard self.trackID == trackID else { return }
        apply(resolved, for: trackID)
    }

    /// Applies a result immediately (manual override import or a direct
    /// resolution).
    public mutating func apply(_ resolved: ResolvedLyrics?, for trackID: UUID) {
        self.trackID = trackID
        lyrics = resolved?.lyrics
        origin = resolved?.origin ?? .none
        isResolving = false
    }
}

/// Resolves lyrics in priority order: manual override first, then a
/// same-name `.lrc` sidecar next to the audio file. Online lookup (LRCLIB)
/// was removed with this fork; the `online` origin remains in the enum only
/// so previously persisted data still decodes.
public final class LyricsService {
    private let cache: LyricsCache

    public init(cache: LyricsCache) {
        self.cache = cache
    }

    public func resolve(for track: Track) async -> ResolvedLyrics? {
        resolveSync(for: track)
    }

    /// 同步判定一首歌是否会有歌词，供封面飞行动画在点选瞬间锁定终点用。
    /// 查找逻辑与 resolve 完全一致（override → 同名 .lrc），只是不切到后台。
    /// 文件都很小且只在点选时调一次，不会卡住主线程。
    public func resolveSync(for track: Track) -> ResolvedLyrics? {
        if let override = cache.loadOverride(for: track.id), !override.lines.isEmpty {
            return ResolvedLyrics(lyrics: override, origin: .override)
        }

        if let url = LyricsSidecar.find(for: track),
           let text = Self.readText(at: url) {
            let parsed = LRCParser.parse(text)
            if !parsed.lines.isEmpty {
                return ResolvedLyrics(lyrics: parsed, origin: .sidecar, sourceURL: url)
            }
        }

        return nil
    }

    /// 点选瞬间预判 hasLyrics：决定黑胶最终停在居中还是左移 250pt。
    /// 和 KongshanModel.hasLyrics 保持同一判定（非空 + 同步歌词或时长有效）。
    public func hasLyricsSync(for track: Track) -> Bool {
        guard let resolved = resolveSync(for: track), !resolved.lyrics.lines.isEmpty else {
            return false
        }
        return resolved.lyrics.isSynced || track.duration > 0
    }

    /// LRC files are small but not always UTF-8. Many Chinese sidecars are
    /// saved as GBK/GB18030, which Foundation's automatic encoding detection
    /// does not recognize, so try that explicitly before giving up.
    public static func readText(at url: URL) -> String? {
        if let text = try? String(contentsOf: url, encoding: .utf8) {
            return text
        }
        var encoding: String.Encoding = .utf8
        if let text = try? String(contentsOf: url, usedEncoding: &encoding) {
            return text
        }
        let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        ))
        return try? String(contentsOf: url, encoding: gb18030)
    }
}

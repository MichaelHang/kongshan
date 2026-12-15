import Foundation

/// What the sidebar's 专辑/艺人 views group the library by.
public enum TrackGroupKind {
    case album
    /// Grouped by the 专辑艺术家 (albumArtist) tag, falling back to the
    /// track artist — the natural home for instrumentals, classical and
    /// soundtracks where no "singer" exists.
    case albumArtist
    case artist
}

/// One group in the album/artist browser. `detail` is fully formatted here so
/// the view layer only lays out `name` and `detail`; the empty-name labels
/// (未知专辑/未知艺人) live in the core so grouping tests share them.
///
/// `artist`, `year` and `isCompilation` feed the card grid: an album whose
/// tracks carry several distinct artists reports 群星 as its artist so a
/// compilation never masquerades as one performer's record.
public struct TrackGroup: Identifiable, Hashable {
    public let name: String
    public let detail: String
    public let tracks: [Track]
    public let artist: String
    public let year: Int?
    public let isCompilation: Bool

    public var id: String { name }

    public init(
        name: String,
        detail: String,
        tracks: [Track],
        artist: String,
        year: Int? = nil,
        isCompilation: Bool = false
    ) {
        self.name = name
        self.detail = detail
        self.tracks = tracks
        self.artist = artist
        self.year = year
        self.isCompilation = isCompilation
    }
}

/// Pure grouping for the album/artist browser. The order of groups and of the
/// tracks inside each group is deterministic, so the view can render without
/// any extra sorting state. Search filtering happens upstream.
public enum LibraryGrouping {
    public static func groups(_ tracks: [Track], by kind: TrackGroupKind) -> [TrackGroup] {
        switch kind {
        case .album: return albumGroups(tracks)
        case .albumArtist: return artistGroups(tracks, key: Self.effectiveAlbumArtist)
        case .artist: return artistGroups(tracks, key: { $0.artist })
        }
    }

    // MARK: - Albums

    private static func albumGroups(_ tracks: [Track]) -> [TrackGroup] {
        Dictionary(grouping: tracks, by: { $0.album })
            .map { album, tracks -> (group: TrackGroup, isUnknown: Bool) in
                let sorted = tracks.sorted(by: albumTrackOrder)
                let trackArtists = Set(sorted.map { $0.artist }.filter { !$0.isEmpty })
                let artist = displayArtist(of: sorted, trackArtists: trackArtists)
                let year = sorted.first(where: { $0.year != nil })?.year
                var parts = [artist]
                if let year { parts.append(String(year)) }
                parts.append(Lf("%d 首", sorted.count))
                let group = TrackGroup(
                    name: album.isEmpty ? L("未知专辑") : album,
                    detail: parts.joined(separator: " · "),
                    tracks: sorted,
                    artist: artist,
                    year: year,
                    isCompilation: trackArtists.count > 1
                )
                // 排序用原始 tag 是否为空判断，而不是比对 L("未知专辑")：
                // 本地化字符串随语言变，拿它当标识会在切换语言后误判。
                return (group, album.isEmpty)
            }
            .sorted { lhs, rhs in
                // 未知专辑 stays at the bottom; everything else alphabetical.
                switch (lhs.isUnknown, rhs.isUnknown) {
                case (true, false): return false
                case (false, true): return true
                default:
                    return lhs.group.name.localizedStandardCompare(rhs.group.name) == .orderedAscending
                }
            }
            .map(\.group)
    }

    /// The name an album is presented under. A single track artist wins — it
    /// also overrides a lazy 群星 tag on a one-artist album. Otherwise a
    /// consistent 专辑艺人 (albumArtist) tag names the album; several unlabeled
    /// artists mean a compilation (群星), and nothing at all is 未知艺人.
    private static func displayArtist(of tracks: [Track], trackArtists: Set<String>) -> String {
        if trackArtists.count == 1, let artist = trackArtists.first {
            return artist
        }
        let albumArtists = Set(tracks.compactMap { $0.albumArtist }.filter { !$0.isEmpty })
        if albumArtists.count == 1, let artist = albumArtists.first {
            return artist
        }
        return trackArtists.isEmpty ? L("未知艺人") : L("群星")
    }

    private static func albumTrackOrder(_ lhs: Track, _ rhs: Track) -> Bool {
        let lhsNumber = lhs.trackNumber
        let rhsNumber = rhs.trackNumber
        switch (lhsNumber, rhsNumber) {
        case (nil, nil): break
        case (nil, _?): return false
        case (_?, nil): return true
        case (let l?, let r?):
            if l != r { return l < r }
        }
        return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
    }

    // MARK: - Artists

    /// 专辑艺术家 tag when present, otherwise the track artist — so a
    /// piano album groups under its pianist, not 未知艺人.
    public static func effectiveAlbumArtist(_ track: Track) -> String {
        if let albumArtist = track.albumArtist, !albumArtist.isEmpty {
            return albumArtist
        }
        return track.artist
    }

    private static func artistGroups(_ tracks: [Track], key: (Track) -> String) -> [TrackGroup] {
        Dictionary(grouping: tracks, by: key)
            .map { artist, tracks -> (group: TrackGroup, isUnknown: Bool) in
                let sorted = tracks.sorted(by: artistTrackOrder)
                let albums = Set(sorted.map { $0.album }.filter { !$0.isEmpty }).count
                let name = artist.isEmpty ? L("未知艺人") : artist
                let group = TrackGroup(
                    name: name,
                    detail: [Lf("%d 张专辑", albums), Lf("%d 首", sorted.count)]
                        .joined(separator: " · "),
                    tracks: sorted,
                    artist: name
                )
                // 同 albumGroups：按原始 tag 判断，不比对本地化字符串。
                return (group, artist.isEmpty)
            }
            .sorted { lhs, rhs in
                // 未知艺人 stays at the bottom; everything else alphabetical.
                switch (lhs.isUnknown, rhs.isUnknown) {
                case (true, false): return false
                case (false, true): return true
                default:
                    return lhs.group.name.localizedStandardCompare(rhs.group.name) == .orderedAscending
                }
            }
            .map(\.group)
    }

    private static func artistTrackOrder(_ lhs: Track, _ rhs: Track) -> Bool {
        let albumOrder = lhs.album.localizedStandardCompare(rhs.album)
        if albumOrder != .orderedSame { return albumOrder == .orderedAscending }
        return albumTrackOrder(lhs, rhs)
    }
}

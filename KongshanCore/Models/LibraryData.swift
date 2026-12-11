import Foundation

public struct LibraryIndex: Codable {
    public var tracks: [Track]
    public var folders: [URL]
    /// Individual files imported on their own (dragged in / chosen in ⌘O),
    /// as opposed to whole imported folders. Kept separate so Settings can
    /// manage them independently and a rescan knows to re-scan them.
    public var files: [URL]
    /// Files the user removed from the library (从音乐库移除). A rescan never
    /// re-adds these, even when the file is still on disk; Settings lists them
    /// and re-adds only on explicit user action. Entries whose file no longer
    /// exists on disk are pruned by every scan.
    public var removedTracks: [Track]
    /// Version of the scan logic that produced this index. When it falls
    /// behind `LibraryScanner.scanVersion`, the next full rescan re-reads
    /// every file once (so metadata / cover improvements reach old rows),
    /// then the version is bumped and launches go incremental again.
    public var scanVersion: Int = 0

    public init(
        tracks: [Track] = [],
        folders: [URL] = [],
        files: [URL] = [],
        removedTracks: [Track] = [],
        scanVersion: Int = 0
    ) {
        self.tracks = tracks
        self.folders = folders
        self.files = files
        self.removedTracks = removedTracks
        self.scanVersion = scanVersion
    }

    private enum CodingKeys: String, CodingKey {
        case tracks
        case folders
        case files
        case removedTracks
        case scanVersion
    }

    /// `files`, `removedTracks` and `scanVersion` are newer fields; an index
    /// written by an older version loads with defaults so its scans behave as
    /// before (scanVersion 0 forces one full re-read after an upgrade).
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        tracks = try container.decode([Track].self, forKey: .tracks)
        folders = try container.decode([URL].self, forKey: .folders)
        files = try container.decodeIfPresent([URL].self, forKey: .files) ?? []
        removedTracks = try container.decodeIfPresent([Track].self, forKey: .removedTracks) ?? []
        scanVersion = try container.decodeIfPresent(Int.self, forKey: .scanVersion) ?? 0
    }
}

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

    public init(
        tracks: [Track] = [],
        folders: [URL] = [],
        files: [URL] = [],
        removedTracks: [Track] = []
    ) {
        self.tracks = tracks
        self.folders = folders
        self.files = files
        self.removedTracks = removedTracks
    }

    private enum CodingKeys: String, CodingKey {
        case tracks
        case folders
        case files
        case removedTracks
    }

    /// `files` and `removedTracks` are newer fields; an index written by an
    /// older version loads with empty lists so its scans behave as before.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        tracks = try container.decode([Track].self, forKey: .tracks)
        folders = try container.decode([URL].self, forKey: .folders)
        files = try container.decodeIfPresent([URL].self, forKey: .files) ?? []
        removedTracks = try container.decodeIfPresent([Track].self, forKey: .removedTracks) ?? []
    }
}

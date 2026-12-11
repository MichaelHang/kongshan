import Foundation

public struct ScanResult {
    public var tracks: [Track]
    public var unreadable: [URL]
    /// Paths whose size and modification time matched the caller's `known`
    /// map: their metadata was not re-read, and the store keeps the existing
    /// rows verbatim. Always disjoint from `tracks`.
    public var unchangedPaths: Set<String>
    /// Embedded artwork captured during the metadata read, keyed by path, so
    /// the store never re-reads a file just for its cover.
    public var artworkByPath: [String: Data]

    public init(
        tracks: [Track] = [],
        unreadable: [URL] = [],
        unchangedPaths: Set<String> = [],
        artworkByPath: [String: Data] = [:]
    ) {
        self.tracks = tracks
        self.unreadable = unreadable
        self.unchangedPaths = unchangedPaths
        self.artworkByPath = artworkByPath
    }
}

/// The store's snapshot of an indexed file, for the incremental skip: same
/// size and modification time → treated as unchanged, metadata not re-read.
public struct KnownFile: Hashable {
    public let fileSize: Int64
    public let modifiedAt: Date

    public init(fileSize: Int64, modifiedAt: Date) {
        self.fileSize = fileSize
        self.modifiedAt = modifiedAt
    }
}

/// Which extensions AVFoundation can open directly and which need the FFmpeg
/// fallback. The scanner and the transcode queue share this one list.
public enum AudioFormatSupport {
    public static let nativeExtensions: Set<String> = [
        "mp3", "m4a", "m4r", "aac", "wav", "aiff", "aif", "flac", "mp4", "alac",
    ]

    public static let fallbackExtensions: Set<String> = [
        "ape", "wma", "ogg", "oga", "opus", "wv", "tta", "dsf", "dff",
    ]

    public static let supportedExtensions: Set<String> =
        nativeExtensions.union(fallbackExtensions)

    public static func isNative(_ url: URL) -> Bool {
        nativeExtensions.contains(url.pathExtension.lowercased())
    }
}

public enum LibraryScanner {
    public static let supportedExtensions = AudioFormatSupport.supportedExtensions

    /// Bump when metadata or cover extraction improves: the next unscoped
    /// rescan re-reads every file once (the store gates on this), then the
    /// version is stored and launches go stat-only again.
    /// v2: stat-first incremental skip introduced.
    public static let scanVersion = 2

    /// At most this many AVFoundation metadata reads run at once. Unbounded
    /// task groups pushed RSS past 1 GB and CPU into the hundreds of percent
    /// on thousand-file imports. The store's cover pass shares this cap.
    static let maxConcurrentReads = 8

    /// Modification-time slack for the unchanged check. Both stat paths
    /// (attributesOfItem and URL resource values) read the same field, but a
    /// sub-second rounding difference would silently disable the skip, so the
    /// comparison allows two seconds — far tighter than any real edit.
    private static let modifiedAtSlack: TimeInterval = 2

    /// One enumerated file and its stat snapshot, taken during enumeration.
    struct ScannedFile {
        let url: URL
        let fileSize: Int64
        let modifiedAt: Date
    }

    public static func scan(
        folders: [URL],
        files: [URL] = [],
        known: [String: KnownFile] = [:],
        reader: MetadataReading = AVFoundationMetadataReader()
    ) async -> ScanResult {
        let manager = FileManager.default

        // Phase 1: enumerate and stat. Cheap — no file contents are read, and
        // the stat values ride along with the directory enumeration.
        var discovered = collectFiles(in: folders)
        for file in files {
            guard supportedExtensions.contains(file.pathExtension.lowercased()) else { continue }
            var isDirectory: ObjCBool = false
            guard manager.fileExists(atPath: file.path, isDirectory: &isDirectory),
                  !isDirectory.boolValue else { continue }
            let standardized = file.standardizedFileURL
            let attributes = try? manager.attributesOfItem(atPath: standardized.path)
            discovered.append(ScannedFile(
                url: standardized,
                fileSize: (attributes?[.size] as? NSNumber)?.int64Value ?? 0,
                modifiedAt: attributes?[.modificationDate] as? Date ?? .distantPast))
        }
        var seen = Set<String>()
        var urls: [ScannedFile] = []
        for file in discovered {
            guard seen.insert(file.url.path).inserted else { continue }
            urls.append(file)
        }
        urls.sort { $0.url.path < $1.url.path }

        // Phase 2: decide which native files need a metadata read at all.
        // Fallback formats are never read here (TrackFactory builds them from
        // filename + stat), so only native files participate in the skip.
        var unchangedPaths = Set<String>()
        var readTargets: [(index: Int, url: URL)] = []
        for (index, file) in urls.enumerated() {
            guard AudioFormatSupport.isNative(file.url) else { continue }
            let path = file.url.path
            if let entry = known[path],
               file.fileSize > 0,
               entry.fileSize == file.fileSize,
               abs(entry.modifiedAt.timeIntervalSince(file.modifiedAt)) <= modifiedAtSlack {
                unchangedPaths.insert(path)
                continue
            }
            readTargets.append((index, file.url))
        }

        // Phase 3: read metadata for the survivors, at most maxConcurrentReads
        // in flight; each completion feeds the next queued file.
        var byIndex: [Int: AudioMetadata] = [:]
        var artworkByPath: [String: Data] = [:]
        await withTaskGroup(of: (Int, AudioMetadata?).self) { group in
            var pending = readTargets.makeIterator()
            var inFlight = 0
            while inFlight < maxConcurrentReads, let target = pending.next() {
                group.addTask { (target.index, await reader.read(url: target.url)) }
                inFlight += 1
            }
            while let (index, metadata) = await group.next() {
                if let metadata {
                    byIndex[index] = metadata
                    if let artwork = metadata.artworkData {
                        artworkByPath[urls[index].url.path] = artwork
                    }
                }
                if let target = pending.next() {
                    group.addTask { (target.index, await reader.read(url: target.url)) }
                }
            }
        }

        var tracks: [Track] = []
        var unreadable: [URL] = []
        for (index, file) in urls.enumerated() {
            // Stat-matched files were not read; the store keeps their rows.
            if unchangedPaths.contains(file.url.path) { continue }
            if AudioFormatSupport.isNative(file.url) {
                if let metadata = byIndex[index] {
                    tracks.append(TrackFactory.make(url: file.url, metadata: metadata))
                } else {
                    unreadable.append(file.url)
                }
            } else {
                tracks.append(TrackFactory.make(url: file.url, metadata: nil))
            }
        }
        return ScanResult(
            tracks: tracks,
            unreadable: unreadable,
            unchangedPaths: unchangedPaths,
            artworkByPath: artworkByPath)
    }

    private static func collectFiles(in folders: [URL]) -> [ScannedFile] {
        let manager = FileManager.default
        var files: [ScannedFile] = []
        for folder in folders {
            guard let enumerator = manager.enumerator(
                at: folder,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else { continue }

            for case let url as URL in enumerator {
                guard supportedExtensions.contains(url.pathExtension.lowercased()) else { continue }
                let values = try? url.resourceValues(
                    forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey])
                if let values, values.isRegularFile == false {
                    continue
                }
                files.append(ScannedFile(
                    url: url.standardizedFileURL,
                    fileSize: Int64(values?.fileSize ?? 0),
                    modifiedAt: values?.contentModificationDate ?? .distantPast))
            }
        }
        return files
    }
}

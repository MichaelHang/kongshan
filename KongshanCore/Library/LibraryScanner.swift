import Foundation

public struct ScanResult {
    public var tracks: [Track]
    public var unreadable: [URL]

    public init(tracks: [Track] = [], unreadable: [URL] = []) {
        self.tracks = tracks
        self.unreadable = unreadable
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

    public static func scan(
        folders: [URL],
        files: [URL] = [],
        reader: MetadataReading = AVFoundationMetadataReader()
    ) async -> ScanResult {
        var urls = collectFiles(in: folders)
        // 单独导入的文件也纳入扫描。校验它仍在磁盘上、是普通文件、格式受支持，
        // 且与文件夹扫描结果去重（文件可能位于某个已导入文件夹内）。
        let manager = FileManager.default
        for file in files {
            guard supportedExtensions.contains(file.pathExtension.lowercased()) else { continue }
            var isDirectory: ObjCBool = false
            guard manager.fileExists(atPath: file.path, isDirectory: &isDirectory),
                  !isDirectory.boolValue else { continue }
            urls.append(file.standardizedFileURL)
        }
        urls = Array(Set(urls)).sorted { $0.path < $1.path }

        var byIndex: [Int: AudioMetadata] = [:]
        await withTaskGroup(of: (Int, AudioMetadata?).self) { group in
            for (index, url) in urls.enumerated()
            where AudioFormatSupport.isNative(url) {
                group.addTask {
                    (index, await reader.read(url: url))
                }
            }
            for await (index, metadata) in group {
                if let metadata { byIndex[index] = metadata }
            }
        }

        var tracks: [Track] = []
        var unreadable: [URL] = []
        for (index, url) in urls.enumerated() {
            if AudioFormatSupport.isNative(url) {
                if let metadata = byIndex[index] {
                    tracks.append(TrackFactory.make(url: url, metadata: metadata))
                } else {
                    unreadable.append(url)
                }
            } else {
                tracks.append(TrackFactory.make(url: url, metadata: nil))
            }
        }
        return ScanResult(tracks: tracks, unreadable: unreadable)
    }

    private static func collectFiles(in folders: [URL]) -> [URL] {
        let manager = FileManager.default
        var urls: [URL] = []
        var seen = Set<URL>()
        for folder in folders {
            guard let enumerator = manager.enumerator(
                at: folder,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else { continue }

            for case let url as URL in enumerator {
                guard supportedExtensions.contains(url.pathExtension.lowercased()) else { continue }
                if let values = try? url.resourceValues(forKeys: [.isRegularFileKey]),
                   values.isRegularFile == false {
                    continue
                }
                let standardized = url.standardizedFileURL
                guard seen.insert(standardized).inserted else { continue }
                urls.append(standardized)
            }
        }
        return urls
    }
}

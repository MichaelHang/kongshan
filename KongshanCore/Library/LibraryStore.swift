import Foundation

/// Why a folder rename was refused. Messages are user-facing (Chinese) so the
/// caller can surface `localizedDescription` directly.
public enum FolderRenameError: LocalizedError {
    case invalidName
    case destinationExists(String)

    public var errorDescription: String? {
        switch self {
        case .invalidName:
            return L("文件夹名称不能为空，也不能包含“/”或“:”。")
        case .destinationExists(let name):
            return Lf("已存在同名文件夹：%@。", name)
        }
    }
}

/// What a scan changed, so the UI can summarize it ("added 3, removed 2").
public struct ScanReport: Equatable {
    public let added: Int
    public let removed: Int
    public init(added: Int, removed: Int) {
        self.added = added
        self.removed = removed
    }
    public static let empty = ScanReport(added: 0, removed: 0)
}

/// 单独导入文件的结果。`added` 是新进入曲库的曲目数，`duplicates` 是因
/// 「已在曲库 / 已被某导入文件夹覆盖」而跳过的文件数，供 UI 提示"已存在"。
public struct FileImportReport: Equatable {
    public let added: Int
    public let duplicates: Int
    public init(added: Int, duplicates: Int) {
        self.added = added
        self.duplicates = duplicates
    }
}

/// Owns the in-memory library and persists it through `IndexStore`.
/// Rescans are incremental: unchanged files keep their `Track` untouched,
/// changed files keep their `id`, and vanished files are removed from the
/// index (so playlists drop them too). Files the user removed from the
/// library are remembered and never re-added while they still exist on disk.
///
/// Main-actor isolated: views read `index` directly, while the expensive
/// scanning and metadata work is awaited inside nonisolated helpers.
@MainActor
public final class LibraryStore {
    public var index: LibraryIndex
    public var playlists: [Playlist]
    public var settings: AppSettings

    /// Files under the imported folders that could not be read on the last scan.
    public private(set) var unreadableURLs: [URL] = []
    /// Last persistence failure, for diagnostics in the settings screen.
    public private(set) var lastError: Error?
    /// User-facing notice when a load had to recover from `.bak` or fall
    /// back to defaults, so corruption is never silent.
    public private(set) var recoveryNotice: String?

    public var missingTracks: [Track] {
        index.tracks.filter(\.isMissing)
    }

    /// Removed files that are still on disk, so Settings can re-add them.
    public var removedTracks: [Track] {
        index.removedTracks
    }

    private let directory: URL
    private let store: IndexStore
    private let manager: FileManager

    private var coversDirectory: URL {
        directory.appendingPathComponent("covers", isDirectory: true)
    }

    public init(directory: URL, manager: FileManager = .default) {
        self.directory = directory
        self.manager = manager
        self.store = IndexStore(directory: directory, manager: manager)
        self.index = LibraryIndex()
        self.playlists = []
        self.settings = AppSettings()
    }

    public func load() {
        let indexResult = store.loadIndexOutcome()
        index = indexResult.value
        let playlistsResult = store.loadPlaylistsOutcome()
        playlists = playlistsResult.value
        let settingsResult = store.loadSettingsOutcome()
        settings = settingsResult.value
        recoveryNotice = Self.recoveryNotice([
            (L("曲库"), indexResult.source),
            (L("播放列表"), playlistsResult.source),
            (L("设置"), settingsResult.source),
        ])
        normalizeIndexMojibake()
        normalizeIndexURLs()
    }

    /// 把索引里所有 URL 统一标准化并落盘（老版本索引可能存过未标准化的
    /// 路径）。之后热路径（设置面板每行渲染、移除文件夹/单曲的前缀比对）
    /// 直接用 `url.path` 比较，不再逐次 `standardizedFileURL`——那是对
    /// 1548 首每行 5ms 级的重复开销。
    private func normalizeIndexURLs() {
        var changed = false
        func fix(_ url: URL) -> URL {
            let standardized = url.standardizedFileURL
            if standardized != url { changed = true }
            return standardized
        }
        index.folders = index.folders.map(fix)
        index.files = index.files.map(fix)
        for position in index.tracks.indices {
            index.tracks[position].url = fix(index.tracks[position].url)
        }
        for position in index.removedTracks.indices {
            index.removedTracks[position].url = fix(index.removedTracks[position].url)
        }
        if changed {
            saveIndex()
        }
    }

    /// A rescan keeps unchanged rows verbatim, so an index written before
    /// `TrackFactory` repaired mojibake would stay garbled forever. Repair the
    /// display strings once at load and persist the healed index.
    private func normalizeIndexMojibake() {
        var changed = false
        for position in index.tracks.indices {
            var track = index.tracks[position]
            let title = Self.repaired(track.title)
            let artist = Self.repaired(track.artist)
            let album = Self.repaired(track.album)
            let albumArtist = track.albumArtist.map(Self.repaired)
            guard title != track.title
                    || artist != track.artist
                    || album != track.album
                    || albumArtist != track.albumArtist else { continue }
            track.title = title
            track.artist = artist
            track.album = album
            track.albumArtist = albumArtist
            index.tracks[position] = track
            changed = true
        }
        if changed {
            saveIndex()
        }
    }

    private static func repaired(_ text: String) -> String {
        MojibakeRepair.repaired(text) ?? text
    }

    private static func recoveryNotice(
        _ sources: [(name: String, source: IndexStore.LoadSource)]
    ) -> String? {
        let backedUp = sources.filter { $0.source == .backup }.map(\.name)
        let unreadable = sources.filter { $0.source == .unreadable }.map(\.name)
        var parts: [String] = []
        if !backedUp.isEmpty {
            parts.append(Lf("%@已从备份恢复", backedUp.joined(separator: "/")))
        }
        if !unreadable.isEmpty {
            parts.append(Lf("%@无法读取，已使用默认数据", unreadable.joined(separator: "/")))
        }
        return parts.isEmpty ? nil : parts.joined(separator: L("；")) + L("。")
    }

    /// Settings are written through the store that owns them, so `AppModel`
    /// never needs a second `IndexStore` competing for the same file.
    public func saveSettings() {
        do {
            try store.saveSettings(settings)
            lastError = nil
        } catch {
            lastError = error
        }
    }

    @discardableResult
    public func addFolder(
        _ url: URL,
        reader: MetadataReading = AVFoundationMetadataReader()
    ) async -> ScanReport {
        let folder = url.standardizedFileURL
        if !index.folders.contains(where: { $0.standardizedFileURL == folder }) {
            index.folders.append(folder)
        }
        // 这个文件夹现在会覆盖其中所有单曲：从 files 里去掉这些条目，
        // 它们的曲目归文件夹管理，设置面板的单曲列表不再重复显示。
        let prefix = folder.path + "/"
        let becameCovered = index.files.filter {
            $0.standardizedFileURL.path.hasPrefix(prefix)
        }
        if !becameCovered.isEmpty {
            index.files.removeAll { $0.standardizedFileURL.path.hasPrefix(prefix) }
            saveIndex()
        }
        return await rescan(reader: reader)
    }

    /// 该文件是否落在某个已导入文件夹内（由文件夹管理，不该单独列出）。
    /// 热路径：设置面板每次渲染对每个单曲调用，靠 load() 时的
    /// normalizeIndexURLs() 保证索引已标准化，这里不再逐次标准化。
    public func isCoveredByFolder(_ url: URL) -> Bool {
        let path = url.path
        return index.folders.contains { path.hasPrefix($0.path + "/") }
    }

    /// 单独导入若干文件（拖入单曲 / ⌘O 选文件）。已存在或被文件夹覆盖的
    /// 文件计入 `duplicates` 并跳过；其余加入 `index.files` 后增量重扫。
    @discardableResult
    public func addFiles(
        _ urls: [URL],
        reader: MetadataReading = AVFoundationMetadataReader()
    ) async -> FileImportReport {
        let existingPaths = Set(index.tracks.map { $0.url.standardizedFileURL.path })
        var duplicates = 0
        var fresh: [URL] = []
        for url in urls {
            let file = url.standardizedFileURL
            let path = file.path
            // 被文件夹覆盖、已在曲库、已登记为单曲 → 视为"已存在"。
            if isCoveredByFolder(file)
                || existingPaths.contains(path)
                || index.files.contains(where: { $0.standardizedFileURL.path == path }) {
                duplicates += 1
                continue
            }
            fresh.append(file)
        }
        guard !fresh.isEmpty else { return FileImportReport(added: 0, duplicates: duplicates) }
        index.files.append(contentsOf: fresh)
        saveIndex()
        // 只扫这次新登记的文件：拖入一首单曲不该把整个曲库重扫一遍。其他
        // 路径的行原样保留，有没有文件消失交给每次启动的全量重扫去发现。
        let report = await rescan(folders: [], files: fresh, scoped: true, reader: reader)
        return FileImportReport(added: report.added, duplicates: duplicates)
    }

    /// 从单曲管理里移除一个文件：注销其 URL 并从曲库删掉曲目（含播放列表
    /// 引用与封面）。URL 已从 `index.files` 去掉，下次 rescan 不会再扫到它，
    /// 所以不必记入 `removedTracks`——这样用户之后重新拖入同一首时能再次加入。
    public func removeFile(_ url: URL) {
        let file = url.standardizedFileURL
        index.files.removeAll { $0.standardizedFileURL == file }
        removeTracks { $0.url.standardizedFileURL == file }
    }

    /// Removes a folder and the tracks that live inside it. Playlist entries for
    /// those tracks are pruned because the user explicitly removed the folder.
    ///
    /// Nested folders imported on their own are removed too: their tracks share
    /// the prefix (and are dropped below), so leaving the folder registered
    /// would silently re-import those tracks on the next rescan.
    public func removeFolder(_ url: URL) {
        let folder = url.standardizedFileURL
        let prefix = folder.path + "/"
        index.folders.removeAll {
            let path = $0.standardizedFileURL.path
            return path == folder.path || path.hasPrefix(prefix)
        }
        // 单独登记且位于该文件夹内的文件也随之注销，否则下次 rescan 会
        // 把它们当成单曲重新加回，违背"移除文件夹"的语义。
        index.files.removeAll { $0.standardizedFileURL.path.hasPrefix(prefix) }
        unreadableURLs.removeAll { $0.standardizedFileURL.path.hasPrefix(prefix) }
        removeTracks { $0.url.standardizedFileURL.path.hasPrefix(prefix) }
    }

    /// Renames an imported folder on disk and rewrites every URL that lived
    /// under it. Track IDs, metadata and playlist membership are preserved,
    /// so the rename is invisible to playback history.
    ///
    /// The directory move happens first; if persisting the updated index
    /// fails, the move is rolled back so disk and index stay in sync.
    @discardableResult
    public func renameFolder(at url: URL, toName name: String) throws -> URL {
        let source = url.standardizedFileURL
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed != ".",
              trimmed != "..",
              !trimmed.contains("/"),
              !trimmed.contains(":") else {
            throw FolderRenameError.invalidName
        }
        let destination = source.deletingLastPathComponent()
            .appendingPathComponent(trimmed, isDirectory: true)
        guard !manager.fileExists(atPath: destination.path) else {
            throw FolderRenameError.destinationExists(trimmed)
        }

        try manager.moveItem(at: source, to: destination)

        let sourcePrefix = source.path + "/"
        let destinationPrefix = destination.path + "/"
        func relocated(_ url: URL) -> URL? {
            let path = url.standardizedFileURL.path
            guard path.hasPrefix(sourcePrefix) else { return nil }
            return URL(fileURLWithPath: destinationPrefix + path.dropFirst(sourcePrefix.count))
        }

        let originalIndex = index
        let originalUnreadable = unreadableURLs

        if let position = index.folders.firstIndex(where: { $0.standardizedFileURL == source }) {
            index.folders[position] = destination
        }
        for position in index.tracks.indices {
            if let newURL = relocated(index.tracks[position].url) {
                index.tracks[position].url = newURL
            }
        }
        unreadableURLs = unreadableURLs.map { relocated($0) ?? $0 }

        do {
            // Atomic write; throws before touching the current file if the
            // temporary copy cannot be written.
            try store.saveIndex(index)
            lastError = nil
        } catch {
            index = originalIndex
            unreadableURLs = originalUnreadable
            try? manager.moveItem(at: destination, to: source)
            lastError = error
            throw error
        }
        savePlaylists()
        return destination
    }

    @discardableResult
    public func rescan(reader: MetadataReading = AVFoundationMetadataReader()) async -> ScanReport {
        await rescan(folders: index.folders, files: index.files, scoped: false, reader: reader)
    }

    /// Rescans one imported folder. Tracks outside it are left exactly as they
    /// were, so refreshing one folder never marks unrelated files missing.
    @discardableResult
    public func rescan(
        folder: URL,
        reader: MetadataReading = AVFoundationMetadataReader()
    ) async -> ScanReport {
        let folder = folder.standardizedFileURL
        guard index.folders.contains(where: { $0.standardizedFileURL == folder }) else {
            return .empty
        }
        return await rescan(folders: [folder], files: [], scoped: true, reader: reader)
    }

    private func rescan(
        folders: [URL],
        files: [URL],
        scoped: Bool,
        reader: MetadataReading
    ) async -> ScanReport {
        guard !folders.isEmpty || !files.isEmpty else {
            if !scoped { unreadableURLs = [] }
            return .empty
        }

        let prefixes = folders.map { $0.standardizedFileURL.path + "/" }
        func inScope(_ url: URL) -> Bool {
            !scoped || prefixes.contains { url.standardizedFileURL.path.hasPrefix($0) }
        }

        // 增量跳过：大小和修改时间与索引一致的文件只做 stat，不重读元数据。
        // 扫描版本落后时强制全量重读一次（让元数据 / 封面提取的改进触达已
        // 入库的文件），扫完把版本写回，之后的启动恢复纯增量。
        let forceFullRead = !scoped && index.scanVersion != LibraryScanner.scanVersion
        var known: [String: KnownFile] = [:]
        if !forceFullRead {
            for track in index.tracks {
                known[track.url.standardizedFileURL.path] = KnownFile(
                    fileSize: track.fileSize, modifiedAt: track.modifiedAt)
            }
        }

        // 回退格式（ape 等）的时长靠 ffprobe 补：有 ffmpeg 才找 ffprobe，
        // 找不到就维持时长 0，其余逻辑不变。
        let ffmpegURL = FFmpegLocator.find(customPath: settings.ffmpegPath)
        let ffprobe = ffmpegURL.flatMap { FFmpegLocator.ffprobe(for: $0) }
        let result = await LibraryScanner.scan(
            folders: folders, files: files, known: known, reader: reader, ffprobe: ffprobe)
        if forceFullRead { index.scanVersion = LibraryScanner.scanVersion }
        unreadableURLs = scoped
            ? unreadableURLs.filter { !inScope($0) } + result.unreadable
            : result.unreadable
        let unreadablePaths = Set(result.unreadable.map { $0.standardizedFileURL.path })

        var existingByPath: [String: Track] = [:]
        for track in index.tracks {
            existingByPath[track.url.standardizedFileURL.path] = track
        }
        // Files the user removed stay ignored as long as they are still on disk.
        let removedPaths = Set(index.removedTracks.map { $0.url.standardizedFileURL.path })

        var scannedPaths = Set<String>()
        var newPaths = Set<String>()
        var kept: [Track] = []
        var rebuild: [Track] = []

        // stat 一致的行原样保留。按索引顺序加入，歌曲视图的顺序在多次启动
        // 之间保持稳定。
        for track in index.tracks {
            let path = track.url.standardizedFileURL.path
            guard result.unchangedPaths.contains(path) else { continue }
            scannedPaths.insert(path)
            var keep = track
            keep.isMissing = false
            kept.append(keep)
        }

        for scanned in result.tracks {
            let path = scanned.url.standardizedFileURL.path
            scannedPaths.insert(path)
            guard let existing = existingByPath.removeValue(forKey: path) else {
                guard !removedPaths.contains(path) else { continue }
                newPaths.insert(path)
                rebuild.append(scanned)
                continue
            }
            // 正常情况下 stat 一致的原生文件已被扫描器跳过，走不到这里；这个
            // 分支现在只接住回退格式（ape 等，构建本来就便宜，不改它们）。
            let sameSize = existing.fileSize == scanned.fileSize
            let sameTime = existing.modifiedAt == scanned.modifiedAt
            let unchanged = sameSize && sameTime
            if unchanged && existing.artworkFileName != nil {
                var keep = existing
                keep.isMissing = false
                kept.append(keep)
            } else {
                var updated = scanned
                updated.id = existing.id
                updated.artworkFileName = existing.artworkFileName
                rebuild.append(updated)
            }
        }

        // Rename/move detection: a vanished row whose file size *and*
        // modification date match exactly one newly discovered path is the
        // same file under a new name. Reusing the row keeps its id, metadata
        // and playlist entries, and suppresses the new path as a duplicate.
        // Zero or several candidates leave the old row missing (ambiguous).
        struct FileFingerprint: Hashable {
            let size: Int64
            let modified: Date
        }
        func fingerprint(_ track: Track) -> FileFingerprint {
            FileFingerprint(size: track.fileSize, modified: track.modifiedAt)
        }

        var newByFingerprint: [FileFingerprint: [String]] = [:]
        var newTrackByPath: [String: Track] = [:]
        for track in rebuild where newPaths.contains(track.url.standardizedFileURL.path) {
            let path = track.url.standardizedFileURL.path
            newByFingerprint[fingerprint(track), default: []].append(path)
            newTrackByPath[path] = track
        }
        var missingByFingerprint: [FileFingerprint: [UUID]] = [:]
        for track in index.tracks {
            let path = track.url.standardizedFileURL.path
            guard !scannedPaths.contains(path),
                  inScope(track.url),
                  !unreadablePaths.contains(path) else { continue }
            missingByFingerprint[fingerprint(track), default: []].append(track.id)
        }
        var renamedURLs: [UUID: URL] = [:]
        var consumedPaths = Set<String>()
        for (key, paths) in newByFingerprint {
            guard paths.count == 1,
                  let missing = missingByFingerprint[key],
                  missing.count == 1,
                  let id = missing.first,
                  let track = newTrackByPath[paths[0]] else { continue }
            renamedURLs[id] = track.url
            consumedPaths.insert(paths[0])
        }
        if !consumedPaths.isEmpty {
            rebuild.removeAll { consumedPaths.contains($0.url.standardizedFileURL.path) }
        }

        // 封面随扫描的元数据读取一并带回（artworkByPath）；只有扫描结果里
        // 没有封面的文件才在这里补读——对 AVFoundation 打不开的回退格式这是
        // 一次立刻返回的空读。stat 一致的文件根本不会走到这里。
        let artwork = await artworkData(for: rebuild, preloaded: result.artworkByPath, reader: reader)
        let rebuilt = rebuild.map { track -> Track in
            var track = track
            if let data = artwork[track.url.standardizedFileURL.path],
               let name = saveArtwork(data, for: track.id) {
                track.artworkFileName = name
            }
            return track
        }

        var tracks = kept + rebuilt
        var autoRemovedIDs: [UUID] = []
        for track in index.tracks where !scannedPaths.contains(track.url.standardizedFileURL.path) {
            var track = track
            if let newURL = renamedURLs[track.id] {
                // Rename/move match: reuse the row under its new path.
                track.url = newURL
                track.isMissing = false
                tracks.append(track)
            } else if inScope(track.url),
                      !unreadablePaths.contains(track.url.standardizedFileURL.path) {
                // The file no longer exists where the scan looked for it. The
                // user asked for vanished files to be removed automatically, so
                // the row is dropped (and its playlist entries and cover with
                // it) instead of being kept as a missing stub. A folder-scoped
                // rescan only judges files it actually scanned; anything
                // outside the folder is carried over untouched.
                autoRemovedIDs.append(track.id)
                deleteArtwork(track)
            } else {
                tracks.append(track)
            }
        }
        index.tracks = tracks
        if !autoRemovedIDs.isEmpty {
            let ids = Set(autoRemovedIDs)
            playlists = playlists.map { playlist in
                var playlist = playlist
                playlist.trackIDs.removeAll { ids.contains($0) }
                return playlist
            }
            savePlaylists()
        }
        // Removed files that have since been deleted from disk are no longer
        // re-addable; forget them so the Settings list stays accurate.
        let survivingRemoved = index.removedTracks.filter {
            manager.fileExists(atPath: $0.url.standardizedFileURL.path)
        }
        if survivingRemoved.count != index.removedTracks.count {
            index.removedTracks = survivingRemoved
        }
        // 单独导入的文件若已从磁盘消失，其曲目已在上面被移除；注销登记，
        // 避免它一直留在设置面板的单曲列表里。
        let survivingFiles = index.files.filter {
            manager.fileExists(atPath: $0.standardizedFileURL.path)
        }
        if survivingFiles.count != index.files.count {
            index.files = survivingFiles
        }
        saveIndex()
        // Rename/move matches are the same file under a new path, so they are
        // neither an addition nor a removal from the user's point of view.
        let added = newPaths.subtracting(consumedPaths).count
        return ScanReport(added: added, removed: autoRemovedIDs.count)
    }

    public func updateTrack(_ track: Track) {
        guard let position = index.tracks.firstIndex(where: { $0.id == track.id }) else { return }
        index.tracks[position] = track
        saveIndex()
    }

    /// Fills in durations read by ffprobe after a scan. Tracks that already
    /// know their duration are left alone, and one save covers the batch.
    public func updateDurations(_ durations: [UUID: TimeInterval]) {
        guard !durations.isEmpty else { return }
        var changed = false
        for position in index.tracks.indices {
            guard let duration = durations[index.tracks[position].id],
                  duration > 0,
                  index.tracks[position].duration <= 0 else { continue }
            index.tracks[position].duration = duration
            changed = true
        }
        if changed {
            saveIndex()
        }
    }

    /// Points tracks at new file locations after an organize (or its undo).
    /// IDs and playlist membership are untouched, so playlists keep working.
    /// Keys are matched standardized, and one save covers the whole batch.
    public func updateTrackURLs(_ mapping: [URL: URL]) {
        guard !mapping.isEmpty else { return }
        var normalized: [URL: URL] = [:]
        for (source, destination) in mapping {
            normalized[source.standardizedFileURL] = destination.standardizedFileURL
        }

        var changed = false
        for position in index.tracks.indices {
            let current = index.tracks[position].url.standardizedFileURL
            guard let destination = normalized[current] else { continue }
            index.tracks[position].url = destination
            index.tracks[position].isMissing = false
            changed = true
        }
        if changed {
            saveIndex()
        }
    }

    /// Adds imported folders so files organized into a new root survive the
    /// next rescan. Returns true when `index.folders` changed.
    @discardableResult
    public func ensureFoldersCovering(_ urls: [URL]) -> Bool {
        var folders = index.folders
        var changed = false
        for url in urls {
            let updated = FolderCoverage.ensureCovered(destination: url, folders: folders)
            if updated != folders {
                folders = updated
                changed = true
            }
        }
        guard changed else { return false }
        index.folders = folders
        saveIndex()
        return true
    }

    public func removeMissingTracks() {
        removeTracks { $0.isMissing }
    }

    /// Removes a single row (used by the missing-file list) and prunes any
    /// playlist entries that pointed at it.
    public func removeTrack(id: UUID) {
        removeTracks { $0.id == id }
    }

    /// Removes several rows in one save. Files on disk are never touched.
    public func removeTracks(ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        // 从音乐库移除 is the user saying "never scan this file back in": the
        // rows are remembered so a later rescan ignores them while the file is
        // still on disk, and Settings can re-add them on request.
        removeTracks(where: { ids.contains($0.id) }, recordRemoved: true)
    }

    /// Re-adds a previously removed file. The path leaves `removedTracks` and
    /// the containing folder is scanned (or imported, if the file sits outside
    /// every imported folder). The row is re-inserted under its original id
    /// first, so the incremental rescan keeps it (and refreshes metadata only
    /// if the file actually changed since it was removed).
    public func reAddRemovedTrack(
        _ track: Track,
        reader: MetadataReading = AVFoundationMetadataReader()
    ) async {
        let path = track.url.standardizedFileURL.path
        index.removedTracks.removeAll { $0.url.standardizedFileURL.path == path }
        if !index.tracks.contains(where: { $0.url.standardizedFileURL.path == path }) {
            var restored = track
            restored.isMissing = false
            index.tracks.append(restored)
        }
        saveIndex()
        let covers = index.folders.contains {
            path.hasPrefix($0.standardizedFileURL.path + "/")
        }
        if covers {
            await rescan(reader: reader)
        } else {
            await addFolder(track.url.deletingLastPathComponent(), reader: reader)
        }
    }

    // MARK: - Private

    private func removeTracks(where predicate: (Track) -> Bool, recordRemoved: Bool = false) {
        let removed = index.tracks.filter(predicate)
        if !removed.isEmpty {
            let ids = Set(removed.map(\.id))
            index.tracks.removeAll { ids.contains($0.id) }
            playlists = playlists.map { playlist in
                var playlist = playlist
                playlist.trackIDs.removeAll { ids.contains($0) }
                return playlist
            }
            for track in removed {
                deleteArtwork(track)
            }
            if recordRemoved {
                // Only files that still exist on disk can be re-added later.
                for track in removed where manager.fileExists(atPath: track.url.standardizedFileURL.path) {
                    let path = track.url.standardizedFileURL.path
                    guard !index.removedTracks.contains(where: { $0.url.standardizedFileURL.path == path })
                    else { continue }
                    index.removedTracks.append(track)
                }
            }
        }
        saveIndex()
        if !removed.isEmpty {
            savePlaylists()
        }
    }

    private func saveIndex() {
        do {
            try store.saveIndex(index)
            lastError = nil
        } catch {
            lastError = error
        }
    }

    /// Single writer for `playlists.json`: `AppModel` syncs its `PlaylistStore`
    /// back into `playlists` and calls this, so no second `IndexStore` exists.
    public func savePlaylists() {
        do {
            try store.savePlaylists(playlists)
            lastError = nil
        } catch {
            lastError = error
        }
    }

    /// Cached cover for a track, when the artwork file still exists.
    public func artworkURL(for track: Track) -> URL? {
        guard let name = track.artworkFileName else { return nil }
        let url = coversDirectory.appendingPathComponent(name)
        return manager.fileExists(atPath: url.path) ? url : nil
    }

    /// Replaces or removes the cached cover after a tag edit, so the list shows
    /// the new artwork without a full rescan. `nil` deletes the cached file.
    public func setArtwork(_ data: Data?, for trackID: UUID) {
        guard let position = index.tracks.firstIndex(where: { $0.id == trackID }) else { return }
        var track = index.tracks[position]
        if let data {
            guard let name = saveArtwork(data, for: trackID) else { return }
            track.artworkFileName = name
        } else {
            deleteArtwork(track)
            track.artworkFileName = nil
        }
        index.tracks[position] = track
        saveIndex()
    }

    /// Cover bytes for `rebuild` rows. Everything the scan already extracted
    /// arrives in `preloaded`; only the rest is read here, with the same
    /// bounded concurrency as the scanner (unbounded groups spiked memory on
    /// thousand-file imports).
    private func artworkData(
        for tracks: [Track],
        preloaded: [String: Data],
        reader: MetadataReading
    ) async -> [String: Data] {
        let pending = tracks.filter { preloaded[$0.url.standardizedFileURL.path] == nil }
        guard !pending.isEmpty else { return preloaded }
        var result = preloaded
        await withTaskGroup(of: (String, Data?).self) { group in
            var remaining = pending.makeIterator()
            var inFlight = 0
            // Return whether work was actually scheduled. If `pending` runs out
            // before the in-flight cap is reached, the priming loop must stop —
            // a void addNext() leaves inFlight below the cap and spins forever.
            @discardableResult
            func addNext() -> Bool {
                guard let track = remaining.next() else { return false }
                let url = track.url
                group.addTask { (url.standardizedFileURL.path, await reader.read(url: url)?.artworkData) }
                inFlight += 1
                return true
            }
            while inFlight < LibraryScanner.maxConcurrentReads, addNext() {}
            for await (path, data) in group {
                if let data { result[path] = data }
                inFlight -= 1
                addNext()
            }
        }
        return result
    }

    @discardableResult
    private func saveArtwork(_ data: Data, for id: UUID) -> String? {
        let name = "\(id.uuidString).jpg"
        do {
            try manager.createDirectory(at: coversDirectory, withIntermediateDirectories: true)
            try data.write(to: coversDirectory.appendingPathComponent(name), options: .atomic)
            return name
        } catch {
            lastError = error
            return nil
        }
    }

    private func deleteArtwork(_ track: Track) {
        guard let name = track.artworkFileName else { return }
        try? manager.removeItem(at: coversDirectory.appendingPathComponent(name))
    }
}

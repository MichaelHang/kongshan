import Foundation

public enum TranscodeError: Error, Equatable {
    case ffmpegMissing
    case failed(String)
    /// 被更新的点播抢占或切歌取消，调用方按取消静默处理即可。
    case cancelled
}

extension TranscodeError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .ffmpegMissing:
            return L("未找到 FFmpeg")
        case .failed(let message):
            return message
        case .cancelled:
            return L("已取消")
        }
    }
}

/// Serial background transcoder. One ffmpeg process at a time; a playback
/// request jumps queued background work, and identical tracks share a job so
/// a source is never decoded twice.
///
/// 正在跑的后台任务可以被点播抢占：新点播到达时立即终止后台 ffmpeg，临时
/// 文件由收尾路径清理，被抢占的任务不重新排队（预热会按收听顺序再来）。
/// model 在切歌时也会对上一首调用 cancel(_:)，把没人等的转码停掉。
public final class TranscodeQueue {
    private final class Job {
        let track: Track
        var waiters: [CheckedContinuation<URL, Error>] = []
        var isPriority = false

        init(track: Track) {
            self.track = track
        }
    }

    /// 转码缓存的磁盘上限。超过后从最旧的文件开始删，削到容量的 3/4。
    /// 缓存可再生，自动清理不需要设置界面；上限调这个常量即可。
    static let cacheByteCap: Int64 = 10 * 1024 * 1024 * 1024

    private let cacheRoot: URL
    private let worker = DispatchQueue(label: "com.local.kongshan.transcode", qos: .utility)
    private let lock = NSLock()
    private var ffmpeg: URL?
    private var jobs: [String: Job] = [:]
    private var priorityKeys: [String] = []
    private var backgroundKeys: [String] = []
    private var activeKey: String?
    /// 正在跑的 ffmpeg 进程，抢占 / 取消时用来终止。锁内读写。
    private var activeProcess: Process?

    public init(cacheRoot: URL, ffmpeg: URL?) {
        self.cacheRoot = cacheRoot
        self.ffmpeg = ffmpeg
        try? FileManager.default.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
    }

    public var isProcessing: Bool {
        lock.lock()
        defer { lock.unlock() }
        return activeKey != nil
    }

    /// The configured binary can change from the settings screen; the queue
    /// keeps its pending work.
    public func updateFFmpeg(_ url: URL?) {
        lock.lock()
        ffmpeg = url
        lock.unlock()
    }

    public func cachedURL(for track: Track) -> URL? {
        let url = TranscodeCache.cacheURL(for: track, root: cacheRoot)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Fire-and-forget work: scanned tracks use `priority: false`, while a
    /// play request uses the high-priority queue.
    public func enqueue(_ track: Track, priority: Bool) {
        guard cachedURL(for: track) == nil, currentFFmpeg() != nil else { return }
        let key = cacheKey(track)

        lock.lock()
        if let job = jobs[key] {
            if priority {
                promoteLocked(key, job: job)
            }
        } else {
            let job = Job(track: track)
            job.isPriority = priority
            jobs[key] = job
            if priority {
                priorityKeys.append(key)
            } else {
                backgroundKeys.append(key)
            }
        }
        if priority {
            preemptBackgroundLocked()
        }
        lock.unlock()

        startNextIfIdle()
    }

    /// Returns the cached file, waiting for a running/queued transcode. This is
    /// the playback path, so the request is promoted ahead of background work.
    public func ensureCached(_ track: Track) async throws -> URL {
        if let cached = cachedURL(for: track) {
            return cached
        }
        guard currentFFmpeg() != nil else {
            throw TranscodeError.ffmpegMissing
        }

        let key = cacheKey(track)
        return try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if let job = jobs[key] {
                job.waiters.append(continuation)
                promoteLocked(key, job: job)
            } else {
                let job = Job(track: track)
                job.isPriority = true
                job.waiters.append(continuation)
                jobs[key] = job
                priorityKeys.append(key)
            }
            preemptBackgroundLocked()
            lock.unlock()

            startNextIfIdle()
        }
    }

    /// 取消一首歌的排队或正在进行的转码（切歌时 model 对上一首调用）。
    /// waiter 收到 `.cancelled`；正在跑的进程被终止，临时文件由收尾路径清理。
    public func cancel(_ track: Track) {
        let key = cacheKey(track)
        lock.lock()
        guard let job = jobs[key] else {
            lock.unlock()
            return
        }
        jobs.removeValue(forKey: key)
        if job.isPriority {
            priorityKeys.removeAll { $0 == key }
        } else {
            backgroundKeys.removeAll { $0 == key }
        }
        if activeKey == key, let process = activeProcess {
            process.terminate()
        }
        let waiters = job.waiters
        job.waiters = []
        lock.unlock()

        for waiter in waiters {
            waiter.resume(throwing: TranscodeError.cancelled)
        }
    }

    /// Refused while any job (running or queued) exists; holds the same lock
    /// the worker uses so a job cannot become active between the check and the
    /// deletion.
    public func clearCache() throws {
        lock.lock()
        defer { lock.unlock() }
        guard activeKey == nil, jobs.isEmpty else {
            throw TranscodeError.failed(L("正在准备歌曲，请稍后再清理缓存。"))
        }

        let manager = FileManager.default
        if manager.fileExists(atPath: cacheRoot.path) {
            try manager.removeItem(at: cacheRoot)
        }
        try manager.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
    }

    // MARK: - Scheduling

    private func promoteLocked(_ key: String, job: Job) {
        guard !job.isPriority else { return }
        job.isPriority = true
        backgroundKeys.removeAll { $0 == key }
        // The active job was already removed from both key lists; appending it
        // again would leave a key with no `jobs` entry and wedge the worker.
        guard activeKey != key else { return }
        priorityKeys.append(key)
    }

    /// 新点播已入队：正在跑的如果是后台预热任务，立即终止给它让路。
    /// 进程终止是发信号，不阻塞；收尾（删临时文件、取下一个任务）由 run()
    /// 的失败路径完成。点播中的任务不被点播抢占，切歌走 cancel(_:)。
    private func preemptBackgroundLocked() {
        guard let key = activeKey, let job = jobs[key], !job.isPriority,
              let process = activeProcess else { return }
        process.terminate()
    }

    private func startNextIfIdle() {
        lock.lock()
        guard activeKey == nil else {
            lock.unlock()
            return
        }
        // Defensive: never let a stale key hide a real queued job.
        while let first = priorityKeys.first, jobs[first] == nil {
            priorityKeys.removeFirst()
        }
        while let first = backgroundKeys.first, jobs[first] == nil {
            backgroundKeys.removeFirst()
        }
        let key = priorityKeys.first ?? backgroundKeys.first
        guard let key, let job = jobs[key] else {
            lock.unlock()
            return
        }
        priorityKeys.removeAll { $0 == key }
        backgroundKeys.removeAll { $0 == key }
        activeKey = key
        let track = job.track
        lock.unlock()

        // The worker is serial and `activeKey` ensures only one block is ever
        // scheduled, so at most one ffmpeg process exists at a time.
        worker.async { [weak self] in
            self?.run(key: key, track: track)
        }
    }

    private func run(key: String, track: Track) {
        // 任务可能在拿到工作线程前就被 cancel(_:) 摘掉：直接收尾。
        lock.lock()
        let stillQueued = jobs[key] != nil
        lock.unlock()
        guard stillQueued else {
            lock.lock()
            activeKey = nil
            lock.unlock()
            startNextIfIdle()
            return
        }

        let result: Result<URL, Error>
        if let cached = cachedURL(for: track) {
            result = .success(cached)
        } else if let ffmpeg = currentFFmpeg() {
            result = transcode(key, track: track, using: ffmpeg)
        } else {
            result = .failure(TranscodeError.ffmpegMissing)
        }

        lock.lock()
        activeKey = nil
        let job = jobs.removeValue(forKey: key)
        lock.unlock()

        // 缓存刚增长，检查磁盘上限。此刻在两次转码之间，没有正在写的临时
        // 文件，删最旧的不会碰到进行中的工作。
        if case .success = result {
            TranscodeCache.trim(root: cacheRoot, capBytes: Self.cacheByteCap)
        }

        if let job {
            for waiter in job.waiters {
                switch result {
                case .success(let url):
                    waiter.resume(returning: url)
                case .failure(let error):
                    waiter.resume(throwing: error)
                }
            }
        }
        startNextIfIdle()
    }

    // MARK: - Process

    private func transcode(_ key: String, track: Track, using ffmpeg: URL) -> Result<URL, Error> {
        let manager = FileManager.default
        let destination = TranscodeCache.cacheURL(for: track, root: cacheRoot)
        let temporary = destination.appendingPathExtension("tmp.m4a")

        do {
            try manager.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
        } catch {
            return .failure(TranscodeError.failed(Lf("无法创建转码缓存目录：%@", error.localizedDescription)))
        }
        try? manager.removeItem(at: temporary)

        let process = Process()
        process.qualityOfService = .utility
        process.executableURL = ffmpeg
        process.arguments = [
            "-y",
            "-i", track.url.path,
            "-vn",
            "-c:a", "alac",
            temporary.path,
        ]
        process.standardOutput = FileHandle.nullDevice
        let errorPipe = Pipe()
        process.standardError = errorPipe

        do {
            try process.run()
        } catch {
            return .failure(TranscodeError.failed(Lf("无法启动 FFmpeg：%@", error.localizedDescription)))
        }

        // 进程已起：登记给抢占 / 取消用。若任务在这条窗口期被取消，就地收尾，
        // 不让孤儿进程把文件写完。
        lock.lock()
        guard jobs[key] != nil else {
            lock.unlock()
            process.terminate()
            try? manager.removeItem(at: temporary)
            return .failure(TranscodeError.cancelled)
        }
        activeProcess = process
        lock.unlock()

        let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        lock.lock()
        activeProcess = nil
        lock.unlock()

        guard process.terminationStatus == 0,
              manager.fileExists(atPath: temporary.path) else {
            try? manager.removeItem(at: temporary)
            let detail = String(data: errorData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let suffix = detail.isEmpty ? "" : "：\(String(detail.suffix(300)))"
            return .failure(TranscodeError.failed(Lf("FFmpeg 转码失败（%d）%@", process.terminationStatus, suffix)))
        }

        do {
            if manager.fileExists(atPath: destination.path) {
                try manager.removeItem(at: destination)
            }
            try manager.moveItem(at: temporary, to: destination)
            return .success(destination)
        } catch {
            try? manager.removeItem(at: temporary)
            return .failure(TranscodeError.failed(Lf("无法写入转码缓存：%@", error.localizedDescription)))
        }
    }

    // MARK: - Helpers

    private func currentFFmpeg() -> URL? {
        lock.lock()
        defer { lock.unlock() }
        return ffmpeg
    }

    private func cacheKey(_ track: Track) -> String {
        TranscodeCache.key(
            url: track.url,
            fileSize: track.fileSize,
            modifiedAt: track.modifiedAt
        )
    }
}

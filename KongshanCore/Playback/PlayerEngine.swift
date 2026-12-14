import AVFoundation
import Combine
import Foundation

/// Plays one file at a time on an `AVAudioEngine`, publishing position and
/// duration.
///
/// All published state is updated on the main queue.
public final class PlayerEngine: ObservableObject {
    @Published public private(set) var isPlaying = false
    /// Position deliberately avoids `@Published`: that publishes in `willSet`,
    /// so subscribers reading `position` back inside the callback still see the
    /// previous value. For a one-shot write with no follow-up tick (restoring a
    /// session: `load()` zeroes, then `seek()` sets the saved offset) the UI
    /// would latch the stale 0 forever while playback resumes from the saved
    /// position. `didSet` publishes after the assignment, so the callback reads
    /// the new value. Nothing observes this via `objectWillChange` anymore —
    /// views subscribe through `positionSubject`.
    public private(set) var position: TimeInterval = 0 {
        didSet { positionSubject.send(position) }
    }
    /// Fires after `position` is assigned, so the value read back is current.
    public let positionSubject = PassthroughSubject<TimeInterval, Never>()
    @Published public private(set) var duration: TimeInterval = 0
    /// Reason for the most recent load/start/seek failure, for the UI.
    @Published public private(set) var lastError: String?

    /// Called on the main queue after the scheduled segment finishes naturally.
    public var onFinish: (() -> Void)?

    /// Created on first use. Building an `AVAudioEngine` talks to CoreAudio's
    /// HAL, which can block for seconds during app launch; deferring it keeps
    /// the first window frame instant and playback startup predictable.
    private var engine: AVAudioEngine?
    private let playerNode = AVAudioPlayerNode()
    /// 设备变化通知的观察者，ensureEngine 创建引擎时注册。
    private var configurationObserver: NSObjectProtocol?

    public init() {}

    private var file: AVAudioFile?
    private var segmentStartFrame: AVAudioFramePosition = 0
    private var segmentScheduled = false
    private var pausedPosition: TimeInterval = 0
    /// Bumped whenever playback is stopped or rescheduled so stale completion
    /// callbacks from `playerNode.stop()` are ignored.
    private var generation = 0
    private var positionTimer: Timer?

    deinit {
        positionTimer?.invalidate()
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
        }
        if let engine {
            engine.stop()
        }
    }

    private func ensureEngine() -> AVAudioEngine {
        if let engine { return engine }
        let engine = AVAudioEngine()
        engine.attach(playerNode)
        // 拔耳机这类设备变化会让 AVAudioEngine 自行停止：就地暂停，而不是
        // 界面显示播放中、实际已经无声。下次播放会重新 start 引擎并续播。
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            self?.handleConfigurationChange()
        }
        self.engine = engine
        return engine
    }

    /// 设备变化后引擎已停：把状态落到「已暂停」，停在当前位置。
    private func handleConfigurationChange() {
        guard isPlaying else { return }
        pause()
    }

    // MARK: - Controls

    /// 是否已加载音频文件。界面据此判断点播放时是直接续播，还是完整加载当前曲目。
    public var hasLoadedFile: Bool { file != nil }

    public func load(url: URL) throws {
        lastError = nil
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: url)
        } catch {
            lastError = Lf("无法读取音频文件（%@）", error.localizedDescription)
            throw error
        }

        generation += 1
        playerNode.stop()
        engine?.stop()
        stopPositionTimer()

        self.file = file
        duration = Double(file.length) / file.processingFormat.sampleRate
        pausedPosition = 0
        position = 0
        isPlaying = false

        let engine = ensureEngine()
        engine.connect(playerNode, to: engine.mainMixerNode, format: file.processingFormat)
        scheduleSegment(fromFrame: 0)
    }

    public func play() {
        lastError = nil
        guard file != nil else {
            lastError = L("没有加载音频文件")
            return
        }
        let engine = ensureEngine()
        if !engine.isRunning {
            engine.prepare()
            do {
                try engine.start()
            } catch {
                lastError = Lf("音频引擎启动失败（%@）", error.localizedDescription)
                isPlaying = false
                return
            }
        }

        if !segmentScheduled {
            scheduleSegment(fromFrame: 0)
            pausedPosition = 0
            position = 0
        }

        playerNode.play()
        isPlaying = true
        startPositionTimer()
    }

    public func pause() {
        guard isPlaying else { return }
        let current = currentPlaybackPosition
        playerNode.pause()
        pausedPosition = current
        position = current
        isPlaying = false
        stopPositionTimer()
    }

    /// Drops the loaded file. Used while a non-native track is being prepared,
    /// so the player bar shows the pending track instead of the previous one
    /// and pressing play cannot resume the old song.
    public func unload() {
        generation += 1
        playerNode.stop()
        engine?.stop()
        stopPositionTimer()
        file = nil
        segmentScheduled = false
        duration = 0
        position = 0
        pausedPosition = 0
        isPlaying = false
    }

    public func seek(to time: TimeInterval) {
        guard let file else { return }
        lastError = nil
        let engine = ensureEngine()
        let wasPlaying = isPlaying
        let clamped = min(max(time, 0), duration)
        let frame = min(AVAudioFramePosition(clamped * file.processingFormat.sampleRate), file.length)

        scheduleSegment(fromFrame: frame)
        pausedPosition = clamped
        position = clamped

        if wasPlaying, segmentScheduled {
            if !engine.isRunning {
                engine.prepare()
                do {
                    try engine.start()
                } catch {
                    lastError = Lf("音频引擎启动失败（%@）", error.localizedDescription)
                    isPlaying = false
                    stopPositionTimer()
                    return
                }
            }
            playerNode.play()
            isPlaying = true
            startPositionTimer()
        } else {
            isPlaying = false
            stopPositionTimer()
        }
    }

    public func setVolume(_ volume: Float) {
        playerNode.volume = min(max(volume, 0), 1)
    }

    // MARK: - Scheduling

    private func scheduleSegment(fromFrame frame: AVAudioFramePosition) {
        guard let file else { return }

        generation += 1
        let generationAtSchedule = generation
        playerNode.stop()
        stopPositionTimer()

        segmentStartFrame = frame
        let remaining = file.length - frame
        guard remaining > 0 else {
            segmentScheduled = false
            return
        }

        file.framePosition = frame
        playerNode.scheduleSegment(
            file,
            startingFrame: frame,
            frameCount: AVAudioFrameCount(remaining),
            at: nil,
            completionCallbackType: .dataPlayedBack
        ) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.generation == generationAtSchedule else { return }
                self.finishPlayback()
            }
        }
        segmentScheduled = true
    }

    private func finishPlayback() {
        generation += 1
        playerNode.stop()
        segmentScheduled = false
        stopPositionTimer()
        isPlaying = false
        pausedPosition = duration
        position = duration
        onFinish?()
    }

    // MARK: - Position

    private var currentPlaybackPosition: TimeInterval {
        guard let file,
              let nodeTime = playerNode.lastRenderTime,
              let playerTime = playerNode.playerTime(forNodeTime: nodeTime) else {
            return pausedPosition
        }
        let playedFrames = max(0, Double(playerTime.sampleTime))
        let seconds = (Double(segmentStartFrame) + playedFrames) / file.processingFormat.sampleRate
        return min(max(seconds, 0), duration)
    }

    private func startPositionTimer() {
        stopPositionTimer()
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self, self.isPlaying else { return }
            self.position = self.currentPlaybackPosition
            self.pausedPosition = self.position
        }
        RunLoop.main.add(timer, forMode: .common)
        positionTimer = timer
    }

    private func stopPositionTimer() {
        positionTimer?.invalidate()
        positionTimer = nil
    }
}

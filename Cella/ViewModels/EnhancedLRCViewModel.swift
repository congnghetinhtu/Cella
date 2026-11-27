import AVFoundation
import Combine
import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension Notification.Name {
    /// Posted when the Clarc editor saves a `.clarc` file so Tab Cella can
    /// immediately reload lyrics for that track. `object` is the audio `URL`.
    static let clarcLyricsSaved = Notification.Name("clarcLyricsSaved")
}

/// Isolated high-frequency playback clock for Tab Clarc.
/// Keeping `currentTime` in its own `ObservableObject` prevents 20Hz ticks from
/// re-rendering `ContentView`, `BottomTabBar`, and the entire 100+ row lyric `List`.
@MainActor
final class ClarcPlaybackClock: ObservableObject {
    @Published var currentTime: TimeInterval = 0
}

/// Sample-accurate, hardware-clock lyric timing & CLARC/1 editor ViewModel.
///
/// Uses the **exact same** `AVAudioEngine + AVAudioFile + AVAudioPlayerNode + AVAudioUnitTimePitch`
/// decoding pipeline and hardware render clock (`playerTime(forNodeTime:)` minus
/// `outputNode.presentationLatency`) as `MixAudioEngine` (Tab Cella). This guarantees
/// zero priming-frame mismatch and <10ms synchronization between recording in Tab Clarc
/// and live playback in Tab Cella — including on AirPods/Bluetooth and across speed changes.
@MainActor
final class EnhancedLRCViewModel: ObservableObject {
    // MARK: - Published State

    /// Dedicated clock observed ONLY by the small transport/slider subview.
    let clock = ClarcPlaybackClock()

    @Published var lines: [EditableLrcLine] = [] {
        didSet {
            refreshCurrentLineIndex(for: clock.currentTime)
        }
    }
    @Published var metadata = LrcMetadata()
    @Published var currentTrackURL: URL?
    @Published var isPlaying = false
    @Published private(set) var currentLineIndex: Int = -1
    @Published var duration: TimeInterval = 0
    @Published var hasUnsavedChanges = false
    @Published var trackName: String = ""
    @Published var playbackSpeed: Float = 1.0
    @Published var isRecording = false
    @Published var recordingCursorIndex: Int = 0
    @Published var loadError: String?

    /// Non-publishing convenience accessor (forwards to isolated `clock`).
    var currentTime: TimeInterval {
        get { clock.currentTime }
        set {
            clock.currentTime = newValue
            refreshCurrentLineIndex(for: newValue)
        }
    }

    /// User-tunable reaction / sync offset in milliseconds (-300ms ... +300ms).
    /// Negative values shift newly stamped lines earlier (compensating for human
    /// reaction time when pressing M after hearing the singer start). Persisted.
    @Published var recordingOffsetMs: Double {
        didSet {
            UserDefaults.standard.set(recordingOffsetMs, forKey: Self.recordingOffsetKey)
        }
    }

    private static let recordingOffsetKey = "clarcRecordingOffsetMs"

    // MARK: - Hardware-Synced AVAudioEngine Pipeline

    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let timePitch = AVAudioUnitTimePitch()
    private var audioFile: AVAudioFile?
    private var engineReady = false
    private var configObserver: NSObjectProtocol?
    private var defaultOutputObserver: AudioOutputLatency.DefaultOutputObserver?
    private var latencyRefreshWorkItems: [DispatchWorkItem] = []

    /// Source-track timestamp (seconds) corresponding to sample 0 of the
    /// currently scheduled segment on `playerNode`.
    private var scheduledBaseOffset: TimeInterval = 0
    /// Minimum audible position during AirPlay/HomePod pre-roll so seek/start
    /// doesn't jump 2s backward before sound arrives at the speaker.
    private var audibleFloor: TimeInterval = 0
    /// Real CoreAudio device + stream + wireless (AirPlay / HomePod / Bluetooth)
    /// output latency in seconds — identical to `MixAudioEngine.cachedOutputLatency`.
    private var cachedOutputLatency: TimeInterval = 0
    private var lastLoggedLatencyKey: String = ""
    /// Saved position when paused or before first render cycle arrives.
    private var pausedOffset: TimeInterval = 0
    /// Monotonic token to ignore stale `scheduleSegment` completion handlers.
    private var scheduleGeneration: Int = 0

    private var timer: Timer?
    private var lrcFileURL: URL?
    private var undoStack: [[EditableLrcLine]] = []
    private var undoMetadataStack: [LrcMetadata] = []
    private var savedLines: [EditableLrcLine] = []
    private var savedMetadata = LrcMetadata()

    // MARK: - Lifecycle

    init() {
        let savedOffset = UserDefaults.standard.object(forKey: Self.recordingOffsetKey) as? Double ?? 0
        self.recordingOffsetMs = max(-300, min(300, savedOffset))
        setupAudioEngine()
        registerRouteObserver()
    }

    deinit {
        if let observer = configObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        defaultOutputObserver?.invalidate()
        for item in latencyRefreshWorkItems { item.cancel() }
        timer?.invalidate()
        playerNode.stop()
        engine.stop()
    }

    private func refreshOutputLatency(scheduleFollowUp: Bool = false) {
        let snap = AudioOutputLatency.measure(for: engine)
        cachedOutputLatency = snap.totalAudibleLatency
        let key = "\(snap.deviceID)-\(snap.transportType)-\(Int((snap.totalAudibleLatency * 1000).rounded()))"
        if key != lastLoggedLatencyKey {
            lastLoggedLatencyKey = key
            print("[Clarc] \(AudioOutputLatency.logString(for: snap))")
        }

        if scheduleFollowUp {
            for item in latencyRefreshWorkItems { item.cancel() }
            latencyRefreshWorkItems.removeAll()
            for delay in [0.8, 2.0] {
                let work = DispatchWorkItem { [weak self] in
                    Task { @MainActor [weak self] in
                        self?.refreshOutputLatency(scheduleFollowUp: false)
                    }
                }
                latencyRefreshWorkItems.append(work)
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
            }
        }
    }

    private func setupAudioEngine() {
        engine.attach(playerNode)
        engine.attach(timePitch)
        timePitch.pitch = 0
        timePitch.rate = 1.0
        timePitch.bypass = true
        let format = AudioConfig.standard.processingFormat
        engine.connect(playerNode, to: timePitch, format: format)
        engine.connect(timePitch, to: engine.mainMixerNode, format: format)
        engine.prepare()
        engineReady = true
        refreshOutputLatency(scheduleFollowUp: true)
    }

    /// Reconnects `playerNode → timePitch → mainMixerNode` using the loaded
    /// file's exact processing format (handles mono/stereo and 44.1/48/96 kHz
    /// without channel-count mismatch exceptions or resampling drift).
    private func configureGraph(for file: AVAudioFile) throws {
        if !engineReady { setupAudioEngine() }
        let wasRunning = engine.isRunning
        if wasRunning {
            playerNode.stop()
            engine.stop()
        }
        engine.disconnectNodeOutput(playerNode)
        engine.disconnectNodeOutput(timePitch)
        let fmt = file.processingFormat
        engine.connect(playerNode, to: timePitch, format: fmt)
        engine.connect(timePitch, to: engine.mainMixerNode, format: fmt)
        engine.prepare()
        try engine.start()
        refreshOutputLatency(scheduleFollowUp: true)
    }

    private func ensureEngineRunning() throws {
        if !engineReady { setupAudioEngine() }
        if !engine.isRunning {
            try engine.start()
        }
        refreshOutputLatency(scheduleFollowUp: false)
    }

    private func registerRouteObserver() {
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleRouteChange()
            }
        }
        defaultOutputObserver = AudioOutputLatency.DefaultOutputObserver { [weak self] in
            Task { @MainActor [weak self] in
                self?.refreshOutputLatency(scheduleFollowUp: true)
            }
        }
    }

    private func handleRouteChange() {
        let wasPlaying = isPlaying
        let pos = liveAudibleTime()
        if audioFile == nil {
            refreshOutputLatency(scheduleFollowUp: true)
            return
        }
        pausedOffset = pos
        currentTime = pos
        do {
            try engine.start()
            refreshOutputLatency(scheduleFollowUp: true)
            scheduleFrom(time: pos, autoplay: wasPlaying)
        } catch {
            refreshOutputLatency(scheduleFollowUp: true)
            isPlaying = false
            stopTimer()
            print("[Clarc] Engine restart after route change failed: \(error)")
        }
    }

    // MARK: - Computed Properties

    var lineCount: Int { lines.count }

    /// Recomputes `currentLineIndex` and ONLY publishes a change when the active
    /// line actually moves (once every few seconds instead of 60×/sec!).
    private func refreshCurrentLineIndex(for time: TimeInterval) {
        let next: Int
        if lines.isEmpty {
            next = -1
        } else {
            var found = 0
            for i in stride(from: lines.count - 1, through: 0, by: -1) {
                if time >= lines[i].time - 0.1 {
                    found = i
                    break
                }
            }
            next = found
        }
        if next != currentLineIndex {
            currentLineIndex = next
        }
    }

    var canUndo: Bool { !undoStack.isEmpty }

    /// Hardware sample-accurate audible position in seconds (exact 1-to-1 match
    /// with `MixAudioEngine.currentTime`, including real CoreAudio AirPlay / HomePod
    /// stream latency and mach host-time interpolation).
    func liveAudibleTime() -> TimeInterval {
        guard isPlaying else { return pausedOffset }
        if let nodeTime = playerNode.lastRenderTime,
           nodeTime.isSampleTimeValid,
           let playerTime = playerNode.playerTime(forNodeTime: nodeTime),
           playerTime.sampleRate > 0,
           playerTime.sampleTime >= 0 {
            let renderedSec = Double(playerTime.sampleTime) / playerTime.sampleRate
            let effectiveRate = Double(timePitch.bypass ? 1.0 : timePitch.rate)
            var hostDelta: TimeInterval = 0
            if nodeTime.isHostTimeValid {
                let nowSec = AVAudioTime.seconds(forHostTime: mach_absolute_time())
                let nodeSec = AVAudioTime.seconds(forHostTime: nodeTime.hostTime)
                let rawDelta = nowSec - nodeSec
                if abs(rawDelta) < 0.5 {
                    hostDelta = rawDelta
                }
            }
            let pitchLatency = timePitch.bypass ? 0.0 : max(0, timePitch.latency)
            let outputLatency = cachedOutputLatency + pitchLatency
            let renderPos = scheduledBaseOffset + renderedSec + (hostDelta * effectiveRate)
            let audible = max(audibleFloor, renderPos - (outputLatency * effectiveRate))
            if duration > 0 {
                return max(0, min(duration, audible))
            }
            return max(0, audible)
        }
        return pausedOffset
    }

    // MARK: - Clean / Undo State

    private func markClean() {
        savedLines = lines
        savedMetadata = metadata
        undoStack = []
        undoMetadataStack = []
        hasUnsavedChanges = false
        vocalistAnchorIndex = nil
    }

    func discardChanges() {
        lines = savedLines
        metadata = savedMetadata
        undoStack = []
        undoMetadataStack = []
        hasUnsavedChanges = false
    }

    private func pushUndo() {
        undoStack.append(lines)
        undoMetadataStack.append(metadata)
        if undoStack.count > 80 {
            undoStack.removeFirst()
            undoMetadataStack.removeFirst()
        }
    }

    func undo() {
        guard let prevLines = undoStack.popLast() else { return }
        lines = prevLines
        if let prevMeta = undoMetadataStack.popLast() {
            metadata = prevMeta
        }
        recordingCursorIndex = min(recordingCursorIndex, max(0, lines.count - 1))
        hasUnsavedChanges = true
    }

    // MARK: - Load Audio & Lyrics

    func loadAudio(from url: URL) async {
        stopPlayback()
        isRecording = false
        recordingCursorIndex = 0

        print("[Clarc] Loading audio (AVAudioEngine): \(url.lastPathComponent)")
        currentTrackURL = url
        trackName = url.deletingPathExtension().lastPathComponent
        loadError = nil

        do {
            let file = try AudioHelpers.readAudio(url: url)
            let fileDur = Double(file.length) / file.processingFormat.sampleRate
            audioFile = file
            duration = fileDur.isFinite ? max(0, fileDur) : 0
            pausedOffset = 0
            scheduledBaseOffset = 0
            currentTime = 0
            try configureGraph(for: file)
            print("[Clarc] Audio ready: \(String(format: "%.2f", duration))s @ \(Int(file.processingFormat.sampleRate))Hz/\(file.processingFormat.channelCount)ch (hardware-synced with Tab Cella)")
        } catch {
            audioFile = nil
            duration = 0
            loadError = "Can't open \(url.pathExtension.uppercased()): \(error.localizedDescription)"
            print("[Clarc] Failed to load audio: \(error)")
        }

        loadLrcIfExists(at: url)
        markClean()
    }

    private func loadLrcIfExists(at audioURL: URL) {
        let folder = audioURL.deletingLastPathComponent()
        let baseName = audioURL.deletingPathExtension().lastPathComponent
        let possibleExtensions = ["clarc", "lrc"]

        let searchDirs = [
            folder.appendingPathComponent("lrc"),
            folder.deletingLastPathComponent().appendingPathComponent("lrc"),
            folder
        ]

        for dir in searchDirs {
            for ext in possibleExtensions {
                let lyrcURL = dir.appendingPathComponent(baseName + "." + ext)
                guard FileManager.default.fileExists(atPath: lyrcURL.path),
                      let content = try? String(contentsOf: lyrcURL, encoding: .utf8) else {
                    continue
                }

                print("[Clarc] Found lyric file: \(lyrcURL.path)")
                lrcFileURL = lyrcURL
                if ext == "clarc", let doc = ClarcParser.parse(content) {
                    metadata = doc.metadata.toLrcMetadata
                    lines = doc.lines.map { EditableLrcLine(from: $0) }
                } else {
                    let result = LrcParser.parse(content)
                    metadata = result.metadata
                    lines = result.lines.map { EditableLrcLine(from: $0) }
                }
                return
            }
        }

        print("[Clarc] No lyric file found")
        metadata = LrcMetadata()
        lines = []
    }

    // MARK: - Close

    func closeEditor() {
        stopPlayback()
        isRecording = false
        audioFile = nil
        currentTrackURL = nil
        trackName = ""
        lrcFileURL = nil
        metadata = LrcMetadata()
        lines = []
        loadError = nil
        duration = 0
        currentTime = 0
        pausedOffset = 0
        scheduledBaseOffset = 0
        recordingCursorIndex = 0
        markClean()
    }

    // MARK: - Sample-Accurate Playback Controls

    private func scheduleFrom(time: TimeInterval, autoplay: Bool) {
        guard let file = audioFile else { return }
        scheduleGeneration += 1
        let gen = scheduleGeneration

        playerNode.stop()
        playerNode.reset()

        let sampleRate = file.processingFormat.sampleRate
        let clamped = max(0, min(duration, time))
        let startFrame = AVAudioFramePosition((clamped * sampleRate).rounded())

        guard startFrame < file.length else {
            pausedOffset = duration
            scheduledBaseOffset = duration
            currentTime = duration
            isPlaying = false
            stopTimer()
            return
        }

        let remainingFrames = AVAudioFrameCount(file.length - startFrame)
        scheduledBaseOffset = clamped
        audibleFloor = clamped
        pausedOffset = clamped
        currentTime = clamped

        applySpeedToNode()

        do {
            try ensureEngineRunning()
        } catch {
            loadError = "Audio engine failed to start: \(error.localizedDescription)"
            isPlaying = false
            stopTimer()
            return
        }

        playerNode.scheduleSegment(
            file,
            startingFrame: startFrame,
            frameCount: remainingFrames,
            at: nil,
            completionCallbackType: .dataPlayedBack
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.scheduleGeneration == gen else { return }
                self.isPlaying = false
                self.isRecording = false
                self.stopTimer()
                self.pausedOffset = self.duration
                self.currentTime = self.duration
            }
        }

        if autoplay {
            playerNode.play()
            isPlaying = true
            startTimer()
        } else {
            isPlaying = false
            stopTimer()
        }
    }

    private func applySpeedToNode() {
        if abs(playbackSpeed - 1.0) < 0.001 {
            timePitch.rate = 1.0
            timePitch.bypass = true
        } else {
            timePitch.rate = playbackSpeed
            timePitch.bypass = false
        }
    }

    func togglePlayback() {
        guard audioFile != nil else { return }
        if isPlaying {
            let pos = liveAudibleTime()
            playerNode.pause()
            pausedOffset = pos
            currentTime = pos
            isPlaying = false
            stopTimer()
        } else {
            // If at the end of track, restart from 0
            let startAt = (duration > 0 && pausedOffset >= duration - 0.15) ? 0 : pausedOffset
            scheduleFrom(time: startAt, autoplay: true)
        }
    }

    func seek(to time: TimeInterval) {
        let clamped = max(0, min(max(duration, 0), time))
        guard audioFile != nil else {
            pausedOffset = clamped
            currentTime = clamped
            return
        }
        scheduleFrom(time: clamped, autoplay: isPlaying)
    }

    /// Auditions playback starting right at a specific lyric line (0.15s pre-roll
    /// optional, default exact timestamp so user immediately verifies sync!).
    func playFromLine(at index: Int) {
        guard index >= 0, index < lines.count, audioFile != nil else { return }
        let target = max(0, lines[index].time)
        scheduleFrom(time: target, autoplay: true)
    }

    func setSpeed(_ speed: Float) {
        let clamped = max(0.25, min(2.0, speed))
        guard abs(clamped - playbackSpeed) > 0.001 else { return }
        let pos = liveAudibleTime()
        playbackSpeed = clamped
        if isPlaying {
            // Reschedule cleanly at the exact current audible position so
            // timePitch bypass/latency toggles never cause a clock jump.
            scheduleFrom(time: pos, autoplay: true)
        } else {
            applySpeedToNode()
        }
    }

    func stopPlayback() {
        scheduleGeneration += 1
        playerNode.stop()
        playerNode.reset()
        isPlaying = false
        stopTimer()
        pausedOffset = 0
        scheduledBaseOffset = 0
        audibleFloor = 0
        currentTime = 0
    }

    private func startTimer() {
        stopTimer()
        // 20 Hz UI clock update on isolated `clock` (zero full-view re-renders!).
        // Recording always reads live hardware time directly at keyDown.
        timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.updateTime()
            }
        }
        timer?.tolerance = 0.01
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func updateTime() {
        guard isPlaying, audioFile != nil else {
            stopTimer()
            return
        }
        let t = liveAudibleTime()
        if t.isFinite {
            currentTime = t
        }
    }

    // MARK: - Pro Tap-Timing / Recording Engine

    func toggleRecording() {
        guard currentTrackURL != nil, audioFile != nil else { return }
        if isRecording {
            isRecording = false
            return
        }
        startRecording(from: nil)
    }

    /// Arms recording from an explicit row index, or automatically picks the first
    /// untimed line (`time <= 0`) — falling back to `currentLineIndex` / `0`.
    func startRecording(from index: Int?) {
        guard currentTrackURL != nil, audioFile != nil, !lines.isEmpty else { return }
        if let index, index >= 0, index < lines.count {
            recordingCursorIndex = index
        } else if let firstUntimed = lines.firstIndex(where: { $0.time <= 0 }) {
            recordingCursorIndex = firstUntimed
        } else {
            recordingCursorIndex = max(0, min(lines.count - 1, currentLineIndex))
        }
        isRecording = true

        // Start audio rolling cleanly if paused/stopped.
        if !isPlaying {
            let startPos: TimeInterval
            if let index, index > 0 {
                // Give a helpful 2.5s lead-in before the previous line when re-recording mid-song.
                startPos = max(0, lines[index - 1].time - 1.0)
            } else if duration > 0 && pausedOffset >= duration - 0.5 {
                startPos = 0
            } else {
                startPos = pausedOffset
            }
            scheduleFrom(time: startPos, autoplay: true)
        }
    }

    /// Stamps the exact hardware audible time into `lines[recordingCursorIndex]`
    /// and advances the cursor. Compensates for both AppKit event-loop latency
    /// (`(CACurrentMediaTime() - eventTime) * playbackSpeed`) and the user's
    /// optional `recordingOffsetMs`.
    func recordLine(eventTime: CFTimeInterval? = nil) {
        guard currentTrackURL != nil, isRecording, !lines.isEmpty else { return }
        guard recordingCursorIndex >= 0, recordingCursorIndex < lines.count else {
            isRecording = false
            return
        }
        pushUndo()

        let handlerNow = CACurrentMediaTime()
        let rawDelay = eventTime.map { max(0, min(0.25, handlerNow - $0)) } ?? 0
        let audioDelay = rawDelay * Double(playbackSpeed)
        let userOffsetSec = recordingOffsetMs / 1000.0

        let rawAudible = liveAudibleTime()
        let stamped = max(0, min(max(duration, rawAudible), rawAudible - audioDelay + userOffsetSec))

        lines[recordingCursorIndex].time = stamped
        currentTime = rawAudible
        recordingCursorIndex += 1
        hasUnsavedChanges = true

        // Auto-stop recording once the final line is stamped.
        if recordingCursorIndex >= lines.count {
            isRecording = false
        }
    }

    /// Steps back 1 line while recording and rewinds audio slightly so the user
    /// can immediately re-stamp a mistimed line without breaking flow.
    func stepRecordingBack() {
        guard isRecording, !lines.isEmpty else { return }
        let targetCursor = max(0, recordingCursorIndex - 1)
        recordingCursorIndex = targetCursor
        let rewindTo: TimeInterval
        if targetCursor > 0 && lines[targetCursor - 1].time > 0 {
            rewindTo = max(0, lines[targetCursor - 1].time - 0.8)
        } else {
            rewindTo = max(0, liveAudibleTime() - 2.5)
        }
        seek(to: rewindTo)
    }

    func moveRecordingCursor(delta: Int) {
        guard !lines.isEmpty else { return }
        recordingCursorIndex = max(0, min(lines.count - 1, recordingCursorIndex + delta))
    }

    func setRecordingCursor(to index: Int) {
        guard index >= 0, index < lines.count else { return }
        recordingCursorIndex = index
    }

    /// Nudges a single line's timestamp by `delta` seconds (e.g. ±0.05s).
    func nudgeLineTime(at index: Int, delta: TimeInterval) {
        guard index >= 0, index < lines.count else { return }
        pushUndo()
        let updated = max(0, min(duration > 0 ? duration : 36000, lines[index].time + delta))
        lines[index].time = updated
        hasUnsavedChanges = true
    }

    /// Shifts every timed line (`time > 0`) by `delta` seconds — ideal for
    /// instant global micro-alignment (±50ms).
    func shiftAllTimestamps(by delta: TimeInterval) {
        guard !lines.isEmpty else { return }
        pushUndo()
        let maxTime = duration > 0 ? duration : 36000
        for i in lines.indices where lines[i].time > 0 || delta > 0 {
            lines[i].time = max(0, min(maxTime, lines[i].time + delta))
        }
        hasUnsavedChanges = true
    }

    /// Stable time-sort (ties preserve row order).
    func sortLinesByTime() {
        guard lines.count > 1 else { return }
        pushUndo()
        lines = lines.enumerated()
            .sorted { ($0.element.time, $0.offset) < ($1.element.time, $1.offset) }
            .map(\.element)
        hasUnsavedChanges = true
    }

    /// Evenly spreads untimed (`[00:00.00]`) lines across the track so a paste
    /// can be preview-played immediately. Timed lines untouched.
    func spreadUntimedLines() {
        guard duration > 0 else { return }
        let idx = lines.indices.filter { lines[$0].time <= 0 }
        guard !idx.isEmpty else { return }
        pushUndo()
        for (k, i) in idx.enumerated() {
            lines[i].time = duration * Double(k + 1) / Double(idx.count + 1)
        }
        hasUnsavedChanges = true
    }

    /// Preview: spread untimed lines, play from top.
    func previewFromTop() {
        guard currentTrackURL != nil, !lines.isEmpty else { return }
        isRecording = false
        spreadUntimedLines()
        scheduleFrom(time: 0, autoplay: true)
    }

    // MARK: - Line Operations

    func appendLines(_ texts: [String]) {
        let fresh = texts
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !fresh.isEmpty else { return }
        var items: [(TimeInterval, String, Bool, [Int])] = []
        for raw in fresh {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.lowercased().hasPrefix("[har") {
                if let harmony = Self.parseHarmonyRow(line) {
                    items.append((harmony.time, harmony.text, true, harmony.vocalists))
                }
                continue
            }
            let parsed = LrcParser.parse(line)
            if let first = parsed.lines.first {
                var text = first.text
                var vocalists = first.vocalists
                // Properly fold a leading `[v1]` / `[v1&v2]` marker into attribution.
                if text.hasPrefix("[v"), let close = text.firstIndex(of: "]") {
                    let markerContent = String(text[text.index(after: text.startIndex)..<close])
                    let parsedIds = markerContent
                        .components(separatedBy: "&")
                        .compactMap { part -> Int? in
                            let clean = part.trimmingCharacters(in: .whitespaces)
                            guard clean.hasPrefix("v") else { return nil }
                            return Int(clean.dropFirst())
                        }
                        .filter { $0 > 0 }
                    if !parsedIds.isEmpty {
                        vocalists = parsedIds
                        text = String(text[text.index(after: close)...]).trimmingCharacters(in: .whitespaces)
                    }
                }
                items.append((first.time, text, false, vocalists))
            } else if parsed.metadata.isEmpty {
                items.append((0, line, false, []))
            }
        }
        guard !items.isEmpty else { return }
        pushUndo()
        for item in items {
            var newLine = EditableLrcLine(time: item.0, text: item.1)
            newLine.isHarmony = item.2
            newLine.vocalists = item.3
            lines.append(newLine)
        }
        lines = lines.enumerated()
            .sorted { ($0.element.time, $0.offset) < ($1.element.time, $1.offset) }
            .map(\.element)
        hasUnsavedChanges = true
    }

    private static func parseHarmonyRow(_ line: String) -> (time: TimeInterval, text: String, vocalists: [Int])? {
        guard let regex = try? NSRegularExpression(
                pattern: #"^\[har\s+(\d+):(\d{1,2})(?:\.(\d{1,3}))?\]\s*(?:\[(v\d+(?:&v\d+)*)\]\s*)?(.*)"#),
              let match = regex.firstMatch(
                in: line, range: NSRange(location: 0, length: (line as NSString).length))
        else { return nil }
        func capture(_ i: Int) -> String {
            let nsLine = line as NSString
            let r = match.range(at: i)
            guard r.location != NSNotFound, r.location + r.length <= nsLine.length else { return "" }
            return nsLine.substring(with: r)
        }
        guard let minutes = Double(capture(1)), let seconds = Double(capture(2)), seconds < 60 else { return nil }
        var fraction: Double = 0
        let frac = capture(3)
        if !frac.isEmpty {
            let padded = frac.padding(toLength: 3, withPad: "0", startingAt: 0)
            fraction = (Double(padded) ?? 0) / 1000.0
        }
        let text = capture(5).trimmingCharacters(in: .whitespaces)
        var vocalists: [Int] = []
        if !capture(4).isEmpty {
            vocalists = capture(4)
                .components(separatedBy: "&")
                .compactMap { Int($0.dropFirst()) }
                .filter { $0 > 0 }
        }
        return (time: minutes * 60 + seconds + fraction, text: text, vocalists: vocalists)
    }

    func addLine(at index: Int? = nil) {
        pushUndo()
        let insertTime: TimeInterval
        if let index = index, index < lines.count {
            insertTime = lines[index].time
        } else {
            insertTime = liveAudibleTime()
        }

        let newLine = EditableLrcLine(time: insertTime, text: "New line", isEditing: true)

        if let index = index {
            lines.insert(newLine, at: index + 1)
        } else {
            lines.append(newLine)
            lines = lines.enumerated()
                .sorted { ($0.element.time, $0.offset) < ($1.element.time, $1.offset) }
                .map(\.element)
        }

        hasUnsavedChanges = true
    }

    func removeLine(at index: Int) {
        guard index >= 0, index < lines.count else { return }
        pushUndo()
        lines.remove(at: index)
        if recordingCursorIndex >= lines.count {
            recordingCursorIndex = max(0, lines.count - 1)
        }
        hasUnsavedChanges = true
    }

    func duplicateLine(at index: Int) {
        guard index >= 0, index < lines.count else { return }
        pushUndo()
        let line = lines[index]
        var copy = EditableLrcLine(time: line.time, text: line.text)
        copy.vocalists = line.vocalists
        copy.isHarmony = line.isHarmony
        copy.duoLead = line.duoLead
        copy.duoTail = line.duoTail
        lines.insert(copy, at: index + 1)
        hasUnsavedChanges = true
    }

    func updateLineText(at index: Int, text: String) {
        guard index >= 0, index < lines.count else { return }
        pushUndo()
        lines[index].apply(text: text)
        lines[index].isEditing = false
        hasUnsavedChanges = true
    }

    func finishEditingLine(at index: Int) {
        guard index >= 0, index < lines.count, lines[index].isEditing else { return }
        lines[index].isEditing = false
    }

    static let duoDragPayload = "[DUO]"

    func applyDuoMarker(at index: Int) {
        guard index >= 0, index < lines.count else { return }
        var line = lines[index]
        guard !line.isHarmony, !line.isDuo, !line.text.isEmpty else { return }
        pushUndo()
        let words = line.text
            .components(separatedBy: .whitespaces)
            .filter { !$0.isEmpty }
        let lead: String
        let tail: String
        if words.count <= 1 {
            lead = words.first ?? line.text
            tail = ""
        } else {
            let leadCount = (words.count + 1) / 2
            lead = words[..<leadCount].joined(separator: " ")
            tail = words[leadCount...].joined(separator: " ")
        }
        line.apply(text: lead + " [DUO]" + (tail.isEmpty ? "" : " " + tail))
        lines[index] = line
        hasUnsavedChanges = true
    }

    func updateLineTime(at index: Int, time: TimeInterval) {
        guard index >= 0, index < lines.count else { return }
        pushUndo()
        lines[index].time = max(0, time)
        hasUnsavedChanges = true
    }

    /// Stamps the exact live hardware audible time onto a clicked row without
    /// yanking the list order out from under the cursor mid-edit.
    func setTimestampForLine(at index: Int) {
        guard index >= 0, index < lines.count else { return }
        pushUndo()
        let handlerNow = CACurrentMediaTime()
        let clickTime = NSApp.currentEvent?.timestamp
        let rawDelay = clickTime.map { max(0, min(0.25, handlerNow - $0)) } ?? 0
        let audioDelay = rawDelay * Double(playbackSpeed)
        let userOffsetSec = recordingOffsetMs / 1000.0
        let rawAudible = liveAudibleTime()
        let stamped = max(0, min(max(duration, rawAudible), rawAudible - audioDelay + userOffsetSec))
        lines[index].time = stamped
        if isRecording {
            recordingCursorIndex = min(lines.count, index + 1)
        }
        hasUnsavedChanges = true
    }

    func moveLine(from source: IndexSet, to destination: Int) {
        pushUndo()
        lines.move(fromOffsets: source, toOffset: destination)
        hasUnsavedChanges = true
    }

    // MARK: - Metadata Adjustment

    func applyMetadataAdjustment(title: String, artists: [String], writer: String, album: String, duration: String) {
        pushUndo()
        let clean: (String) -> String = { $0.trimmingCharacters(in: .whitespaces) }
        metadata.title = clean(title)
        metadata.artist = artists
            .map(clean)
            .filter { !$0.isEmpty }
            .joined(separator: " & ")
        metadata.author = clean(writer)
        metadata.album = clean(album)
        metadata.length = clean(duration)
        hasUnsavedChanges = true
    }

    // MARK: - Vocalist Marks (clarc [vN] attribution)

    var vocalistNames: [String] {
        ArtistMatcher.splitRaw(metadata.artist)
    }

    private var vocalistAnchorIndex: Int?

    func setVocalist(lineIndex: Int, artistNumber: Int, command: Bool, shift: Bool = false) {
        guard lineIndex >= 0, lineIndex < lines.count,
              artistNumber >= 1, artistNumber <= max(vocalistNames.count, 1) else { return }

        if command {
            pushUndo()
            let line = lines[lineIndex]
            if line.vocalists.contains(artistNumber) {
                lines[lineIndex].vocalists = line.vocalists.filter { $0 != artistNumber }
            } else {
                lines[lineIndex].vocalists = (line.vocalists + [artistNumber]).sorted()
            }
            hasUnsavedChanges = true
            return
        }

        if shift, let anchor = vocalistAnchorIndex {
            let clampedAnchor = min(max(anchor, 0), lines.count - 1)
            let start = min(clampedAnchor, lineIndex)
            let end = max(clampedAnchor, lineIndex)
            pushUndo()
            for i in start...end {
                lines[i].vocalists = [artistNumber]
            }
            vocalistAnchorIndex = lineIndex
            hasUnsavedChanges = true
            return
        }

        pushUndo()
        let line = lines[lineIndex]
        if line.vocalists.contains(artistNumber) {
            lines[lineIndex].vocalists = line.vocalists.filter { $0 != artistNumber }
        } else {
            lines[lineIndex].vocalists = [artistNumber]
        }
        vocalistAnchorIndex = lineIndex
        hasUnsavedChanges = true
    }

    func setHarmony(lineIndex: Int, isHarmony: Bool) {
        guard lineIndex >= 0, lineIndex < lines.count else { return }
        pushUndo()
        lines[lineIndex].isHarmony = isHarmony
        hasUnsavedChanges = true
    }

    // MARK: - Save (CLARC/1)

    func saveLrc() {
        guard let audioURL = currentTrackURL else { return }

        // Keep lines monotonically sorted (stable on equal timestamps) per CLARC/1 spec.
        let sortedLines = lines.enumerated()
            .sorted { ($0.element.time, $0.offset) < ($1.element.time, $1.offset) }
            .map(\.element)
        lines = sortedLines

        let albumDir = audioURL.deletingLastPathComponent()
        let clarcDir = albumDir.appendingPathComponent("lrc")

        if !FileManager.default.fileExists(atPath: clarcDir.path) {
            try? FileManager.default.createDirectory(at: clarcDir, withIntermediateDirectories: true)
        }

        let base = audioURL.deletingPathExtension().lastPathComponent
        let saveURL = clarcDir.appendingPathComponent(base + ".clarc")
        let content = ClarcParser.compose(
            metadata: ClarcParser.from(lrc: metadata),
            lines: sortedLines.map(\.asLrcLine)
        )

        print("[Clarc] Saving \(sortedLines.count) lines to \(saveURL.path)")
        do {
            try content.write(to: saveURL, atomically: true, encoding: .utf8)
            lrcFileURL = saveURL
            markClean()
            for staleExt in ["lrc", "elrc"] {
                let stale = clarcDir.appendingPathComponent(base + "." + staleExt)
                guard FileManager.default.fileExists(atPath: stale.path) else { continue }
                do {
                    try FileManager.default.trashItem(at: stale, resultingItemURL: nil)
                } catch {
                    try? FileManager.default.removeItem(at: stale)
                }
            }
            NotificationCenter.default.post(name: .clarcLyricsSaved, object: audioURL)
            print("[Clarc] Save OK")
        } catch {
            showTransientError("Failed to save .clarc: \(error.localizedDescription)")
            print("[Clarc] Failed to save: \(error)")
        }
    }

    // MARK: - Export (clarc / lrc, optional break strip)

    func exportLyrics() -> URL? {
        guard let audioURL = currentTrackURL else { return nil }

        let panel = NSSavePanel()
        let base = audioURL.deletingPathExtension().lastPathComponent
        panel.directoryURL = audioURL.deletingLastPathComponent()

        let accessory = ClarcExportAccessoryView(base: base)
        accessory.onFormatChange = { [weak panel] isClarc in
            guard let panel else { return }
            panel.allowedContentTypes = [UTType(filenameExtension: isClarc ? "clarc" : "lrc")].compactMap { $0 }
            panel.nameFieldStringValue = base + (isClarc ? ".clarc" : ".lrc")
        }
        accessory.isClarc = true
        panel.accessoryView = accessory
        panel.allowedContentTypes = [UTType(filenameExtension: "clarc")].compactMap { $0 }
        panel.nameFieldStringValue = base + ".clarc"
        panel.prompt = "Export"

        guard panel.runModal() == .OK, let chosen = panel.url else { return nil }

        let ext = accessory.isClarc ? "clarc" : "lrc"
        let saveURL = chosen.pathExtension.lowercased() == ext
            ? chosen
            : chosen.deletingPathExtension().appendingPathExtension(ext)

        var exportLines = lines.enumerated()
            .sorted { ($0.element.time, $0.offset) < ($1.element.time, $1.offset) }
            .map(\.element)
        if accessory.removeBreaks {
            exportLines = exportLines.filter { line in
                let t = line.text.trimmingCharacters(in: .whitespaces)
                if t.isEmpty { return true }
                return !t.allSatisfy { $0 == "." || $0 == "…" }
            }
        }

        let content = accessory.isClarc
            ? ClarcParser.compose(
                metadata: ClarcParser.from(lrc: metadata),
                lines: exportLines.map(\.asLrcLine))
            : exportLrcText(metadata: metadata, lines: exportLines)

        do {
            try content.write(to: saveURL, atomically: true, encoding: .utf8)
            return saveURL
        } catch {
            print("[Clarc] Failed to export: \(error)")
            return nil
        }
    }

    private func exportLrcText(metadata: LrcMetadata, lines: [EditableLrcLine]) -> String {
        var content = ""
        if !metadata.isEmpty {
            content = metadata.toLrcString() + "\n"
        }
        content += lines.map { line in
            let totalCs = Int((max(0, line.time) * 100.0).rounded())
            let minutes = totalCs / 6000
            let seconds = (totalCs / 100) % 60
            let fraction = totalCs % 100
            return String(format: "[%02d:%02d.%02d]%@", minutes, seconds, fraction, line.text)
        }.joined(separator: "\n")
        return content
    }

    // MARK: - LRC → CLARC Conversion (drop flow)

    struct PendingClarcConversion: Identifiable {
        let id = UUID()
        let sourceURL: URL
        var title: String
        var artists: [String]
        var writer: String
        var album: String
        var duration: String
        var lines: [EditableLrcLine]
        var hadMeta: Bool
    }

    @Published var pendingConversion: PendingClarcConversion?
    private var conversionQueue: [URL] = []

    func handleConverterDrop(_ urls: [URL]) {
        for url in urls {
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            switch url.pathExtension.lowercased() {
            case "clarc":
                adoptClarc(at: url, ifAudioMatches: false)
            case "lrc":
                beginClarcConversion(from: url)
            default:
                break
            }
        }
    }

    func beginClarcConversion(from url: URL) {
        guard pendingConversion == nil else {
            conversionQueue.append(url)
            return
        }
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let result = LrcParser.load(from: url)
        guard !result.metadata.isEmpty || !result.lines.isEmpty else {
            showTransientError("No lyrics inside \(url.lastPathComponent)")
            return
        }

        let rawArtist = result.metadata.artist.trimmingCharacters(in: .whitespaces)
        let split = ArtistMatcher.splitRaw(rawArtist)
        let pending = PendingClarcConversion(
            sourceURL: url,
            title: result.metadata.title,
            artists: split.isEmpty && !rawArtist.isEmpty ? [rawArtist] : split,
            writer: result.metadata.author,
            album: result.metadata.album,
            duration: normalizeDurationTag(result.metadata.length),
            lines: result.lines.map { EditableLrcLine(from: $0) },
            hadMeta: !result.metadata.isEmpty)
        pendingConversion = pending

        if pending.duration.isEmpty {
            Task { await self.lookupAudioDuration(for: pending) }
        }
    }

    func cancelClarcConversion() {
        pendingConversion = nil
        conversionQueue.removeAll()
    }

    func confirmClarcConversion(title: String, artists: [String], writer: String, album: String, duration: String) {
        guard let pending = pendingConversion else { return }
        pendingConversion = nil
        Task {
            await performClarcConversion(
                pending,
                title: title,
                artists: artists.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty },
                writer: writer,
                album: album,
                duration: duration)
            if self.pendingConversion == nil, let next = self.conversionQueue.first {
                self.conversionQueue.removeFirst()
                self.beginClarcConversion(from: next)
            }
        }
    }

    private func performClarcConversion(
        _ pending: PendingClarcConversion,
        title: String,
        artists: [String],
        writer: String,
        album: String,
        duration: String
    ) async {
        var meta = ClarcMetadata()
        meta.title = title.trimmingCharacters(in: .whitespaces)
        meta.artists = artists
        meta.writer = writer.trimmingCharacters(in: .whitespaces)
        meta.album = album.trimmingCharacters(in: .whitespaces)
        meta.duration = duration.trimmingCharacters(in: .whitespaces)

        let content = ClarcParser.compose(
            metadata: meta,
            lines: pending.lines.map(\.asLrcLine))
        let destURL = pending.sourceURL
            .deletingLastPathComponent()
            .appendingPathComponent(pending.sourceURL.deletingPathExtension().lastPathComponent + ".clarc")

        do {
            try content.write(to: destURL, atomically: true, encoding: .utf8)
        } catch {
            showTransientError("Couldn't write .clarc: \(error.localizedDescription)")
            return
        }

        do {
            try FileManager.default.trashItem(at: pending.sourceURL, resultingItemURL: nil)
        } catch {
            try? FileManager.default.removeItem(at: pending.sourceURL)
        }
        print("[Clarc] Converted \(pending.sourceURL.lastPathComponent) → \(destURL.lastPathComponent)")
        adoptClarc(at: destURL, ifAudioMatches: true)
    }

    func adoptClarcFile(_ url: URL) {
        adoptClarc(at: url, ifAudioMatches: false)
    }

    private func adoptClarc(at url: URL, ifAudioMatches: Bool) {
        if ifAudioMatches, let audio = currentTrackURL {
            guard audio.deletingPathExtension().lastPathComponent
                == url.deletingPathExtension().lastPathComponent else { return }
        }
        guard let content = try? String(contentsOf: url, encoding: .utf8),
              let doc = ClarcParser.parse(content) else {
            showTransientError("Not a valid CLARC file: \(url.lastPathComponent)")
            return
        }
        if currentTrackURL == nil {
            trackName = url.deletingPathExtension().lastPathComponent
        }
        lrcFileURL = url
        metadata = doc.metadata.toLrcMetadata
        lines = doc.lines.map { EditableLrcLine(from: $0) }
        markClean()
    }

    private func lookupAudioDuration(for pending: PendingClarcConversion) async {
        let base = pending.sourceURL.deletingPathExtension().lastPathComponent
        let lrcDir = pending.sourceURL.deletingLastPathComponent()
        let audioExts = ["mp3", "wav", "m4a", "flac", "aac", "caf", "ogg", "aif", "aiff"]
        var audioURL: URL?
        for dir in [lrcDir, lrcDir.deletingLastPathComponent()] {
            guard let contents = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { continue }
            if let match = contents.first(where: {
                $0.deletingPathExtension().lastPathComponent == base
                    && audioExts.contains($0.pathExtension.lowercased())
            }) {
                audioURL = match
                break
            }
        }
        guard let audioURL else { return }
        let fileDur = (try? AudioHelpers.readAudio(url: audioURL)).map { Double($0.length) / $0.processingFormat.sampleRate }
        guard var p = pendingConversion, p.id == pending.id,
              let d = fileDur, d.isFinite, d > 0, p.duration.isEmpty else { return }
        p.duration = String(format: "%02d:%02d", Int(d) / 60, Int(d) % 60)
        pendingConversion = p
    }

    private func normalizeDurationTag(_ tag: String) -> String {
        let trimmed = tag.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !trimmed.allSatisfy({ $0 == "0" || $0 == ":" }) else { return "" }
        return trimmed
    }

    private func showTransientError(_ message: String) {
        loadError = message
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if self?.loadError == message { self?.loadError = nil }
        }
    }
}

// MARK: - Export Accessory (format switch + break strip)

final class ClarcExportAccessoryView: NSView {
    var onFormatChange: ((Bool) -> Void)?

    var isClarc: Bool {
        get { formatPopup.indexOfSelectedItem == 0 }
        set { formatPopup.selectItem(at: newValue ? 0 : 1) }
    }
    var removeBreaks: Bool { removeBreaksCheck.state == .on }

    private let formatPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let removeBreaksCheck = NSButton(title: "Remove \"...\" break lines", target: nil, action: nil)

    init(base: String) {
        super.init(frame: NSRect(x: 0, y: 0, width: 300, height: 78))
        setUp()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: 300, height: 78)
    }

    private func setUp() {
        formatPopup.addItems(withTitles: ["CLARC (.clarc)", "LRC (.lrc)"])
        formatPopup.selectItem(at: 0)
        formatPopup.font = NSFont.systemFont(ofSize: 12)
        formatPopup.target = self
        formatPopup.action = #selector(formatChanged)

        removeBreaksCheck.setButtonType(.switch)
        removeBreaksCheck.font = NSFont.systemFont(ofSize: 12)
        removeBreaksCheck.state = .off

        let formatLabel = NSTextField(labelWithString: "FORMAT")
        formatLabel.font = NSFont.monospacedSystemFont(ofSize: 9, weight: .bold)
        formatLabel.textColor = .secondaryLabelColor

        let formatRow = NSStackView(views: [formatLabel, formatPopup])
        formatRow.orientation = .horizontal
        formatRow.spacing = 10

        let column = NSStackView(views: [formatRow, removeBreaksCheck])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 8

        addSubview(column)
        column.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            column.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            column.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -4),
            column.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            column.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
        ])
    }

    @objc private func formatChanged() {
        onFormatChange?(isClarc)
    }
}

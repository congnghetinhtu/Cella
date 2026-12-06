
//
//  MixAudioEngine.swift
//  Cella
//
//  AVAudioEngine-based dual-player audio engine for automix.
//  BPM sync, beat phase alignment, vocal-preserving crossfade.
//  Gradual tempo synchronization with multi-step rate adjustment.
//

import AVFoundation
import Accelerate
import SPFKAudioBase

typealias TrackEndHandler = () -> Void

class MixAudioEngine {
    // MARK: - Properties

    private let engine = AVAudioEngine()
    private let playerA = AVAudioPlayerNode()
    private let playerB = AVAudioPlayerNode()
    private let timePitchA = AVAudioUnitTimePitch()
    private let timePitchB = AVAudioUnitTimePitch()
    private let eqA = AVAudioUnitEQ(numberOfBands: 3)
    private let eqB = AVAudioUnitEQ(numberOfBands: 3)
    private let reverbA = AVAudioUnitReverb()
    private let reverbB = AVAudioUnitReverb()
    private let hallReverb = AVAudioUnitReverb()
    private let profileEq: AVAudioUnitEQ
    private let surroundEq: AVAudioUnitEQ

    /// Stereo width factor for the current surround mode. Updated by the
    /// ramp timer. `StereoWidthEffect.process()` reads this value to apply
    /// real-time M/S widening to the mixer output buffer.
    private var currentWidthValue: Float = 1.0

    /// Current surround staging mode (family of stage EQ + reverb mix).
    private var surroundMode: SurroundMode = .off
    /// Reverb node for surround/preset ambience (wet/dry driven by callers).
    private var motionReverb = false
    /// Index (0–9) of a soloed EQ band, or nil. All other bands bypassed.
    private var soloBand: Int?

    private let peakLimiter: AVAudioUnit = {
        let desc = AudioComponentDescription(
            componentType: kAudioUnitType_Effect,
            componentSubType: kAudioUnitSubType_PeakLimiter,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0, componentFlagsMask: 0
        )
        var result: AVAudioUnit?
        let semaphore = DispatchSemaphore(value: 0)
        AVAudioUnit.instantiate(with: desc, options: []) { au, _ in
            result = au
            semaphore.signal()
        }
        semaphore.wait()
        guard let unit = result else {
            fatalError("MixAudioEngine: failed to instantiate Apple PeakLimiter")
        }
        return unit
    }()
    private let mixerNode = AVAudioMixerNode()

    private var currentPlayer: AVAudioPlayerNode
    private var otherPlayer: AVAudioPlayerNode
    private var currentTimePitch: AVAudioUnitTimePitch
    private var otherTimePitch: AVAudioUnitTimePitch
    private var currentEQ: AVAudioUnitEQ { playerA === currentPlayer ? eqA : eqB }
    private var otherEQ: AVAudioUnitEQ { playerA === currentPlayer ? eqB : eqA }
    private var currentReverb: AVAudioUnitReverb { playerA === currentPlayer ? reverbA : reverbB }
    private var otherReverb: AVAudioUnitReverb { playerA === currentPlayer ? reverbB : reverbA }

    private var currentURL: URL?
    private var currentDuration: TimeInterval = 0

    private let config: AudioConfig

    var onTrackEnd: TrackEndHandler?
    var onCrossfadeCompleted: (() -> Void)?
    /// Fired the moment a blend actually starts, carrying the chosen transition
    /// style so the UI (playing pill) can name the method instead of "Mixing".
    var onCrossfadeStarted: ((TransitionStyle) -> Void)?

    private(set) var isPlaying = false
    private(set) var isCrossfading = false
    /// Solo play-through: no beat-aligned crossfade trigger — track plays to its
    /// true end. Set by playThroughToEnd(), cleared by stop/crossfade/resume.
    private(set) var soloPlayThrough = false

    private var crossfadeTimer: Timer?
    private var trackEndTimer: Timer?
    private var preCrossfadeTimer: Timer?
    private var trackStartTime: Date?
    private var fxRampTimer: Timer?
    private var reverbRampTimer: Timer?

    private var remainingAtStart: TimeInterval = 0
    private var seekOffset: TimeInterval = 0
    /// Full-song timestamp corresponding to sample 0 of the currently scheduled
    /// audio on `currentPlayer` (0 on loadTrack, seek time on seek, and
    /// `incomingCueOffset - padTrackSec` after an AutoMix swap). Used with
    /// `currentPlayer.playerTime(forNodeTime:)` so Tab Cella and Tab Clarc share
    /// the exact same hardware sample-accurate audible clock.
    private var scheduledBaseOffset: TimeInterval = 0
    /// Minimum audible timestamp returned during wireless (AirPlay / HomePod)
    /// buffer pre-roll right after load/seek/resume so lyrics & progress hold
    /// steady at the target instead of jumping backward by 2s before sound arrives.
    private var audibleFloor: TimeInterval = 0
    /// Cached real CoreAudio hardware + stream + wireless (AirPlay / HomePod /
    /// Bluetooth) presentation latency in seconds. Refreshed on start, load,
    /// play, and macOS output-route changes.
    private var cachedOutputLatency: TimeInterval = 0
    private var lastLoggedLatencyKey: String = ""
    /// True after pausing on a high-latency wireless output (> 150ms, e.g.
    /// HomePod Mini / AirPlay) because `currentPlayer` rendered ~2s ahead of
    /// what was audibly heard; resuming re-schedules cleanly from `seekOffset`.
    private var needsReseekOnResume: Bool = false
    private var currentCrossfadeDuration: TimeInterval = 0
    private var currentRate: Float = 1.0
    private var incomingTargetRate: Float = 1.0
    /// Tempo-match rate actually applied during the active blend (for post-
    /// swap bookkeeping + glide-back). Reset on stop / next blend start.
    private var blendTempoRate: Float = 1.0
    /// Real-second silence pad prepended to the incoming buffer (phase align).
    private var blendPadDelay: Double = 0
    private var currentBarTimestamps: [Double] = []
    private var beatAlignedCrossfadeTime: TimeInterval = 0
    private var incomingCueOffset: Double = 0
    private var currentTrackAnalysis: TrackAnalysis?
    /// Optional timestamp of the outgoing track's final lyric line (from `.clarc`/`.lrc`)
    /// so AutoMix waits for the final sung phrase to resolve instead of cutting mid-lyric.
    private var currentOutgoingLastLyric: Double?
    private var crossfadeStartTime: Date?
    /// True when the armed crossfade trigger was picked by the second-half
    /// energy-match search (rather than the legacy near-the-end search) — the
    /// vocal never-cut floor only applies to the legacy path.
    private var triggerFromEnergyMatch: Bool = false

    private var configurationObserver: NSObjectProtocol?
    private var defaultOutputObserver: AudioOutputLatency.DefaultOutputObserver?
    private var latencyRefreshWorkItems: [DispatchWorkItem] = []
    private var actualIncomingDuration: TimeInterval = 0  // post-intro-skip, pre-beat-padding
    private var fullIncomingDuration: TimeInterval = 0    // full source audio duration (untrimmed)
    private var pendingIncomingURL: URL?
    /// Seconds from loadTrack to the scheduled crossfade trigger. The view
    /// model uses it to stage the next track's buffer ahead of time.
    private(set) var crossfadeTriggerDelay: TimeInterval = 0

    /// Background-staged incoming buffer (decode + trim done, silence pad
    /// still pending — the pad needs transition-time phase). Consumed once
    /// by crossfadeToNext when the URL matches; otherwise the sync path runs.
    private struct PreparedCrossfade {
        let url: URL
        let cueOffset: Double
        let buffer: AVAudioPCMBuffer
        let duration: TimeInterval
        let fullDuration: TimeInterval
    }
    private var preparedCrossfade: PreparedCrossfade?
    private var crossfadePrepGeneration = 0

    private var outgoingGain: Float = 1.0
    private var incomingGain: Float = 1.0
    private var outgoingCrossfadeStartPos: TimeInterval = 0
    private var curveExponent: Double = 1.0
    private var moodEqLowPassEndHz: Float = 3000.0  // mood-adapted EQ end frequency
    private var tempoRampTimer: Timer?
    private var tempoRampGeneration: Int = 0
    private var volumeRampTimer: Timer?
    private var volumeGlideTargetGain: Float = 1.0
    private var isVolumeGliding: Bool = false
    private var deckVolumeRampTimer: Timer?
    private var lastIncomingVolume: Float = 1.0

    // MARK: - Initialization

    init(config: AudioConfig = .standard) {
        self.config = config
        self.profileEq = AVAudioUnitEQ(numberOfBands: 10)
        self.surroundEq = AVAudioUnitEQ(numberOfBands: 4)
        self.currentPlayer = playerA
        self.otherPlayer = playerB
        self.currentTimePitch = timePitchA
        self.otherTimePitch = timePitchB

        engageKeylock(timePitchA)
        engageKeylock(timePitchB)

        eqA.globalGain = 0
        eqB.globalGain = 0

        profileEq.globalGain = 0
        surroundEq.globalGain = 0

        setupEngine()
        registerConfigurationObserver()
    }

    deinit {
        if let observer = configurationObserver {
            NotificationCenter.default.removeObserver(observer)
            configurationObserver = nil
        }
        defaultOutputObserver?.invalidate()
        defaultOutputObserver = nil
        for item in latencyRefreshWorkItems { item.cancel() }
        latencyRefreshWorkItems.removeAll()
        stop()
        crossfadeTimer?.invalidate()
        trackEndTimer?.invalidate()
        preCrossfadeTimer?.invalidate()
        tempoRampTimer?.invalidate()
        volumeRampTimer?.invalidate()
        deckVolumeRampTimer?.invalidate()
        fxRampTimer?.invalidate()
        profileRampTimer?.invalidate()
        reverbRampTimer?.invalidate()
    }

    // MARK: - Audio Device / Route Change

    /// Refreshes the real CoreAudio device + stream + AirPlay latency cache.
    /// When `scheduleFollowUp` is true (e.g. after switching to HomePod Mini),
    /// also schedules delayed re-reads once the AirPlay HAL finishes publishing
    /// its final stream latency.
    private func refreshOutputLatency(scheduleFollowUp: Bool = false) {
        let snap = AudioOutputLatency.measure(for: engine)
        cachedOutputLatency = snap.totalAudibleLatency
        let key = "\(snap.deviceID)-\(snap.transportType)-\(Int((snap.totalAudibleLatency * 1000).rounded()))"
        if key != lastLoggedLatencyKey {
            lastLoggedLatencyKey = key
            print("[Engine] \(AudioOutputLatency.logString(for: snap))")
        }

        if scheduleFollowUp {
            for item in latencyRefreshWorkItems { item.cancel() }
            latencyRefreshWorkItems.removeAll()
            for delay in [0.8, 2.0] {
                let work = DispatchWorkItem { [weak self] in
                    self?.refreshOutputLatency(scheduleFollowUp: false)
                }
                latencyRefreshWorkItems.append(work)
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
            }
        }
    }

    /// Restarts the engine and resumes playback when the output device changes
    /// (e.g., headphones unplugged or switching to/from HomePod Mini via AirPlay).
    private func registerConfigurationObserver() {
        configurationObserver = NotificationCenter.default.addObserver(
            forName: Notification.Name.AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            self?.handleEngineConfigurationChange()
        }
        defaultOutputObserver = AudioOutputLatency.DefaultOutputObserver { [weak self] in
            self?.refreshOutputLatency(scheduleFollowUp: true)
        }
    }

    private func handleEngineConfigurationChange() {
        // Capture audible position using the PREVIOUS device's latency before
        // updating to the new output device so the user never misses 2s when
        // switching between HomePod Mini and built-in speakers.
        let wasPlaying = isPlaying
        let position = currentTime
        let rate = currentRate
        let bars = currentBarTimestamps

        if !engine.isRunning {
            try? engine.start()
        }
        refreshOutputLatency(scheduleFollowUp: true)

        guard let url = currentURL, currentDuration > 0 else { return }

        print("[Engine] Output config changed — restarting on new device (wasPlaying=\(wasPlaying), pos=\(String(format: "%.1f", position)), latency=\(String(format: "%.3f", cachedOutputLatency))s)")

        do {
            try reloadTrack(url: url, position: position, rate: rate, barTimestamps: bars, play: wasPlaying)
        } catch {
            print("[Engine] Reload after config change failed: \(error)")
        }
    }

    /// Re-establishes the current track on a (re)started engine at a given position.
    private func reloadTrack(url: URL, position: TimeInterval, rate: Float, barTimestamps: [Double], play: Bool) throws {
        let savedLastLyric = currentOutgoingLastLyric
        cancelTrackEndTimer()
        tempoRampTimer?.invalidate()
        tempoRampTimer = nil
        deckVolumeRampTimer?.invalidate()
        deckVolumeRampTimer = nil
        stop()
        currentOutgoingLastLyric = savedLastLyric

        let file = try AudioHelpers.readAudio(url: url)
        let duration = file.duration

        currentURL = url
        currentDuration = duration
        currentRate = rate
        currentBarTimestamps = barTimestamps

        if currentPlayer === playerA {
            currentTimePitch = timePitchA
            otherTimePitch = timePitchB
        } else {
            currentTimePitch = timePitchB
            otherTimePitch = timePitchA
        }

        playerA.stop(); playerA.reset(); playerB.stop(); playerB.reset()
        currentPlayer.volume = 1.0
        engageKeylock(currentTimePitch, rate: rate)
        otherPlayer.volume = 0
        engageKeylock(otherTimePitch)

        seekOffset = 0
        scheduledBaseOffset = 0
        audibleFloor = 0
        needsReseekOnResume = false
        remainingAtStart = duration / Double(rate)
        trackStartTime = Date()

        currentPlayer.scheduleFile(file, at: nil)
        if position > 0.05 {
            seek(to: position)
        }

        if play {
            currentPlayer.play()
            isPlaying = true
        } else {
            isPlaying = false
        }

        let maxFade = config.generousCrossfadeEstimate
        beatAlignedCrossfadeTime = computeBeatAlignedCrossfadeTime(
            duration: duration,
            rate: Double(rate),
            barTimestamps: barTimestamps,
            crossfadeDuration: maxFade,
            outgoingAnalysis: nil,
            incomingAnalysis: nil
        )
        let reloadDelay = max(0.1, remainingAtStart - beatAlignedCrossfadeTime)
        schedulePreCrossfadeEQ(delay: reloadDelay - 5.0)
        scheduleTrackEndTimer(delay: reloadDelay)

        print("[Engine] Resumed on new device at \(String(format: "%.1f", position))s")

        // Re-apply current width if surround mode is active.
        if surroundMode != .off {
            StereoWidthEffect.currentWidth = widthValue(for: surroundMode)
            currentWidthValue = widthValue(for: surroundMode)
        }
    }

    // MARK: - Engine Setup

    private func setupEngine() {
        engine.attach(playerA)
        engine.attach(playerB)
        engine.attach(timePitchA)
        engine.attach(timePitchB)
        engine.attach(eqA)
        engine.attach(eqB)
        engine.attach(reverbA)
        engine.attach(reverbB)
        engine.attach(profileEq)
        engine.attach(surroundEq)
        engine.attach(hallReverb)
        engine.attach(peakLimiter)
        engine.attach(mixerNode)

        let format = config.processingFormat
        engine.connect(playerA, to: timePitchA, format: format)
        engine.connect(playerB, to: timePitchB, format: format)
        engine.connect(timePitchA, to: eqA, format: format)
        engine.connect(timePitchB, to: eqB, format: format)
        engine.connect(eqA, to: reverbA, format: format)
        engine.connect(eqB, to: reverbB, format: format)
        engine.connect(reverbA, to: mixerNode, format: format)
        engine.connect(reverbB, to: mixerNode, format: format)

        reverbA.loadFactoryPreset(.mediumHall)
        reverbA.wetDryMix = 0
        reverbA.bypass = true
        reverbB.loadFactoryPreset(.mediumHall)
        reverbB.wetDryMix = 0
        reverbB.bypass = true

        mixerNode.volume = 1.0
        engine.connect(mixerNode, to: profileEq, format: format)
        profileEq.globalGain = 0

        engine.connect(profileEq, to: surroundEq, format: format)
        surroundEq.globalGain = 0

        engine.connect(surroundEq, to: hallReverb, format: format)
        hallReverb.loadFactoryPreset(.largeHall)
        hallReverb.wetDryMix = 0

        engine.connect(hallReverb, to: peakLimiter, format: format)

        engine.connect(peakLimiter, to: engine.mainMixerNode, format: nil)

        // Start with current (A) playing, other (B) stopped
        playerA.volume = 1.0
        playerB.volume = 0

        engine.prepare()
        do {
            try engine.start()
        } catch {
            print("[Engine] FAILED to start: \(error)")
        }

        // Stereo width tap — processes M/S widening on the mixer output
        // in-place. Runs every render cycle; StereoWidthEffect.currentWidth
        // controls the width factor (1.0 = unmodified).
        mixerNode.installTap(onBus: 0, bufferSize: 512, format: config.processingFormat) { buffer, _ in
            StereoWidthEffect.process(buffer)
        }

        // Re-apply defaults after engine start — engine may reinitialize
        // node internal state on start, losing pre-attach values.
        engageKeylock(timePitchA)
        engageKeylock(timePitchB)

        for band in profileEq.bands { band.bypass = true }
        profileEq.globalGain = 0

        for band in surroundEq.bands { band.bypass = true }
        surroundEq.globalGain = 0

        hallReverb.wetDryMix = 0

        refreshOutputLatency(scheduleFollowUp: true)
    }

    // MARK: - Playback Controls

    func loadTrack(url: URL, rate: Float = 1.0, barTimestamps: [Double] = [], analysis: TrackAnalysis? = nil) throws {
        cancelTrackEndTimer()
        stop()
        clearPreparedCrossfade()

        // Ensure the audio engine is running — may have been stopped by
        // a device configuration change while idle.
        if !engine.isRunning {
            try? engine.start()
        }
        refreshOutputLatency(scheduleFollowUp: true)

        let file = try AudioHelpers.readAudio(url: url)
        let duration = file.duration

        currentURL = url
        currentDuration = duration
        currentRate = rate
        currentBarTimestamps = barTimestamps

        // Preserve current player assignment — after a crossfade, currentPlayer
        // may be playerB. Hardcoding to playerA would apply rate/bypass to the
        // wrong timePitch node, shifting pitch on the loaded track.
        if currentPlayer === playerA {
            currentTimePitch = timePitchA
            otherTimePitch = timePitchB
        } else {
            currentTimePitch = timePitchB
            otherTimePitch = timePitchA
        }

        playerA.stop()
        playerA.reset()
        playerB.stop()
        playerB.reset()

        resetEQ(eqA)
        resetEQ(eqB)
        resetReverb(reverbA)
        resetReverb(reverbB)

        currentPlayer.volume = 1.0
        engageKeylock(currentTimePitch, rate: rate)
        otherPlayer.volume = 0
        engageKeylock(otherTimePitch)

        remainingAtStart = duration / Double(rate)
        seekOffset = 0
        scheduledBaseOffset = 0
        audibleFloor = 0
        needsReseekOnResume = false
        trackStartTime = Date()

        // Compute beat-aligned crossfade trigger time.
        // Use generous lead time to cover max possible Crossfader.computeCrossfadeParams duration (1.3× config + bar quantization).
        let maxFadeDuration = config.generousCrossfadeEstimate
        beatAlignedCrossfadeTime = computeBeatAlignedCrossfadeTime(
            duration: duration,
            rate: Double(rate),
            barTimestamps: barTimestamps,
            crossfadeDuration: maxFadeDuration,
            outgoingAnalysis: analysis,
            incomingAnalysis: nil
        )

        currentTrackAnalysis = analysis

        currentPlayer.scheduleFile(file, at: nil)
        currentPlayer.play()
        isPlaying = true

        let triggerOffset = remainingAtStart - beatAlignedCrossfadeTime
        let finalDelay = max(0.1, triggerOffset)
        crossfadeTriggerDelay = finalDelay

        print("[Engine] Playing: \(url.lastPathComponent) — \(String(format: "%.1f", duration))s @ rate \(String(format: "%.3f", rate)), crossfade in \(String(format: "%.2f", finalDelay))s (bar=\(String(format: "%.2f", triggerOffset)))")

        // Start low-pass filter 5 seconds before crossfade for smooth prep
        schedulePreCrossfadeEQ(delay: finalDelay - 5.0)
        scheduleTrackEndTimer(delay: finalDelay)
    }

    func play() {
        guard engine.isRunning, !isPlaying else { return }
        refreshOutputLatency(scheduleFollowUp: false)
        if needsReseekOnResume, currentURL != nil {
            needsReseekOnResume = false
            let resumeTarget = currentDuration > 0.1
                ? max(0, min(currentDuration - 0.05, seekOffset))
                : max(0, seekOffset)
            isPlaying = true
            seek(to: resumeTarget)
            return
        }
        needsReseekOnResume = false
        trackStartTime = Date()
        currentPlayer.play()
        isPlaying = true
        restartTrackEndTimer()
    }

    /// Maps a UI volume level `[0, 1]` to a perceptually natural linear gain
    /// (quadratic audio taper: 0.5 → −12 dB ≈ half loudness, 0.7 → −6 dB, 1.0 → 0 dB)
    /// so every step along the rail sounds evenly spaced instead of bunching near 0%.
    private static func perceptualGain(for level: Float) -> Float {
        let clamped = min(1.0, max(0.0, level))
        return clamped * clamped
    }

    func smoothVolume(to target: Float, duration: TimeInterval = 0.25) {
        volumeRampTimer?.invalidate()
        volumeRampTimer = nil
        isVolumeGliding = false
        let start = mixerNode.volume
        let targetGain = Self.perceptualGain(for: target)
        volumeGlideTargetGain = targetGain
        guard duration > 0, abs(targetGain - start) > 0.0005 else {
            mixerNode.volume = targetGain
            return
        }
        let interval: TimeInterval = 1.0 / 60.0
        let origin = ProcessInfo.processInfo.systemUptime
        volumeRampTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            let t = min(1.0, max(0.0, (ProcessInfo.processInfo.systemUptime - origin) / duration))
            let s = t * t * (3.0 - 2.0 * t)
            self.mixerNode.volume = start + Float(s) * (targetGain - start)
            if t >= 1.0 {
                timer.invalidate()
                self.volumeRampTimer = nil
                self.mixerNode.volume = targetGain
            }
        }
        volumeRampTimer?.tolerance = 0.004
    }

    /// Silky 60Hz exponential-chase volume glide for interactive scroll/drag:
    /// feels instantaneous under trackpad/mouse while eliminating zipper clicks
    /// and stepped jumps across wheel notches.
    func glideVolume(to target: Float) {
        let targetGain = Self.perceptualGain(for: target)
        volumeGlideTargetGain = targetGain
        if !isVolumeGliding {
            volumeRampTimer?.invalidate()
            volumeRampTimer = nil
        }
        if abs(targetGain - mixerNode.volume) < 0.0004 {
            volumeRampTimer?.invalidate()
            volumeRampTimer = nil
            isVolumeGliding = false
            mixerNode.volume = targetGain
            return
        }
        guard volumeRampTimer == nil else { return }
        isVolumeGliding = true
        volumeRampTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            let cur = self.mixerNode.volume
            let diff = self.volumeGlideTargetGain - cur
            if abs(diff) < 0.0005 {
                self.mixerNode.volume = self.volumeGlideTargetGain
                timer.invalidate()
                self.volumeRampTimer = nil
                self.isVolumeGliding = false
                return
            }
            self.mixerNode.volume = cur + diff * 0.34
        }
        volumeRampTimer?.tolerance = 0.004
    }

    /// Immediate perceptual volume without timer (used on pause/resume restore).
    func setVolumeImmediate(_ volume: Float) {
        volumeRampTimer?.invalidate()
        volumeRampTimer = nil
        isVolumeGliding = false
        let targetGain = Self.perceptualGain(for: volume)
        volumeGlideTargetGain = targetGain
        mixerNode.volume = targetGain
    }

    func pause() {
        guard isPlaying else { return }
        // Capture exact audible position BEFORE pausing so resume/UI stay locked.
        let pos = currentTime
        currentPlayer.pause()
        seekOffset = pos
        audibleFloor = pos
        remainingAtStart = max(0, currentDuration - pos)
        needsReseekOnResume = cachedOutputLatency > 0.15
        isPlaying = false
        cancelTrackEndTimer()
        // Abandon any in-flight crossfade blend: a paused clock must never drive
        // completeCrossfade (which force-resumes playback on progress >= 1).
        crossfadeTimer?.invalidate()
        crossfadeTimer = nil
        isCrossfading = false
        // Cancel any active tempo recovery ramp — resume will restart if needed
        tempoRampTimer?.invalidate()
        tempoRampTimer = nil
        deckVolumeRampTimer?.invalidate()
        deckVolumeRampTimer = nil
    }

    func stop() {
        playerA.stop()
        playerA.reset()
        playerB.stop()
        playerB.reset()
        currentWidthValue = 1.0
        StereoWidthEffect.currentWidth = 1.0
        resetEQ(eqA)
        resetEQ(eqB)
        resetReverb(reverbA)
        resetReverb(reverbB)
        isPlaying = false
        isCrossfading = false
        soloPlayThrough = false
        currentURL = nil
        currentDuration = 0
        seekOffset = 0
        scheduledBaseOffset = 0
        audibleFloor = 0
        needsReseekOnResume = false
        pendingIncomingURL = nil
        currentRate = 1.0
        incomingTargetRate = 1.0
        blendTempoRate = 1.0
        blendPadDelay = 0
        crossfadeStartTime = nil
        lastIncomingVolume = 1.0
        cancelTrackEndTimer()
        cancelPreCrossfadeEQ()
        crossfadeTimer?.invalidate()
        crossfadeTimer = nil
        tempoRampTimer?.invalidate()
        tempoRampTimer = nil
        deckVolumeRampTimer?.invalidate()
        deckVolumeRampTimer = nil
        currentOutgoingLastLyric = nil

        engageKeylock(timePitchA)
        engageKeylock(timePitchB)
    }

    // MARK: - Playback Head

    /// Current playback head in source samples (0-based), or nil if unknown.
    private func currentPlaybackFrame() -> Int64? {
        guard let nodeTime = currentPlayer.lastRenderTime,
              let playerTime = currentPlayer.playerTime(forNodeTime: nodeTime) else {
            return nil
        }
        return Int64(playerTime.sampleTime) + Int64(seekOffset * playerTime.sampleRate)
    }

    var isWidenModeActive: Bool { surroundMode != .off }

    func seek(to time: TimeInterval) {
        guard let url = currentURL else { return }

        cancelTrackEndTimer()
        // Abandon any in-flight crossfade blend — a seek must not let the blend
        // timer drive completeCrossfade (which force-resumes playback on progress >= 1).
        crossfadeTimer?.invalidate()
        crossfadeTimer = nil
        isCrossfading = false
        // Cancel any active tempo recovery ramp
        tempoRampTimer?.invalidate()
        tempoRampTimer = nil
        deckVolumeRampTimer?.invalidate()
        deckVolumeRampTimer = nil

        do {
            let file = try AudioHelpers.readAudio(url: url)

            currentPlayer.stop()
            currentPlayer.reset()
            otherPlayer.stop()
            otherPlayer.reset()
            resetEQ(eqA)
            resetEQ(eqB)

            currentRate = 1.0
            engageKeylock(currentTimePitch)
            engageKeylock(otherTimePitch)

            let sampleRate = file.processingFormat.sampleRate
            let framePosition = AVAudioFramePosition(time * sampleRate)

            guard framePosition >= 0, framePosition < file.length else { return }

            let remainingFrames = AVAudioFrameCount(file.length - framePosition)
            let seekDuration = Double(remainingFrames) / sampleRate
            remainingAtStart = seekDuration / Double(currentRate)
            seekOffset = time
            scheduledBaseOffset = time
            audibleFloor = time
            needsReseekOnResume = false
            trackStartTime = Date()

            currentPlayer.scheduleSegment(file, startingFrame: framePosition, frameCount: remainingFrames, at: nil)
            if isPlaying {
                currentPlayer.play()
            }
            if soloPlayThrough {
                if remainingAtStart > 0 {
                    scheduleTrackEndTimer(delay: max(0.1, remainingAtStart))
                }
                return
            }
            // Reuse the armed trigger (bar seam in FULL-song time). If the user
            // scrubbed past the planned seam (e.g. near the end to preview the
            // AutoMix), pick an upcoming bar a few seconds ahead instead of
            // waiting until 0.0s remaining and cutting into silence!
            let remaining = trueRemaining()
            let effEnd: Double
            if let trail = currentTrackAnalysis?.trailingSilence, trail > 1.0 {
                effEnd = min(currentDuration, trail)
            } else {
                effEnd = currentDuration
            }
            let effectiveRemaining = max(0, effEnd - time)
            let newDelay: TimeInterval
            if remaining > beatAlignedCrossfadeTime {
                newDelay = remaining - beatAlignedCrossfadeTime
            } else if effectiveRemaining > 4.0 {
                let targetMinTime = time + 1.5
                let minFadeRoom = min(config.crossfadeDuration, effectiveRemaining * 0.65)
                let maxSafeTime = max(targetMinTime, effEnd - max(4.0, minFadeRoom))
                if let bar = currentBarTimestamps.first(where: { $0 >= targetMinTime && $0 <= maxSafeTime }) {
                    newDelay = max(0.5, bar - time)
                } else {
                    newDelay = max(1.0, effectiveRemaining - minFadeRoom)
                }
            } else {
                newDelay = 0.25
            }
            crossfadeTriggerDelay = newDelay
            schedulePreCrossfadeEQ(delay: newDelay - 5.0)
            scheduleTrackEndTimer(delay: newDelay)
            print("[Engine] Seek to \(String(format: "%.1f", time))s — transition armed in \(String(format: "%.1f", newDelay))s (remaining=\(String(format: "%.1f", remaining))s)")
        } catch {
            print("[Engine] Seek failed: \(error)")
        }
    }

    // MARK: - Automix Crossfade

    /// Full automix transition with beat phase alignment, vocal preservation,
    /// gradual tempo sync, and soft limiting.
    /// Returns `false` when a crossfade is already in progress (caller should
    /// not advance the queue).
    /// Full decode + cue-point trim of the incoming track (no silence pad —
    /// beatPhaseDelay is only known at transition time). Keeps the natural
    /// opening intact from `cueOffset` (never destructively chopping to
    /// `beatTimestamps.first` — true bar-to-bar phase alignment happens via
    /// `computeIncomingPhaseDelay` + silence padding).
    /// Heavy: whole-file decode, conversion, and buffer copies. Must run off
    /// the main thread (see prepareCrossfadeBuffer); the in-transition sync
    /// call is a last-resort fallback. Returns nil buffer when the file
    /// should stream directly instead (trim failed) — duration still set.
    private func decodeIncomingBuffer(
        incomingURL: URL,
        params: CrossfadeParams
    ) throws -> (buffer: AVAudioPCMBuffer?, duration: TimeInterval, fullDuration: TimeInterval, cueOffset: Double) {
        let incomingFile = try AudioHelpers.readAudio(url: incomingURL)
        let incomingDuration = incomingFile.duration
        // Use engine processing format sample rate for frame calculations,
        // since readEntireFile converts buffers to engine format.
        let sampleRate = config.processingFormat.sampleRate
        let cueOffset = max(0.0, params.vocalConnectionPoint)

        if cueOffset > 0.02 {
            let duration = max(1.0, incomingDuration - cueOffset)  // trimmed buffer length
            print("[Engine] Entry trim \(String(format: "%.2f", cueOffset))s (skipIntro=\(params.skipIntro))")

            let fileBuffer = try readEntireFile(incomingFile)
            let skipFrames = AVAudioFramePosition(cueOffset * sampleRate)
            if skipFrames > 0, skipFrames < AVAudioFramePosition(fileBuffer.frameLength) {
                let remainingFrames = fileBuffer.frameLength - AVAudioFrameCount(skipFrames)
                if let trimmed = AudioHelpers.extractBuffer(fileBuffer, from: skipFrames, frameCount: remainingFrames) {
                    return (trimmed, duration, incomingDuration, cueOffset)
                }
            }
            return (nil, duration, incomingDuration, cueOffset)
        }

        let fileBuffer = try readEntireFile(incomingFile)
        return (fileBuffer, incomingDuration, incomingDuration, 0.0)
    }

    /// Background-decodes + trims the upcoming track ahead of the automatic
    /// transition, so the bar-boundary handoff never blocks main on a full
    /// file decode. Safe to call from main; stale results are dropped and a
    /// URL or cue-offset mismatch at transition time silently uses the sync path.
    func prepareCrossfadeBuffer(
        incomingURL: URL,
        params: CrossfadeParams,
        incomingAnalysis: TrackAnalysis?
    ) {
        _ = incomingAnalysis
        crossfadePrepGeneration += 1
        let gen = crossfadePrepGeneration
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            guard let made = try? self.decodeIncomingBuffer(
                incomingURL: incomingURL,
                params: params
            ), let buffer = made.buffer else { return }
            // Hop to main for the handoff so crossfadeToNext (main) never races it.
            DispatchQueue.main.async { [weak self, buffer] in
                guard let self, gen == self.crossfadePrepGeneration else { return }
                self.preparedCrossfade = PreparedCrossfade(
                    url: incomingURL,
                    cueOffset: made.cueOffset,
                    buffer: buffer,
                    duration: made.duration,
                    fullDuration: made.fullDuration
                )
            }
        }
    }

    /// Computes the real-second silence pad `beatPhaseDelay` to prepend to the
    /// incoming buffer (starting at `cueOffset`) so the incoming track's first
    /// bar downbeat lands sample-accurately on an outgoing bar downbeat,
    /// compensating for any `AVAudioUnitTimePitch` DSP latency difference between decks.
    private func computeIncomingPhaseDelay(
        outgoingNow: Double,
        outEffectiveEnd: Double,
        desiredCrossfadeDuration: Double,
        cueOffset: Double,
        tempoRate: Double,
        relativeInLatency: Double,
        outgoingAnalysis: TrackAnalysis?,
        incomingAnalysis: TrackAnalysis?,
        beatPhaseLock: Bool
    ) -> (padDelay: Double, inRefBar: Double, alignedGrid: String) {
        guard beatPhaseLock, let outAnalysis = outgoingAnalysis else {
            return (0, cueOffset, "unlocked")
        }
        let outBars = outAnalysis.barTimestamps
        let outBeats = outAnalysis.beatTimestamps
        guard !outBars.isEmpty || !outBeats.isEmpty else {
            return (0, cueOffset, "no-out-grid")
        }

        // Locate the incoming track's reference bar downbeat at or after `cueOffset`
        // so that bar-1 of Track 2 locks directly onto bar-1 of Track 1 (preserving
        // any natural pickup/anacrusis notes between `cueOffset` and `inRefBar`).
        let inBars = incomingAnalysis?.barTimestamps ?? []
        let inBeats = incomingAnalysis?.beatTimestamps ?? []
        let inBarInterval: Double = {
            if let bpm = incomingAnalysis?.bpm, bpm > 0 { return 240.0 / bpm }
            return 2.0
        }()
        var inRefBar = cueOffset
        if let firstBar = inBars.first(where: { $0 >= cueOffset - 0.02 }) {
            inRefBar = firstBar
            if inRefBar - cueOffset > inBarInterval * 1.1 {
                let stepsBack = floor((inRefBar - cueOffset) / inBarInterval)
                inRefBar = max(cueOffset, inRefBar - stepsBack * inBarInterval)
            }
        } else if let firstBeat = inBeats.first(where: { $0 >= cueOffset - 0.02 }) {
            inRefBar = firstBeat
        }

        let safeRate = max(0.25, tempoRate)
        let inOffsetToBarReal = max(0.0, (inRefBar - cueOffset) / safeRate)
        // Earliest outgoing render-timeline moment Track 2's reference downbeat can
        // exit `otherTimePitch` when `padDelay == 0`.
        let earliestArrival = outgoingNow + relativeInLatency + inOffsetToBarReal

        // Prefer aligning to an outgoing BAR line so 4/4 phrases & kicks lock cleanly.
        var barTarget: Double?
        for barTime in outBars where barTime >= earliestArrival - 0.03 {
            barTarget = barTime
            break
        }
        if barTarget == nil, let lastBar = outBars.last, let outBPM = outAnalysis.bpm, outBPM > 0 {
            let outBarInterval = 240.0 / outBPM
            var candidate = lastBar + outBarInterval
            while candidate < earliestArrival - 0.03 {
                candidate += outBarInterval
            }
            barTarget = candidate
        }

        var padDelay = max(0.0, (barTarget ?? earliestArrival) - earliestArrival)
        var alignedGrid = "bar"

        // If waiting for a full bar would squeeze Track 1's remaining audible audio
        // too tight (or exceed 2.4s on a slow track), lock onto the nearest outgoing
        // BEAT instead so kick/pulse stays 100% synced without starving Track 1.
        let remainingAfterBarPad = outEffectiveEnd - (outgoingNow + padDelay)
        let squeezesOutgoing = remainingAfterBarPad < desiredCrossfadeDuration * 0.85 && padDelay > 0.70
        if (squeezesOutgoing || padDelay > 2.4) && !outBeats.isEmpty {
            var beatTarget: Double?
            for beatTime in outBeats where beatTime >= earliestArrival - 0.03 {
                beatTarget = beatTime
                break
            }
            if beatTarget == nil, let lastBeat = outBeats.last, let outBPM = outAnalysis.bpm, outBPM > 0 {
                let beatInterval = 60.0 / outBPM
                var candidate = lastBeat + beatInterval
                while candidate < earliestArrival - 0.03 {
                    candidate += beatInterval
                }
                beatTarget = candidate
            }
            if let beatTarget {
                let beatPad = max(0.0, beatTarget - earliestArrival)
                if beatPad < padDelay {
                    padDelay = beatPad
                    alignedGrid = "beat"
                }
            }
        }

        return (padDelay, inRefBar, alignedGrid)
    }

    /// Measures whether the outgoing track is ALREADY naturally fading out across
    /// the upcoming crossfade window. Returns an extra hold offset `[0.0, 0.12]`
    /// so our mixer fader doesn't multiply on top of the track's own outro decay
    /// and make Track 1 vanish prematurely.
    private static func computeOutgoingHoldExtra(
        analysis: TrackAnalysis?,
        startPos: Double,
        duration: Double,
        crossfadeDuration: Double
    ) -> Double {
        guard let energy = analysis?.energyProfile, energy.count >= 8,
              duration > 0, crossfadeDuration > 1.0 else { return 0 }
        let n = energy.count
        func avgEnergy(from t0: Double, to t1: Double) -> Double {
            let lo = max(0, min(n - 1, Int((t0 / duration) * Double(n))))
            let hi = max(lo + 1, min(n, Int((t1 / duration) * Double(n))))
            var sum: Double = 0
            for i in lo..<hi { sum += Double(energy[i]) }
            return sum / Double(max(1, hi - lo))
        }
        let earlyAvg = avgEnergy(from: startPos, to: startPos + crossfadeDuration * 0.30)
        let lateAvg = avgEnergy(from: startPos + crossfadeDuration * 0.45, to: startPos + crossfadeDuration)
        guard earlyAvg > 0.015 else { return 0.08 }
        let decayRatio = lateAvg / earlyAvg
        // If Track 1 stays full energy (ratio >= 0.78), no extra hold needed.
        // If Track 1 decays strongly (ratio <= 0.35), grant full +0.12 extra hold.
        guard decayRatio < 0.78 else { return 0 }
        let strength = min(1.0, max(0.0, (0.78 - decayRatio) / 0.43))
        return 0.12 * strength
    }

    /// Drops any staged buffer (track changed, fresh load, queue cleared).
    func clearPreparedCrossfade() {
        crossfadePrepGeneration += 1
        preparedCrossfade = nil
    }

    @discardableResult
    func crossfadeToNext(
        outgoingURL: URL,
        incomingURL: URL,
        crossfader: Crossfader,
        params: CrossfadeParams,
        outgoingAnalysis: TrackAnalysis? = nil,
        incomingAnalysis: TrackAnalysis? = nil
    ) -> Bool {
        guard !isCrossfading else {
            print("[Engine] Crossfade skipped — already in progress")
            return false
        }

        guard !soloPlayThrough else {
            print("[Engine] Crossfade refused — solo play-through")
            return false
        }

        soloPlayThrough = false
        cancelTrackEndTimer()
        cancelPreCrossfadeEQ()
        tempoRampTimer?.invalidate()
        tempoRampTimer = nil
        deckVolumeRampTimer?.invalidate()
        deckVolumeRampTimer = nil
        currentOutgoingLastLyric = nil

        // Sync timePitch with actual current player — after a crossfade role swap,
        // currentTimePitch may still point to the old node.
        if currentPlayer === playerA {
            currentTimePitch = timePitchA
            otherTimePitch = timePitchB
        } else {
            currentTimePitch = timePitchB
            otherTimePitch = timePitchA
        }

        let windDownBody = Float(params.outgoingWindDownBodyRate)
        let windDownTail = Float(params.outgoingWindDownTailRate)
        let windDownActive = !params.beatPhaseLock && windDownTail < 0.985 && windDownBody <= 1.0
        let windDownDepth: Float = windDownActive
            ? min(1.0, max(0.0, (1.0 - windDownTail) / 0.15))
            : 0.0
        let startingOutRate: Float = max(0.25, min(1.5, currentTimePitch.rate))

        // Both decks stay keylocked (never toggle bypass mid-song). Wind-down uses a
        // finer overlap for cleaner stretch; synced blends ride the master-tempo glide.
        engageKeylock(currentTimePitch, rate: startingOutRate, overlap: windDownActive ? 16.0 : 8.0)
        let tempoRate = Float(params.tempoRate)
        engageKeylock(otherTimePitch, rate: tempoRate)

        do {
            pendingIncomingURL = incomingURL
            let targetCueOffset = max(0.0, params.vocalConnectionPoint)
            let outEffEnd: Double
            if let trail = outgoingAnalysis?.trailingSilence, trail > 1.0 {
                outEffEnd = min(currentDuration, trail)
            } else {
                outEffEnd = currentDuration
            }

            // ── 0. MOOD PRESERVATION ──────────────────────────────────────
            // Compute mood-based EQ warmth without distorting blend length.
            let moodParams = computeMoodPreservationParams(
                outgoingAnalysis: outgoingAnalysis,
                incomingAnalysis: incomingAnalysis
            )
            self.moodEqLowPassEndHz = max(2800.0, moodParams.eqLowPassEndHz)

            // ── 1. BPM SYNC / PITCH-LOCKED WIND-DOWN ────────────────────
            let outBPM = outgoingAnalysis?.bpm ?? 0
            let inBPM = incomingAnalysis?.bpm ?? 0
            incomingTargetRate = tempoRate
            let windDownLog = windDownActive
                ? String(format: " | windDown(pitch=0)=%.2f→%.2f", windDownBody, windDownTail)
                : ""
            print("[Engine] Style=\(params.style.rawValue) (\(params.styleReason)) | out \(String(format: "%.1f", outBPM)) BPM → in \(String(format: "%.1f", inBPM)) BPM @ rate \(String(format: "%.4f", tempoRate))\(windDownLog)")

            // ── 2. INCOMING TRACK METADATA & DECK PREP ───────────────────
            incomingCueOffset = targetCueOffset
            currentTrackAnalysis = incomingAnalysis
            currentBarTimestamps = incomingAnalysis?.barTimestamps ?? []

            otherPlayer.stop()
            otherPlayer.reset()
            otherPlayer.volume = 0

            // Prepare per-deck EQ & Reverb cleanly before playback starts.
            resetEQ(currentEQ)
            resetEQ(otherEQ)
            resetReverb(currentReverb)
            resetReverb(otherReverb)

            // Bass-Swap prep: start incoming with low-end cut so both kicks never collide.
            if params.style == .bassSwap {
                otherEQ.bands[0].filterType = .highPass
                otherEQ.bands[0].frequency = config.bassSwapCutoffHz
                otherEQ.bands[0].bypass = false
            }

            // Store loudness-matching gains so track-to-track volume stays consistent.
            self.outgoingGain = Float(params.outgoingGainCompensation)
            self.incomingGain = Float(params.incomingGainCompensation)

            // ── 3. INCOMING BUFFER — staged if the warmup beat us here ──
            // Fetch/decode BEFORE measuring outgoingNow so decode latency never
            // shifts beat-phase alignment! Verify cueOffset matches so a manual
            // skip never consumes an automatic intro-trimmed buffer.
            let sampleRate = config.processingFormat.sampleRate
            let prePad: AVAudioPCMBuffer?
            if let staged = preparedCrossfade,
               staged.url == incomingURL,
               abs(staged.cueOffset - targetCueOffset) < 0.02 {
                prePad = staged.buffer
                actualIncomingDuration = staged.duration
                fullIncomingDuration = staged.fullDuration
                preparedCrossfade = nil
            } else {
                if preparedCrossfade != nil { preparedCrossfade = nil }
                let made = try decodeIncomingBuffer(
                    incomingURL: incomingURL,
                    params: params
                )
                prePad = made.buffer
                actualIncomingDuration = made.duration
                fullIncomingDuration = made.fullDuration
            }

            // Fallback bookkeeping: when no decoded buffer is available the raw file
            // is scheduled from 0 (no intro trim, no silence pad — see the scheduling
            // branch below). Keep the engine's coordinates consistent with what is
            // actually playing so `completeCrossfade` never subtracts a pad that was
            // never applied or adds a cue offset that was never trimmed.
            let usedFallback = prePad == nil
            let effectiveCueOffset = usedFallback ? 0.0 : targetCueOffset
            if usedFallback {
                incomingCueOffset = 0
                actualIncomingDuration = fullIncomingDuration
            }

            // ── 4. TRUE BAR-TO-BAR PHASE ALIGNMENT + DSP LATENCY COMP ────
            // Measured on the audio-graph render clock (NOT audible time) because both
            // decks travel through the exact same downstream AirPlay / speaker pipeline.
            // Compensate for `otherTimePitch.latency` (~50–90ms when active) so kicks
            // exit both decks in exact sample sync.
            let outgoingNow = self.currentRenderTime()
            let outPitchLat = currentTimePitch.bypass ? 0.0 : max(0.0, currentTimePitch.latency)
            let inPitchLat = otherTimePitch.bypass ? 0.0 : max(0.0, otherTimePitch.latency)
            let relativeInLatency = max(0.0, inPitchLat - outPitchLat)

            // Mood preservation extends/shrinks blends for seamless mood matching, but
            // Beatmatch Only is a user-forced groove-lock mode: keep the Crossfader's
            // beat-aligned duration authoritative so phase alignment stays exact.
            let desiredDuration = max(
                3.5,
                params.duration * (crossfader.beatmatchOnly ? 1.0 : moodParams.durationMultiplier)
            )
            let phaseResult = computeIncomingPhaseDelay(
                outgoingNow: outgoingNow,
                outEffectiveEnd: outEffEnd,
                desiredCrossfadeDuration: desiredDuration,
                cueOffset: effectiveCueOffset,
                tempoRate: Double(tempoRate),
                relativeInLatency: relativeInLatency,
                outgoingAnalysis: outgoingAnalysis,
                incomingAnalysis: incomingAnalysis,
                beatPhaseLock: params.beatPhaseLock
            )
            // No buffer to pad in the fallback path, so there is no phase delay to apply.
            let beatPhaseDelay = usedFallback ? 0.0 : (phaseResult.padDelay > 0.01 ? phaseResult.padDelay : 0.0)

            // ── Master-tempo glide (Apple AutoMix style) ──────────────────
            // Both decks share one tempo that morphs from the outgoing BPM to the
            // incoming BPM: outgoing = R^(−m), incoming = R^(1−m). Their ratio stays R,
            // so beats remain locked while the incoming lands exactly on 1.0 — no
            // post-mix tempo drift.
            let glideRatio = Double(tempoRate)
            let tempoGlide = params.beatPhaseLock && abs(glideRatio - 1.0) >= 0.001
            let glideEndP = 0.85
            let nominalGlideStartP = 0.18
            let avgOutRate: Double = {
                guard tempoGlide else { return 1.0 }
                let steps = 60
                var sum = 0.0
                for i in 0..<steps {
                    let p = (Double(i) + 0.5) / Double(steps)
                    let t = min(1.0, max(0.0, (p - nominalGlideStartP) / (glideEndP - nominalGlideStartP)))
                    let m = t * 0.65 + t * t * (3.0 - 2.0 * t) * 0.35
                    sum += pow(glideRatio, -m)
                }
                return sum / Double(steps)
            }()

            // Fit crossfadeDuration cleanly inside the outgoing track's remaining audible
            // audio AFTER `beatPhaseDelay` so Track 1 never hits dead silence mid-blend.
            // Remaining track-seconds are converted to real seconds at the glided rate.
            var crossfadeDuration = desiredDuration
            let outRemainingAfterPad = max(0.0, outEffEnd - (outgoingNow + beatPhaseDelay)) / max(0.5, avgOutRate)
            if outRemainingAfterPad > 2.2 && outRemainingAfterPad < crossfadeDuration {
                crossfadeDuration = max(3.0, outRemainingAfterPad - 0.25)
            } else if outRemainingAfterPad <= 2.2 {
                let rawRemainingAfterPad = max(0.0, currentDuration - (outgoingNow + beatPhaseDelay)) / max(0.5, avgOutRate)
                if rawRemainingAfterPad > 1.5 && rawRemainingAfterPad < crossfadeDuration {
                    crossfadeDuration = max(2.5, rawRemainingAfterPad - 0.2)
                }
            }
            currentCrossfadeDuration = crossfadeDuration

            // Hold the shared tempo until Track 2's reference downbeat has landed on
            // Track 1's grid, then morph across the body of the blend.
            let refLandReal = max(0.0, (phaseResult.inRefBar - effectiveCueOffset) / max(0.25, glideRatio))
            let glideStartP = min(0.40, max(0.15, refLandReal / max(0.1, crossfadeDuration) + 0.03))

            print("[Engine] Phase lock: pad=\(String(format: "%.3f", beatPhaseDelay))s grid=\(phaseResult.alignedGrid) inRefBar=\(String(format: "%.2f", phaseResult.inRefBar))s cue=\(String(format: "%.2f", effectiveCueOffset))s tpLat=\(String(format: "%.3f", relativeInLatency))s outNow=\(String(format: "%.2f", outgoingNow))/\(String(format: "%.1f", outEffEnd))s dur=\(String(format: "%.2f", crossfadeDuration))s glide=\(tempoGlide ? String(format: "%.2f→%.2f@%.4f", glideStartP, glideEndP, glideRatio) : "off")\(usedFallback ? " [fallback: raw file, no trim/pad]" : "")")
            blendTempoRate = tempoRate
            blendPadDelay = beatPhaseDelay

            // Apply micro fade-in to the ACTUAL incoming audio onset BEFORE prepending
            // silence pad so entering mid-intro is 100% click-free even when pad > 0.
            var bufferToSchedule: AVAudioPCMBuffer?
            if let pre = prePad {
                let fadeMs: Double = targetCueOffset > 0.05 ? 0.045 : 0.004
                applyMicroFadeIn(pre, durationSeconds: fadeMs)
                bufferToSchedule = self.padWithSilence(pre, sampleRate: sampleRate, beatPhaseOffset: beatPhaseDelay, rate: incomingTargetRate)
            }

            if let bufferToSchedule {
                print("[Engine] Scheduling incoming buffer: \(bufferToSchedule.frameLength) frames @ \(String(format: "%.0f", bufferToSchedule.format.sampleRate))Hz/\(bufferToSchedule.format.channelCount)ch")
                otherPlayer.scheduleBuffer(bufferToSchedule, at: nil)
            } else {
                print("[Engine] Scheduling incoming file directly (no buffer prep)")
                otherPlayer.scheduleFile(try AudioHelpers.readAudio(url: incomingURL), at: nil)
            }

            otherPlayer.play()
            crossfadeStartTime = Date()
            // Outgoing track position in FULL-song render coordinates (seek/intro-trim aware)
            // for accurate real-time DSP vocal ducking, outro-decay check, & curve shaping.
            self.outgoingCrossfadeStartPos = max(0, self.currentRenderTime())

            let energyExponent = computeEnergyCurveExponent(
                outgoingAnalysis: outgoingAnalysis,
                incomingAnalysis: incomingAnalysis,
                outgoingTime: self.outgoingCrossfadeStartPos,
                outgoingDuration: self.currentDuration,
                incomingTime: self.incomingCueOffset,
                incomingDuration: actualIncomingDuration
            )
            self.curveExponent = max(0.3, min(3.5, energyExponent * moodParams.curveExponentBias))

            // Detect natural outro fade-out so our mixer fader holds Track 1 warmer/longer
            // instead of compounding a second fade-out on top of Track 1's own decay.
            let outHoldExtra = Self.computeOutgoingHoldExtra(
                analysis: outgoingAnalysis,
                startPos: self.outgoingCrossfadeStartPos + beatPhaseDelay,
                duration: self.currentDuration,
                crossfadeDuration: crossfadeDuration
            )

            print("[Engine] Automix: \(String(format: "%.1f", crossfadeDuration))s, strategy \(params.vocalStrategy), curveExp \(String(format: "%.2f", self.curveExponent)), outHoldExtra=\(String(format: "%.2f", outHoldExtra))")

            // ── 5. SEAMLESS OVERLAPPING DJ CROSSFADE ENVELOPE ────────────
            // Driven by real monotonic elapsed time (`systemUptime`) instead of timer step
            // counting so even minor RunLoop jitter never stretches or stutters the blend.
            isCrossfading = true
            onCrossfadeStarted?(params.style)
            let rampInterval = 0.02
            let blendOriginUptime = ProcessInfo.processInfo.systemUptime + beatPhaseDelay
            let startingOutVolume = max(0.05, self.currentPlayer.volume)
            var smoothedOutDuckDB: Float = 0
            var smoothedInDuckDB: Float = 0
            let transitionStyle = params.style
            let vocalStrategy = params.vocalStrategy
            let outAnalysisForLoop = outgoingAnalysis
            let inAnalysisForLoop = incomingAnalysis
            let outStartPos = self.outgoingCrossfadeStartPos + beatPhaseDelay
            let inStartPos = self.incomingCueOffset

            @inline(__always)
            func windowProgress(_ p: Double, start: Double, end: Double) -> Double {
                guard end > start else { return p >= end ? 1.0 : 0.0 }
                return min(1.0, max(0.0, (p - start) / (end - start)))
            }

            /// Gentle smooth glide: eases start & finish softly without compressing
            /// the middle into a steep cliff (unlike quintic smootherstep's 1.875× slope).
            @inline(__always)
            func softGlide(_ t: Double) -> Double {
                let x = min(1.0, max(0.0, t))
                let cubic = x * x * (3.0 - 2.0 * x)
                return x * 0.65 + cubic * 0.35
            }

            let outRateVars = windDownActive
            let outTimePitch = self.currentTimePitch
            let inTimePitch = self.otherTimePitch
            let outPlayerForLoop = self.currentPlayer
            let inPlayerForLoop = self.otherPlayer
            var outRenderedElapsed: Double = 0
            var inRenderedElapsed: Double = 0
            var lastLoopUptime = ProcessInfo.processInfo.systemUptime
            var currentWindDownRate: Float = startingOutRate
            var appliedOutRate: Double = Double(startingOutRate)
            var appliedInRate: Double = glideRatio

            // ── Beat-grid phase-lock loop ─────────────────────────────────
            // BPM estimates are never perfect, so over a 10–15s blend kicks would
            // slowly flam apart. Measure both decks' positions on their detected beat
            // grids every tick and nudge the incoming rate (≤ ±1.5%, pitch-locked) to
            // pull its beats back onto the outgoing beats.
            let outGrid = outgoingAnalysis?.beatTimestamps ?? []
            let inGrid = incomingAnalysis?.beatTimestamps ?? []
            let harmonic: Double = {
                guard outBPM > 0, inBPM > 0 else { return 1.0 }
                let f = glideRatio * inBPM / outBPM
                return [0.5, 1.0, 2.0].min(by: { abs(log($0 / f)) < abs(log($1 / f)) }) ?? 1.0
            }()
            let phaseLockLoop = params.beatPhaseLock
                && outBPM > 0 && inBPM > 0
                && outGrid.count >= 8 && inGrid.count >= 8
                && abs(log(glideRatio * inBPM / outBPM / harmonic)) < 0.06
            let outBeatPeriod = outBPM > 0 ? 60.0 / outBPM : 0.5
            let inBeatPeriod = inBPM > 0 ? 60.0 / inBPM : 0.5
            let padTrackSeconds = (prePad != nil && beatPhaseDelay > 0.01) ? beatPhaseDelay * glideRatio : 0.0
            let inRefBarForLoop = phaseResult.inRefBar
            var smoothedPhaseError: Double = 0
            var hasPhaseSample = false
            var phaseCorrection: Double = 1.0
            var maxAbsPhaseError: Double = 0

            crossfadeTimer?.invalidate()
            crossfadeTimer = Timer.scheduledTimer(withTimeInterval: rampInterval, repeats: true) { [weak self] timer in
                guard let self = self, self.isCrossfading else {
                    timer.invalidate()
                    return
                }

                let nowUptime = ProcessInfo.processInfo.systemUptime
                let dt = max(0.0, min(0.2, nowUptime - lastLoopUptime))
                lastLoopUptime = nowUptime
                let elapsedBlend = nowUptime - blendOriginUptime

                // During the beat-phase pad (elapsedBlend < 0) the incoming buffer
                // is still playing silence — keep outgoing untouched at its current volume.
                if elapsedBlend < 0 {
                    self.currentPlayer.volume = self.clampVolume(startingOutVolume)
                    self.otherPlayer.volume = 0
                    return
                }

                let progress = min(1.0, max(0.0, elapsedBlend / max(0.1, crossfadeDuration)))
                let g = softGlide(progress)
                outRenderedElapsed += dt * appliedOutRate
                inRenderedElapsed += dt * appliedInRate
                let outVocal = Self.sampleVocalActivity(outAnalysisForLoop, at: outStartPos + outRenderedElapsed)

                // ── Vocal-Protected Pitch-Locked Wind-Down ────────────────
                // AVAudioUnitTimePitch (pitch = 0, overlap = 16) preserves original
                // pitch 100%, while LPF + reverb wash absorb high-frequency stretch shimmer.
                if outRateVars {
                    let curveTarget: Float
                    if progress < 0.16 {
                        curveTarget = 1.0
                    } else if progress <= 0.68 {
                        let s1 = Float(softGlide(windowProgress(progress, start: 0.16, end: 0.68)))
                        curveTarget = 1.0 - s1 * (1.0 - windDownBody)
                    } else {
                        let s2 = Float(softGlide(windowProgress(progress, start: 0.68, end: 0.96)))
                        curveTarget = windDownBody - s2 * (windDownBody - windDownTail)
                    }

                    // Protect active outgoing vocals from rhythmic sluggishness before LPF warms.
                    var guardedTarget = curveTarget
                    if outVocal > 0.35 && progress < 0.72 {
                        let vocalFloor: Float = max(windDownTail, 0.96)
                        let vocalStrength = min(1.0, (outVocal - 0.35) / 0.35)
                        let heldTarget = max(curveTarget, vocalFloor)
                        guardedTarget = curveTarget * (1.0 - vocalStrength) + heldTarget * vocalStrength
                    }

                    // Monotonic downward rule: ease smoothly down, never bounce tempo back up.
                    let clampedTarget = min(currentWindDownRate, max(windDownTail, guardedTarget))
                    let slewAlpha = Float(1.0 - exp(-dt / 0.18))
                    currentWindDownRate += (clampedTarget - currentWindDownRate) * slewAlpha
                    outTimePitch.rate = max(0.25, min(1.0, currentWindDownRate))
                    appliedOutRate = Double(outTimePitch.rate)
                }

                // ── Shared master tempo + beat phase-lock ──────────────────
                let glideM = tempoGlide ? softGlide(windowProgress(progress, start: glideStartP, end: glideEndP)) : 0.0
                let baseInRate = tempoGlide ? pow(glideRatio, 1.0 - glideM) : glideRatio
                if tempoGlide {
                    let outRate = pow(glideRatio, -glideM)
                    outTimePitch.rate = Float(outRate)
                    appliedOutRate = outRate
                }

                var correctionTarget = 1.0
                // Phase-lock covers the FULL blend body (not just the first 90%): with
                // flexible/longer Beatmatch blends the tail is where residual drift shows
                // up un-corrected.
                if phaseLockLoop && progress < 1.0 {
                    let nowSec = AVAudioTime.seconds(forHostTime: mach_absolute_time())
                    if let outRendered = self.renderedSeconds(of: outPlayerForLoop, rate: appliedOutRate, nowSec: nowSec),
                       let inRendered = self.renderedSeconds(of: inPlayerForLoop, rate: appliedInRate, nowSec: nowSec) {
                        let outTrackPos = self.scheduledBaseOffset + outRendered
                        let inTrackPos = inStartPos + (inRendered - padTrackSeconds)
                        if inTrackPos >= inRefBarForLoop - 0.02,
                           let outPhase = Self.beatPhase(outGrid, at: outTrackPos, period: outBeatPeriod),
                           let inPhase = Self.beatPhase(inGrid, at: inTrackPos, period: inBeatPeriod) {
                            // Positive = incoming beats arrive early (ahead of outgoing).
                            let outBeatReal = outBeatPeriod / max(0.25, appliedOutRate)
                            let errorSec: Double
                            if harmonic >= 1.0 {
                                let e = inPhase - harmonic * outPhase
                                errorSec = (e - (e + 0.5).rounded(.down)) * outBeatReal / harmonic
                            } else {
                                let e = outPhase - inPhase / harmonic
                                errorSec = -(e - (e + 0.5).rounded(.down)) * outBeatReal
                            }
                            if hasPhaseSample {
                                // Limit per-tick innovation so a single grid glitch can't yank tempo.
                                let innovation = max(-0.03, min(0.03, errorSec - smoothedPhaseError))
                                smoothedPhaseError += innovation * 0.12
                            } else {
                                smoothedPhaseError = errorSec
                                hasPhaseSample = true
                            }
                            maxAbsPhaseError = max(maxAbsPhaseError, abs(smoothedPhaseError))
                            // Soft 4ms deadband, ~2.5s pull-in time constant, ±1.5% ceiling.
                            let magnitude = max(0.0, abs(smoothedPhaseError) - 0.004)
                            let signedError = smoothedPhaseError < 0 ? -magnitude : magnitude
                            correctionTarget = 1.0 - max(-0.015, min(0.015, signedError / 2.5))
                        }
                    }
                }
                let correctionSlew = 1.0 - exp(-dt / 0.25)
                phaseCorrection += (correctionTarget - phaseCorrection) * correctionSlew
                let inRate = max(0.25, min(1.5, baseInRate * phaseCorrection))
                if abs(inRate - appliedInRate) > 0.00002 {
                    inTimePitch.rate = Float(inRate)
                    appliedInRate = inRate
                }

                // ── Overlapping Asymmetric DJ Fader Envelope ──────────────
                // Incoming intro blooms early & smoothly while Track 1 stays full and
                // grounded, then Track 1 resolves gently all the way to the finish —
                // eliminating the mid-fade dip and preventing Track 1 from vanishing early.
                let outAmplitude: Float
                let inAmplitude: Float
                switch transitionStyle {
                case .bassSwap, .beatmatchBlend:
                    // Incoming rises across 0.00 → 0.82; Outgoing holds firm through
                    // 0.00 → (0.18 + outHoldExtra) then glides smoothly to 1.00.
                    let outStart = min(0.32, 0.18 + outHoldExtra)
                    let outG = softGlide(windowProgress(progress, start: outStart, end: 1.00))
                    let inG = softGlide(windowProgress(progress, start: 0.00, end: 0.82))
                    outAmplitude = Float(cos(outG * .pi / 2.0))
                    inAmplitude = Float(sin(inG * .pi / 2.0))

                case .echoOut:
                    // Cohesive Atmospheric Wash (zero mid-fade volume hole!):
                    // Incoming enters smoothly across 0.06 → 0.84 while Outgoing holds
                    // clear through 0.00 → (0.16 + outHoldExtra*0.8) and dissolves
                    // gracefully across → 0.96 (leaving a 4% reverb settle tail).
                    let outStart = min(0.28, 0.16 + outHoldExtra * 0.8)
                    let outG = softGlide(windowProgress(progress, start: outStart, end: 0.96))
                    let inG = softGlide(windowProgress(progress, start: 0.06, end: 0.84))
                    outAmplitude = Float(cos(outG * .pi / 2.0))
                    inAmplitude = Float(sin(inG * .pi / 2.0))

                case .ambientBlend:
                    // Ultra-lush overlapping veil for calm/acoustic/ballad pairs.
                    let outStart = min(0.32, 0.20 + outHoldExtra)
                    let gentleExp = max(0.90, min(1.15, self.curveExponent))
                    let outG = pow(softGlide(windowProgress(progress, start: outStart, end: 1.00)), gentleExp)
                    let inG = softGlide(windowProgress(progress, start: 0.00, end: 0.80))
                    outAmplitude = Float(cos(outG * .pi / 2.0))
                    inAmplitude = Float(sin(inG * .pi / 2.0))

                case .quickPhraseCut:
                    let outStart = min(0.24, 0.15 + outHoldExtra * 0.5)
                    let outG = softGlide(windowProgress(progress, start: outStart, end: 1.00))
                    let inG = softGlide(windowProgress(progress, start: 0.00, end: 0.80))
                    outAmplitude = Float(cos(outG * .pi / 2.0))
                    inAmplitude = Float(sin(inG * .pi / 2.0))
                }

                // Start outgoing seamlessly from `startingOutVolume` (no sudden jump at p=0)
                // and smoothly blend toward loudness-compensated target.
                let effectiveOutGain = startingOutVolume + Float(g) * (self.outgoingGain - startingOutVolume)
                self.currentPlayer.volume = self.clampVolume(outAmplitude * effectiveOutGain)
                self.otherPlayer.volume = self.clampVolume(inAmplitude * self.incomingGain)

                if progress >= 1.0 {
                    self.lastIncomingVolume = self.clampVolume(self.incomingGain)
                }

                // ── Subtle, Musical 3-Band EQ & Per-Deck Airy Reverb ──────
                // Keep Track 1 full-bandwidth during the opening third so it never
                // sounds prematurely muffled while Track 2 is still arriving.
                let outEQ = self.currentEQ
                let inEQ = self.otherEQ
                let outRev = self.currentReverb

                switch transitionStyle {
                case .bassSwap:
                    // Band 0 (HPF): silky low-end swap across mid-phrase (0.38 → 0.66)
                    let bassHz = self.config.bassSwapCutoffHz
                    if progress < 0.38 {
                        outEQ.bands[0].bypass = true
                        inEQ.bands[0].filterType = .highPass
                        inEQ.bands[0].frequency = bassHz
                        inEQ.bands[0].bypass = false
                    } else if progress <= 0.66 {
                        let swapS = Float(softGlide(windowProgress(progress, start: 0.38, end: 0.66)))
                        let outHP = 20.0 * pow(bassHz / 20.0, swapS)
                        let inHP = bassHz * pow(20.0 / bassHz, swapS)
                        outEQ.bands[0].filterType = .highPass
                        outEQ.bands[0].frequency = outHP
                        outEQ.bands[0].bypass = outHP < 25.0
                        inEQ.bands[0].filterType = .highPass
                        inEQ.bands[0].frequency = inHP
                        inEQ.bands[0].bypass = inHP < 25.0
                    } else {
                        outEQ.bands[0].filterType = .highPass
                        outEQ.bands[0].frequency = bassHz
                        outEQ.bands[0].bypass = false
                        inEQ.bands[0].bypass = true
                    }
                    // Band 2 (LPF): gentle warm roll-off starting at 38% so Track 1 stays vivid early
                    if self.config.eqFadeEnabled && progress > 0.38 {
                        let lpS = Float(softGlide(windowProgress(progress, start: 0.38, end: 1.00)))
                        let endHz = max(3800.0, self.moodEqLowPassEndHz)
                        let lpCut = 18000.0 * pow(endHz / 18000.0, lpS)
                        outEQ.bands[2].filterType = .lowPass
                        outEQ.bands[2].frequency = lpCut
                        outEQ.bands[2].bypass = false
                    }

                case .echoOut:
                    // Subtle airy reverb halo blooms cleanly and settles before resetReverb.
                    // Deepens warmly when varispeed wind-down is active to soften pitch drop.
                    let revStart = outRateVars ? 0.16 : 0.20
                    if progress > revStart {
                        let revIn = softGlide(windowProgress(progress, start: revStart, end: 0.78))
                        let revTailFade = 1.0 - softGlide(windowProgress(progress, start: 0.90, end: 1.00))
                        let peakWet = self.config.echoOutMaxWetMix + windDownDepth * (self.config.windDownMaxWetMix - self.config.echoOutMaxWetMix)
                        outRev.bypass = false
                        outRev.wetDryMix = peakWet * Float(revIn * revTailFade)
                    }

                    let hpStart = outRateVars ? 0.34 : 0.38
                    if progress > hpStart {
                        let hpTop: Float = 110.0 + windDownDepth * 25.0
                        let hpS = Float(softGlide(windowProgress(progress, start: hpStart, end: 1.00)))
                        let hpCut = 20.0 * pow(hpTop / 20.0, hpS)
                        outEQ.bands[0].filterType = .highPass
                        outEQ.bands[0].frequency = hpCut
                        outEQ.bands[0].bypass = hpCut < 25.0
                    }

                    let lpStart = outRateVars ? 0.24 : 0.32
                    let lpFinish = outRateVars ? 0.96 : 1.00
                    if self.config.eqFadeEnabled && progress > lpStart {
                        let lpEndHz = 3000.0 - windDownDepth * (3000.0 - self.config.windDownLowPassEndHz)
                        let lpS = Float(softGlide(windowProgress(progress, start: lpStart, end: lpFinish)))
                        let lpCut = 18000.0 * pow(lpEndHz / 18000.0, lpS)
                        outEQ.bands[2].filterType = .lowPass
                        outEQ.bands[2].frequency = lpCut
                        outEQ.bands[2].bypass = false
                    }

                case .ambientBlend:
                    // Ultra-transparent warm veil (with subtle halo + warmer LPF if winding down).
                    if outRateVars && progress > 0.22 {
                        let revIn = softGlide(windowProgress(progress, start: 0.22, end: 0.78))
                        let revTailFade = 1.0 - softGlide(windowProgress(progress, start: 0.90, end: 1.00))
                        outRev.bypass = false
                        outRev.wetDryMix = 18.0 * windDownDepth * Float(revIn * revTailFade)
                    }
                    let ambientLpStart = outRateVars ? 0.30 : 0.40
                    if self.config.eqFadeEnabled && progress > ambientLpStart {
                        let ambientEndHz: Float = 4500.0 - windDownDepth * 1900.0
                        let lpS = Float(softGlide(windowProgress(progress, start: ambientLpStart, end: 1.00)))
                        let lpCut = 18000.0 * pow(ambientEndHz / 18000.0, lpS)
                        outEQ.bands[2].filterType = .lowPass
                        outEQ.bands[2].frequency = lpCut
                        outEQ.bands[2].bypass = false
                    }

                case .beatmatchBlend:
                    // Gentle sub-bass clear in second half + warm roll-off after 38%.
                    if progress > 0.50 {
                        let hpS = Float(softGlide(windowProgress(progress, start: 0.50, end: 1.00)))
                        let hpCut = 20.0 * pow(110.0 / 20.0, hpS)
                        outEQ.bands[0].filterType = .highPass
                        outEQ.bands[0].frequency = hpCut
                        outEQ.bands[0].bypass = hpCut < 25.0
                    }
                    if self.config.eqFadeEnabled && progress > 0.38 {
                        let lpS = Float(softGlide(windowProgress(progress, start: 0.38, end: 1.00)))
                        let endHz = max(3600.0, self.moodEqLowPassEndHz)
                        let lpCut = 18000.0 * pow(endHz / 18000.0, lpS)
                        outEQ.bands[2].filterType = .lowPass
                        outEQ.bands[2].frequency = lpCut
                        outEQ.bands[2].bypass = false
                    }

                case .quickPhraseCut:
                    if self.config.eqFadeEnabled && progress > 0.38 {
                        let lpS = Float(softGlide(windowProgress(progress, start: 0.38, end: 1.00)))
                        let lpCut = 18000.0 * pow(4200.0 / 18000.0, lpS)
                        outEQ.bands[2].filterType = .lowPass
                        outEQ.bands[2].frequency = lpCut
                        outEQ.bands[2].bypass = false
                    }
                }

                // ── Dynamic Vocal Mid-Ducking (Band 1 @ 1800 Hz) ───────────
                // Gentle -3.5 dB pocket for active vocals without hollowing out the mix.
                // Style-independent: any non-standard vocal strategy needs ducking
                // during the crossfade seam, regardless of transition style.
                if vocalStrategy != .standard {
                    let inVocal = Self.sampleVocalActivity(inAnalysisForLoop, at: inStartPos + inRenderedElapsed)
                    let maxDuck = self.config.vocalDuckMaxDB

                    var targetOutDuck: Float = 0
                    var targetInDuck: Float = 0

                    switch vocalStrategy {
                    case .duckIncoming, .priorityOutgoing:
                        if outVocal > 0.35 {
                            targetInDuck = maxDuck * min(1.0, (outVocal - 0.30) / 0.55)
                        }
                    case .duckOutgoing, .priorityIncoming:
                        if inVocal > 0.35 {
                            targetOutDuck = maxDuck * min(1.0, (inVocal - 0.30) / 0.55)
                        }
                    case .standard:
                        break
                    }

                    smoothedOutDuckDB += (targetOutDuck - smoothedOutDuckDB) * 0.18
                    smoothedInDuckDB += (targetInDuck - smoothedInDuckDB) * 0.18

                    outEQ.bands[1].filterType = .parametric
                    outEQ.bands[1].frequency = self.config.vocalDuckFreqHz
                    outEQ.bands[1].bandwidth = 1.2
                    outEQ.bands[1].gain = smoothedOutDuckDB
                    outEQ.bands[1].bypass = abs(smoothedOutDuckDB) < 0.15

                    inEQ.bands[1].filterType = .parametric
                    inEQ.bands[1].frequency = self.config.vocalDuckFreqHz
                    inEQ.bands[1].bandwidth = 1.2
                    inEQ.bands[1].gain = smoothedInDuckDB
                    inEQ.bands[1].bypass = abs(smoothedInDuckDB) < 0.15
                }

                // ── End ─────────────────────────────────────────────────
                if progress >= 1.0 {
                    timer.invalidate()
                    self.crossfadeTimer = nil
                    if phaseLockLoop {
                        print("[Engine] Phase-lock: residual=\(String(format: "%.1f", smoothedPhaseError * 1000))ms peak=\(String(format: "%.1f", maxAbsPhaseError * 1000))ms samples=\(hasPhaseSample) harmonic=\(harmonic) glide=\(tempoGlide)")
                    }
                    self.completeCrossfade(incomingDuration: self.actualIncomingDuration)
                    return
                }
            }

            return true
        } catch {
            pendingIncomingURL = nil
            engageKeylock(currentTimePitch)
            engageKeylock(otherTimePitch)
            tempoRampTimer?.invalidate()
            tempoRampTimer = nil
            print("[Engine] Crossfade failed: \(error)")
            return false
        }
    }

    // MARK: - Current State

    /// Audio-graph render position in full-song seconds (WITHOUT subtracting
    /// downstream hardware / AirPlay / Bluetooth output latency).
    ///
    /// Used by internal engine scheduling (`trueRemaining`, `beatPhaseDelay`,
    /// DSP vocal ducking, and `nextDownbeatDelay`) because Deck A and Deck B
    /// share the exact same downstream output pipe.
    private func currentRenderTime() -> TimeInterval {
        guard isPlaying else { return seekOffset }
        if let nodeTime = currentPlayer.lastRenderTime,
           nodeTime.isSampleTimeValid,
           let playerTime = currentPlayer.playerTime(forNodeTime: nodeTime),
           playerTime.sampleRate > 0,
           playerTime.sampleTime >= 0 {
            let renderedSec = Double(playerTime.sampleTime) / playerTime.sampleRate
            let effectiveRate = Double(currentTimePitch.bypass ? 1.0 : currentTimePitch.rate)
            var hostDelta: TimeInterval = 0
            if nodeTime.isHostTimeValid {
                let nowSec = AVAudioTime.seconds(forHostTime: mach_absolute_time())
                let nodeSec = AVAudioTime.seconds(forHostTime: nodeTime.hostTime)
                let rawDelta = nowSec - nodeSec
                // Guard against stale timestamps or virtual drivers with large
                // hostTime lookahead so downstream latency is never double-counted.
                if abs(rawDelta) < 0.5 {
                    hostDelta = rawDelta
                }
            }
            let pos = scheduledBaseOffset + renderedSec + (hostDelta * effectiveRate)
            if currentDuration > 0 {
                return max(0, min(currentDuration, pos))
            }
            return max(0, pos)
        }
        guard let startTime = trackStartTime else { return seekOffset }
        let elapsed = -startTime.timeIntervalSinceNow
        return max(0, seekOffset + min(elapsed, remainingAtStart))
    }

    /// Public read-only view of the unshifted audio-graph render clock for
    /// beat-locked scheduling in `PlayerViewModel` (e.g. manual skip downbeat wait).
    var renderTime: TimeInterval { currentRenderTime() }

    /// Hardware sample-accurate AUDIBLE playback position in full-song seconds.
    ///
    /// Interpolates `currentPlayer.playerTime(forNodeTime: lastRenderTime)` with
    /// `mach_absolute_time()` and subtracts real CoreAudio device + stream +
    /// AirPlay / HomePod / Bluetooth latency (`cachedOutputLatency`) plus in-graph
    /// DSP latency (`timePitch.latency + peakLimiter.latency`). Matches Tab Clarc's
    /// `liveAudibleTime()` 1-to-1 across Built-In Speakers, AirPods, and HomePod Mini.
    var currentTime: TimeInterval {
        guard isPlaying else { return seekOffset }
        let effectiveRate = Double(currentTimePitch.bypass ? 1.0 : currentTimePitch.rate)
        let dspLatency = (currentTimePitch.bypass ? 0.0 : max(0, currentTimePitch.latency))
            + max(0, peakLimiter.latency)
        let latencyInTrackSec = (cachedOutputLatency + dspLatency) * effectiveRate

        if let nodeTime = currentPlayer.lastRenderTime,
           nodeTime.isSampleTimeValid,
           let playerTime = currentPlayer.playerTime(forNodeTime: nodeTime),
           playerTime.sampleRate > 0,
           playerTime.sampleTime >= 0 {
            let renderedSec = Double(playerTime.sampleTime) / playerTime.sampleRate
            var hostDelta: TimeInterval = 0
            if nodeTime.isHostTimeValid {
                let nowSec = AVAudioTime.seconds(forHostTime: mach_absolute_time())
                let nodeSec = AVAudioTime.seconds(forHostTime: nodeTime.hostTime)
                let rawDelta = nowSec - nodeSec
                if abs(rawDelta) < 0.5 {
                    hostDelta = rawDelta
                }
            }
            let renderPos = scheduledBaseOffset + renderedSec + (hostDelta * effectiveRate)
            let audible = max(audibleFloor, renderPos - latencyInTrackSec)
            if currentDuration > 0 {
                return max(0, min(currentDuration, audible))
            }
            return max(0, audible)
        }
        guard let startTime = trackStartTime else { return seekOffset }
        let elapsed = -startTime.timeIntervalSinceNow
        let fallbackRender = seekOffset + min(elapsed, remainingAtStart)
        let fallbackAudible = max(audibleFloor, fallbackRender - latencyInTrackSec)
        if currentDuration > 0 {
            return max(0, min(currentDuration, fallbackAudible))
        }
        return max(0, fallbackAudible)
    }

    var duration: TimeInterval { currentDuration }

    // MARK: - Track End Detection

    private func scheduleTrackEndTimer(delay: TimeInterval) {
        cancelTrackEndTimer()
        trackEndTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            guard let self = self, !self.isCrossfading, self.isPlaying else { return }
            print("[Engine] Track end")
            self.trackEndTimer = nil
            self.onTrackEnd?()
        }
    }

    /// True remaining audio-graph playback time, pause-aware. Uses `currentRenderTime()`
    /// so `trackEndTimer` and crossfade handoffs fire at the true audio-graph seam
    /// even when playing to a 2.0s-buffered AirPlay / HomePod Mini speaker.
    private func trueRemaining() -> TimeInterval {
        guard remainingAtStart > 0 else { return 0 }
        let played = max(0, currentRenderTime() - seekOffset)
        return max(0, remainingAtStart - played)
    }

    /// Solo play-through: fire onTrackEnd at the true track end, no early
    /// crossfade trigger and no pre-crossfade EQ. Safe to call while paused
    /// (flag only — play() schedules via restartTrackEndTimer).
    func playThroughToEnd() {
        soloPlayThrough = true
        cancelTrackEndTimer()
        cancelPreCrossfadeEQ()
        guard isPlaying else { return }
        scheduleTrackEndTimer(delay: max(0.1, trueRemaining()))
    }

    /// Clears solo play-through without scheduling (paused exit path).
    func cancelSoloPlayThrough() {
        soloPlayThrough = false
        cancelTrackEndTimer()
        cancelPreCrossfadeEQ()
    }

    /// Restores normal beat-aligned crossfade scheduling after solo (playing path).
    /// Delay counts from NOW (true remaining), not from track load — otherwise
    /// the trigger lands past the true end and the song just stops with no mix.
    func resumeAutoCrossfade() {
        soloPlayThrough = false
        guard isPlaying, currentDuration > 0 else { return }
        cancelTrackEndTimer()
        cancelPreCrossfadeEQ()
        let remaining = trueRemaining()
        guard remaining > 0.15 else {
            // Song basically over — hand off immediately so it mixes to next.
            scheduleTrackEndTimer(delay: 0.1)
            return
        }
        let finalDelay = max(0.1, remaining - beatAlignedCrossfadeTime)
        schedulePreCrossfadeEQ(delay: finalDelay - 5.0)
        scheduleTrackEndTimer(delay: finalDelay)
    }

    /// Refreshes the current track's analysis + bar grid in place after the
    /// library analysis pass attaches richer data to a track that already
    /// loaded (import flow analyzes after loading). The caller re-arms the
    /// transition right after so the new grid is actually used.
    func refreshCurrentTrackAnalysis(_ analysis: TrackAnalysis) {
        currentTrackAnalysis = analysis
        if !analysis.barTimestamps.isEmpty { currentBarTimestamps = analysis.barTimestamps }
    }

    /// Re-arms the automatic transition timer now that the next track (and its
    /// analysis) is known — e.g. once the queue resolves the successor of the
    /// current song. Recomputes the beat-aligned trigger with BOTH analyses so
    /// the second-half energy-match search can score real RMS/slope fit, then
    /// re-arms the timer. Safe to call any time during playback (idempotent).
    /// `incomingEntryTime` (the actual landing point of the incoming buffer,
    /// after intro trim) anchors the energy comparison to the real audio.
    func rescheduleForNextTrack(
        nextAnalysis: TrackAnalysis?,
        incomingEntryTime: Double = 0,
        crossfadeDuration: Double? = nil,
        outgoingLastLyric: Double? = nil
    ) {
        if let outgoingLastLyric {
            currentOutgoingLastLyric = outgoingLastLyric
        }
        guard !soloPlayThrough, isPlaying, currentDuration > 0 else { return }
        cancelTrackEndTimer()
        cancelPreCrossfadeEQ()
        let effectiveFade = min(config.maxCrossfadeDuration, max(config.minCrossfadeDuration, crossfadeDuration ?? config.crossfadeDuration))
        beatAlignedCrossfadeTime = computeBeatAlignedCrossfadeTime(
            duration: currentDuration,
            rate: Double(currentRate),
            barTimestamps: currentBarTimestamps,
            crossfadeDuration: effectiveFade,
            outgoingAnalysis: currentTrackAnalysis,
            incomingAnalysis: nextAnalysis,
            incomingEntryTime: incomingEntryTime,
            outgoingLastLyric: currentOutgoingLastLyric
        )
        let remaining = trueRemaining()
        let now = currentRenderTime()
        let effEnd: Double
        if let trail = currentTrackAnalysis?.trailingSilence, trail > 1.0 {
            effEnd = min(currentDuration, trail)
        } else {
            effEnd = currentDuration
        }
        let effectiveRemaining = max(0, effEnd - now)
        let finalDelay: TimeInterval
        if remaining > beatAlignedCrossfadeTime {
            finalDelay = max(0.1, remaining - beatAlignedCrossfadeTime)
        } else if effectiveRemaining > 4.0 {
            // Already past the optimal bar (e.g. analysis finished late in the song):
            // trigger on the next clean bar while preserving audible outro room.
            let minFadeRoom = min(effectiveFade, effectiveRemaining * 0.65)
            let maxSafe = max(now + 1.5, effEnd - max(4.0, minFadeRoom))
            if let nextBar = currentBarTimestamps.first(where: { $0 >= now + 1.0 && $0 <= maxSafe }) {
                finalDelay = max(0.5, nextBar - now)
            } else {
                finalDelay = max(0.5, effectiveRemaining - minFadeRoom)
            }
        } else {
            finalDelay = 0.1
        }
        crossfadeTriggerDelay = finalDelay
        schedulePreCrossfadeEQ(delay: finalDelay - 5.0)
        scheduleTrackEndTimer(delay: finalDelay)
        print("[Engine] Transition for next track re-armed in " + String(format: "%.2f", finalDelay) + "s (renderPos=\(String(format: "%.1f", currentRenderTime()))/\(String(format: "%.1f", currentDuration))s, triggerFromEnd=\(String(format: "%.1f", beatAlignedCrossfadeTime))s, energyMatch=\(triggerFromEnergyMatch))")
    }

    private func restartTrackEndTimer() {
        guard trackStartTime != nil, remainingAtStart > 0 else { return }
        let remaining = trueRemaining()
        if soloPlayThrough {
            if remaining > 0 {
                scheduleTrackEndTimer(delay: max(0.1, remaining))
            }
            return
        }
        if remaining > beatAlignedCrossfadeTime {
            let delay = remaining - beatAlignedCrossfadeTime
            schedulePreCrossfadeEQ(delay: delay - 5.0)
            scheduleTrackEndTimer(delay: delay)
        } else if remaining > 0 {
            scheduleTrackEndTimer(delay: max(0.1, remaining))
        }
    }

    private func cancelTrackEndTimer() {
        trackEndTimer?.invalidate()
        trackEndTimer = nil
    }

    private func cancelPreCrossfadeEQ() {
        preCrossfadeTimer?.invalidate()
        preCrossfadeTimer = nil
    }

    /// Pre-roll-off DISABLED. The outgoing used to start low-passing 5 seconds
    /// BEFORE the crossfade even began — the song sounded filtered/dull long
    /// before any blend was audible. The blend's own EQ fade (see the crossfade
    /// envelope below) handles the handoff, so there is deliberately nothing to
    /// schedule here; this stays as a no-op so callers remain valid.
    private func schedulePreCrossfadeEQ(delay: TimeInterval) {
        _ = delay
        cancelPreCrossfadeEQ()
    }

    /// Time (seconds) of the outgoing track's last musical content (vocal OR energy
    /// spike), so the crossfade can overlap the resolving tail consistently. Uses a
    /// smoothed signal so brief dips / bright tails don't skew it per-song.
    private static func lastContentEndTime(analysis: TrackAnalysis?, duration: Double) -> Double {
        guard let a = analysis, duration > 0 else { return 0 }
        var end: Double = 0

        if !a.vocalActivity.isEmpty {
            let s = smooth(a.vocalActivity, window: 3)
            let timePer = duration / Double(s.count)
            for i in (0..<s.count).reversed() where s[i] > 0.15 {
                end = max(end, Double(i) * timePer)
                break
            }
        }

        if !a.energyProfile.isEmpty {
            let s = smooth(a.energyProfile, window: 3)
            let tailCount = max(1, s.count / 10)
            let tailAvg = s.suffix(tailCount).reduce(0, +) / Float(tailCount)
            let threshold = tailAvg * 1.4 + 0.02
            let timePer = duration / Double(s.count)
            for i in (0..<s.count).reversed() where s[i] > threshold {
                end = max(end, Double(i) * timePer)
                break
            }
        }

        return end
    }

    private static func smooth(_ values: [Float], window: Int) -> [Float] {
        guard values.count > window else { return values }
        var out = [Float](repeating: 0, count: values.count)
        let half = window / 2
        for i in 0..<values.count {
            let lo = max(0, i - half)
            let hi = min(values.count - 1, i + half)
            var sum: Float = 0
            for j in lo...hi { sum += values[j] }
            out[i] = sum / Float(hi - lo + 1)
        }
        return out
    }

    /// End time of the last high-energy section ("chorus" / "bridge") in the
    /// outgoing track. Returns 0 if none found — the crossfade should never
    /// trigger before this point or the musical climax gets cut.
    private static func lastHighEnergySectionEnd(analysis: TrackAnalysis?) -> Double {
        guard let sections = analysis?.structureSections, !sections.isEmpty else { return 0 }
        for section in sections.reversed() {
            if section.label == "chorus" || section.label == "bridge" {
                return section.endTime
            }
        }
        return 0
    }

    // MARK: - Beat Phase Alignment

    /// Estimates where the outgoing track's musically audible body finishes before
    /// a long natural fade-out tail into `effectiveEnd`. Returns a timestamp in
    /// `[max(effectiveEnd * 0.85, effectiveEnd - 8.0), effectiveEnd]` (rate-adjusted).
    private static func computeMusicalTailEnd(
        analysis: TrackAnalysis?,
        adjustedDuration: Double,
        effectiveEnd: Double
    ) -> Double {
        guard let energy = analysis?.energyProfile, energy.count >= 8,
              adjustedDuration > 0, effectiveEnd > 0 else {
            return effectiveEnd
        }
        let smoothed = smooth(energy, window: 3)
        let audible = smoothed.filter { $0 > 0.005 }.sorted()
        guard !audible.isEmpty else { return effectiveEnd }
        let bodyRMS = audible[Int(Double(audible.count - 1) * 0.60)]
        let threshold = max(Float(0.015), bodyRMS * 0.22)

        let endIdx = max(0, min(smoothed.count - 1,
                                Int((effectiveEnd / adjustedDuration) * Double(smoothed.count))))
        var musicalEnd = effectiveEnd
        for i in stride(from: endIdx, through: 0, by: -1) {
            if smoothed[i] >= threshold {
                musicalEnd = min(effectiveEnd, (Double(i + 1) / Double(smoothed.count)) * adjustedDuration)
                break
            }
        }
        let minAllowed = max(effectiveEnd * 0.85, effectiveEnd - 8.0)
        return max(minAllowed, min(effectiveEnd, musicalEnd))
    }

    /// Estimates when the final lyric line starting at `lyricStart` actually finishes
    /// being sung, scanning `vocalActivity` up to +6.5s forward (or +3.0s fallback).
    private static func estimateVocalPhraseEnd(
        after lyricStart: Double,
        analysis: TrackAnalysis?,
        adjustedDuration: Double,
        effectiveEnd: Double
    ) -> Double {
        let fallback = min(effectiveEnd - 0.5, lyricStart + 3.0)
        guard let activity = analysis?.vocalActivity, !activity.isEmpty,
              adjustedDuration > 0 else {
            return fallback
        }
        let smoothed = smooth(activity, window: 3)
        let startIdx = max(0, min(smoothed.count - 1,
                                  Int((lyricStart / adjustedDuration) * Double(smoothed.count))))
        let maxEndTime = min(effectiveEnd - 0.5, lyricStart + 6.5)
        let endIdx = max(startIdx, min(smoothed.count - 1,
                                       Int((maxEndTime / adjustedDuration) * Double(smoothed.count))))
        var lastVocalIdx = startIdx
        for i in startIdx...endIdx {
            if smoothed[i] >= 0.25 {
                lastVocalIdx = i
            } else if i > startIdx + 2 && smoothed[i] < 0.18 {
                break
            }
        }
        let scannedEnd = (Double(lastVocalIdx + 1) / Double(smoothed.count)) * adjustedDuration
        return min(maxEndTime, max(lyricStart + 1.5, scannedEnd))
    }

    /// Computes the natural Apple AutoMix outro runway window `[lower, upper]` and
    /// ideal start timestamp (in rate-adjusted seconds) for the outgoing track.
    ///
    /// Design goals:
    /// - NEVER cut a song 40–75 seconds early mid-chorus.
    /// - NEVER run Track 1 into dead trailing silence halfway through the crossfade
    ///   (`minLead >= blendLen + 0.5` before `effectiveEnd`, AND accounts for long
    ///   natural fade-out tails via `computeMusicalTailEnd`).
    /// - When valid `.clarc`/`.lrc` `outgoingLastLyric` is present, protect the full
    ///   final sung phrase while ALWAYS keeping >= ~2 bars of search width so bar
    ///   selection never collapses to zero and falls back off-grid.
    private func computeOutroRunwayWindow(
        adjustedDuration: Double,
        rate: Double,
        crossfadeDuration: Double,
        outgoingAnalysis: TrackAnalysis?,
        outgoingLastLyric: Double?
    ) -> (effectiveEnd: Double, lower: Double, upper: Double, idealStart: Double, outroStart: Double) {
        let effectiveEnd: Double
        if let trail = outgoingAnalysis?.trailingSilence, trail > 1.0 {
            effectiveEnd = min(adjustedDuration, trail / max(0.25, rate))
        } else {
            effectiveEnd = adjustedDuration
        }

        let musicalEnd = Self.computeMusicalTailEnd(
            analysis: outgoingAnalysis,
            adjustedDuration: adjustedDuration,
            effectiveEnd: effectiveEnd
        )
        let tailDecay = max(0.0, effectiveEnd - musicalEnd)

        // Flexible blend length window (Beatmatch blends may use 6–24s): blends stretch
        // for long intros/outro tails or tighten for clean handoffs — never below 6s or above 24s.
        let blendLen = min(config.maxCrossfadeDuration, max(config.minCrossfadeDuration, crossfadeDuration))
        let outIntroEnd = (outgoingAnalysis?.introRegion?.end ?? 0) / max(0.25, rate)
        let outroStart = (outgoingAnalysis?.outroRegion?.start ?? 0) / max(0.25, rate)

        // Cap how early AutoMix may begin: lets the full song & final chorus play out,
        // while allowing enough extra lead when a song has a long natural fade-out tail.
        let maxLead = min(effectiveEnd * 0.26, max(blendLen + tailDecay + 6.0, 24.0))
        // Minimum active runway before trailing silence: ALWAYS cover the full blend
        // so Track 1 never hits dead silence mid-transition!
        let minLead = min(maxLead, max(blendLen + 0.5, config.minCrossfadeDuration))

        var lower = max(effectiveEnd - maxLead, outIntroEnd)
        let upper = max(lower, effectiveEnd - minLead)

        // Ideal start: for hard endings, ~1.5s before `effectiveEnd - blendLen`;
        // for long fade-out tails, anchor so Track 2 is ~75% established before
        // Track 1 decays past `musicalEnd`.
        let anchorFromEffective = effectiveEnd - (blendLen + 1.5)
        let anchorFromMusical = musicalEnd - (blendLen * 0.75)
        var idealStart = max(lower, min(upper, min(anchorFromEffective, anchorFromMusical)))

        // If a genuine outro section starts inside the runway window, anchor to it.
        if outroStart >= lower && outroStart <= upper {
            idealStart = outroStart
        }

        // Lyric-aware vocal protection: ignore incomplete/truncated `.lrc` files (< 72% of
        // track); when valid, let the final sung phrase finish cleanly at 98–100% volume
        // while keeping >= ~2 bars of window width so bar search never collapses off-grid.
        if let rawLastLyric = outgoingLastLyric, rate > 0 {
            let scaledLastLyric = rawLastLyric / rate
            if scaledLastLyric >= effectiveEnd * 0.72 && scaledLastLyric <= effectiveEnd - 2.0 {
                let estimatedVocalEnd = Self.estimateVocalPhraseEnd(
                    after: scaledLastLyric,
                    analysis: outgoingAnalysis,
                    adjustedDuration: adjustedDuration,
                    effectiveEnd: effectiveEnd
                )
                // Our DJ envelope holds Track 1 at 98–100% unfiltered through the opening
                // ~20% (~2.2–2.6s) of the blend, so starting up to 2.0s before the final
                // vocal resolves lets the singer finish untouched while Track 2 shimmers in.
                let safeStart = max(scaledLastLyric + 0.5, estimatedVocalEnd - 2.0)
                let twoBars = (outgoingAnalysis?.bpm ?? 0) > 0 ? (480.0 / outgoingAnalysis!.bpm!) : 4.0
                let minBarWindow = min(5.5, max(3.0, twoBars))
                let maxLyricFloor = max(lower, upper - minBarWindow)
                let lyricFloor = min(maxLyricFloor, safeStart - 1.5)
                lower = max(lower, lyricFloor)
                idealStart = max(lower, min(upper, safeStart))
            }
        }

        return (effectiveEnd, lower, upper, idealStart, outroStart)
    }

    /// Computes the best bar boundary for crossfade based on natural outro runway,
    /// lyric vocal protection, beat phrase alignment, and energy matching.
    /// Returns seconds-from-end when the crossfade should trigger.
    private func computeBeatAlignedCrossfadeTime(
        duration: Double,
        rate: Double,
        barTimestamps: [Double],
        crossfadeDuration: Double,
        outgoingAnalysis: TrackAnalysis?,
        incomingAnalysis: TrackAnalysis?,
        incomingEntryTime: Double = 0,
        outgoingLastLyric: Double? = nil
    ) -> Double {
        let effectiveLastLyric = outgoingLastLyric ?? currentOutgoingLastLyric
        let adjustedDuration = duration / max(0.25, rate)
        let window = computeOutroRunwayWindow(
            adjustedDuration: adjustedDuration,
            rate: rate,
            crossfadeDuration: crossfadeDuration,
            outgoingAnalysis: outgoingAnalysis,
            outgoingLastLyric: effectiveLastLyric
        )

        // ── Natural Outro Energy-Matched Bar Search ──────────
        triggerFromEnergyMatch = false
        if let energyBar = energyMatchedTransitionBar(
            duration: duration,
            rate: rate,
            barTimestamps: barTimestamps,
            outgoingAnalysis: outgoingAnalysis,
            incomingAnalysis: incomingAnalysis,
            incomingEntryTime: incomingEntryTime,
            window: window
        ) {
            triggerFromEnergyMatch = true
            print("[Engine] Outro runway transition at bar \(String(format: "%.2f", energyBar))s / effEnd=\(String(format: "%.1f", window.effectiveEnd))s (lead=\(String(format: "%.1f", window.effectiveEnd - energyBar))s, ideal=\(String(format: "%.1f", window.idealStart))s)")
            return max(0.5, adjustedDuration - energyBar)
        }

        // Phrase-aligned fallback inside the exact same natural outro runway window
        // (used when incoming analysis is not ready yet).
        if !barTimestamps.isEmpty && rate > 0 {
            var bestBar: Double?
            var bestRank = -Double.infinity
            for (barIndex, rawBar) in barTimestamps.enumerated() {
                let barTime = rawBar / rate
                guard barTime >= window.lower, barTime <= window.upper else { continue }

                let dist = abs(barTime - window.idealStart)
                let idealScore = exp(-(dist * dist) / (2.0 * 4.5 * 4.5))

                let phraseScore: Double
                if barIndex % 16 == 0 {
                    phraseScore = 1.0
                } else if barIndex % 8 == 0 {
                    phraseScore = 0.85
                } else if barIndex % 4 == 0 {
                    phraseScore = 0.60
                } else {
                    phraseScore = 0.25
                }

                let outroBonus = (window.outroStart >= window.lower && abs(barTime - window.outroStart) <= 3.5) ? 0.22 : 0.0
                let vCost = vocalCost(
                    at: barTime,
                    windowSeconds: 3.0,
                    activity: outgoingAnalysis?.vocalActivity ?? [],
                    duration: adjustedDuration
                )
                let rank = idealScore * 0.50 + phraseScore * 0.30 + (1.0 - vCost) * 0.20 + outroBonus
                if rank > bestRank {
                    bestRank = rank
                    bestBar = barTime
                }
            }

            if let bar = bestBar {
                let triggerPoint = max(0.5, adjustedDuration - bar)
                print("[Engine] Phrase-aligned outro bar at \(String(format: "%.2f", bar))s → \(String(format: "%.1f", triggerPoint))s from end (effEnd=\(String(format: "%.1f", window.effectiveEnd))s, rank=\(String(format: "%.2f", bestRank)))")
                return triggerPoint
            }
        }

        // Free-time / no-bars fallback: trigger right at `window.idealStart` so even
        // acoustic/ballad tracks get the exact same smooth 10–14s runway before silence.
        let fallbackFromEnd = max(0.5, adjustedDuration - window.idealStart)
        print("[Engine] Free-time outro trigger at \(String(format: "%.2f", window.idealStart))s → \(String(format: "%.1f", fallbackFromEnd))s from end (effEnd=\(String(format: "%.1f", window.effectiveEnd))s)")
        return fallbackFromEnd
    }

    /// Scores how well the outgoing energy trajectory matches the incoming energy trajectory.
    /// Compares both absolute levels and slope direction during the crossfade window.
    private func computeEnergyMatchScore(
        outgoingTime: Double,
        outgoingDuration: Double,
        outgoingEnergy: [Float],
        incomingEnergy: [Float]
    ) -> Double {
        guard !outgoingEnergy.isEmpty, !incomingEnergy.isEmpty else { return 0.5 }

        let outCount = outgoingEnergy.count
        let inCount = incomingEnergy.count

        // Outgoing energy at trigger point
        let outIndex = Int(outgoingTime / outgoingDuration * Double(outCount))
        let outClamped = max(0, min(outIndex, outCount - 1))
        let outEnergyVal = Double(outgoingEnergy[outClamped])

        // Incoming energy at start
        let inEnergyVal = Double(incomingEnergy[0])

        // Absolute level match (60% weight)
        let levelDiff = abs(outEnergyVal - inEnergyVal)
        let levelScore = max(0, 1.0 - levelDiff * 2.0)

        // Slope match (40% weight) — compare energy direction during crossfade window
        let windowSize = max(1, outCount / 20)  // ~5% of track
        let outSlopeStart = max(0, outClamped - windowSize)
        let outSlopeEnd = min(outCount - 1, outClamped + windowSize)
        let outSlope = Double(outgoingEnergy[outSlopeEnd] - outgoingEnergy[outSlopeStart])

        let inSlopeEnd = min(inCount - 1, windowSize)
        let inSlope = Double(incomingEnergy[inSlopeEnd] - incomingEnergy[0])

        // Normalize slopes to [-1, 1]
        let maxSlope = max(abs(outSlope), abs(inSlope), 0.001)
        let outSlopeNorm = outSlope / maxSlope
        let inSlopeNorm = inSlope / maxSlope

        // Score: same direction = high, opposite = low
        let slopeSimilarity = 1.0 - abs(outSlopeNorm - inSlopeNorm) / 2.0
        let slopeScore = max(0, slopeSimilarity)

        return levelScore * 0.6 + slopeScore * 0.4
    }

    // MARK: - Natural Outro Energy-Matched Seam

    /// Selects the cleanest bar inside the natural outro runway window `[window.lower, window.upper]`
    /// by combining proximity to the natural outro/post-vocal start, 4/8/16-bar phrase alignment,
    /// outgoing→incoming energy/slope fit, and gentle resolving momentum.
    private func energyMatchedTransitionBar(
        duration: Double,
        rate: Double,
        barTimestamps: [Double],
        outgoingAnalysis: TrackAnalysis?,
        incomingAnalysis: TrackAnalysis?,
        incomingEntryTime: Double = 0,
        window: (effectiveEnd: Double, lower: Double, upper: Double, idealStart: Double, outroStart: Double)
    ) -> Double? {
        guard !barTimestamps.isEmpty, duration > 0, rate > 0 else { return nil }
        guard let out = outgoingAnalysis, let inn = incomingAnalysis else { return nil }
        guard !out.energyProfile.isEmpty, !inn.energyProfile.isEmpty else { return nil }

        let adjustedDuration = duration / rate
        let outEnergy = out.energyProfile
        var inEnergy = inn.energyProfile
        if incomingEntryTime > 0.5, inn.duration > 0, !inEnergy.isEmpty {
            let entryIdx = max(0, min(inEnergy.count - 1,
                                      Int(incomingEntryTime / inn.duration * Double(inEnergy.count))))
            if entryIdx > 0, inEnergy.count - entryIdx >= 8 {
                inEnergy = Array(inEnergy[entryIdx...])
            }
        }
        let activity = out.vocalActivity

        var bestBar: Double?
        var bestScore = -Double.infinity

        for (barIndex, rawBar) in barTimestamps.enumerated() {
            let bar = rawBar / rate
            guard bar >= window.lower, bar <= window.upper else { continue }

            // 1. Natural outro runway proximity (Gaussian centered on ideal outro start)
            let dist = abs(bar - window.idealStart)
            let runwayScore = exp(-(dist * dist) / (2.0 * 4.5 * 4.5))

            // 2. Energy seam fit against incoming natural intro
            let energyScore = computeEnergyMatchScore(
                outgoingTime: bar,
                outgoingDuration: adjustedDuration,
                outgoingEnergy: outEnergy,
                incomingEnergy: inEnergy
            )

            // 3. Musical phrase alignment (4/8/16-bar boundary)
            let phraseScore: Double
            if barIndex % 16 == 0 {
                phraseScore = 1.0
            } else if barIndex % 8 == 0 {
                phraseScore = 0.85
            } else if barIndex % 4 == 0 {
                phraseScore = 0.60
            } else {
                phraseScore = 0.25
            }

            // 4. Vocal openness at blend entry
            let vCost = vocalCost(at: bar, windowSeconds: 3.0, activity: activity, duration: adjustedDuration)
            let vocalScore = max(0, 1.0 - vCost)

            // 5. Outro-start bonus (cleanest handoff when song naturally enters outro)
            let outroBonus = (window.outroStart >= window.lower && abs(bar - window.outroStart) <= 3.5) ? 0.18 : 0.0

            // 6. Resolving momentum: gently prefer falling/settling bars over rising builds
            let centerIdx = max(0, min(outEnergy.count - 1,
                                       Int(bar / adjustedDuration * Double(outEnergy.count))))
            let win = max(1, outEnergy.count / 34)
            let slopeAt = Double(outEnergy[min(outEnergy.count - 1, centerIdx + win * 2)]
                - outEnergy[max(0, centerIdx - win * 2)])
            let resolvingBonus = 0.08 * min(1.0, max(-1.0, -slopeAt * 4.0))

            let combined = runwayScore * 0.42
                + energyScore * 0.22
                + phraseScore * 0.22
                + vocalScore * 0.14
                + outroBonus
                + resolvingBonus

            if combined > bestScore {
                bestScore = combined
                bestBar = bar
            }
        }

        return bestBar
    }

    /// Max (mean) outgoing vocal activity over the crossfade window starting at
    /// `time` — higher means the candidate starts deep inside a vocal line.
    private func vocalCost(at time: Double, windowSeconds: Double,
                           activity: [Float], duration: Double) -> Double {
        guard !activity.isEmpty, duration > 0, windowSeconds > 0 else { return 0 }
        let startIdx = max(0, min(activity.count - 1,
                                  Int(time / duration * Double(activity.count))))
        let rawEnd = Int((time + windowSeconds) / duration * Double(activity.count))
        let endIdx = min(activity.count, max(startIdx + 1, rawEnd))
        let slice = activity[startIdx..<endIdx]
        guard !slice.isEmpty else { return Double(activity[startIdx]) }
        return Double(slice.reduce(0, +) / Float(slice.count))
    }

    // MARK: - Vocal Preservation

    private func clampVolume(_ volume: Float) -> Float {
        min(2.0, max(0, volume))
    }

    private func resetEQ(_ eq: AVAudioUnitEQ) {
        // Band 0: High-Pass (Bass Swap)
        eq.bands[0].filterType = .highPass
        eq.bands[0].frequency = 20.0
        eq.bands[0].bypass = true

        // Band 1: Parametric Mid (Dynamic Vocal Ducking)
        if eq.bands.count > 1 {
            eq.bands[1].filterType = .parametric
            eq.bands[1].frequency = config.vocalDuckFreqHz
            eq.bands[1].bandwidth = 1.2
            eq.bands[1].gain = 0
            eq.bands[1].bypass = true
        }

        // Band 2: Low-Pass (Warm Roll-off)
        if eq.bands.count > 2 {
            eq.bands[2].filterType = .lowPass
            eq.bands[2].frequency = config.eqLowPassStartHz
            eq.bands[2].bypass = true
        }
    }

    private func resetReverb(_ reverb: AVAudioUnitReverb) {
        reverb.wetDryMix = 0
        reverb.bypass = true
    }

    /// Samples a track's vocal activity (0.0–1.0) at a given timestamp in seconds.
    private static func sampleVocalActivity(_ analysis: TrackAnalysis?, at time: Double) -> Float {
        guard let analysis, !analysis.vocalActivity.isEmpty, analysis.duration > 0 else { return 0 }
        let ratio = max(0.0, min(1.0, time / analysis.duration))
        let idx = min(analysis.vocalActivity.count - 1, Int(ratio * Double(analysis.vocalActivity.count)))
        return analysis.vocalActivity[idx]
    }

    // MARK: - Hall Reverb (Motions tab only)

    func setHallReverb(_ enabled: Bool) {
        motionReverb = enabled
        beginReverbRamp(motionReverb ? 55 : 0)
    }

    private func beginReverbRamp(_ target: Float) {
        reverbRampTimer?.invalidate()
        reverbRampTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            let diff = target - self.hallReverb.wetDryMix
            if abs(diff) > 0.2 {
                self.hallReverb.wetDryMix += diff * 0.25
            } else {
                self.hallReverb.wetDryMix = target
                self.reverbRampTimer?.invalidate()
                self.reverbRampTimer = nil
            }
        }
        reverbRampTimer?.tolerance = 0.005
    }

    // MARK: - Surround Staging (EQ restage + stereo width, inline)

    func setSurroundMode(_ mode: SurroundMode) {
        surroundMode = mode
        beginSurroundRamp()
    }

    /// Width factor for each surround mode. 1.0 = original stereo, >1 = wider.
    /// Controls the StereoWidthEffect AUAudioUnit parameter directly — no
    /// player swapping, no silent gaps.
    private func widthValue(for mode: SurroundMode) -> Float {
        switch mode {
        case .off: return 1.0
        case .ampliado: return 2.0
        case .teatro: return 1.5
        }
    }

    private func beginSurroundRamp() {
        let configs: [(type: AVAudioUnitEQFilterType, freq: Float)] = [
            (.lowShelf, 60),
            (.parametric, 400),
            (.parametric, 2500),
            (.highShelf, 10000),
        ]

        let targets: [Float]
        let widthTarget = widthValue(for: surroundMode)
        switch surroundMode {
        case .off:
            targets = [0, 0, 0, 0]
        case .ampliado:
            targets = [-2.5, -1.0, -2.0, 6.0]
        case .teatro:
            targets = [6.0, 2.0, -3.0, -1.5]
        }

        for (i, band) in surroundEq.bands.enumerated() {
            band.bypass = false
            band.bandwidth = 0.6
            band.filterType = configs[i].type
            band.frequency = configs[i].freq
        }
        surroundEq.globalGain = 0

        // Gain compensation — the surround EQ stacks on top of profileEq.
        // Half compensation — reduce profileEq.globalGain by half the max
        // surround boost. Provides clipping headroom without killing volume.
        let maxSurroundBoost = targets.max() ?? 0
        profileEq.globalGain = -max(0, maxSurroundBoost) / 2

        fxRampTimer?.invalidate()
        fxRampTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            var done = true

            // Ramp EQ bands.
            for (i, band) in self.surroundEq.bands.enumerated() {
                let target = i < targets.count ? targets[i] : 0
                let diff = target - band.gain
                if abs(diff) > 0.01 { done = false }
                band.gain += diff * 0.25
            }

            // Ramp stereo width — writes directly to the static processor.
            let cur = self.currentWidthValue
            let diff = widthTarget - cur
            if abs(diff) > 0.003 { done = false }
            let next = cur + diff * 0.25
            self.currentWidthValue = next
            StereoWidthEffect.currentWidth = next

            if done {
                self.fxRampTimer?.invalidate()
                self.fxRampTimer = nil
            }
        }
        fxRampTimer?.tolerance = 0.005
    }

    #if DEBUG
    /// Returns the current surround effect state (for tests / debugging).
    var debugSurroundReverbMix: Float {
        motionReverb ? 55 : 0
    }
    #endif

    // MARK: - Gain Compensation

    /// Max positive gain (dB) the surround EQ will apply for the current mode.
    /// Used to reduce profileEq.globalGain so both EQs don't stack and clip.
    /// Returns half the actual boost for more natural volume.
    private func maxSurroundBoostForCurrentMode() -> Float {
        let full: Float
        switch surroundMode {
        case .off: full = 0
        case .ampliado: full = 6.0
        case .teatro: full = 6.0
        }
        return full / 2
    }

    // MARK: - Solo Band

    func setSoloBand(_ index: Int?) {
        soloBand = index
    }

    // MARK: - Audio Profile (EQ only)

    private var profileRampTimer: Timer?
    private var profileTargets: [Float] = []

    func applyProfileEQ(_ preset: OrquestaPreset) {
        let bands = preset.eqBands

        // Fixed geometry per band — only gain animates, so a preset swap never
        // re-engages a filter (that transient is what pops the gain).
        for (i, band) in profileEq.bands.enumerated() {
            band.filterType = .parametric
            band.bandwidth = 0.5
            if i < bands.count {
                band.frequency = bands[i].freq
                band.bypass = false
            } else {
                band.bypass = true
            }
        }
        // Solo masking — keep only the soloed band audible.
        if let solo = soloBand {
            for (i, band) in profileEq.bands.enumerated() {
                band.bypass = i != solo
            }
        }
        // Gain compensation — offset the surround EQ boost so combined
        // output doesn't clip when both EQs are active.
        let surroundBoost = maxSurroundBoostForCurrentMode()
        profileEq.globalGain = -max(0, surroundBoost)

        profileTargets = bands.map { $0.gain }
        startProfileRamp()
    }

    /// Glide each parametric band gain to its target — exponential approach,
    /// ~0.15s settle. Tight callers (live drag) just retarget mid-flight.
    private func startProfileRamp() {
        profileRampTimer?.invalidate()
        profileRampTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            var done = true
            for (i, band) in self.profileEq.bands.enumerated() where !band.bypass {
                let target = i < self.profileTargets.count ? self.profileTargets[i] : 0
                let diff = target - band.gain
                if abs(diff) > 0.01 { done = false }
                band.gain += diff * 0.22
            }
            if done {
                self.profileRampTimer?.invalidate()
                self.profileRampTimer = nil
            }
        }
        profileRampTimer?.tolerance = 0.005
    }

    /// Samples a track's vocal activity level (0–1) at a given time.
    /// Computes crossfade curve exponent from energy ratio and slope direction at the transition.
    /// When outgoing energy >> incoming energy, exponent > 1 delays incoming blend
    /// (outgoing stays full longer, incoming rises gradually). When incoming energy >>
    /// outgoing, exponent < 1 blends incoming sooner. Slope direction adjusts the exponent:
    /// both falling (calm→calm) = smoother blend, outgoing falling + incoming rising (build) =
    /// incoming rises faster, outgoing rising + incoming falling (drop) = outgoing stays dominant.
    private func computeEnergyCurveExponent(
        outgoingAnalysis: TrackAnalysis?,
        incomingAnalysis: TrackAnalysis?,
        outgoingTime: Double,
        outgoingDuration: Double,
        incomingTime: Double,
        incomingDuration: Double
    ) -> Double {
        let outEnergy = outgoingAnalysis?.energyProfile ?? []
        let inEnergy = incomingAnalysis?.energyProfile ?? []
        guard !outEnergy.isEmpty, !inEnergy.isEmpty, outgoingDuration > 0, incomingDuration > 0 else {
            return 1.0
        }
        let outIdx = max(0, min(outEnergy.count - 1, Int(outgoingTime / outgoingDuration * Double(outEnergy.count))))
        let inIdx = max(0, min(inEnergy.count - 1, Int(incomingTime / incomingDuration * Double(inEnergy.count))))
        // Wider averaging window (5 samples) for stability
        let halfWindow = 2
        let outSlice = max(0, outIdx - halfWindow)...min(outEnergy.count - 1, outIdx + halfWindow)
        let inSlice = max(0, inIdx - halfWindow)...min(inEnergy.count - 1, inIdx + halfWindow)
        let outAvg = outSlice.map { Double(outEnergy[$0]) }.reduce(0, +) / Double(outSlice.count)
        let inAvg = inSlice.map { Double(inEnergy[$0]) }.reduce(0, +) / Double(inSlice.count)
        let ratio = inAvg / max(outAvg, 0.001)

        // Base exponent from ratio: ratio=1 → 1.0, ratio=0.25 → 0.4, ratio=4 → 2.5
        var exponent = max(0.4, min(2.5, ratio))

        // Slope adjustment: consider energy direction at transition point
        let outSlope = energyDirectionAt(outEnergy, index: outIdx)
        let inSlope = energyDirectionAt(inEnergy, index: inIdx)

        // Both falling (calm→calm): smooth blend, nudge exponent toward 1.0
        if outSlope < -0.01 && inSlope < -0.01 {
            exponent = exponent * 0.85 + 0.15 // pull toward 1.0
        }
        // Outgoing falling, incoming rising (build): incoming rises faster
        else if outSlope < -0.01 && inSlope > 0.01 {
            exponent = max(0.35, exponent * 0.8)
        }
        // Outgoing rising, incoming falling (drop): outgoing stays dominant
        else if outSlope > 0.01 && inSlope < -0.01 {
            exponent = min(3.0, exponent * 1.2)
        }

        return max(0.35, min(3.0, exponent))
    }

    /// Energy direction at a given index: positive = rising, negative = falling.
    private func energyDirectionAt(_ profile: [Float], index: Int) -> Double {
        guard profile.count >= 3 else { return 0 }
        let window = 3
        let lo = max(0, index - window)
        let hi = min(profile.count - 1, index + window)
        guard hi > lo else { return 0 }
        let firstHalf = profile[lo..<(lo + (hi - lo) / 2 + 1)]
        let secondHalf = profile[(lo + (hi - lo) / 2)...hi]
        let firstAvg = Double(firstHalf.reduce(0, +)) / Double(firstHalf.count)
        let secondAvg = Double(secondHalf.reduce(0, +)) / Double(secondHalf.count)
        return secondAvg - firstAvg
    }

    // MARK: - Mood Preservation

    struct MoodPreservationParams {
        /// Volume curve exponent adjustment: energetic tracks get steeper curves.
        let curveExponentBias: Double
        /// EQ low-pass end Hz: energetic = less filtering, calm = more.
        let eqLowPassEndHz: Float
        /// Duration multiplier: mood-matched = longer, clash = shorter.
        let durationMultiplier: Double
        /// Whether both tracks share a similar mood (for logging).
        let moodsMatch: Bool
        /// True when both tracks are energetic (happy/angry) — the energy-driven
        /// duration from computeCrossfadeDuration already decides the blend.
        let bothEnergetic: Bool
    }

    /// Computes mood-aware crossfade parameters.
    /// Energetic tracks: steeper curve, less EQ, shorter overlap.
    /// Calm tracks: gentler curve, more EQ, longer overlap.
    /// Mood-matched: extended crossfade for seamless blend.
    private func computeMoodPreservationParams(
        outgoingAnalysis: TrackAnalysis?,
        incomingAnalysis: TrackAnalysis?
    ) -> MoodPreservationParams {
        let outMood = MusicMood.from(analysis: outgoingAnalysis)
        let inMood = MusicMood.from(analysis: incomingAnalysis)

        // Mood energy classification
        let outEnergetic = outMood == .energeticHappy || outMood == .energeticAngry
        let inEnergetic = inMood == .energeticHappy || inMood == .energeticAngry

        // Similarity: same mood = 1.0, same energy class = 0.7, different = 0.3
        let moodsMatch = outMood == inMood
        let sameEnergyClass = outEnergetic == inEnergetic
        let similarity: Double
        if moodsMatch {
            similarity = 1.0
        } else if sameEnergyClass {
            similarity = 0.7
        } else {
            similarity = 0.3
        }

        // Curve exponent: energetic = steeper (0.8–1.2), calm = gentler (1.0–1.5)
        let curveBias: Double
        if outEnergetic && inEnergetic {
            curveBias = 0.9   // fast in, fast out — keep energy up
        } else if !outEnergetic && !inEnergetic {
            curveBias = 1.3   // slow in, slow out — preserve calm
        } else {
            curveBias = 1.1   // mixed — balanced
        }

        // EQ: calm tracks benefit from more filtering, energetic need clarity
        let eqEndHz: Float
        if outEnergetic && inEnergetic {
            eqEndHz = 5000.0   // less filtering — preserve brightness
        } else if !outEnergetic && !inEnergetic {
            eqEndHz = 2000.0   // more filtering — smooth warm blend
        } else {
            eqEndHz = 3000.0   // default
        }

        // Duration: mood-matched gets longer, clash gets shorter
        let durationMult: Double
        if moodsMatch {
            durationMult = 1.2   // 20% longer for seamless mood preservation
        } else if sameEnergyClass {
            durationMult = 1.0   // normal
        } else {
            durationMult = 0.8   // shorter — minimize mood clash
        }

        print("[Mood] out=\(outMood.rawValue), in=\(inMood.rawValue), match=\(moodsMatch), curveBias=\(String(format: "%.2f", curveBias)), eqEnd=\(Int(eqEndHz))Hz, durMult=\(String(format: "%.2f", durationMult))")

        return MoodPreservationParams(
            curveExponentBias: curveBias,
            eqLowPassEndHz: eqEndHz,
            durationMultiplier: durationMult,
            moodsMatch: moodsMatch,
            bothEnergetic: outEnergetic && inEnergetic
        )
    }

    // MARK: - Private Helpers

    private func readEntireFile(_ file: AVAudioFile) throws -> AVAudioPCMBuffer {
        let engineFormat = config.processingFormat
        let fileFormat = file.processingFormat

        // Read into engine processing format so scheduled buffers match the
        // connection format. When the file's native rate differs from the
        // engine rate (e.g. 48 kHz vs 44.1 kHz), scheduleBuffer may not
        // resample correctly, causing a pitch shift that persists for the
        // entire scheduled buffer duration.
        if fileFormat.sampleRate == engineFormat.sampleRate
            && fileFormat.channelCount == engineFormat.channelCount {
            // Formats match — fast path, no conversion needed.
            let frameCount = AVAudioFrameCount(file.length)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: fileFormat, frameCapacity: frameCount) else {
                throw NSError(domain: "MixAudioEngine", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to allocate buffer"])
            }
            try file.read(into: buffer)
            return buffer
        }

        // Read in file's native format, then convert to engine format.
        print("[Engine] Format mismatch: file=\(String(format: "%.0f", fileFormat.sampleRate))Hz/\(fileFormat.channelCount)ch, engine=\(String(format: "%.0f", engineFormat.sampleRate))Hz/\(engineFormat.channelCount)ch — converting")
        let frameCount = AVAudioFrameCount(file.length)
        guard let srcBuffer = AVAudioPCMBuffer(pcmFormat: fileFormat, frameCapacity: frameCount) else {
            throw NSError(domain: "MixAudioEngine", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to allocate source buffer"])
        }
        try file.read(into: srcBuffer)

        guard let converter = AVAudioConverter(from: fileFormat, to: engineFormat) else {
            print("[Engine] WARNING: Could not create format converter, using file format buffer")
            return srcBuffer
        }

        let dstFrameCount = AVAudioFrameCount(Double(frameCount) * engineFormat.sampleRate / fileFormat.sampleRate)
        guard let dstBuffer = AVAudioPCMBuffer(pcmFormat: engineFormat, frameCapacity: dstFrameCount) else {
            print("[Engine] WARNING: Could not allocate destination buffer, using file format buffer")
            return srcBuffer
        }

        var conversionError: NSError?
        var isDone = false
        converter.convert(to: dstBuffer, error: &conversionError) { _, outStatus in
            if isDone {
                outStatus.pointee = .noDataNow
                return nil
            }
            isDone = true
            outStatus.pointee = .haveData
            return srcBuffer
        }

        if let error = conversionError {
            print("[Engine] Format conversion failed: \(error), using file format buffer")
            return srcBuffer
        }

        print("[Engine] Converted buffer: \(dstBuffer.frameLength) frames @ \(String(format: "%.0f", engineFormat.sampleRate))Hz")
        return dstBuffer
    }

    /// Prepends silence to align the incoming track's first beat with the outgoing
    /// track's beat phase. The silence length is scaled by the playback rate so it
    /// lasts the intended real-world time.
    /// Applies a smooth cosine fade-in so the buffer starts cleanly at zero without
    /// clicks or abrupt attacks when entering a trimmed intro cue point.
    private func applyMicroFadeIn(_ buffer: AVAudioPCMBuffer, durationSeconds: Double = 0.003) {
        let fadeFrames = max(1, Int(durationSeconds * buffer.format.sampleRate))
        let chs = Int(buffer.format.channelCount)
        let limit = min(fadeFrames, Int(buffer.frameLength))
        guard limit > 0 else { return }
        for f in 0..<limit {
            let phase = Double(f) / Double(limit)
            let gain = Float(0.5 * (1.0 - cos(.pi * phase)))
            for ch in 0..<chs {
                guard let ptr = buffer.floatChannelData?[ch] else { continue }
                ptr[f] *= gain
            }
        }
    }

    /// Imperceptibly glides `currentPlayer.volume` from a temporary crossfade gain
    /// compensation back toward unity (1.0) so tracks stay consistent without sudden jumps.
    private func startDeckVolumeNormalization(from startVol: Float, to targetVol: Float = 1.0, duration: TimeInterval = 5.0) {
        deckVolumeRampTimer?.invalidate()
        deckVolumeRampTimer = nil
        guard abs(targetVol - startVol) > 0.01, duration > 0 else {
            currentPlayer.volume = clampVolume(targetVol)
            return
        }
        let targetPlayer = currentPlayer
        let origin = ProcessInfo.processInfo.systemUptime
        deckVolumeRampTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] timer in
            guard let self, !self.isCrossfading, self.currentPlayer === targetPlayer else {
                timer.invalidate()
                return
            }
            let t = min(1.0, max(0.0, (ProcessInfo.processInfo.systemUptime - origin) / duration))
            let s = t * t * (3.0 - 2.0 * t)
            targetPlayer.volume = self.clampVolume(startVol + Float(s) * (targetVol - startVol))
            if t >= 1.0 {
                timer.invalidate()
                self.deckVolumeRampTimer = nil
                targetPlayer.volume = self.clampVolume(targetVol)
            }
        }
    }

    private func padWithSilence(_ buffer: AVAudioPCMBuffer, sampleRate: Double, beatPhaseOffset: Double, rate: Float) -> AVAudioPCMBuffer {
        guard beatPhaseOffset > 0.01 else { return buffer }
        let silenceFrames = AVAudioFramePosition(beatPhaseOffset * sampleRate * Double(rate))
        guard silenceFrames > 0 else { return buffer }
        if let silence = AudioHelpers.createSilence(frames: silenceFrames, format: buffer.format),
           let mixed = AudioHelpers.concatenateBuffers([silence, buffer]) {
            return mixed
        }
        return buffer
    }

    /// Keylock stays engaged on both decks permanently: toggling `bypass` on a live
    /// deck shifts its latency (audible stutter), and identical latency on both
    /// decks is what keeps their beats sample-aligned through a blend.
    private func engageKeylock(_ node: AVAudioUnitTimePitch, rate: Float = 1.0, overlap: Float = 8.0) {
        node.pitch = 0
        node.overlap = overlap
        node.rate = max(0.25, min(1.5, rate))
        node.bypass = false
    }

    /// Source-track seconds a player has rendered from its scheduled content,
    /// extrapolated to `nowSec` on the host clock.
    private func renderedSeconds(of player: AVAudioPlayerNode, rate: Double, nowSec: Double) -> Double? {
        guard let nodeTime = player.lastRenderTime,
              nodeTime.isSampleTimeValid,
              let playerTime = player.playerTime(forNodeTime: nodeTime),
              playerTime.sampleRate > 0,
              playerTime.sampleTime >= 0 else { return nil }
        var seconds = Double(playerTime.sampleTime) / playerTime.sampleRate
        if nodeTime.isHostTimeValid {
            let delta = nowSec - AVAudioTime.seconds(forHostTime: nodeTime.hostTime)
            if abs(delta) < 0.5 { seconds += delta * rate }
        }
        return seconds
    }

    /// Fractional beat index of `time` on a detected beat grid. nil outside the grid
    /// or across an irregular gap (missed/doubled detections would skew the index).
    private static func beatPhase(_ beats: [Double], at time: Double, period: Double) -> Double? {
        guard beats.count >= 2, period > 0, time >= beats[0], time < beats[beats.count - 1] else { return nil }
        var lo = 0
        var hi = beats.count - 1
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if beats[mid] <= time { lo = mid } else { hi = mid }
        }
        let span = beats[hi] - beats[lo]
        guard span > period * 0.6, span < period * 1.6 else { return nil }
        return Double(lo) + (time - beats[lo]) / span
    }

    /// Smoothly ramps a timePitch node's rate using a smoothstep curve.
    private func startTempoRamp(node: AVAudioUnitTimePitch, from startRate: Float, to targetRate: Float, duration: TimeInterval, completion: (() -> Void)? = nil) {
        tempoRampTimer?.invalidate()
        tempoRampGeneration += 1
        let generation = tempoRampGeneration
        guard duration > 0, abs(targetRate - startRate) > 0.001 else {
            node.rate = targetRate
            completion?()
            return
        }
        let interval: TimeInterval = 0.05
        let steps = max(1, Int(duration / interval))
        var step = 0
        tempoRampTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] timer in
            guard let self = self, self.tempoRampGeneration == generation else {
                timer.invalidate()
                return
            }
            step += 1
            let t = min(1.0, Double(step) / Double(steps))
            let s = t * t * (3.0 - 2.0 * t)  // smoothstep
            node.rate = startRate + Float(s) * (targetRate - startRate)
            if step >= steps {
                timer.invalidate()
                self.tempoRampTimer = nil
                node.rate = targetRate
                completion?()
            }
        }
    }

    private func completeCrossfade(incomingDuration: TimeInterval) {
        print("[Engine] Automix done — incomingDuration=\(String(format: "%.2f", incomingDuration))s")

        // ── Diagnostic: snapshot all audio node states before swap ──────
        let outPlayerID = currentPlayer === playerA ? "A" : "B"
        let inPlayerID = otherPlayer === playerA ? "A" : "B"
        print("[Engine] Pre-swap: current=\(outPlayerID) vol=\(String(format: "%.3f", currentPlayer.volume)), other=\(inPlayerID) vol=\(String(format: "%.3f", otherPlayer.volume))")
        print("[Engine] Pre-swap: currentTimePitch rate=\(String(format: "%.4f", currentTimePitch.rate)) pitch=\(String(format: "%.1f", currentTimePitch.pitch)) bypass=\(currentTimePitch.bypass), otherTimePitch rate=\(String(format: "%.4f", otherTimePitch.rate)) bypass=\(otherTimePitch.bypass)")
        print("[Engine] Pre-swap: eqA lpf=\(String(format: "%.0f", eqA.bands[2].frequency))Hz hpf=\(String(format: "%.0f", eqA.bands[0].frequency))Hz rev=\(String(format: "%.0f", reverbA.wetDryMix))%, eqB lpf=\(String(format: "%.0f", eqB.bands[2].frequency))Hz hpf=\(String(format: "%.0f", eqB.bands[0].frequency))Hz rev=\(String(format: "%.0f", reverbB.wetDryMix))%")
        print("[Engine] Pre-swap: currentRate=\(String(format: "%.4f", currentRate)), isCrossfading=\(isCrossfading), isPlaying=\(isPlaying)")
        print("[Engine] Pre-swap: actualIncomingDuration=\(String(format: "%.2f", actualIncomingDuration)), currentDuration=\(String(format: "%.2f", currentDuration)), seekOffset=\(String(format: "%.2f", seekOffset))")

        if let url = pendingIncomingURL {
            currentURL = url
            pendingIncomingURL = nil
        }

        let incomingRenderedSec = renderedSeconds(
            of: otherPlayer,
            rate: Double(otherTimePitch.rate),
            nowSec: AVAudioTime.seconds(forHostTime: mach_absolute_time())
        )

        currentPlayer.stop()
        currentPlayer.reset()

        let temp = currentPlayer
        currentPlayer = otherPlayer
        otherPlayer = temp
        let tempPitch = currentTimePitch
        currentTimePitch = otherTimePitch
        otherTimePitch = tempPitch

        resetEQ(eqA)
        resetEQ(eqB)
        resetReverb(reverbA)
        resetReverb(reverbB)

        currentPlayer.volume = lastIncomingVolume
        otherPlayer.volume = 0
        startDeckVolumeNormalization(from: lastIncomingVolume, to: 1.0, duration: 5.0)

        // Keep engine clock in FULL-song coordinates (matching TrackAnalysis,
        // barTimestamps, lyrics, and seek) even when incoming intro was trimmed!
        let fullDur = max(fullIncomingDuration, incomingCueOffset + actualIncomingDuration)
        currentDuration = fullDur
        isCrossfading = false
        isPlaying = true

        // Sample 0 of the scheduled incoming buffer begins with `blendPadDelay`
        // real seconds of silence (= blendPadDelay * blendTempoRate track-seconds),
        // followed by source audio starting at `incomingCueOffset`.
        let padTrackSeconds = blendPadDelay * Double(blendTempoRate)
        // Track-seconds of the trimmed incoming buffer consumed — read from the deck's
        // sample clock because the blend rate varied (tempo glide + phase-lock).
        let consumedTrack: Double
        if let incomingRenderedSec {
            consumedTrack = max(0, incomingRenderedSec - padTrackSeconds)
        } else {
            let elapsed = -(crossfadeStartTime ?? Date()).timeIntervalSinceNow
            consumedTrack = max(0, elapsed - blendPadDelay) * Double(blendTempoRate)
        }
        let remaining = max(0.1, actualIncomingDuration - consumedTrack)
        // True playback timestamp in full-song coordinates = cue offset + consumed!
        seekOffset = min(fullDur, incomingCueOffset + consumedTrack)
        scheduledBaseOffset = incomingCueOffset - padTrackSeconds
        audibleFloor = max(0, incomingCueOffset)
        needsReseekOnResume = false
        trackStartTime = Date()
        refreshOutputLatency(scheduleFollowUp: false)

        // The master-tempo glide lands the incoming on its natural tempo; only
        // ease back if it didn't (keylock stays engaged either way — no bypass flip).
        let landedRate = max(0.25, min(1.5, currentTimePitch.rate))
        remainingAtStart = remaining
        engageKeylock(otherTimePitch)
        if abs(landedRate - 1.0) < 0.003 {
            currentRate = 1.0
            currentTimePitch.rate = 1.0
        } else {
            let delta = Double(abs(landedRate - 1.0))
            let glideDuration = 4.0 + min(4.0, delta * 35.0)
            currentRate = landedRate
            startTempoRamp(node: currentTimePitch, from: landedRate, to: 1.0, duration: glideDuration) { [weak self] in
                self?.currentRate = 1.0
            }
        }

        // Arm default phrase-aligned fallback BEFORE notifying ViewModel so that
        // `onCrossfadeCompleted -> scheduleCrossfadeWarmup -> rescheduleForNextTrack`
        // ALWAYS wins with the true next-track analysis instead of getting overwritten!
        let maxFade = config.generousCrossfadeEstimate
        beatAlignedCrossfadeTime = computeBeatAlignedCrossfadeTime(
            duration: fullDur,
            rate: 1.0,
            barTimestamps: currentBarTimestamps,
            crossfadeDuration: maxFade,
            outgoingAnalysis: currentTrackAnalysis,
            incomingAnalysis: nil
        )
        crossfadeTriggerDelay = max(0.1, remainingAtStart - beatAlignedCrossfadeTime)
        scheduleTrackEndTimer(delay: crossfadeTriggerDelay)

        onCrossfadeCompleted?()

        // ── Diagnostic: verify state after swap ────────────────────────
        let newCurrentPlayerID = currentPlayer === playerA ? "A" : "B"
        let newOtherPlayerID = otherPlayer === playerA ? "A" : "B"
        print("[Engine] Post-swap: currentPlayer=\(newCurrentPlayerID) (was \(inPlayerID)), otherPlayer=\(newOtherPlayerID) (was \(outPlayerID))")
        print("[Engine] Post-swap: fullDur=\(String(format: "%.1f", fullDur))s, pos=\(String(format: "%.1f", seekOffset))s (cue=\(String(format: "%.1f", incomingCueOffset))s), remaining=\(String(format: "%.1f", remaining))s, nextTriggerIn=\(String(format: "%.1f", crossfadeTriggerDelay))s")
    }

}

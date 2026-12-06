//
//  Crossfader.swift
//  Cella
//
//  Tempo-aligned, key-corrected, vocal-aware crossfade rendering.
//  Equal-power crossfade with quintic smoothstep + cos/sin curves.
//

import AVFoundation
import Accelerate

/// Determines how vocals are handled during a crossfade transition.
enum VocalTransitionStrategy: Sendable {
    case standard              // Neither track has vocals: standard equal-power crossfade
    case duckIncoming          // Only outgoing has vocals: duck incoming during outgoing vocal phrases
    case duckOutgoing          // Only incoming has vocals: duck outgoing during incoming vocal phrases
    case priorityOutgoing      // Both have vocals, outgoing is stronger: incoming ducks
    case priorityIncoming      // Both have vocals, incoming is stronger: outgoing ducks
}

/// Whether a transition was triggered automatically at track end or manually by the user.
enum TransitionContext: Sendable {
    case automatic
    case manualSkip
}

/// Parameters for a crossfade transition.
struct CrossfadeParams: Sendable {
    /// Duration of the crossfade in seconds.
    let duration: Double

    /// Crossfade point in the outgoing track (seconds from start).
    let crossfadeStart: Double

    /// Context-aware DJ transition style selected for this track pair.
    let style: TransitionStyle

    /// Human-readable reason explaining why this style was selected (for debug logs).
    let styleReason: String

    /// Whether the incoming track should be beat-phase-aligned to an outgoing bar line.
    /// False for free-time/ambient transitions where forcing a beat pad feels unnatural.
    let beatPhaseLock: Bool

    /// Vocal transition strategy for this crossfade.
    let vocalStrategy: VocalTransitionStrategy

    /// Transition log entry for this crossfade.
    let transitionLog: TransitionLog

    /// Whether the incoming track's intro should be skipped to align energy/vocals.
    let skipIntro: Bool

    /// Actual entry point in incoming track (seconds, always >= leadingSilence).
    let vocalConnectionPoint: Double

    /// Gain compensation for incoming track (1.0 = no change). Computed from LUFS/RMS difference.
    let incomingGainCompensation: Double

    /// Gain compensation for outgoing track (1.0 = no change).
    let outgoingGainCompensation: Double

    /// Tempo ratio (incoming playback rate at blend start; 1.0 = natural tempo).
    /// Computed from outgoing/incoming BPM (harmonic-aware). When beat-sync is
    /// active both decks glide a shared master tempo so the incoming lands on 1.0.
    let tempoRate: Double

    /// False when the BPM gap fits no direct or harmonic ratio within
    /// `maxBpmAdjustment`, or when beat confidence is too low to beatmatch.
    let tempoCompatible: Bool

    /// Outgoing deck target rate across the audible body of a pitch-locked
    /// Fast → Slow blend (`1.0` = disabled / normal speed).
    let outgoingWindDownBodyRate: Double

    /// Deepest outgoing target rate reached in the receding outro tail
    /// (`1.0` = disabled). Executed via pitch-locked `AVAudioUnitTimePitch`
    /// (`pitch = 0`, high spectral overlap) under warm LPF + reverb wash.
    let outgoingWindDownTailRate: Double
}

/// Renders crossfade buffers with tempo alignment, vocal-aware EQ, and context-aware DJ styles.
struct Crossfader {
    let config: AudioConfig

    /// Beatmatch Only mode: force `.beatmatchBlend`, beatPhaseLock, tempo sync
    /// regardless of BPM/key/confidence. Set by `PlayerViewModel`.
    var beatmatchOnly: Bool = false

    init(config: AudioConfig = .standard) {
        self.config = config
    }

    // MARK: - Crossfade Parameter Computation

    /// Computes crossfade parameters for a transition between two tracks.
    /// `incomingFirstLyric` (optional, from `.clarc`/`.lrc`) prevents cutting
    /// the incoming track's natural intro or landing too close to its first vocal.
    func computeCrossfadeParams(
        outgoing: TrackAsset,
        incoming: TrackAsset,
        context: TransitionContext = .automatic,
        incomingFirstLyric: Double? = nil
    ) -> CrossfadeParams {
        let outAnalysis = outgoing.analysis
        let inAnalysis = incoming.analysis

        let outConf = outAnalysis?.beatConfidence ?? 0
        let inConf = inAnalysis?.beatConfidence ?? 0
        let bothRhythmic = outConf >= config.minBeatConfidenceForSync && inConf >= config.minBeatConfidenceForSync

        // Tempo match FIRST: only beat-sync when both tracks have crisp, reliable beats
        // and fall within `config.maxBpmAdjustment` (direct or 2:1 octave ratio).
        let rawMatch = Self.computeTempoMatch(
            outBPM: outAnalysis?.bpm,
            inBPM: inAnalysis?.bpm,
            maxAdjustment: config.maxBpmAdjustment
        )
        // Beatmatch Only: force full beatmatch regardless of BPM/key/confidence.
        let tempoCompatible = beatmatchOnly ? true : (bothRhythmic && rawMatch.compatible)

        // Select context-aware transition style (Bass-Swap, Beatmatch, Lush Echo-Out, Ambient).
        let decision: StyleDecision = beatmatchOnly
            ? StyleDecision(
                style: .beatmatchBlend,
                reason: "Beatmatch Only",
                useTempoSync: true,
                beatPhaseLock: true
            )
            : selectTransitionStyle(
                outgoing: outAnalysis,
                incoming: inAnalysis,
                bothRhythmic: bothRhythmic,
                tempoCompatible: tempoCompatible,
                tempoRate: rawMatch.rate,
                context: context
            )

        let effectiveTempoRate = decision.useTempoSync ? rawMatch.rate : 1.0

        let crossfadeDuration = Self.computeCrossfadeDuration(
            from: outgoing,
            to: incoming,
            config: config,
            style: decision.style,
            tempoRate: effectiveTempoRate,
            tempoCompatible: tempoCompatible,
            context: context
        )

        // Crossfade starts near the end of the outgoing track (anchored to trailingSilence when known).
        let crossfadeStart: Double
        if let out = outAnalysis, out.duration > 0 {
            let effectiveEnd = out.trailingSilence > 1.0 ? min(out.duration, out.trailingSilence) : out.duration
            crossfadeStart = max(0, effectiveEnd - crossfadeDuration)
        } else {
            crossfadeStart = 0
        }

        // Determine vocal transition strategy
        let vocalStrategy = computeVocalStrategy(
            outgoing: outAnalysis,
            incoming: inAnalysis
        )

        // Preserve natural intros for a lush runway; always trim dead leading silence,
        // and only trim very long (>20s) intros while keeping 14s+ of musical build-in.
        let leadingSilence = inAnalysis?.leadingSilence ?? 0
        let connectionPoint = findConnectionPoint(
            outgoing: outAnalysis,
            incoming: inAnalysis,
            crossfadeDuration: crossfadeDuration,
            context: context,
            incomingFirstLyric: incomingFirstLyric
        )

        // Flag intro skip only when skipping meaningful musical intro beyond dead silence.
        let skipIntro = connectionPoint > max(0.5, leadingSilence + 0.5)

        // Compute loudness-matching gain compensation
        let (outGain, inGain) = computeGainCompensation(
            outgoing: outAnalysis,
            incoming: inAnalysis
        )

        // When tempo sync cannot bridge a Fast → Slow gap, let Track 1 ease down
        // cleanly at its original pitch (`pitch = 0`) under LPF + reverb rather
        // than leaving an abrupt BPM cliff.
        let windDown = computeOutgoingWindDownRates(
            outgoing: outAnalysis,
            incoming: inAnalysis,
            beatPhaseLock: decision.beatPhaseLock,
            style: decision.style,
            context: context
        )
        let finalReason = windDown.tailRate < 0.985
            ? "\(decision.reason) + pitch-locked wind-down → \(Int((windDown.tailRate * 100).rounded()))%"
            : decision.reason

        // Build rich transition log
        let transitionLog = TransitionLog(
            fromTrack: outgoing.url,
            toTrack: incoming.url,
            crossfadeDuration: crossfadeDuration,
            style: decision.style,
            reason: finalReason,
            tempoRate: effectiveTempoRate,
            outgoingWindDownRate: windDown.tailRate,
            incomingEntryTime: connectionPoint,
            outBeatConfidence: outConf,
            inBeatConfidence: inConf,
            bpmAdjusted: abs(effectiveTempoRate - 1.0) > 0.001 || windDown.tailRate < 0.985,
            keyCorrected: false,
            vocalDuckingApplied: vocalStrategy != .standard
        )

        return CrossfadeParams(
            duration: crossfadeDuration,
            crossfadeStart: crossfadeStart,
            style: decision.style,
            styleReason: finalReason,
            beatPhaseLock: decision.beatPhaseLock,
            vocalStrategy: vocalStrategy,
            transitionLog: transitionLog,
            skipIntro: skipIntro,
            vocalConnectionPoint: connectionPoint,
            incomingGainCompensation: inGain,
            outgoingGainCompensation: outGain,
            tempoRate: effectiveTempoRate,
            tempoCompatible: tempoCompatible,
            outgoingWindDownBodyRate: windDown.bodyRate,
            outgoingWindDownTailRate: windDown.tailRate
        )
    }

    /// Computes target outgoing pitch-locked deceleration rates for unlocked Fast → Slow
    /// transitions so Track 1 eases naturally toward Track 2's tempo without shifting pitch.
    private func computeOutgoingWindDownRates(
        outgoing: TrackAnalysis?,
        incoming: TrackAnalysis?,
        beatPhaseLock: Bool,
        style: TransitionStyle,
        context: TransitionContext
    ) -> (bodyRate: Double, tailRate: Double) {
        guard !beatPhaseLock,
              style == .echoOut || style == .ambientBlend,
              let out = outgoing,
              let outBPM = out.bpm, outBPM > 0 else {
            return (1.0, 1.0)
        }

        let minConfidence: Float = (style == .ambientBlend)
            ? max(0.50, config.minBeatConfidenceForSync)
            : config.minBeatConfidenceForSync
        guard out.beatConfidence >= minConfidence else {
            return (1.0, 1.0)
        }

        // Pick the closest slower target ratio (preferring 2:1 double-time alignment when
        // Track 2 sits around half tempo so minimal stretching bridges the groove cleanly).
        let idealRatio: Double
        if let inBPM = incoming?.bpm, inBPM > 0 {
            var candidates: [Double] = []
            if inBPM < outBPM / 1.04 {
                candidates.append(inBPM / outBPM)
            }
            let inRhythmic = (incoming?.beatConfidence ?? 0) >= config.minBeatConfidenceForSync
            let doubleTime = inBPM * 2.0
            if inRhythmic, doubleTime < outBPM / 1.04 {
                candidates.append(doubleTime / outBPM)
            }
            // Only activate when Track 1 is actually faster than Track 2.
            guard let bestRatio = candidates.max() else {
                return (1.0, 1.0)
            }
            idealRatio = bestRatio
        } else if style == .echoOut {
            // Beatless calm/ambient incoming intro after a fast track: gentle 10% ease-out.
            idealRatio = 0.90
        } else {
            return (1.0, 1.0)
        }

        let bodyFloor: Double
        let tailFloor: Double
        switch (style, context) {
        case (.echoOut, .automatic):
            bodyFloor = Double(config.windDownBodyMinRate)
            tailFloor = Double(config.windDownTailMinRate)
        case (.echoOut, .manualSkip):
            bodyFloor = 0.92
            tailFloor = 0.88
        case (.ambientBlend, .automatic):
            bodyFloor = 0.94
            tailFloor = 0.90
        case (.ambientBlend, .manualSkip):
            bodyFloor = 0.95
            tailFloor = 0.92
        default:
            return (1.0, 1.0)
        }

        let bodyRate = min(1.0, max(bodyFloor, idealRatio))
        let tailRate = min(bodyRate, max(tailFloor, idealRatio))
        guard bodyRate <= 0.985 || tailRate <= 0.985 else {
            return (1.0, 1.0)
        }
        return (bodyRate, tailRate)
    }

    // MARK: - Context-Aware Transition Style Selection

    private struct StyleDecision {
        let style: TransitionStyle
        let reason: String
        let useTempoSync: Bool
        let beatPhaseLock: Bool
    }

    private func selectTransitionStyle(
        outgoing: TrackAnalysis?,
        incoming: TrackAnalysis?,
        bothRhythmic: Bool,
        tempoCompatible: Bool,
        tempoRate: Double,
        context: TransitionContext
    ) -> StyleDecision {
        _ = context
        guard let out = outgoing, let inn = incoming else {
            return StyleDecision(
                style: .ambientBlend,
                reason: "missing analysis → smooth ambient blend",
                useTempoSync: false,
                beatPhaseLock: false
            )
        }

        let outMood = MusicMood.from(analysis: out)
        let inMood = MusicMood.from(analysis: inn)
        let outEnergetic = outMood == .energeticHappy || outMood == .energeticAngry
        let inEnergetic = inMood == .energeticHappy || inMood == .energeticAngry
        let moodClash = outEnergetic != inEnergetic
        let keyScore = MixEngine.keyCompatibility(a: out, b: inn)
        let tempoDelta = abs(tempoRate - 1.0)

        // 1. Free-time / Ballad / Acoustic (low beat confidence on either track):
        // Never force time-stretching or beat-grid locking; glide gently.
        if !bothRhythmic {
            if outEnergetic && !inEnergetic {
                return StyleDecision(
                    style: .echoOut,
                    reason: "energetic → calm free-time → lush atmospheric wash",
                    useTempoSync: false,
                    beatPhaseLock: false
                )
            }
            return StyleDecision(
                style: .ambientBlend,
                reason: "free-time / acoustic (conf out=\(String(format: "%.2f", out.beatConfidence)), in=\(String(format: "%.2f", inn.beatConfidence))) → velvety ambient blend",
                useTempoSync: false,
                beatPhaseLock: false
            )
        }

        // 2. Incompatible BPM (> maxBpmAdjustment even at half/double-time):
        // Never use a harsh 2–3s quick cut or metallic time-stretching; glide via
        // an unhurried 9.5–12.5s lush atmospheric fade (or ambient blend for calm pairs).
        if !tempoCompatible {
            if !outEnergetic && !inEnergetic {
                return StyleDecision(
                    style: .ambientBlend,
                    reason: "different tempos (calm pair) → unhurried ambient blend",
                    useTempoSync: false,
                    beatPhaseLock: false
                )
            }
            return StyleDecision(
                style: .echoOut,
                reason: "different tempos (beyond sync range) → lush atmospheric wash (natural tempo)",
                useTempoSync: false,
                beatPhaseLock: false
            )
        }

        // 3. Harmonic Key Clash (< 0.35 on Camelot wheel):
        // Dissolve harmonic tension over a silky warm LPF + subtle halo wash.
        // Keep drums rhythmically locked when BPMs are close (<= 6%) so the wash stays cohesive.
        if keyScore < 0.35 {
            let gentleLock = tempoDelta <= 0.06
            return StyleDecision(
                style: .echoOut,
                reason: "harmonic distance (key=\(String(format: "%.2f", keyScore))) → silky warm wash",
                useTempoSync: gentleLock,
                beatPhaseLock: gentleLock
            )
        }

        // 4. Both rhythmic, BPM (<= 8%) & key compatible:
        // Use Bass-Swap only for genuinely punchy, tight-tempo rhythmic pairs;
        // otherwise use the transparent, velvety Beatmatch Blend.
        let outBass = Self.edgeBassEnergy(out, useEnd: true)
        let inBass = Self.edgeBassEnergy(inn, useEnd: false)
        if out.beatConfidence >= 0.65 && inn.beatConfidence >= 0.65
            && tempoDelta <= 0.06
            && outBass >= 0.35 && inBass >= 0.35 {
            return StyleDecision(
                style: .bassSwap,
                reason: "tight beatmatch + deep low-end (bass out=\(String(format: "%.2f", outBass)), in=\(String(format: "%.2f", inBass))) → smooth bass swap",
                useTempoSync: true,
                beatPhaseLock: true
            )
        }

        return StyleDecision(
            style: .beatmatchBlend,
            reason: "rhythmic + BPM/key compatible (key=\(String(format: "%.2f", keyScore))\(moodClash ? ", energy-shift" : "")) → velvety beatmatch blend",
            useTempoSync: true,
            beatPhaseLock: true
        )
    }

    private static func edgeBassEnergy(_ analysis: TrackAnalysis, useEnd: Bool) -> Float {
        let bass = analysis.bassEnergyProfile
        guard !bass.isEmpty else { return 0 }
        let dur = max(0.1, analysis.duration)
        let n = bass.count
        let window = min(20, max(1, n / 8))
        if useEnd {
            let trail = analysis.trailingSilence > 1.0 ? min(dur, analysis.trailingSilence) : dur
            let endIdx = max(1, min(n, Int((trail / dur) * Double(n))))
            let startIdx = max(0, endIdx - window)
            let slice = bass[startIdx..<endIdx]
            return slice.reduce(0, +) / Float(max(1, slice.count))
        } else {
            let startIdx = max(0, min(n - 1, Int((analysis.leadingSilence / dur) * Double(n))))
            let endIdx = min(n, startIdx + window)
            let slice = bass[startIdx..<endIdx]
            return slice.reduce(0, +) / Float(max(1, slice.count))
        }
    }

    // MARK: - Tempo Match (beat-fit)

    /// Finds the incoming playback rate that beat-matches the outgoing track.
    /// Tries the direct ratio plus exact octave ratios (half/double-time 2:1)
    /// and keeps the smallest adjustment within `maxAdjustment`.
    /// Deliberately excludes 3:2 ratios because they create triplet polyrhythms
    /// that feel rushed against 4/4 bars.
    static func computeTempoMatch(
        outBPM: Double?,
        inBPM: Double?,
        maxAdjustment: Double
    ) -> (rate: Double, compatible: Bool) {
        guard let out = outBPM, out > 0, let inn = inBPM, inn > 0 else {
            return (1.0, true)
        }
        let targets = [out, out * 2.0, out / 2.0]
        let directRate = out / inn
        var bestRate: Double = (directRate > 0.25 && directRate < 4.0) ? directRate : 1.0
        var bestAdjust = abs(bestRate - 1.0)
        for target in targets {
            let rate = target / inn
            guard rate > 0.25, rate < 4.0 else { continue }
            let adjust = abs(rate - 1.0)
            if adjust < bestAdjust {
                bestAdjust = adjust
                bestRate = rate
            }
        }
        guard bestAdjust <= maxAdjustment else { return (1.0, false) }
        return (bestRate, true)
    }

    // MARK: - Gain Compensation

    /// Computes loudness-matching gain for both tracks so perceived volume stays consistent.
    /// Uses LUFS if available, falls back to averageRMS, then peakAmplitude.
    /// Returns (outgoingGain, incomingGain) where 1.0 = no change.
    private func computeGainCompensation(
        outgoing: TrackAnalysis?,
        incoming: TrackAnalysis?
    ) -> (outgoing: Double, incoming: Double) {
        guard let out = outgoing, let incoming = incoming else { return (1.0, 1.0) }

        // Try LUFS first (most accurate for perceived loudness)
        if let outLUFS = out.loudnessIntegrated,
           let inLUFS = incoming.loudnessIntegrated {
            // Both are in dB — compute the difference
            let diffDB = outLUFS - inLUFS
            // The quieter track needs boost, the louder needs attenuation
            // We boost the quieter one rather than attenuate the louder one
            if diffDB > 0 {
                // Outgoing is louder — boost incoming
                let boost = min(config.maxGainBoostDB, Float(diffDB))
                let gain = pow(10.0, boost / 20.0)
                return (1.0, Double(gain))
            } else if diffDB < 0 {
                // Incoming is louder — boost outgoing
                let boost = min(config.maxGainBoostDB, Float(-diffDB))
                let gain = pow(10.0, boost / 20.0)
                return (Double(gain), 1.0)
            }
            return (1.0, 1.0)
        }

        // Fallback to averageRMS
        let outRMS = Double(out.averageRMS)
        let inRMS = Double(incoming.averageRMS)
        guard outRMS > 0.001, inRMS > 0.001 else { return (1.0, 1.0) }

        // Compute ratio: louder track stays at 1.0, quieter gets boosted
        if outRMS > inRMS {
            let ratio = outRMS / inRMS
            let gainDB = 20.0 * log10(ratio)
            let clampedDB = min(Double(config.maxGainBoostDB), gainDB)
            return (1.0, pow(10.0, clampedDB / 20.0))
        } else if inRMS > outRMS {
            let ratio = inRMS / outRMS
            let gainDB = 20.0 * log10(ratio)
            let clampedDB = min(Double(config.maxGainBoostDB), gainDB)
            return (pow(10.0, clampedDB / 20.0), 1.0)
        }

        return (1.0, 1.0)
    }

    // MARK: - Vocal Strategy

    /// Determines the vocal transition strategy based on both tracks' vocal content.
    private func computeVocalStrategy(
        outgoing: TrackAnalysis?,
        incoming: TrackAnalysis?
    ) -> VocalTransitionStrategy {
        let outHasVocals = outgoing?.hasVocals ?? false
        let inHasVocals = incoming?.hasVocals ?? false

        guard outHasVocals || inHasVocals else { return .standard }

        if outHasVocals && !inHasVocals {
            return .duckIncoming
        }

        if !outHasVocals && inHasVocals {
            return .duckOutgoing
        }

        // Both have vocals — determine priority based on vocal activity strength
        let outVocalStrength = averageVocalStrength(outgoing, useEnd: true)
        let inVocalStrength = averageVocalStrength(incoming, useEnd: false)

        // The track with stronger vocals "wins" — the other gets ducked
        if outVocalStrength >= inVocalStrength {
            return .priorityOutgoing
        } else {
            return .priorityIncoming
        }
    }

    /// Computes average vocal activity strength in the crossfade-relevant region.
    private func averageVocalStrength(_ analysis: TrackAnalysis?, useEnd: Bool) -> Float {
        guard let analysis = analysis else { return 0 }
        let activity = analysis.vocalActivity
        guard !activity.isEmpty else { return 0 }

        let sampleCount = min(activity.count, 10)
        let startIdx: Int
        if useEnd {
            startIdx = max(0, activity.count - sampleCount)
        } else {
            startIdx = 0
        }
        let endIdx = min(startIdx + sampleCount, activity.count)
        let slice = Array(activity[startIdx..<endIdx])
        return slice.reduce(0, +) / Float(slice.count)
    }

    // MARK: - Dynamic Crossfade Duration

    private static func computeCrossfadeDuration(
        from: TrackAsset,
        to: TrackAsset,
        config: AudioConfig,
        style: TransitionStyle,
        tempoRate: Double,
        tempoCompatible: Bool,
        context: TransitionContext
    ) -> Double {
        let outBar: Double
        if let bpm = from.analysis?.bpm, bpm > 0 {
            outBar = 240.0 / bpm  // 4 beats per bar
        } else {
            outBar = 2.0  // default: assume 120 BPM
        }

        // Silky manual skip: unhurried 5.5–7.5s glide (3–4 bars when rhythmic)
        // so even manual Next / track-pick gives Track 1 plenty of room to resolve seamlessly.
        if context == .manualSkip {
            let minD = config.manualSkipMinDuration
            let maxD = config.manualSkipMaxDuration
            switch style {
            case .bassSwap, .beatmatchBlend, .quickPhraseCut:
                let fourBars = outBar * 4.0
                if fourBars >= minD && fourBars <= maxD { return fourBars }
                let threeBars = outBar * 3.0
                if threeBars >= minD && threeBars <= maxD { return threeBars }
                let twoBars = outBar * 2.0
                if twoBars >= minD && twoBars <= maxD { return twoBars }
                return min(maxD, max(minD, threeBars))
            case .echoOut:
                return min(maxD, max(minD, 6.5))
            case .ambientBlend:
                return min(maxD, max(minD, 7.0))
            }
        }

        // Style-specific automatic durations — generous & unhurried where the style
        // needs it (echoOut / ambient), tight where it doesn't (beatmatch blends).
        // Beatmatch blends use a FLEXIBLE [6.0s, 24.0s] window so long intros / outro
        // tails / extended mixes get runway while clean same-groove handoffs stay tight.
        switch style {
        case .quickPhraseCut:
            return min(7.5, max(5.5, outBar * 3.0))
        case .echoOut:
            // Lush atmospheric wash: 9.5–12.5s (~4–6 bars) so outgoing stays warm
            // and dissolves gently while incoming blooms underneath.
            let bars = max(4.0, round(11.0 / max(1.0, outBar)))
            return min(12.5, max(9.5, bars * outBar))
        case .ambientBlend:
            return min(13.5, max(10.5, config.crossfadeDuration))
        case .beatmatchBlend, .bassSwap:
            break
        }

        guard let fromAnalysis = from.analysis,
              let toAnalysis = to.analysis else {
            return min(config.maxCrossfadeDuration, max(config.minCrossfadeDuration, config.crossfadeDuration))
        }

        if !tempoCompatible {
            // Flexible unhurried wash: no harsh quick cut, no metallic stretch —
            // generous enough for any groove gap, tight enough to stay musical.
            return min(config.maxCrossfadeDuration, max(config.minCrossfadeDuration, config.crossfadeDuration * 0.95))
        }

        let baseDuration = max(11.0, config.crossfadeDuration)
        let barInterval = outBar

        let fromEnergy = fromAnalysis.averageRMS
        let toEnergy = toAnalysis.averageRMS
        let energyDiff = abs(fromEnergy - toEnergy)

        // Energy slope: direction of energy at transition boundaries
        let outSlope = energySlope(fromAnalysis.energyProfile, at: .end)
        let inSlope = energySlope(toAnalysis.energyProfile, at: .start)
        let slopeMatch = 1.0 - min(1.0, abs(outSlope - inSlope) * 5.0)

        var rawDuration: Double
        if energyDiff > 0.18 {
            rawDuration = baseDuration * 0.92
        } else if slopeMatch > 0.8 && energyDiff < 0.08 {
            rawDuration = baseDuration * 1.15
        } else {
            let compat = MixEngine.scoreCompatibility(a: fromAnalysis, b: toAnalysis)
            rawDuration = compat > 0.82 ? baseDuration * 1.18 : baseDuration
        }

        // Quantize to whole bars on BOTH grids, clamped to a FLEXIBLE [6.0s, 24.0s]
        // window so Beatmatch blends stretch for long intros / outro tails / extended
        // mixes (runway) while never over-stretching or truncating a handoff.
        let bars = max(2.0, round(rawDuration / max(1.0, barInterval)))
        var bestBars = bars
        if let inBPM = toAnalysis.bpm, inBPM > 0, tempoRate > 0 {
            let inBar = 240.0 / (inBPM * tempoRate)
            var bestErr = Double.greatestFiniteMagnitude
            let lo = max(2, Int(bars) - 1)
            for n in lo...(Int(bars) + 2) {
                let candidateSec = Double(n) * barInterval
                guard candidateSec >= config.minCrossfadeDuration && candidateSec <= config.maxCrossfadeDuration else { continue }
                let inBars = candidateSec / inBar
                let err = abs(inBars - inBars.rounded())
                if err < bestErr - 0.001
                    || (abs(err - bestErr) <= 0.001 && abs(Double(n) - bars) < abs(bestBars - bars)) {
                    bestErr = err
                    bestBars = Double(n)
                }
            }
        }
        return min(config.maxCrossfadeDuration, max(config.minCrossfadeDuration, bestBars * barInterval))
    }

    /// Energy slope: positive = rising, negative = falling.
    /// Computed from the last/first 12 samples of the energy profile.
    private enum SlopeRegion { case start, end }

    private static func energySlope(_ profile: [Float], at region: SlopeRegion) -> Double {
        guard profile.count >= 6 else { return 0 }
        let count = min(12, profile.count / 4)
        let slice: [Float]
        switch region {
        case .start:
            slice = Array(profile.prefix(count))
        case .end:
            slice = Array(profile.suffix(count))
        }
        guard slice.count >= 2 else { return 0 }
        let mid = slice.count / 2
        let first = Double(slice[..<(slice.count - mid)].reduce(0, +)) / Double(max(1, slice.count - mid))
        let second = Double(slice[(slice.count - mid)...].reduce(0, +)) / Double(max(1, mid))
        return second - first
    }

    // MARK: - Natural-Intro Entry Point

    /// Determines where the incoming track enters during the blend.
    ///
    /// Apple AutoMix philosophy: **preserve the song's natural opening intro** so
    /// the incoming instrumental gently blooms underneath the outgoing outro for
    /// 10–14 seconds instead of abruptly jumping into a loud mid-intro bar.
    ///
    /// - Always trims dead leading silence (`incoming.leadingSilence`).
    /// - Only trims unusually long instrumental intros (> 20s before first vocal)
    ///   and ALWAYS preserves at least `max(crossfadeDuration + 4.0, 14.0)` seconds
    ///   of musical runway before the incoming singer starts.
    private func findConnectionPoint(
        outgoing: TrackAnalysis?,
        incoming: TrackAnalysis?,
        crossfadeDuration: Double,
        context: TransitionContext = .automatic,
        incomingFirstLyric: Double? = nil
    ) -> Double {
        _ = outgoing
        guard let incoming else { return 0 }
        let silenceFloor = min(incoming.leadingSilence, max(0, incoming.duration * 0.15))

        // On manual skip, always start from the natural opening (just trim dead silence).
        if context == .manualSkip {
            return silenceFloor
        }

        // Only consider trimming if the incoming track has a genuinely LONG intro
        // (> ~22s) so we still leave a generous 14+ second musical intro runway
        // overlapping smoothly under the outgoing outro.
        let desiredIntroRunway = max(crossfadeDuration + 4.0, 14.0)
        let trimTriggerThreshold = silenceFloor + desiredIntroRunway + 6.0

        // Prefer exact lyric onset when `.clarc` / `.lrc` is present and sensible;
        // otherwise fall back ONLY to a detected low-energy `introRegion`.
        let reliableIntroEnd: Double
        if let lyricStart = incomingFirstLyric,
           lyricStart > silenceFloor + 2.0,
           incoming.duration > 0,
           lyricStart < incoming.duration * 0.45 {
            reliableIntroEnd = lyricStart
        } else if let intro = incoming.introRegion,
                  intro.end > trimTriggerThreshold,
                  incoming.duration > 0,
                  intro.end < incoming.duration * 0.35 {
            reliableIntroEnd = intro.end
        } else {
            return silenceFloor
        }

        guard reliableIntroEnd > trimTriggerThreshold else {
            return silenceFloor
        }

        let targetEntry = max(silenceFloor, reliableIntroEnd - desiredIntroRunway)
        let snapped = Self.snapToBarBefore(targetEntry, bars: incoming.barTimestamps)
        let maxSkip = min(incoming.duration * 0.25, 28.0)
        let clamped = min(max(silenceFloor, snapped), maxSkip)
        // Only trim if we're shaving at least 3.0s of excess intro; otherwise keep intact.
        return (clamped > silenceFloor + 3.0) ? clamped : silenceFloor
    }

    /// 1.0 when the incoming level sits on the target; drops cost more than
    /// rises of the same size.
    private static func seamEnergyFit(incoming: Float, target: Float) -> Double {
        let delta = incoming - target
        let weight: Float = delta < 0 ? MixTuning.energyDropPenalty : 1.0
        return max(0.0, min(1.0, 1.0 - Double(abs(delta) * weight) * 3.0))
    }

    /// Average of the last `count` energy samples (seam window).
    private static func segmentAverage(_ profile: [Float], suffix count: Int) -> Float {
        let segment = profile.suffix(count)
        guard !segment.isEmpty else { return 0 }
        return segment.reduce(0, +) / Float(segment.count)
    }

    // MARK: - Vocal Overlap Prevention

    /// Finds the optimal point in the incoming track to connect vocals.
    /// Returns a timestamp shortly BEFORE the first vocal onset so the incoming
    /// has a brief instrumental build-up before the vocal hits — seamless
    /// vocal-to-vocal without starting abruptly.
    private func findVocalConnectionPoint(
        outgoing: TrackAnalysis?,
        incoming: TrackAnalysis?,
        crossfadeDuration: Double
    ) -> Double {
        guard let incoming = incoming else { return 0 }

        let leadInDuration = max(crossfadeDuration + 0.5, 2.0)
        let result: Double

        // Priority 1: Lead-in before first vocal onset
        // vocalOnsetTimestamps come from RMS energy detection (beats/drums
        // included).  Validate each onset against the spectral vocalActivity
        // array so rap percussion is not mistaken for voice.
        // Also skip tracks with sustained vocal presence (rap/spoken-word):
        // look for a vocal gap BEFORE the onset, not just the onset itself.
        let validatedOnset = incoming.vocalOnsetTimestamps.first { onset in
            guard onset > 0, !incoming.vocalActivity.isEmpty else { return onset > 0 }
            let idx = max(0, min(incoming.vocalActivity.count - 1,
                Int(onset / max(1, incoming.duration) * Double(incoming.vocalActivity.count))))
            guard incoming.vocalActivity[idx] > 0.5 else { return false }
            // Confirm there was a vocal gap before this onset — if vocal
            // activity has been sustained (rap), skip to avoid wrong landing.
            let lookbackSamples = max(0, idx - 3)
            for j in lookbackSamples..<idx {
                if incoming.vocalActivity[j] < 0.25 { return true }
            }
            return false
        }
        if let firstOnset = validatedOnset {
            result = max(0, firstOnset - leadInDuration)
        // Priority 2: Intro region end
        } else if let intro = incoming.introRegion {
            let introEnd = intro.end
            if introEnd > 0 { result = introEnd } else { return 0 }
        // Priority 3: First energy peak
        } else {
            let energy = incoming.energyProfile
            if !energy.isEmpty {
                let threshold = energy.max() ?? 0.5
                var found = false
                var firstEnergyTime: Double = 0
                for (i, e) in energy.enumerated() {
                    if e > threshold * 0.5 {
                        let timePerSample = incoming.duration / Double(max(1, energy.count * 2))
                        firstEnergyTime = Double(i) * timePerSample
                        found = true
                        break
                    }
                }
                if found { result = firstEnergyTime } else { return 0 }
            } else { return 0 }
        }

        // Beat-fit: snap the skip point to the nearest incoming bar line at
        // or before the raw point — never overshoot into the vocal/drop.
        // (No bars, or point before the first bar: keep the raw point.)
        let snapped = Self.snapToBarBefore(result, bars: incoming.barTimestamps)

        // Cap: never skip more than ~25s or 30% of the track — the song should
        // still sound like itself, and we must not jump over the vocals.
        let cap = min(incoming.duration * 0.3, 25.0)
        return min(snapped, cap)
    }

    /// Latest bar line at or before `time` (bars ascending). Falls back to
    /// `time` when there is no earlier bar.
    private static func snapToBarBefore(_ time: Double, bars: [Double]) -> Double {
        guard time > 0, !bars.isEmpty else { return time }
        var best = time
        for bar in bars {
            if bar <= time + 0.01 {
                best = bar
            } else {
                break
            }
        }
        return best
    }
}

//
//  AudioConfig.swift
//  Cella
//
//  Global audio configuration for the automix engine.
//

import Foundation
import AVFoundation

/// Shared tuning for energy-matched transitions.
enum MixTuning {
    /// Aim the incoming track slightly hotter than the outgoing ending (RMS).
    static let energyBuildDelta: Float = 0.02

    /// A drop costs this much more than a rise of the same size.
    static let energyDropPenalty: Float = 1.9
}

struct AudioConfig {
    /// Sample rate for audio processing (Hz).
    var sampleRate: Double = 44100

    /// Buffer size for real-time audio rendering.
    var bufferSize: AVAudioFrameCount = 4096

    /// Default crossfade duration in seconds (~4–6 bars for unhurried Apple AutoMix runway).
    var crossfadeDuration: Double = 12.0

    /// Minimum crossfade duration in seconds — tight Beatmatch handoffs never go below.
    var minCrossfadeDuration: Double = 12.0

    /// Maximum crossfade duration in seconds — long intros / outro tails / extended mixes
    /// never exceed. Beatmatch blends live inside this flexible window.
    var maxCrossfadeDuration: Double = 30.0

    /// Generous crossfade estimate for fallback arming math, clamped into the flexible window.
    var generousCrossfadeEstimate: Double {
        min(maxCrossfadeDuration, max(minCrossfadeDuration, crossfadeDuration * 2.0))
    }

    /// Order the queue so every handoff starts where the previous track ends
    /// (a slight build is ideal, hard drops are penalised).
    var energyArcOrdering: Bool = true

    /// Longer, softer crossfades (dreamy blends): generous bar-quantized runway,
    /// velvety filter curves, zero rushed cuts.
    var dreamyBlends: Bool = true

    /// Maximum allowed BPM adjustment as a percentage (0.0–1.0).
    /// The master-tempo glide splits the stretch across both decks (the incoming
    /// enters at full ratio while quiet and lands on 1.0), so ±12% stays clean on
    /// pitch-locked AVAudioUnitTimePitch; larger gaps use a natural-tempo wash.
    var maxBpmAdjustment: Double = 0.12

    /// Number of concurrent analysis operations.
    var maxConcurrentAnalysis: Int = 3

    /// Maximum pitch shift per chunk in semitones (subtle correction).
    var maxPitchShiftPerChunk: Double = 0.25

    /// Maximum total pitch shift in semitones (conservative limit).
    var maxTotalPitchShift: Double = 2.0

    /// Maximum tempo change per chunk as a ratio (0.02 = 2%).
    var maxTempoChangePerChunk: Double = 0.02

    /// Target LUFS for normalization.
    var targetLUFS: Double = -20.0

    /// Soft compression ratio above threshold.
    var compressionRatio: Float = 3.0

    /// Compression threshold (linear amplitude).
    var compressionThreshold: Float = 0.85

    /// Maximum gain boost in dB (gentle ±3 dB avoids sudden volume jumps / limiter pumping).
    var maxGainBoostDB: Float = 3.0

    /// Maximum gain reduction in dB.
    var maxGainReductionDB: Float = -6.0

    /// Enable low-pass filter on outgoing track during crossfade.
    /// Smoothly rolls off highs as the outgoing fades, keeping midrange
    /// from clashing with the incoming track.
    var eqFadeEnabled: Bool = true

    /// Low-pass filter start cutoff (Hz) — outgoing starts here at progress=0.
    var eqLowPassStartHz: Float = 20000.0

    /// Low-pass filter end cutoff (Hz) — outgoing reaches here at progress=1.
    /// 3000 = gentle warm roll-off, 500 = aggressive filter-close.
    var eqLowPassEndHz: Float = 3000.0

    /// High-pass filter start cutoff (Hz) — incoming starts here at progress=0.
    var eqHighPassStartHz: Float = 20.0

    /// High-pass filter end cutoff (Hz) — incoming reaches here at progress=1.
    /// Disabled by default (20→20 = no change).
    var eqHighPassEndHz: Float = 20.0

    // MARK: - Apple AutoMix-Style DSP & Decision Tuning (Zero-config)

    /// Minimum beat confidence (0–1) required on both tracks before engaging
    /// beat-sync time-stretching and phase-locked transitions.
    var minBeatConfidenceForSync: Float = 0.40

    /// High-pass cutoff (Hz) used for clean Bass Swap between decks.
    var bassSwapCutoffHz: Float = 180.0

    /// Center frequency (Hz) for dynamic vocal mid-range ducking.
    var vocalDuckFreqHz: Float = 1800.0

    /// Maximum attenuation (dB) applied to the background deck's mid band
    /// when the priority deck has active vocals.
    var vocalDuckMaxDB: Float = -3.5

    /// Peak wet/dry mix (0–100) for subtle airy Echo-Out halo on outgoing track.
    var echoOutMaxWetMix: Float = 28.0

    /// Minimum outgoing playback rate during the audible body of a pitch-locked
    /// Fast → Slow transition (0.90 = −10% with pitch=0, transparent & artifact-free).
    var windDownBodyMinRate: Float = 0.90

    /// Deepest outgoing playback rate allowed during the receding fade-out tail
    /// of an automatic Fast → Slow blend (0.84 = −16% under LPF + reverb wash, pitch=0).
    var windDownTailMinRate: Float = 0.84

    /// Warm low-pass cutoff target (Hz) during a pitch-locked tempo wind-down so
    /// high-frequency time-stretch partials dissolve cleanly inside the filter wash.
    var windDownLowPassEndHz: Float = 2200.0

    /// Peak wet/dry reverb mix (0–100) during a pitch-locked wind-down tail.
    var windDownMaxWetMix: Float = 34.0

    /// Maximum wait time (seconds) before starting a manual skip blend.
    var manualSkipMaxWaitSeconds: Double = 1.5

    /// Target duration range (seconds) for silky manual skip blends.
    var manualSkipMinDuration: Double = 5.5
    var manualSkipMaxDuration: Double = 7.5

    /// Final mix peak limit (linear).
    var finalPeakLimit: Float = 0.95

    /// Final mix gain range (min, max).
    var finalGainRange: (min: Float, max: Float) = (0.8, 1.2)

    /// The audio processing format used throughout the engine.
    var processingFormat: AVAudioFormat {
        AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2)
            ?? AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!
    }

    nonisolated static let standard = AudioConfig()
}

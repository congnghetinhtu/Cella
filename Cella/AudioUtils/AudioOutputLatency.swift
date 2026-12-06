//
//  AudioOutputLatency.swift
//  Cella
//
//  Measures real hardware + stream + wireless (AirPlay / HomePod /
//  Bluetooth / AirPods) output latency so Tab Cella lyrics and Tab Clarc
//  recording stay locked to the actual sound hitting the user's ears.
//
//  Why this exists on macOS:
//  `AVAudioEngine.outputNode.presentationLatency` only reports CoreAudio's
//  `kAudioDevicePropertyLatency`, which is `0.0s` on macOS AirPlay HAL while
//  the real 2.000s HomePod / AirPlay buffer lives in `kAudioStreamPropertyLatency`
//  (e.g. 88200 frames @ 44100 Hz = 2.0000s). Reading the CoreAudio device AND
//  output streams directly recovers the exact presentation delay.
//

import AVFoundation
import Foundation
#if os(macOS)
import CoreAudio
import AudioToolbox
#endif

enum AudioOutputLatency {
    struct Snapshot: Sendable {
        let deviceID: UInt32
        let deviceName: String
        let transportType: UInt32
        let sampleRate: Double
        let deviceLatencySec: Double
        let streamLatencySec: Double
        let safetyOffsetSec: Double
        let bufferSizeSec: Double
        let avPresentationSec: Double
        /// Total presentation latency (seconds) AFTER CoreAudio's `lastRenderTime.hostTime`
        /// until audio is physically audible at the speaker / HomePod / AirPods.
        let totalAudibleLatency: TimeInterval

        #if os(macOS)
        var isAirPlay: Bool { transportType == kAudioDeviceTransportTypeAirPlay }
        var isBluetooth: Bool {
            transportType == kAudioDeviceTransportTypeBluetooth
                || transportType == kAudioDeviceTransportTypeBluetoothLE
        }

        var transportLabel: String {
            switch transportType {
            case kAudioDeviceTransportTypeAirPlay: return "AirPlay"
            case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return "Bluetooth"
            case kAudioDeviceTransportTypeBuiltIn: return "Built-In"
            case kAudioDeviceTransportTypeUSB: return "USB"
            case kAudioDeviceTransportTypeHDMI: return "HDMI"
            case kAudioDeviceTransportTypeDisplayPort: return "DisplayPort"
            case kAudioDeviceTransportTypeAggregate: return "Aggregate"
            default: return String(format: "0x%08x", transportType)
            }
        }
        #else
        var isAirPlay: Bool { totalAudibleLatency >= 0.5 }
        var isBluetooth: Bool { totalAudibleLatency >= 0.08 && totalAudibleLatency < 0.5 }
        var transportLabel: String { "AVAudioSession" }
        #endif
    }

    /// Standard macOS AirPlay 2 system-audio network buffer (88200 frames @ 44.1 kHz)
    /// used if the AirPlay CoreAudio HAL hasn't finished publishing its stream latency yet.
    private static let airPlayFallbackLatency: TimeInterval = 2.00

    /// Queries the real hardware + stream latency of the active audio output
    /// device attached to `engine.outputNode` (falling back to system default output).
    static func measure(for engine: AVAudioEngine) -> Snapshot {
        #if os(macOS)
        let devID = activeOutputDeviceID(for: engine)
        let name = deviceName(for: devID)
        let transport = getUInt32(devID, kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal)
        let rawSR = getDouble(devID, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal)
        let sr = rawSR > 0 ? rawSR : 48000.0

        let devLatFrames = getUInt32(devID, kAudioDevicePropertyLatency, kAudioObjectPropertyScopeOutput)
        let safetyFrames = getUInt32(devID, kAudioDevicePropertySafetyOffset, kAudioObjectPropertyScopeOutput)
        let bufFrames = getUInt32(devID, kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeOutput)
        let streamLatFrames = maxOutputStreamLatencyFrames(for: devID)

        let devLatSec = Double(devLatFrames) / sr
        let streamLatSec = Double(streamLatFrames) / sr
        let safetySec = Double(safetyFrames) / sr
        let bufSec = Double(bufFrames) / sr
        let avPres = max(0, engine.outputNode.presentationLatency)

        // In CoreAudio HAL, `lastRenderTime.hostTime` is `outOutputTime` (the time
        // sample 0 reaches the output driver/hardware boundary, already accounting for
        // I/O double-buffering). Device + stream latency occur downstream of `outOutputTime`.
        let coreAudioDownstream = devLatSec + streamLatSec
        var total = max(coreAudioDownstream, avPres)

        // AirPlay (HomePod / HomePod Mini / Apple TV): macOS AirPlay HAL normally
        // publishes ~2.000s in `kAudioStreamPropertyLatency` (88200 frames @ 44.1 kHz).
        // Trust CoreAudio when it reports >= 0.30s; fall back to 2.00s during transient
        // driver handshakes where stream latency briefly reports 0.
        if transport == kAudioDeviceTransportTypeAirPlay {
            let airPlayReported = devLatSec + streamLatSec + safetySec
            if airPlayReported >= 0.30 {
                total = max(total, airPlayReported)
            } else {
                total = max(total, airPlayFallbackLatency)
            }
        } else if transport == kAudioDeviceTransportTypeBluetooth
                    || transport == kAudioDeviceTransportTypeBluetoothLE {
            // Bluetooth AAC (AirPods, etc.) typically buffers 140–220ms.
            let btReported = devLatSec + streamLatSec
            total = max(total, btReported >= 0.08 ? btReported : 0.15)
        }

        return Snapshot(
            deviceID: devID,
            deviceName: name,
            transportType: transport,
            sampleRate: sr,
            deviceLatencySec: devLatSec,
            streamLatencySec: streamLatSec,
            safetyOffsetSec: safetySec,
            bufferSizeSec: bufSec,
            avPresentationSec: avPres,
            totalAudibleLatency: total
        )
        #else
        let session = AVAudioSession.sharedInstance()
        let outLat = max(0, session.outputLatency)
        let ioBuf = max(0, session.ioBufferDuration)
        let avPres = max(0, engine.outputNode.presentationLatency)
        let total = max(outLat, avPres)
        let routeName = session.currentRoute.outputs.first?.portName ?? "Output"
        return Snapshot(
            deviceID: 0,
            deviceName: routeName,
            transportType: 0,
            sampleRate: session.sampleRate > 0 ? session.sampleRate : 48000,
            deviceLatencySec: outLat,
            streamLatencySec: 0,
            safetyOffsetSec: 0,
            bufferSizeSec: ioBuf,
            avPresentationSec: avPres,
            totalAudibleLatency: total
        )
        #endif
    }

    static func logString(for snap: Snapshot) -> String {
        "[OutputLatency] \(snap.deviceName) (\(snap.transportLabel)) @ \(Int(snap.sampleRate))Hz — dev=\(String(format: "%.3f", snap.deviceLatencySec))s, stream=\(String(format: "%.3f", snap.streamLatencySec))s, safety=\(String(format: "%.3f", snap.safetyOffsetSec))s, avPres=\(String(format: "%.3f", snap.avPresentationSec))s => total=\(String(format: "%.3f", snap.totalAudibleLatency))s"
    }

    // MARK: - Default Output Device Observer

    /// Observes macOS default audio output changes (e.g. switching to/from
    /// HomePod Mini in Control Center) and calls `onChange` on the main queue.
    final class DefaultOutputObserver {
        #if os(macOS)
        private var block: AudioObjectPropertyListenerBlock?
        private var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        init(onChange: @escaping () -> Void) {
            let listener: AudioObjectPropertyListenerBlock = { _, _ in
                onChange()
            }
            self.block = listener
            AudioObjectAddPropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                DispatchQueue.main,
                listener
            )
        }

        func invalidate() {
            guard let listener = block else { return }
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                DispatchQueue.main,
                listener
            )
            block = nil
        }

        deinit {
            invalidate()
        }
        #else
        init(onChange: @escaping () -> Void) {
            _ = onChange
        }
        func invalidate() {}
        #endif
    }

    // MARK: - CoreAudio Property Helpers (macOS)

    #if os(macOS)
    private static func activeOutputDeviceID(for engine: AVAudioEngine) -> AudioDeviceID {
        // When the engine is running, query the exact HAL device currently bound
        // to its output AudioUnit. When stopped/idle, prefer the live system default
        // output device so switching to HomePod Mini before playback is picked up immediately.
        if engine.isRunning, let au = engine.outputNode.audioUnit {
            var devID = AudioDeviceID(0)
            var size = UInt32(MemoryLayout<AudioDeviceID>.size)
            let status = AudioUnitGetProperty(
                au,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &devID,
                &size
            )
            if status == noErr, devID != 0 {
                return devID
            }
        }
        var defaultDev = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &defaultDev)
        return defaultDev
    }

    private static func deviceName(for devID: AudioDeviceID) -> String {
        guard devID != 0 else { return "Unknown" }
        var nameRef: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(devID, &addr, 0, nil, &size, &nameRef)
        guard status == noErr, let cf = nameRef?.takeRetainedValue() else { return "Device \(devID)" }
        return cf as String
    }

    private static func maxOutputStreamLatencyFrames(for devID: AudioDeviceID) -> UInt32 {
        guard devID != 0 else { return 0 }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(devID, &addr, 0, nil, &size) == noErr, size > 0 else {
            return 0
        }
        let count = Int(size) / MemoryLayout<AudioStreamID>.size
        var streams = [AudioStreamID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(devID, &addr, 0, nil, &size, &streams) == noErr else {
            return 0
        }
        var maxLat: UInt32 = 0
        for streamID in streams {
            let lat = getUInt32(streamID, kAudioStreamPropertyLatency, kAudioObjectPropertyScopeGlobal)
            if lat > maxLat { maxLat = lat }
        }
        return maxLat
    }

    private static func getUInt32(_ obj: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope) -> UInt32 {
        guard obj != 0 else { return 0 }
        var val: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(obj, &addr) else { return 0 }
        let status = AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &val)
        return status == noErr ? val : 0
    }

    private static func getDouble(_ obj: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope) -> Double {
        guard obj != 0 else { return 0 }
        var val: Double = 0
        var size = UInt32(MemoryLayout<Double>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(obj, &addr) else { return 0 }
        let status = AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &val)
        return status == noErr ? val : 0
    }
    #endif
}

import Foundation
#if os(macOS)
import CoreAudio
#else
import AVFoundation
#endif

/// The default output device's latency: how long a sample takes from the player to the speaker.
/// Bluetooth headphones report ~170 ms, built-in speakers a few ms. Repeat mode stops that much
/// before a boundary, so the next sentence's first sound, already sent, is not heard.
enum AudioOutput {
    /// Seconds, clamped to 0...0.4 (a device reporting nonsense must not cut sentences short).
    /// Read each time: the device can change (headphones connect) while the app runs.
    static func latency() -> Double {
        if let s = ProcessInfo.processInfo.environment["CUTREPEATER_STOP_LEAD"], let v = Double(s) { return v }  // dev
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        return min(max(session.outputLatency + session.ioBufferDuration, 0), 0.4)
        #else
        guard let device = uint32(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice,
                                  kAudioObjectPropertyScopeGlobal) else { return 0 }
        let out = kAudioDevicePropertyScopeOutput
        guard let rate = float64(device, kAudioDevicePropertyNominalSampleRate, out), rate > 0 else { return 0 }
        var frames = (uint32(device, kAudioDevicePropertyLatency, out) ?? 0)
            + (uint32(device, kAudioDevicePropertySafetyOffset, out) ?? 0)
            + (uint32(device, kAudioDevicePropertyBufferFrameSize, out) ?? 0)
        if let stream = firstOutputStream(device) {
            frames += uint32(stream, kAudioStreamPropertyLatency, kAudioObjectPropertyScopeGlobal) ?? 0
        }
        return min(max(Double(frames) / rate, 0), 0.4)
        #endif
    }

    #if os(macOS)

    private static func address(_ selector: AudioObjectPropertySelector,
                                _ scope: AudioObjectPropertyScope) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func uint32(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                               _ scope: AudioObjectPropertyScope) -> UInt32? {
        var addr = address(selector, scope)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func float64(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                _ scope: AudioObjectPropertyScope) -> Float64? {
        var addr = address(selector, scope)
        var value: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        return AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func firstOutputStream(_ device: AudioObjectID) -> AudioStreamID? {
        var addr = address(kAudioDevicePropertyStreams, kAudioDevicePropertyScopeOutput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &addr, 0, nil, &size) == noErr, size > 0 else { return nil }
        var streams = [AudioStreamID](repeating: 0, count: Int(size) / MemoryLayout<AudioStreamID>.size)
        guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &streams) == noErr else { return nil }
        return streams.first
    }
    #endif
}

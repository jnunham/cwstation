import AudioToolbox
import AVFoundation
import CoreAudio
import CWCore

struct AudioDevice: Identifiable, Hashable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    var isLikelyRadio: Bool { name.localizedCaseInsensitiveContains("USB Audio CODEC") || name.localizedCaseInsensitiveContains("FTDX") }
}

/// Captures receive audio from the radio's USB codec, takes the first channel, and resamples to
/// 8 kHz mono Float32 for the decoder and waterfall.
final class AudioInput {
    static let outputRate: Double = 8000
    /// Called on the audio thread with 8 kHz samples.
    var onSamples: (([Float]) -> Void)?

    private var engine: AVAudioEngine?
    private var converter: AVAudioConverter?
    private let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: AudioInput.outputRate, channels: 1, interleaved: false)!

    static func requestPermission(_ done: @escaping (Bool) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: done(true)
        case .notDetermined: AVCaptureDevice.requestAccess(for: .audio) { ok in DispatchQueue.main.async { done(ok) } }
        default: done(false)
        }
    }

    func start(deviceUID: String?) throws {
        stop()
        let engine = AVAudioEngine()
        let input = engine.inputNode
        if let uid = deviceUID, let dev = Self.inputDevices().first(where: { $0.uid == uid }) {
            var id = dev.id
            guard let unit = input.audioUnit else { throw NSError(domain: "CWStation", code: 1, userInfo: [NSLocalizedDescriptionKey: "No audio unit for input"]) }
            let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                              &id, UInt32(MemoryLayout<AudioDeviceID>.size))
            if status != noErr {
                throw NSError(domain: "CWStation", code: Int(status),
                              userInfo: [NSLocalizedDescriptionKey: "Could not select audio device \(dev.name) (error \(status))"])
            }
            diag(.info, "audio", "Input device: \(dev.name)")
        }
        let hwFormat = input.inputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            throw NSError(domain: "CWStation", code: 2, userInfo: [NSLocalizedDescriptionKey: "The selected audio device has no input channels."])
        }
        guard let monoIn = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: hwFormat.sampleRate, channels: 1, interleaved: false),
              let conv = AVAudioConverter(from: monoIn, to: outFormat) else {
            throw NSError(domain: "CWStation", code: 3, userInfo: [NSLocalizedDescriptionKey: "Unsupported audio format \(hwFormat)"])
        }
        converter = conv
        input.installTap(onBus: 0, bufferSize: 2048, format: hwFormat) { [weak self] buffer, _ in
            self?.handle(buffer, monoFormat: monoIn)
        }
        engine.prepare()
        try engine.start()
        self.engine = engine
        diag(.info, "audio", "Capturing at \(Int(hwFormat.sampleRate)) Hz, \(hwFormat.channelCount) ch → 8000 Hz mono")
    }

    func stop() {
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        converter = nil
    }

    private func handle(_ buffer: AVAudioPCMBuffer, monoFormat: AVAudioFormat) {
        guard let conv = converter, let src = buffer.floatChannelData, buffer.frameLength > 0,
              let mono = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: buffer.frameLength) else { return }
        mono.frameLength = buffer.frameLength
        mono.floatChannelData![0].update(from: src[0], count: Int(buffer.frameLength))   // channel 1 = main receiver
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * outFormat.sampleRate / monoFormat.sampleRate) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity) else { return }
        var supplied = false
        var error: NSError?
        conv.convert(to: out, error: &error) { _, status in
            if supplied { status.pointee = .noDataNow; return nil }
            supplied = true
            status.pointee = .haveData
            return mono
        }
        guard error == nil, out.frameLength > 0, let data = out.floatChannelData else { return }
        onSamples?(Array(UnsafeBufferPointer(start: data[0], count: Int(out.frameLength))))
    }

    // MARK: Device list

    static func inputDevices() -> [AudioDevice] {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap { id in
            guard inputChannelCount(id) > 0,
                  let name = stringProperty(id, kAudioObjectPropertyName),
                  let uid = stringProperty(id, kAudioDevicePropertyDeviceUID) else { return nil }
            return AudioDevice(id: id, uid: uid, name: name)
        }
    }

    private static func inputChannelCount(_ id: AudioDeviceID) -> Int {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                              mScope: kAudioDevicePropertyScopeInput,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func stringProperty(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &value) { ptr in
            AudioObjectGetPropertyData(id, &addr, 0, nil, &size, ptr)
        }
        guard status == noErr, let v = value else { return nil }
        return v.takeRetainedValue() as String
    }
}

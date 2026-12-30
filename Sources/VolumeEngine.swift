import CoreAudio
import Foundation

/// Software volume for an output device that has no hardware volume control.
///
/// A Core Audio process tap captures everything other apps send to the device and
/// mutes the original. A private aggregate device (the real device + the tap) runs an
/// IOProc that copies the tapped audio back out to the device with gain applied.
final class VolumeEngine: @unchecked Sendable {
    /// Shared with the real-time IO thread: [targetGain, currentGain].
    /// Aligned Float reads/writes are atomic on Apple silicon, so no lock is needed.
    private let gain = UnsafeMutablePointer<Float>.allocate(capacity: 2)
    /// Peak level per input buffer of the last IO cycle, for diagnostics only.
    let inputPeaks = UnsafeMutablePointer<Float>.allocate(capacity: 8)
    let inputPeakCount = UnsafeMutablePointer<Int>.allocate(capacity: 1)
    /// Counts IO cycles. While the engine runs it rises about 100 times a second, with or
    /// without sound playing, so a value that stops rising means audio has stopped flowing.
    let ticks = UnsafeMutablePointer<UInt64>.allocate(capacity: 1)

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var controllerTapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private(set) var runningDeviceUID: String?
    private(set) var runningControllerUID: String?

    init() {
        gain[0] = 1; gain[1] = 1
        inputPeakCount.pointee = 0
        ticks.pointee = 0
    }

    deinit {
        stop()
        gain.deallocate(); inputPeaks.deallocate(); inputPeakCount.deallocate(); ticks.deallocate()
    }

    /// Volume level, 0...1. The IO callback applies a cubic taper to it.
    var level: Float {
        get { gain[0] }
        set { gain[0] = max(0, min(1, newValue)) }
    }

    /// With a `controllerUID`, the main mix (channels 1-2) sent to that DJ controller also plays
    /// on the device. The controller's own outputs, headphones included, are left as they are.
    func start(deviceUID: String, controllerUID: String? = nil) throws {
        stop()
        do {
            tapID = try createTap(deviceUID: deviceUID, mute: .muted)
            if let controllerUID { controllerTapID = try createTap(deviceUID: controllerUID, mute: .unmuted) }
            try createAggregate(deviceUID: deviceUID)
            try startIO()
            runningDeviceUID = deviceUID
            runningControllerUID = controllerUID
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        if let ioProcID {
            AudioDeviceStop(aggregateID, ioProcID)
            AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
            self.ioProcID = nil
        }
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
        if controllerTapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(controllerTapID)
            controllerTapID = AudioObjectID(kAudioObjectUnknown)
        }
        runningDeviceUID = nil
        runningControllerUID = nil
    }

    // MARK: - Setup

    private func createTap(deviceUID: String, mute: CATapMuteBehavior) throws -> AudioObjectID {
        // Our own output must be excluded from the tap, or it would feed back into itself.
        let me = processObject(for: getpid())
        guard me != kAudioObjectUnknown else {
            throw AudioError("Couldn't find this app's Core Audio process object")
        }
        // Only take audio that's headed to this device; other outputs are left alone. It has to
        // be this initializer: a global tap with deviceUID set afterwards still takes (and
        // mutes) sound going to every other device, such as a DJ controller's headphones
        // (measured on macOS 27.2.1).
        let description = CATapDescription(excludingProcesses: [me], deviceUID: deviceUID, stream: 0)
        description.name = "SoloVolume tap"
        description.uuid = UUID()
        description.isPrivate = true
        description.muteBehavior = mute
        var id = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateProcessTap(description, &id), "Couldn't create the audio tap")
        return id
    }

    private func createAggregate(deviceUID: String) throws {
        let taps: [[String: Any]] = try tapIDs.map { id in
            guard let uid = readString(id, kAudioTapPropertyUID) else {
                throw AudioError("Couldn't read the tap's UID")
            }
            return [kAudioSubTapUIDKey: uid, kAudioSubTapDriftCompensationKey: true]
        }
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "SoloVolume",
            kAudioAggregateDeviceUIDKey: "com.jacobhokanson.SoloVolume.aggregate.\(UUID().uuidString)",
            kAudioAggregateDeviceMainSubDeviceKey: deviceUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: deviceUID]],
            kAudioAggregateDeviceTapListKey: taps,
        ]
        try check(AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggregateID),
                  "Couldn't create the aggregate device")
    }

    /// In the order their streams appear, after the device's own inputs.
    private var tapIDs: [AudioObjectID] {
        [tapID, controllerTapID].filter { $0 != kAudioObjectUnknown }
    }

    private func startIO() throws {
        let tapCount = tapIDs.count
        let gain = self.gain
        let peaks = inputPeaks
        let peakCount = inputPeakCount
        let ticks = self.ticks

        try check(AudioDeviceCreateIOProcIDWithBlock(&ioProcID, aggregateID, nil) { _, inInput, _, outOutput, _ in
            ticks.pointee &+= 1
            let inputs = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInput))
            let outputs = UnsafeMutableAudioBufferListPointer(outOutput)

            for out in outputs {
                if let data = out.mData { memset(data, 0, Int(out.mDataByteSize)) }
            }

            peakCount.pointee = min(inputs.count, 8)
            for i in 0..<peakCount.pointee {
                var peak: Float = 0
                if let data = inputs[i].mData?.assumingMemoryBound(to: Float.self) {
                    for s in 0..<Int(inputs[i].mDataByteSize) / 4 { peak = max(peak, abs(data[s])) }
                }
                peaks[i] = peak
            }

            guard inputs.count >= tapCount, let out = outputs.first,
                  let dst = out.mData?.assumingMemoryBound(to: Float.self) else { return }
            let outChannels = max(1, Int(out.mNumberChannels))
            let outFrames = Int(out.mDataByteSize) / (4 * outChannels)
            guard outFrames > 0 else { return }

            // Ramp across the buffer so slider moves don't click.
            let start = gain[1], end = gain[0]
            let step = (end - start) / Float(outFrames)

            // The taps are the last input streams in the aggregate (after the device's own inputs).
            for t in 0..<tapCount {
                let tap = inputs[inputs.count - tapCount + t]
                guard let src = tap.mData?.assumingMemoryBound(to: Float.self) else { continue }
                let inChannels = max(1, Int(tap.mNumberChannels))
                // Of a controller, only the main mix: channels 3-4 are its headphones.
                let used = t == 0 ? inChannels : min(2, inChannels)
                let frames = min(outFrames, Int(tap.mDataByteSize) / (4 * inChannels))
                var g = start
                for f in 0..<frames {
                    g += step
                    let g2 = g * g * g   // perceptual (roughly logarithmic) taper
                    for c in 0..<outChannels {
                        dst[f * outChannels + c] += src[f * inChannels + min(c, used - 1)] * g2
                    }
                }
            }
            gain[1] = end
        }, "Couldn't create the IO callback")

        disableDeviceInputs()
        try check(AudioDeviceStart(aggregateID, ioProcID), "Couldn't start audio")
    }

    /// Diagnostics only: stop IO behind the engine's back, the way a failed restart inside
    /// Core Audio does, so the watchdog can be tested.
    func simulateStall() {
        if let ioProcID { AudioDeviceStop(aggregateID, ioProcID) }
    }

    /// Turn off every input stream except the taps (the last ones), so the interface's
    /// microphone inputs are never opened and the mic indicator stays off.
    private func disableDeviceInputs() {
        guard let ioProcID else { return }
        var addr = address(kAudioDevicePropertyIOProcStreamUsage, kAudioObjectPropertyScopeInput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(aggregateID, &addr, 0, nil, &size) == noErr else { return }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 8)
        defer { raw.deallocate() }
        let usage = raw.assumingMemoryBound(to: AudioHardwareIOProcStreamUsage.self)
        usage.pointee.mIOProc = unsafeBitCast(ioProcID, to: UnsafeMutableRawPointer.self)
        guard AudioObjectGetPropertyData(aggregateID, &addr, 0, nil, &size, raw) == noErr else { return }

        let count = Int(usage.pointee.mNumberStreams)
        let flagsOffset = MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mStreamIsOn)!
        let flags = (raw + flagsOffset).assumingMemoryBound(to: UInt32.self)
        for i in 0..<max(0, count - tapIDs.count) { flags[i] = 0 }
        AudioObjectSetPropertyData(aggregateID, &addr, 0, nil, size, raw)
    }
}

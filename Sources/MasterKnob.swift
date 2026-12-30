import CoreMIDI
import Foundation

/// Follows the MASTER LEVEL knob of an AlphaTheta DDJ-GRV6. In hardware the knob only sets the
/// controller's own rear outputs, but it also sends its position over USB MIDI (seen on a real
/// unit: control change 8 on channel 7, 0 to 127). Every other message is ignored.
final class MasterKnob {
    static let deviceName = "DDJ-GRV6"

    /// Both are called on the main thread.
    var onMove: ((_ from: Double, _ to: Double) -> Void)?
    var onConnectionChange: ((Bool) -> Void)?

    private var client = MIDIClientRef()
    private var port = MIDIPortRef()
    private var sources: Set<MIDIEndpointRef> = []
    /// Nil until the knob first moves: the controller doesn't report its position on its own.
    private var position: Double?

    func start() {
        guard client == 0 else { return }
        let clientStatus = MIDIClientCreateWithBlock("SoloVolume" as CFString, &client) { [weak self] message in
            guard message.pointee.messageID == .msgSetupChanged else { return }
            DispatchQueue.main.async { self?.refresh() }
        }
        guard clientStatus == noErr else {
            NSLog("SoloVolume: MIDI isn't available (\(clientStatus))")
            return
        }
        let portStatus = MIDIInputPortCreateWithProtocol(client, "Master knob" as CFString, ._1_0, &port) { [weak self] list, _ in
            let values = Self.knobValues(in: list)
            guard !values.isEmpty else { return }
            DispatchQueue.main.async { values.forEach { self?.moved(to: $0) } }
        }
        guard portStatus == noErr else {
            NSLog("SoloVolume: can't listen for MIDI (\(portStatus))")
            return
        }
        refresh()
    }

    /// The new volume after the knob moves. The knob and the volume can disagree (the volume
    /// keys and the slider don't turn the knob), so the volume moves in proportion to the
    /// travel left in that direction: it never jumps, and both reach 0 and 1 together.
    static func volume(_ volume: Double, from old: Double, to new: Double) -> Double {
        let result: Double
        if new > old {
            result = volume + (new - old) * (1 - volume) / (1 - old)
        } else if new < old {
            result = volume * new / old
        } else {
            result = volume
        }
        return min(1, max(0, result))
    }

    private func moved(to new: Double) {
        defer { position = new }
        guard let old = position, old != new else { return }
        onMove?(old, new)
    }

    /// Connect to the controller when it's plugged in, and notice when it's gone.
    private func refresh() {
        let found = Set((0..<MIDIGetNumberOfSources()).map(MIDIGetSource).filter {
            Self.name(of: $0).hasPrefix(Self.deviceName)
        })
        guard found != sources else { return }
        let wasConnected = !sources.isEmpty
        for source in sources.subtracting(found) { MIDIPortDisconnectSource(port, source) }
        for source in found.subtracting(sources) { MIDIPortConnectSource(port, source, nil) }
        sources = found
        position = nil
        if wasConnected != !found.isEmpty { onConnectionChange?(!found.isEmpty) }
    }

    private static func name(of source: MIDIEndpointRef) -> String {
        var name: Unmanaged<CFString>?
        guard MIDIObjectGetStringProperty(source, kMIDIPropertyDisplayName, &name) == noErr else { return "" }
        return name?.takeRetainedValue() as String? ?? ""
    }

    private static func knobValues(in list: UnsafePointer<MIDIEventList>) -> [Double] {
        var values: [Double] = []
        for packet in list.unsafeSequence() {
            let words = packet.words()
            var i = words.startIndex
            while i < words.endIndex {
                let word = words[i]
                // Type 2 = MIDI 1.0 channel message; then status B6 (control change, channel 7), control 8.
                if word >> 28 == 2, word >> 8 & 0xFFFF == 0xB608 {
                    values.append(Double(word & 0x7F) / 127)
                }
                // Of the message types MIDI 1.0 uses, only SysEx (type 3) is two words long.
                i += word >> 28 == 3 ? 2 : 1
            }
        }
        return values
    }
}

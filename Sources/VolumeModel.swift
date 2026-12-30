import AppKit
import CoreAudio
import ServiceManagement

@MainActor
final class VolumeModel: ObservableObject {
    @Published var volume: Double {
        didSet { UserDefaults.standard.set(volume, forKey: "volume"); applyLevel() }
    }
    @Published var muted: Bool {
        didSet { UserDefaults.standard.set(muted, forKey: "muted"); applyLevel() }
    }
    @Published var selectedUID: String? {
        didSet { UserDefaults.standard.set(selectedUID, forKey: "deviceUID"); reconcile() }
    }
    @Published private(set) var devices: [OutputDevice] = []
    @Published private(set) var status = "Starting…"
    @Published var launchAtLogin = SMAppService.mainApp.status == .enabled {
        didSet {
            do {
                if launchAtLogin { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                status = "Login item: \(error.localizedDescription)"
            }
        }
    }

    @Published var volumeKeysEnabled: Bool {
        didSet { UserDefaults.standard.set(volumeKeysEnabled, forKey: "volumeKeys"); updateVolumeKeys(prompt: true) }
    }
    @Published private(set) var volumeKeysNeedPermission = false

    /// Play a DJ controller's main mix on the chosen device and follow its master knob. Off
    /// until chosen: it's for speakers that aren't plugged into the controller itself.
    @Published var controllerEnabled: Bool {
        didSet { UserDefaults.standard.set(controllerEnabled, forKey: "djController"); reconcile() }
    }
    /// The connected controller, unless it's the chosen device (then it needs no help).
    var controllerUID: String? {
        devices.first { $0.name.hasPrefix(MasterKnob.deviceName) && $0.id != selectedUID }?.id
    }

    let engine = VolumeEngine()
    private let knob = MasterKnob()
    private let keys = VolumeKeyInterceptor()
    private let hud = VolumeHUD()
    private var permissionTimer: Timer?
    private var diagnosticsTimer: Timer?
    private var watchdogTimer: Timer?
    private var lastTicks: UInt64 = 0
    private var stalledChecks = 0
    private var retryDelay: TimeInterval = 2
    /// Diagnostics only: how many of the next starts to refuse (SOLOVOLUME_TEST_FAIL_STARTS).
    private var testFailStarts = 0
    private var nextRetry = Date.distantPast

    init() {
        let defaults = UserDefaults.standard
        volume = defaults.object(forKey: "volume") as? Double ?? 0.5
        muted = defaults.bool(forKey: "muted")
        selectedUID = defaults.string(forKey: "deviceUID")
        volumeKeysEnabled = defaults.object(forKey: "volumeKeys") as? Bool ?? true
        controllerEnabled = defaults.bool(forKey: "djController")

        refreshDevices()
        if selectedUID == nil {
            selectedUID = devices.first { $0.name.localizedCaseInsensitiveContains("Scarlett") }?.id
        }
        applyLevel()
        reconcile()
        watchdogTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkEngine() }
        }

        var addr = address(kAudioHardwarePropertyDevices)
        AudioObjectAddPropertyListenerBlock(systemObject, &addr, .main) { [weak self] _, _ in
            MainActor.assumeIsolated {
                self?.refreshDevices()
                self?.reconcile()
            }
        }

        keys.shouldHandle = { [weak self] in
            // Only take over the keys while sound is actually going to our device.
            MainActor.assumeIsolated {
                guard let uid = self?.engine.runningDeviceUID else { return false }
                return defaultOutputDeviceUID() == uid
            }
        }
        keys.onKey = { [weak self] key, fine in
            MainActor.assumeIsolated { self?.handleKey(key, fine: fine) }
        }
        // Show the system Accessibility prompt only on first launch; after that the menu's
        // "Open Settings" button covers it, so relaunches don't nag.
        updateVolumeKeys(prompt: !defaults.bool(forKey: "promptedAccessibility"))
        defaults.set(true, forKey: "promptedAccessibility")

        knob.onMove = { [weak self] old, new in
            MainActor.assumeIsolated { self?.handleKnob(from: old, to: new) }
        }
        knob.start()

        if ProcessInfo.processInfo.environment["SOLOVOLUME_DIAG"] != nil { startDiagnostics() }
    }

    private func handleKey(_ key: VolumeKey, fine: Bool) {
        let step = fine ? 1.0 / 64 : 1.0 / 16
        switch key {
        case .up:
            muted = false
            volume = min(1, ((volume + step) / step).rounded() * step)
        case .down:
            volume = max(0, ((volume - step) / step).rounded() * step)
        case .mute:
            muted.toggle()
        }
        hud.show(level: volume, muted: muted, iconName: iconName)
    }

    private func handleKnob(from old: Double, to new: Double) {
        guard engine.runningControllerUID != nil else { return }
        volume = MasterKnob.volume(volume, from: old, to: new)
        hud.show(level: volume, muted: muted, iconName: iconName)
    }

    /// Start or stop the key tap. Without Accessibility permission, keep checking until it's granted.
    private func updateVolumeKeys(prompt: Bool) {
        permissionTimer?.invalidate()
        permissionTimer = nil
        guard volumeKeysEnabled else {
            keys.stop()
            volumeKeysNeedPermission = false
            return
        }
        if VolumeKeyInterceptor.hasPermission(prompt: prompt) && keys.start() {
            volumeKeysNeedPermission = false
            return
        }
        volumeKeysNeedPermission = true
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard VolumeKeyInterceptor.hasPermission(prompt: false) else { return }
                self?.updateVolumeKeys(prompt: false)
            }
        }
    }

    func openAccessibilitySettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    var iconName: String {
        if muted || volume == 0 { return "speaker.slash.fill" }
        if volume < 0.34 { return "speaker.wave.1.fill" }
        if volume < 0.67 { return "speaker.wave.2.fill" }
        return "speaker.wave.3.fill"
    }

    var selectedName: String {
        devices.first { $0.id == selectedUID }?.name ?? "No device"
    }

    func quit() {
        engine.stop()
        exit(0)
    }

    private func applyLevel() {
        engine.level = muted ? 0 : Float(volume)
    }

    private func refreshDevices() {
        devices = outputDevices()
    }

    /// Make the engine match the selected device: start, restart, or stop as needed.
    private func reconcile() {
        guard let uid = selectedUID, devices.contains(where: { $0.id == uid }) else {
            engine.stop()
            status = selectedUID == nil ? "Choose an output device" : "\(selectedName) is disconnected"
            return
        }
        let controller = controllerEnabled ? controllerUID : nil
        guard engine.runningDeviceUID != uid || engine.runningControllerUID != controller else { return }
        do {
            if testFailStarts > 0 {
                testFailStarts -= 1
                throw NSError(domain: "SoloVolume", code: 1, userInfo: [NSLocalizedDescriptionKey: "Test: start refused"])
            }
            try engine.start(deviceUID: uid, controllerUID: controller)
            status = "Controlling \(selectedName)"
            retryDelay = 2
        } catch {
            // The watchdog tries again, waiting longer each time (2 s up to 30 s).
            status = "\(error.localizedDescription). Trying again…"
            nextRetry = Date().addingTimeInterval(retryDelay)
            retryDelay = min(30, retryDelay * 2)
        }
    }

    /// Every 2 seconds: because SoloVolume mutes the other apps and replays their sound, the
    /// Mac is silent whenever the engine is down. Core Audio can stop it without telling us
    /// (for example when a microphone starts and its own restart of our IO fails), and a
    /// start can fail outright. Either way, bring it back.
    private func checkEngine() {
        guard let uid = selectedUID, devices.contains(where: { $0.id == uid }) else {
            stalledChecks = 0
            return
        }
        if engine.runningDeviceUID == uid {
            let now = engine.ticks.pointee
            if now != lastTicks {
                lastTicks = now
                stalledChecks = 0
                return
            }
            // Two checks in a row, so a slow wake from sleep doesn't cause a restart.
            stalledChecks += 1
            guard stalledChecks >= 2 else { return }
            NSLog("SoloVolume: audio stopped flowing; restarting the engine")
            engine.stop()
            nextRetry = .distantPast
        }
        stalledChecks = 0
        guard Date() >= nextRetry else { return }
        reconcile()
    }

    private func startDiagnostics() {
        if ProcessInfo.processInfo.environment["SOLOVOLUME_TEST_STALL"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
                FileHandle.standardError.write("TEST: stalling the engine\n".data(using: .utf8)!)
                // Optionally refuse the next few starts too, to exercise the retry with back-off.
                self?.testFailStarts = Int(ProcessInfo.processInfo.environment["SOLOVOLUME_TEST_FAIL_STARTS"] ?? "") ?? 0
                self?.engine.simulateStall()
            }
        }
        diagnosticsTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let peaks = (0..<self.engine.inputPeakCount.pointee).map { String(format: "%.4f", self.engine.inputPeaks[$0]) }
                let line = "ticks=\(self.engine.ticks.pointee) status=\(self.status) input peaks: \(peaks) level: \(self.engine.level) | keys: trusted=\(AXIsProcessTrusted()) "
                    + "tap=\(self.keys.isRunning) engineUID=\(self.engine.runningDeviceUID ?? "nil") "
                    + "defaultUID=\(defaultOutputDeviceUID() ?? "nil")\n"
                FileHandle.standardError.write(line.data(using: .utf8)!)
            }
        }
    }
}

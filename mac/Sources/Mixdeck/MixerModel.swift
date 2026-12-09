import AppKit
import AudioIO
import AVFoundation
import CMixEngine
import CoreAudio
import Foundation
import ServiceManagement

/// Owns the engine and the settings; the single control thread is the main thread.
@MainActor
final class MixerModel: ObservableObject {
    enum StripStatus: Equatable { case empty, ok, missing, error(String) }

    struct Meter: Equatable { var l: Float = 0; var r: Float = 0 }

    @Published var settings: AppSettings
    @Published private(set) var status: [UUID: StripStatus] = [:]
    @Published private(set) var stripMeters: [Meter] = Array(repeating: Meter(), count: Int(MIXER_MAX_STRIPS))
    @Published private(set) var busMeters: [Meter] = Array(repeating: Meter(), count: 6)
    @Published private(set) var stripFx: [FxMeters] = Array(repeating: FxMeters(), count: Int(MIXER_MAX_STRIPS))
    @Published private(set) var busFx: [FxMeters] = Array(repeating: FxMeters(), count: 6)
    @Published private(set) var stripUnderruns: [UInt64] = Array(repeating: 0, count: Int(MIXER_MAX_STRIPS))
    /// Auto level per strip: gain in 0.1 dB steps, and whether it is holding (gated).
    @Published private(set) var stripAuto: [AutoReading] = Array(repeating: AutoReading(), count: Int(MIXER_MAX_STRIPS))
    @Published private(set) var busStatus: [String?] = [nil, nil, nil]
    /// Engine state only (driver missing, engine not running); other problems are `notices`.
    @Published var engineError: String?
    /// Whether the driver bundled in the app is installed (DriverInstaller); drives the install banner.
    @Published private(set) var driverState: DriverInstaller.State = .current
    @Published private(set) var driverInstalling = false
    @Published var notices: [Notice] = []
    @Published private(set) var load: Double = 0
    @Published private(set) var inputs: [AudioDevice] = []
    @Published private(set) var outputs: [AudioDevice] = []
    @Published private(set) var apps: [(bundleID: String, name: String)] = []

    struct PlayerInfo: Equatable { var playing = false; var position: Double = 0; var duration: Double = 0 }
    enum RecorderState: Equatable { case idle, armed, recording, paused, saving }

    // Phase 4 state (spec/features/control-and-recording.md); logic in MixerModel+Control.swift.
    @Published var playerInfo: [UUID: PlayerInfo] = [:]
    @Published var recorderState = RecorderState.idle
    @Published var recElapsed: Double = 0
    @Published var recDropped: UInt64 = 0
    @Published var recError: String?
    @Published var lastRecording: URL?
    @Published var midiLearnPath: String?
    @Published var lastMidi: String = "—"
    @Published var controlStatus: [String: String] = [:]
    @Published var hotkeyFailures: Set<UUID> = []
    // Phase 5 subset (spec/features/plugins-and-balance.md); logic in MixerModel+Plugins.swift.
    enum InsertStatus: Equatable { case loading, ok, missing, failed(String) }
    struct BalanceResult: Equatable { var name: String; var measured: Double?; var newGain: Float?; var clamped = false }
    enum BalanceState: Equatable { case idle, measuring(Double), done([BalanceResult]) }
    @Published var insertStatus: [UUID: InsertStatus] = [:]
    @Published var insertErrors: [UUID: UInt64] = [:]
    @Published var balanceState = BalanceState.idle
    var balanceUndo: [UUID: Float] = [:]
    var plugins: [UUID: PluginInstance] = [:]
    var players: [Int: FilePlayer] = [:]
    var writer: RecordWriter?
    var api: ApiServer?
    var osc: OscServer?
    var midi: MidiInput?
    var hotkeyCenter: HotkeyCenter?

    private(set) var mixer: OpaquePointer?
    private var taps: [Int: ProcessTap] = [:]
    private var saveWork: DispatchWorkItem?
    private var meterTimer: Timer?
    private var deviceListener: AudioObjectPropertyListenerBlock?
    /// False when a damaged settings file could not be set aside (saving would destroy it).
    private var canSave = true

    /// `--snapshot <dir>`: render the UI with the saved settings and sample meter levels,
    /// without starting the engine, opening devices or saving anything.
    static let isPreview = CommandLine.arguments.contains("--snapshot")

    init() {
        let loaded = AppSettings.load(setAsideDamaged: !Self.isPreview)
        settings = loaded.settings
        canSave = loaded.canSave && !Self.isPreview
        if let problem = loaded.problem { report(problem, key: "settings.load") }
        if Self.isPreview { fillPreviewState(); return }
        driverState = DriverInstaller.state()
        refreshDevices()
        startEngine()
        listenForDeviceChanges()
        syncLoginItem()
        startControl()
        meterTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollMeters() }
        }
        // Access granted in System Settings shows up when the user comes back.
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshMicrophoneAuthorization() }
        }
        if driverState == .missing || driverState == .outdated {
            // After launch has settled, so the alert is not shown from inside view setup.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.installDriver() }
        }
    }

    // MARK: Driver

    /// Explains, asks for an administrator password, installs the bundled driver, then relaunches
    /// Mixdeck so every device, tap and plug-in is opened against the restarted Core Audio.
    func installDriver() {
        guard !driverInstalling, driverState == .missing || driverState == .outdated,
              DriverInstaller.confirm(driverState) else { return }
        driverInstalling = true
        DriverInstaller.install { [weak self] outcome in
            MainActor.assumeIsolated {
                guard let self else { return }
                switch outcome {
                case .installed:
                    self.driverState = DriverInstaller.state()
                    guard self.driverState == .current else {
                        // Never relaunch into another prompt: say so and stop.
                        self.driverInstalling = false
                        self.report("The audio driver was copied, but Mixdeck still can't confirm its version. Quit and reopen Mixdeck; if this keeps happening, reinstall Mixdeck.",
                                    key: "driver.install")
                        return
                    }
                    self.clearNotice("driver.install")
                    self.relaunchWhenDriverIsUp()
                case .cancelled:
                    self.driverInstalling = false
                case .failed(let why):
                    self.driverInstalling = false
                    self.report("The audio driver could not be installed: \(why)", key: "driver.install")
                }
            }
        }
    }

    private func relaunchWhenDriverIsUp(tries: Int = 0) {
        if AudioDevices.device(uid: AudioDevices.feedUID) == nil && tries < 40 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.relaunchWhenDriverIsUp(tries: tries + 1) }
            return
        }
        let relaunch = Process()
        relaunch.executableURL = URL(fileURLWithPath: "/bin/sh")
        relaunch.arguments = ["-c", "while kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; /usr/bin/open \"$2\"",
                              "sh", String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundlePath]
        try? relaunch.run()
        NSApp.terminate(nil)
    }

    // MARK: Engine

    private func startEngine() {
        guard let feed = AudioDevices.device(uid: AudioDevices.feedUID) else {
            engineError = driverState == .notBundled
                ? "The Mixdeck driver is not installed. Run: sudo mac/scripts/install-driver.sh"
                : "The Mixdeck audio driver is not installed, so the Mixdeck Mic 1–3 microphones are missing."
            return
        }
        var err = [CChar](repeating: 0, count: 256)
        guard let m = MixerCreate(feed.id, 256, &err, err.count) else {
            engineError = "Engine failed to start: " + String(cString: err)
            return
        }
        mixer = m
        engineError = nil
        for i in settings.strips.indices { applyStrip(i) }
        syncAutoLevel()
        for b in 0..<6 { applyBus(b) }
        loadAllInserts()
        startMixer()
        rearmRecorder()
    }

    /// Starts (or retries starting) the feed device's I/O.
    private func startMixer() {
        guard let m = mixer else { return }
        let st = MixerStart(m)
        engineError = st == noErr ? nil : "Engine failed to start: the Mixdeck feed device would not start (OSStatus \(st)). Mixdeck retries when audio devices change."
        if st != noErr { appLog.error("MixerStart failed: \(st)") }
    }

    private func fillPreviewState() {
        let levels: [Float] = [0.42, 0.18, 0.6, 0.08, 0.3, 0.5, 0.25, 0.12]
        stripMeters = levels.map { Meter(l: $0, r: $0 * 0.85) }
        busMeters = [0.55, 0.3, 0.0, 0.45, 0.2, 0.0].map { Meter(l: $0, r: $0 * 0.9) }
        for s in settings.strips where s.source != nil { status[s.id] = .ok }
        load = 0.031
    }

    func shutdown() {
        if Self.isPreview { return }
        meterTimer?.invalidate()
        if recorderState == .recording || recorderState == .paused { stopRecording(); writerDrainForQuit() }
        saveNow()
        if let m = mixer { MixerDestroy(m) }
        mixer = nil
        plugins.values.forEach { $0.dispose() }
        plugins.removeAll()
        writer?.shutdown(); writer = nil
        taps.removeAll()
        players.removeAll()
    }

    // MARK: Strips

    func applyStrip(_ i: Int) {
        guard let m = mixer, i < Int(MIXER_MAX_STRIPS) else { return }
        let s = settings.strips[i]
        MixerStripSetGainDB(m, Int32(i), s.gainDB)
        MixerStripSetPan(m, Int32(i), s.pan)
        MixerStripSetMono(m, Int32(i), s.mono)
        MixerStripSetMute(m, Int32(i), s.mute)
        MixerStripSetSolo(m, Int32(i), s.solo)
        for b in 0..<6 { MixerStripSetAssign(m, Int32(i), Int32(b), s.assign[b]) }
        var fx = s.fx.cParams
        MixerStripSetFx(m, Int32(i), &fx)
        placeInserts(.strip(i))
        attachSource(i)
    }

    private func attachSource(_ i: Int) {
        defer { syncAutoLevel() }
        guard let m = mixer else { return }
        let s = settings.strips[i]
        MixerStripDetach(m, Int32(i))
        taps[i] = nil
        players[i] = nil
        playerInfo[s.id] = nil
        guard let source = s.source else { status[s.id] = .empty; return }
        var err = [CChar](repeating: 0, count: 256)
        switch source {
        case .device(let uid, _, let a, let b):
            guard let dev = AudioDevices.device(uid: uid) else { status[s.id] = .missing; return }
            let st = MixerStripAttachDevice(m, Int32(i), dev.id, UInt32(a), UInt32(b), &err, err.count)
            status[s.id] = st == noErr ? .ok : .error(String(cString: err))
        case .file(let path, _):
            do {
                let p = try FilePlayer(url: URL(fileURLWithPath: path))
                p.setLoop(s.loop)
                let id = s.id
                p.onFinished = { [weak self] in self?.playerInfo[id]?.playing = false }
                MixerStripAttachRing(m, Int32(i), p.ring)
                players[i] = p
                playerInfo[s.id] = PlayerInfo(playing: false, position: 0, duration: p.duration)
                status[s.id] = .ok
            } catch {
                status[s.id] = FileManager.default.fileExists(atPath: path) ? .error("\(error)") : .missing
            }
        case .systemAudio, .app:
            do {
                let target: ProcessTap.Target
                if case .app(let ids, _) = source { target = .apps(ids) } else { target = .system }
                let tap = try ProcessTap(target)
                let st = MixerStripAttachDevice(m, Int32(i), tap.deviceID, tap.channelA, tap.channelB, &err, err.count)
                if st == noErr { taps[i] = tap; status[s.id] = .ok } else { status[s.id] = .error(String(cString: err)) }
            } catch ProcessTap.TapError.noMatchingProcess {
                status[s.id] = .missing
            } catch {
                status[s.id] = .error("\(error)")
            }
        }
    }

    func addStrip() {
        guard settings.strips.count < Int(MIXER_MAX_STRIPS) else { return }
        settings.strips.append(StripSetting(name: "Strip \(settings.strips.count + 1)"))
        applyStrip(settings.strips.count - 1)
        scheduleSave()
    }

    func removeStrip(_ id: UUID) {
        guard let m = mixer, let idx = settings.strips.firstIndex(where: { $0.id == id }) else { return }
        if recorderState == .recording || recorderState == .paused || recorderState == .saving {
            recError = "Stop recording before removing a strip"
            return
        }
        // Engine slots follow array order: detach everything from idx on, then re-apply.
        for i in idx..<settings.strips.count {
            MixerStripDetach(m, Int32(i)); taps[i] = nil; players[i] = nil
            for k in 0..<Int(MIXER_INSERT_SLOTS) { MixerStripSetInsert(m, Int32(i), Int32(k), nil) }
        }
        for ins in settings.strips[idx].inserts { plugins.removeValue(forKey: ins.id)?.dispose(); insertStatus[ins.id] = nil }
        settings.strips.remove(at: idx)
        playerInfo[id] = nil
        // Arms follow strip positions.
        settings.recorder.armStrips.remove(at: idx)
        settings.recorder.armStrips.append(false)
        rearmRecorder()
        status[id] = nil
        for i in idx..<settings.strips.count { applyStrip(i) }
        syncAutoLevel()
        scheduleSave()
    }

    func setSource(_ id: UUID, _ source: SourceSetting?) {
        guard let i = index(id) else { return }
        // The name follows the source unless the user typed their own.
        let current = settings.strips[i].name
        let auto = current.isEmpty || current.hasPrefix("Strip ") || current == "Mic"
            || settings.strips[i].source.map { shortName($0) == current } == true
        settings.strips[i].source = source
        if auto { settings.strips[i].name = source.map(shortName) ?? "Strip \(i + 1)" }
        attachSource(i)
        scheduleSave()
    }

    func update(_ id: UUID, _ change: (inout StripSetting) -> Void) {
        guard let i = index(id), let m = mixer else { return }
        change(&settings.strips[i])
        let s = settings.strips[i]
        MixerStripSetGainDB(m, Int32(i), s.gainDB)
        MixerStripSetPan(m, Int32(i), s.pan)
        MixerStripSetMono(m, Int32(i), s.mono)
        MixerStripSetMute(m, Int32(i), s.mute)
        MixerStripSetSolo(m, Int32(i), s.solo)
        for b in 0..<6 { MixerStripSetAssign(m, Int32(i), Int32(b), s.assign[b]) }
        var fx = s.fx.cParams
        MixerStripSetFx(m, Int32(i), &fx)
        syncAutoLevel()
        scheduleSave()
    }

    // MARK: Presets

    func applyPreset(_ id: UUID, _ preset: FxSetting) { update(id) { $0.fx = preset.stripPreset } }

    func savePreset(_ name: String, from id: UUID) {
        let name = name.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, let i = index(id) else { return }
        settings.userPresets[name] = settings.strips[i].fx.stripPreset
        scheduleSave()
    }

    func deletePreset(_ name: String) {
        settings.userPresets[name] = nil
        scheduleSave()
    }

    func index(_ id: UUID) -> Int? { settings.strips.firstIndex { $0.id == id } }

    private func shortName(_ s: SourceSetting) -> String {
        switch s {
        case .device(_, let name, _, _): return String(name.prefix(14))
        case .systemAudio: return "System"
        case .app(_, let name): return String(name.prefix(14))
        case .file(_, let name): return String((name as NSString).deletingPathExtension.prefix(14))
        }
    }

    // MARK: Buses

    private func applyBus(_ b: Int) {
        guard let m = mixer else { return }
        let s = settings.buses[b]
        MixerBusSetGainDB(m, Int32(b), s.gainDB)
        MixerBusSetMute(m, Int32(b), s.mute)
        var fx = s.fx.cParams
        MixerBusSetFx(m, Int32(b), &fx)
        placeInserts(.bus(b))
        if b < 3 { attachBusDevice(b) }
    }

    private func attachBusDevice(_ b: Int) {
        guard let m = mixer else { return }
        var err = [CChar](repeating: 0, count: 256)
        guard let uid = settings.buses[b].deviceUID else {
            MixerBusSetDevice(m, Int32(b), 0, &err, err.count)
            busStatus[b] = nil
            return
        }
        guard let dev = AudioDevices.device(uid: uid) else {
            MixerBusSetDevice(m, Int32(b), 0, &err, err.count)
            busStatus[b] = "missing"
            return
        }
        busStatus[b] = MixerBusSetDevice(m, Int32(b), dev.id, &err, err.count) == noErr ? nil : String(cString: err)
    }

    func setBusDevice(_ b: Int, _ dev: AudioDevice?) {
        settings.buses[b].deviceUID = dev?.uid
        settings.buses[b].deviceName = dev?.name
        attachBusDevice(b)
        scheduleSave()
    }

    func updateBus(_ b: Int, _ change: (inout BusSetting) -> Void) {
        guard let m = mixer else { return }
        change(&settings.buses[b])
        MixerBusSetGainDB(m, Int32(b), settings.buses[b].gainDB)
        MixerBusSetMute(m, Int32(b), settings.buses[b].mute)
        var fx = settings.buses[b].fx.cParams
        MixerBusSetFx(m, Int32(b), &fx)
        scheduleSave()
    }

    var allVirtualMuted: Bool { (3..<6).allSatisfy { settings.buses[$0].mute } }

    func toggleVirtualMute() {
        let target = !allVirtualMuted
        for b in 3..<6 { updateBus(b) { $0.mute = target } }
    }

    // MARK: Devices

    func refreshDevices() {
        let all = AudioDevices.all()
        inputs = all.filter { $0.inputChannels > 0 && !AudioDevices.isMixdeck($0) }
        outputs = all.filter { $0.outputChannels > 0 && !AudioDevices.isMixdeck($0) }
        let me = Bundle.main.bundleIdentifier ?? ""
        var seen = Set<String>()
        apps = ProcessTap.audioProcesses().compactMap { p in
            guard !p.bundleID.isEmpty, p.bundleID != me, seen.insert(p.bundleID).inserted else { return nil }
            let name = NSRunningApplication(processIdentifier: p.pid)?.localizedName ?? p.bundleID
            return (p.bundleID, name)
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private func listenForDeviceChanges() {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor in self?.devicesChanged() }
        }
        deviceListener = block
        let st = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, DispatchQueue.main, block)
        if st != noErr {
            report("Mixdeck can't watch for audio devices being connected (OSStatus \(st)). Restart Mixdeck after plugging devices in or out.",
                   key: "devices.listen")
        }
    }

    private func devicesChanged() {
        refreshDevices()
        if mixer == nil { startEngine(); return }
        if engineError != nil { startMixer() }
        // Reconnect anything that was missing.
        for (i, s) in settings.strips.enumerated() where status[s.id] == .missing { attachSource(i) }
        for b in 0..<3 where busStatus[b] == "missing" { attachBusDevice(b) }
    }

    // MARK: Meters

    private func pollMeters() {
        guard let m = mixer else { return }
        var s = MixerStats()
        MixerGetStats(m, &s)
        let strips = withUnsafeBytes(of: &s.strip) { Array($0.bindMemory(to: MixerChannelStats.self)) }
        let buses = withUnsafeBytes(of: &s.bus) { Array($0.bindMemory(to: MixerChannelStats.self)) }
        // Peak hold with a fall-off of about 20 dB per second.
        let fall: Float = 0.79
        stripMeters = zip(stripMeters, strips).map { Meter(l: max($1.peakL, $0.l * fall), r: max($1.peakR, $0.r * fall)) }
        busMeters = zip(busMeters, buses).map { Meter(l: max($1.peakL, $0.l * fall), r: max($1.peakR, $0.r * fall)) }
        stripUnderruns = strips.map(\.underruns)
        let auto = strips.map { AutoReading(gainDB: ($0.autoGainDB * 10).rounded() / 10, holding: $0.autoHolding) }
        if auto != stripAuto { stripAuto = auto }
        // Indicators: hold the gain-reduction peak and let it fall back gently.
        stripFx = zip(stripFx, strips).map { old, new in smoothFx(old, new.fx) }
        busFx = zip(busFx, buses).map { old, new in smoothFx(old, new.fx) }
        load = s.load
        pollPhase4()
    }

    private func smoothFx(_ old: FxMeters, _ new: FxMeters) -> FxMeters {
        var m = new
        m.compGainReductionDB = max(new.compGainReductionDB, old.compGainReductionDB - 1.5)
        m.limiterGainReductionDB = max(new.limiterGainReductionDB, old.limiterGainReductionDB - 1.5)
        m.compInputDB = max(new.compInputDB, old.compInputDB - 1.5)
        return m
    }

    // MARK: Persistence and login item

    func scheduleSave() {
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.saveNow() } }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    func saveNow() {
        guard canSave else { return }
        captureInsertStates()
        do {
            try settings.save()
            clearNotice("settings.save")
        } catch {
            report("Settings could not be saved: \(describe(error))", key: "settings.save")
        }
    }

    /// Makes the system login item match the setting (e.g. after the app was reinstalled).
    private func syncLoginItem() {
        let enabled = SMAppService.mainApp.status == .enabled
        attempt("Launch at login", key: "login") {
            if settings.launchAtLogin && !enabled { try SMAppService.mainApp.register() }
            if !settings.launchAtLogin && enabled { try SMAppService.mainApp.unregister() }
        }
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            settings.launchAtLogin = on
            clearNotice("login")
        } catch {
            settings.launchAtLogin = SMAppService.mainApp.status == .enabled
            report("Launch at login: \(describe(error))", key: "login")
        }
        scheduleSave()
    }

    // MARK: Permissions

    /// Cached: the view redraws with every meter tick, and each status query is an IPC to tccd.
    @Published private(set) var microphoneAuthorized = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized

    func refreshMicrophoneAuthorization() {
        let ok = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        if ok != microphoneAuthorized { microphoneAuthorized = ok }
    }

    func requestMicrophone() {
        AVCaptureDevice.requestAccess(for: .audio) { _ in
            Task { @MainActor in
                self.refreshMicrophoneAuthorization()
                for i in self.settings.strips.indices { self.attachSource(i) }
            }
        }
    }

    func openPrivacySettings(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }
}

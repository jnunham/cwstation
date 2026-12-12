import AppKit
import Combine
import CWCore
import Foundation
import UniformTypeIdentifiers

/// Persistent preferences.
struct AppSettings: Codable, Equatable {
    var catPortPath: String? = nil          // nil = automatic
    var keyingPortPath: String? = nil       // nil = sibling of the CAT port
    var keyingSignal: KeyingSignal = .dtr
    var demoRadio = false
    var audioDeviceUID: String? = nil
    var decoder = DecoderSettings()
    var timing = SendTiming()
    var syncRadioSpeed = true
    var liveTyping = true                   // characters go to the queue as you type
    var station = MacroContext()
    var macroSets: [MacroSet] = [MacroSet.general(), MacroSet.arrl10m()]
    var activeMacroSetID: UUID? = nil

    /// The active set's macros (what the buttons and F-keys send).
    var macros: [Macro] {
        get { macroSets[activeMacroSetIndex].macros }
        set { macroSets[activeMacroSetIndex].macros = newValue }
    }

    var activeMacroSetIndex: Int {
        if macroSets.isEmpty { return 0 }
        return macroSets.firstIndex { $0.id == activeMacroSetID } ?? 0
    }

    init() {}

    enum CodingKeys: String, CodingKey {
        case catPortPath, keyingPortPath, keyingSignal, demoRadio, audioDeviceUID, decoder, timing
        case syncRadioSpeed, liveTyping, station, macros, macroSets, activeMacroSetID
    }

    /// Every field is optional on load, so settings saved by an older or newer version never wipe
    /// your callsign and macros.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppSettings()
        catPortPath = try? c.decodeIfPresent(String.self, forKey: .catPortPath)
        keyingPortPath = try? c.decodeIfPresent(String.self, forKey: .keyingPortPath)
        keyingSignal = (try? c.decodeIfPresent(KeyingSignal.self, forKey: .keyingSignal)) ?? d.keyingSignal
        demoRadio = (try? c.decodeIfPresent(Bool.self, forKey: .demoRadio)) ?? d.demoRadio
        audioDeviceUID = try? c.decodeIfPresent(String.self, forKey: .audioDeviceUID)
        self.decoder = (try? c.decodeIfPresent(DecoderSettings.self, forKey: .decoder)) ?? d.decoder
        timing = (try? c.decodeIfPresent(SendTiming.self, forKey: .timing)) ?? d.timing
        syncRadioSpeed = (try? c.decodeIfPresent(Bool.self, forKey: .syncRadioSpeed)) ?? d.syncRadioSpeed
        liveTyping = (try? c.decodeIfPresent(Bool.self, forKey: .liveTyping)) ?? d.liveTyping
        station = (try? c.decodeIfPresent(MacroContext.self, forKey: .station)) ?? d.station
        if let sets = try? c.decodeIfPresent([MacroSet].self, forKey: .macroSets), !sets.isEmpty {
            macroSets = sets
            activeMacroSetID = try? c.decodeIfPresent(UUID.self, forKey: .activeMacroSetID)
        } else if let legacy = try? c.decodeIfPresent([Macro].self, forKey: .macros), !legacy.isEmpty {
            // Settings from before macro sets: keep the user's macros as the first set, add the contest preset.
            macroSets = [MacroSet(name: "General / POTA", macros: legacy), MacroSet.arrl10m()]
        } else {
            macroSets = d.macroSets
        }
        if macroSets.isEmpty { macroSets = d.macroSets }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(catPortPath, forKey: .catPortPath)
        try c.encodeIfPresent(keyingPortPath, forKey: .keyingPortPath)
        try c.encode(keyingSignal, forKey: .keyingSignal)
        try c.encode(demoRadio, forKey: .demoRadio)
        try c.encodeIfPresent(audioDeviceUID, forKey: .audioDeviceUID)
        try c.encode(decoder, forKey: .decoder)
        try c.encode(timing, forKey: .timing)
        try c.encode(syncRadioSpeed, forKey: .syncRadioSpeed)
        try c.encode(liveTyping, forKey: .liveTyping)
        try c.encode(station, forKey: .station)
        try c.encode(macroSets, forKey: .macroSets)
        try c.encodeIfPresent(activeMacroSetID, forKey: .activeMacroSetID)
    }

    static let key = "CWStation.settings.v1"
    static func load() -> AppSettings {
        guard let d = UserDefaults.standard.data(forKey: key),
              let s = try? JSONDecoder().decode(AppSettings.self, from: d) else { return AppSettings() }
        return s
    }
    func save() { if let d = try? JSONEncoder().encode(self) { UserDefaults.standard.set(d, forKey: Self.key) } }
}

enum TransmitOutput: Equatable {
    case disarmed
    case armed(String)
    case error(String)
}

/// Wires radio control, keyer, audio and decoder together for the UI. All @Published properties are
/// only mutated on the main thread.
final class AppModel: ObservableObject {
    @Published var settings = AppSettings.load() { didSet { settingsChanged(old: oldValue) } }

    // Radio
    @Published var connection: CATController.State = .disconnected
    @Published var radio = RadioState()

    // Transmit
    @Published var keyer = KeyerSnapshot()
    @Published var output: TransmitOutput = .disarmed
    @Published var watchdogTripped = false
    /// Shown when a macro couldn't be sent because a field it uses is empty.
    @Published var macroWarning: String?
    /// Shown when the app is keying but the radio never reports transmitting.
    @Published var txWarning: String?

    // Receive
    @Published var decodedText = ""
    /// The word being decoded now, not yet judged by the quality gate (shown dimmed).
    @Published var pendingWord = ""
    @Published var decoderStatus = DecoderStatus()
    /// True while the decoder is anchored to the radio's CW pitch; false after a click on the waterfall.
    @Published var pitchFromRadio = true
    private var clickFrequencyHz: Int?
    @Published var audioError: String?
    @Published var audioDevices: [AudioDevice] = []
    @Published var ports: [SerialPortInfo] = []
    let waterfall = WaterfallModel()

    private(set) var cat: CATController
    private let cwKeyer = CWKeyer()
    private var keyLine: SerialKeyLine?
    private let audio = AudioInput()
    private let dsp = DispatchQueue(label: "dsp", qos: .userInitiated)
    private let decoder: CWDecoder
    private let spectrum = SpectrumAnalyzer(size: 1024, sampleRate: 8000, overlap: 0.5)
    private var lastStatusPublish = Date.distantPast
    private var pendingText = ""
    private var lastRadioKS: Int?
    private var eventMonitor: Any?

    init() {
        let s = AppSettings.load()
        decoder = CWDecoder(sampleRate: AudioInput.outputRate, settings: s.decoder)
        cat = AppModel.makeController(demo: s.demoRadio)
        cwKeyer.timing = s.timing
        wireCallbacks()
        refreshDevices()
        installKeyMonitor()
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            self?.shutdown()
        }
    }

    private static func makeController(demo: Bool) -> CATController {
        if demo {
            let sim = SimulatedFTDX10()
            return CATController(profile: FTDX10Profile(),
                                 transportFactory: { _, _, _ in sim.reopen() },
                                 portLister: { [SerialPortInfo(path: "/dev/demo-ftdx10", vendorID: 0x10C4, productID: 0xEA70, interfaceNumber: 0, productName: "Demo FTDX10")] })
        }
        return CATController(profile: FTDX10Profile())
    }

    private func wireCallbacks() {
        cat.onStateChange = { [weak self] st in DispatchQueue.main.async { self?.connectionChanged(st) } }
        cat.onRadioState = { [weak self] r in DispatchQueue.main.async { self?.radioChanged(r) } }
        cwKeyer.onUpdate = { [weak self] snap in DispatchQueue.main.async { self?.keyer = snap } }
        cwKeyer.onWatchdog = { [weak self] in DispatchQueue.main.async { self?.watchdogTripped = true } }
        decoder.onText = { [weak self] text in
            DispatchQueue.main.async {
                guard let self else { return }
                self.decodedText += text
                if self.decodedText.count > 50_000 { self.decodedText = String(self.decodedText.suffix(40_000)) }
            }
        }
        decoder.onPending = { [weak self] word in DispatchQueue.main.async { self?.pendingWord = word } }
        audio.onSamples = { [weak self] samples in self?.dsp.async { self?.processAudio(samples) } }
    }

    // MARK: Lifecycle

    func start() {
        connectRadio()
        startAudio()
    }

    func shutdown() {
        cwKeyer.shutdown()
        keyLine?.close()
        keyLine = nil
        audio.stop()
        cat.disconnect()
        settings.save()
    }

    // MARK: Radio

    func connectRadio() {
        cat.connect(path: settings.demoRadio ? nil : settings.catPortPath)
    }

    func disconnectRadio() {
        disarm()
        cat.disconnect()
    }

    func setFrequency(kHz: Double) { cat.setFrequency(Int((kHz * 1000).rounded())) }
    func setMode(_ m: OperatingMode) { cat.setMode(m) }
    func enableBreakIn() { cat.setBreakIn(true) }

    private func connectionChanged(_ st: CATController.State) {
        connection = st
        switch st {
        case .connected:
            if settings.syncRadioSpeed { cat.setKeyerSpeed(Int(settings.timing.wpm.rounded())) }
        case .lost, .failed, .disconnected:
            disarm()   // never leave a keying port open to a radio we can't see
        case .searching:
            break
        }
    }

    private func radioChanged(_ r: RadioState) {
        let old = radio
        radio = r
        // The decoder looks first at the radio's CW pitch. A click overrides that until you retune.
        if let pitch = r.cwPitchHz {
            let retuned = clickFrequencyHz.flatMap { f in r.frequencyHz.map { abs($0 - f) > 150 } } ?? false
            if pitch != old.cwPitchHz || (!pitchFromRadio && retuned) { followRadioPitch(Double(pitch)) }
        }
        // Operator turned the radio's speed knob: follow it.
        if settings.syncRadioSpeed, let ks = r.keyerWPM, ks != lastRadioKS {
            let first = lastRadioKS == nil
            lastRadioKS = ks
            if !first, Int(settings.timing.wpm.rounded()) != ks { settings.timing.wpm = Double(ks) }
        }
    }

    func refreshDevices() {
        audioDevices = AudioInput.inputDevices()
        ports = SerialPortScanner.list()
    }

    // MARK: Transmit

    /// Opens the keying port. Never happens automatically.
    func arm() {
        guard case .connected = connection else {
            output = .error("Connect to the radio first."); return
        }
        if settings.demoRadio {
            let rec = RecordingKeyLine()
            cwKeyer.keyLine = rec
            output = .armed("Demo (no transmitter)")
            return
        }
        let path: String
        if let manual = settings.keyingPortPath {
            path = manual
        } else {
            let all = SerialPortScanner.list()
            guard let catPath = cat.currentPath, let catInfo = all.first(where: { $0.path == catPath }),
                  let k = SerialPortScanner.keyingPort(for: catInfo, in: all) else {
                output = .error("Couldn't find the radio's Standard COM (keying) port. Choose it in Settings → Radio.")
                return
            }
            path = k.path
        }
        do {
            let line = try SerialKeyLine(path: path, signal: settings.keyingSignal)
            keyLine = line
            cwKeyer.keyLine = line
            output = .armed(line.name)
            txWarning = nil
            let info = ports.first { $0.path == path }
            diag(.info, "keyer", "Transmit armed: \(line.name) (USB interface \(info?.interfaceNumber.map(String.init) ?? "?"), CAT on \(cat.currentPath ?? "?"))")
        } catch {
            output = .error(error.localizedDescription)
        }
    }

    func disarm() {
        cwKeyer.stop()
        cwKeyer.keyLine = nil
        keyLine?.close()
        keyLine = nil
        if case .armed = output { diag(.info, "keyer", "Transmit disarmed") }
        output = .disarmed
    }

    var isArmed: Bool { if case .armed = output { return true }; return false }

    func send(_ text: String) {
        guard isArmed else { output = .error("Arm transmit first (the TX switch at top right)."); return }
        let rejected = MorseCode.tokenize(text).rejected
        if !rejected.isEmpty { diag(.warning, "keyer", "Not sendable, skipped: \(String(rejected))") }
        if !keyer.isSending, case .armed(let line) = output {
            diag(.info, "keyer", "Sending via \(line): \(text.trimmingCharacters(in: .whitespaces))")
            watchForTransmit()
        }
        cwKeyer.enqueue(text)
    }

    /// If we've been keying for a while and CAT never shows the radio transmitting, say why that
    /// usually happens instead of failing silently.
    private func watchForTransmit() {
        guard !settings.demoRadio else { return }
        final class Watch { var checks = 0 }
        let watch = Watch()
        Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            watch.checks += 1
            if self.radio.transmitting == true { self.txWarning = nil; timer.invalidate(); return }
            if !self.keyer.isSending || watch.checks >= 12 {
                timer.invalidate()
                guard watch.checks >= 6, self.isArmed else { return }
                var reasons: [String] = []
                if self.radio.breakIn == false { reasons.append("Break-in (BK-IN) is off, so keying only makes sidetone") }
                if let m = self.radio.mode, !m.isCW { reasons.append("The radio is in \(m.rawValue), not CW") }
                reasons.append("PC KEYING on the radio (CW settings, menu 02-16) must be \(self.settings.keyingSignal.rawValue), matching Settings → Radio → Keying line")
                reasons.append("The keying port must be the radio's other USB serial port, not the CAT port (Settings → Radio → Keying port)")
                self.txWarning = "The app keyed \(self.settings.keyingSignal.rawValue) but the radio didn't report transmitting. Check: " + reasons.joined(separator: "; ") + "."
                diag(.warning, "keyer", "No TX reported by radio while keying. BI=\(String(describing: self.radio.breakIn)) mode=\(self.radio.mode?.rawValue ?? "?")")
            }
        }
    }

    /// Live typing: each character goes straight to the queue.
    func typed(_ text: String) { send(text) }

    func editPending(_ text: String) { cwKeyer.setPending(text) }

    func stopTransmit() {
        cwKeyer.stop()
        diag(.info, "keyer", "STOP")
    }

    /// Sends a macro only if every field it uses is filled in, so you never send "CQ DE  K".
    func runMacro(_ m: Macro) {
        let (text, missing) = MacroExpander.expand(m.text, context: settings.station)
        if !missing.isEmpty {
            let names = Array(Set(missing)).sorted().map(MacroExpander.friendlyName)
            macroWarning = "“\(m.label)” wasn't sent because it needs \(names.joined(separator: ", ")). Fill it in and press the macro again."
            diag(.warning, "macro", "\(m.label) not sent; empty: \(missing.joined(separator: ", "))")
            return
        }
        macroWarning = nil
        send((keyer.pending.isEmpty && keyer.current.isEmpty ? "" : " ") + text + " ")
        if m.clearsCall && isArmed {
            settings.station.theirCall = ""   // ready for the next station
        }
    }

    func activateMacroSet(_ id: UUID) { settings.activeMacroSetID = id }

    /// Which fields the macros use, so the main window can flag empty ones.
    var fieldsUsedByMacros: Set<String> {
        var used = Set<String>()
        for m in settings.macros {
            var rest = Substring(m.text)
            while let open = rest.firstIndex(of: "{"), let close = rest[open...].firstIndex(of: "}") {
                used.insert(rest[rest.index(after: open)..<close].uppercased())
                rest = rest[rest.index(after: close)...]
            }
        }
        return used
    }

    func clearSent() { cwKeyer.clearSentHistory() }

    // MARK: Receive

    func startAudio() {
        AudioInput.requestPermission { [weak self] ok in
            guard let self else { return }
            guard ok else {
                self.audioError = "Microphone access is off for CWStation. Turn it on in System Settings → Privacy & Security → Microphone."
                return
            }
            var uid = self.settings.audioDeviceUID
            if uid == nil, let radio = self.audioDevices.first(where: { $0.isLikelyRadio }) {
                uid = radio.uid
                self.settings.audioDeviceUID = radio.uid
            }
            do {
                try self.audio.start(deviceUID: uid)
                self.audioError = nil
            } catch {
                self.audioError = error.localizedDescription
                diag(.error, "audio", error.localizedDescription)
            }
        }
    }

    /// Click on the waterfall: decode that signal now.
    func selectTone(_ hz: Double) {
        dsp.async { self.decoder.select(toneHz: hz) }
        pitchFromRadio = false
        clickFrequencyHz = radio.frequencyHz
        settings.decoder.pitchHz = hz
    }

    /// Go back to decoding at the radio's CW pitch.
    func followRadioPitch(_ hz: Double? = nil) {
        let pitch = hz ?? radio.cwPitchHz.map(Double.init) ?? 600
        dsp.async { self.decoder.setPreferredPitch(pitch) }
        pitchFromRadio = true
        clickFrequencyHz = nil
        settings.decoder.pitchHz = pitch
    }

    func clearDecoded() { decodedText = ""; pendingWord = "" }
    func copyDecoded() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(decodedText, forType: .string)
    }

    func saveDecoded() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HHmm"
        panel.nameFieldStringValue = "CW decode \(f.string(from: Date())).txt"
        if panel.runModal() == .OK, let url = panel.url {
            try? decodedText.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    private func processAudio(_ samples: [Float]) {
        decoder.process(samples)
        spectrum.process(samples) { power in waterfall.append(power: power, binHz: spectrum.binHz) }
        let now = Date()
        if now.timeIntervalSince(lastStatusPublish) > 0.066 {
            lastStatusPublish = now
            let st = decoder.status
            DispatchQueue.main.async { self.decoderStatus = st }
        }
    }

    // MARK: Settings

    private func settingsChanged(old: AppSettings) {
        settings.save()
        if old.decoder != settings.decoder {
            let d = settings.decoder
            dsp.async { self.decoder.settings = d }
        }
        if old.timing != settings.timing {
            cwKeyer.timing = settings.timing
            let w = Int(settings.timing.wpm.rounded())
            if settings.syncRadioSpeed, w != Int(old.timing.wpm.rounded()), case .connected = connection, w != radio.keyerWPM {
                lastRadioKS = w
                cat.setKeyerSpeed(w)
            }
        }
        if old.audioDeviceUID != settings.audioDeviceUID && old.audioDeviceUID != nil { startAudio() }
        if old.demoRadio != settings.demoRadio || old.catPortPath != settings.catPortPath {
            disarm()
            cat.disconnect()
            cat = AppModel.makeController(demo: settings.demoRadio)
            wireCallbacks()
            connectRadio()
        }
        if old.keyingSignal != settings.keyingSignal || old.keyingPortPath != settings.keyingPortPath { disarm() }
    }

    // MARK: Keyboard: Esc = STOP (always, even while typing), F1–F12 = macros

    private static let functionKeyCodes: [UInt16: Int] = [
        122: 1, 120: 2, 99: 3, 118: 4, 96: 5, 97: 6, 98: 7, 100: 8, 101: 9, 109: 10, 103: 11, 111: 12,
    ]

    private func installKeyMonitor() {
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            if event.keyCode == 53 { self.stopTransmit(); return nil }
            if let n = Self.functionKeyCodes[event.keyCode], let m = self.settings.macros.first(where: { $0.functionKey == n }) {
                self.runMacro(m); return nil
            }
            return event
        }
    }
}

/// Rolling spectrogram for the waterfall view, written from the DSP queue and read by the view.
final class WaterfallModel: ObservableObject {
    static let rows = 160
    let minHz = 200.0, maxHz = 1400.0
    private let lock = NSLock()
    private var data: [[Float]] = []
    private var noiseFloor: Float = -80
    @Published private(set) var revision = 0

    func append(power: [Float], binHz: Double) {
        let lo = Int(minHz / binHz), hi = min(power.count - 1, Int(maxHz / binHz))
        guard hi > lo else { return }
        let row = power[lo...hi].map { 10 * log10($0 + 1e-12) }
        let sorted = row.sorted()
        noiseFloor = 0.95 * noiseFloor + 0.05 * sorted[sorted.count / 4]
        let floor = noiseFloor
        let scaled = row.map { max(0, min(1, ($0 - floor) / 40)) }
        lock.lock()
        data.append(scaled)
        if data.count > Self.rows { data.removeFirst(data.count - Self.rows) }
        lock.unlock()
        DispatchQueue.main.async { self.revision &+= 1 }
    }

    func snapshot() -> [[Float]] { lock.lock(); defer { lock.unlock() }; return data }
}

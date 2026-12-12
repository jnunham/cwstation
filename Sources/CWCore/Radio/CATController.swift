import Foundation

/// Owns the CAT link: discovery, one-command-at-a-time I/O, polling, disconnect detection, reconnect.
///
/// All work happens on one serial queue, so commands from the UI, polling and reconnects can never
/// interleave on the wire. Nothing this class sends can make the radio transmit: it never issues
/// TX1/MX1, and connecting or reconnecting only reads state.
public final class CATController {
    public enum State: Equatable {
        case disconnected
        case searching
        case connected(port: String, baud: Int)
        case lost(String)       // was connected; trying to reconnect
        case failed(String)     // gave up; needs user action
    }

    public typealias TransportFactory = (_ path: String, _ baud: Int, _ stopBits: Int) throws -> ByteTransport

    public let profile: RadioProfile
    /// Callbacks arrive on the controller's queue; hop to the main thread in UI code.
    public var onStateChange: ((State) -> Void)?
    public var onRadioState: ((RadioState) -> Void)?

    public var pollInterval: TimeInterval = 0.3
    public var responseTimeout: TimeInterval = 0.4
    public var maxConsecutiveTimeouts = 3
    public var autoReconnect = true
    public var logPolling = false

    private let queue = DispatchQueue(label: "cat.controller", qos: .userInitiated)
    private let makeTransport: TransportFactory
    private let listPorts: () -> [SerialPortInfo]

    private var transport: ByteTransport?
    private var connectedPath: String?
    private var connectedBaud = 0
    private var rxBuffer = ""
    private var state: State = .disconnected { didSet { if state != oldValue { onStateChange?(state) } } }
    private var radio = RadioState() { didSet { if radio != oldValue { onRadioState?(radio) } } }

    private struct Request {
        let command: String
        let expect: String?            // prefix of the answer, nil for set commands
        let completion: ((CATAnswer?) -> Void)?
        let isPoll: Bool
    }
    private var requests: [Request] = []
    private var inFlight: Request?
    private var timeoutItem: DispatchWorkItem?
    private var timeouts = 0
    private var pollTimer: DispatchSourceTimer?
    private var pollTick = 0
    private var reconnectItem: DispatchWorkItem?
    private var userWantsConnection = false
    private var preferredPath: String?
    private var hadConnection = false
    private var probeGeneration = 0

    public init(profile: RadioProfile,
                transportFactory: @escaping TransportFactory = CATController.serialTransport,
                portLister: @escaping () -> [SerialPortInfo] = SerialPortScanner.list) {
        self.profile = profile
        self.makeTransport = transportFactory
        self.listPorts = portLister
    }

    public static func serialTransport(path: String, baud: Int, stopBits: Int) throws -> ByteTransport {
        let p = SerialPort(path: path)
        try p.open(baud: baud, stopBits: stopBits, exclusive: true)
        return p
    }

    // MARK: Public API (thread-safe)

    /// Connects to `path`, or discovers the radio automatically when nil.
    public func connect(path: String? = nil) {
        queue.async {
            self.userWantsConnection = true
            self.preferredPath = path
            self.reconnectItem?.cancel()
            self.openLink()
        }
    }

    public func disconnect() {
        queue.async {
            self.userWantsConnection = false
            self.hadConnection = false
            self.reconnectItem?.cancel()
            self.teardown()
            self.state = .disconnected
        }
    }

    public func setFrequency(_ hz: Int) {
        guard profile.frequencyRangeHz.contains(hz) else {
            diag(.warning, "cat", "Frequency \(hz) Hz is outside the radio's range"); return
        }
        send(YaesuCAT.setFrequencyA(hz), thenRead: YaesuCAT.readFrequencyA)
    }

    public func setMode(_ mode: OperatingMode) {
        guard let code = profile.modeCode(mode) else { return }
        send(YaesuCAT.setMode(code: code), thenRead: YaesuCAT.readMode)
    }

    public func setKeyerSpeed(_ wpm: Int) {
        let w = min(max(wpm, profile.keyerSpeedRange.lowerBound), profile.keyerSpeedRange.upperBound)
        send(YaesuCAT.setKeySpeed(w), thenRead: YaesuCAT.readKeySpeed)
    }

    public func setBreakIn(_ on: Bool) {
        send(YaesuCAT.setBreakIn(on), thenRead: YaesuCAT.readBreakIn)
    }

    /// The path of the CAT port currently in use.
    public var currentPath: String? { queue.sync { connectedPath } }

    // MARK: Link management

    private func openLink() {
        probeGeneration += 1   // abandons any discovery still in progress
        teardown()
        state = .searching
        let ports = listPorts()
        let candidates: [String]
        if let p = preferredPath {
            candidates = [p]
        } else {
            candidates = SerialPortScanner.catCandidates(ports).map(\.path)
            if candidates.isEmpty {
                fail("No Yaesu USB CAT port found. Check the radio is on and the USB cable is connected. " +
                     "If it still isn't found, choose the port manually in Settings.")
                return
            }
        }
        probe(candidates: candidates, bauds: profile.baudRates)
    }

    /// Tries each port/baud combination with "ID;" until the expected identification comes back.
    private func probe(candidates: [String], bauds: [Int]) {
        var attempts: [(String, Int)] = []
        for c in candidates { for b in bauds { attempts.append((c, b)) } }
        var lastError: String?
        let generation = probeGeneration

        func next() {
            guard userWantsConnection, generation == probeGeneration else { return }
            guard !attempts.isEmpty else {
                fail(lastError ?? "The radio did not answer on any CAT port or baud rate. " +
                     "Check the CAT RATE menu setting and that no other program is using the port.")
                return
            }
            let (path, baud) = attempts.removeFirst()
            do {
                let t = try makeTransport(path, baud, profile.stopBits)
                attach(t)
                diag(.info, "cat", "Probing \(path) at \(baud)")
                enqueue(Request(command: YaesuCAT.readID, expect: "ID", completion: { [weak self] answer in
                    guard let self else { return }
                    if case .identification(let id)? = answer, id == self.profile.identification {
                        self.connectedPath = path
                        self.connectedBaud = baud
                        self.timeouts = 0
                        self.hadConnection = true
                        self.state = .connected(port: path, baud: baud)
                        diag(.info, "cat", "\(self.profile.name) found on \(path) at \(baud) baud")
                        self.startSession()
                    } else {
                        if case .identification(let id)? = answer {
                            lastError = "A radio answered on \(path) with ID \(id), but this profile expects \(self.profile.identification) (\(self.profile.name))."
                        }
                        self.teardown()
                        next()
                    }
                }, isPoll: false), probing: true)
            } catch {
                lastError = error.localizedDescription
                diag(.warning, "cat", lastError!)
                next()
            }
        }
        next()
    }

    private func attach(_ t: ByteTransport) {
        transport = t
        rxBuffer = ""
        t.onData = { [weak self] data in self?.queue.async { self?.received(data) } }
        t.onClose = { [weak self] reason in self?.queue.async { self?.linkLost("USB connection lost (\(reason))") } }
    }

    private func startSession() {
        enqueue(Request(command: YaesuCAT.autoInformationOff, expect: nil, completion: nil, isPoll: false))
        for cmd in [YaesuCAT.readFrequencyA, YaesuCAT.readMode, YaesuCAT.readTransmit, YaesuCAT.readKeySpeed, YaesuCAT.readBreakIn, YaesuCAT.readPitch] {
            enqueue(Request(command: cmd, expect: String(cmd.prefix(2)), completion: nil, isPoll: false))
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + pollInterval, repeating: pollInterval)
        timer.setEventHandler { [weak self] in self?.poll() }
        pollTimer = timer
        timer.resume()
    }

    private func poll() {
        guard transport != nil, requests.count < 4 else { return }
        pollTick += 1
        var cmds = [YaesuCAT.readFrequencyA, YaesuCAT.readTransmit]
        if pollTick % 2 == 0 { cmds.append(YaesuCAT.readMode) }
        if pollTick % 6 == 0 { cmds += [YaesuCAT.readKeySpeed, YaesuCAT.readBreakIn, YaesuCAT.readPitch] }
        for c in cmds { enqueue(Request(command: c, expect: String(c.prefix(2)), completion: nil, isPoll: true)) }
    }

    private func linkLost(_ reason: String) {
        guard case .connected = state else { return }   // during discovery, timeouts move on to the next port
        diag(.warning, "cat", reason)
        teardown()
        if userWantsConnection && autoReconnect {
            state = .lost(reason)
            scheduleRetry(after: 2)
        } else {
            state = .failed(reason)
        }
    }

    private func scheduleRetry(after delay: TimeInterval) {
        reconnectItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.userWantsConnection else { return }
            self.openLink()
        }
        reconnectItem = item
        queue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func fail(_ message: String) {
        teardown()
        if userWantsConnection && autoReconnect && hadConnection {
            // The radio was working earlier (e.g. switched off, cable pulled): keep looking quietly.
            state = .lost(message)
            scheduleRetry(after: 3)
        } else {
            state = .failed(message)
        }
    }

    private func teardown() {
        pollTimer?.cancel(); pollTimer = nil
        timeoutItem?.cancel(); timeoutItem = nil
        let pending = requests
        requests.removeAll()
        let flying = inFlight
        inFlight = nil
        transport?.onData = nil
        transport?.onClose = nil
        transport?.close()
        transport = nil
        connectedPath = nil
        rxBuffer = ""
        flying?.completion?(nil)
        pending.forEach { $0.completion?(nil) }
    }

    // MARK: Request pipeline

    private func send(_ setCommand: String, thenRead read: String) {
        queue.async {
            guard self.transport != nil, case .connected = self.state else {
                diag(.warning, "cat", "Not connected; ignored \(setCommand)"); return
            }
            self.enqueue(Request(command: setCommand, expect: nil, completion: nil, isPoll: false))
            self.enqueue(Request(command: read, expect: String(read.prefix(2)), completion: nil, isPoll: false))
        }
    }

    private func enqueue(_ r: Request, probing: Bool = false) {
        // Polls never jump ahead of user commands, and identical queued polls are dropped.
        if r.isPoll && requests.contains(where: { $0.command == r.command }) { return }
        requests.append(r)
        pump()
    }

    private func pump() {
        guard inFlight == nil, !requests.isEmpty, let t = transport else { return }
        let r = requests.removeFirst()
        if !r.isPoll || logPolling { diag(.debug, "cat", "→ \(r.command)") }
        do {
            try t.write(Data(r.command.utf8))
        } catch {
            r.completion?(nil)
            linkLost(error.localizedDescription)
            pump()
            return
        }
        guard r.expect != nil else {
            // Set commands have no answer unless rejected; give the radio a moment, then continue.
            inFlight = r
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                if let f = self.inFlight, f.command == r.command { self.inFlight = nil; f.completion?(nil); self.pump() }
            }
            timeoutItem = item
            queue.asyncAfter(deadline: .now() + 0.03, execute: item)
            return
        }
        inFlight = r
        let item = DispatchWorkItem { [weak self] in self?.timedOut(r) }
        timeoutItem = item
        queue.asyncAfter(deadline: .now() + responseTimeout, execute: item)
    }

    private func timedOut(_ r: Request) {
        guard let f = inFlight, f.command == r.command else { return }
        inFlight = nil
        timeouts += 1
        diag(.warning, "cat", "No answer to \(r.command) (\(timeouts)/\(maxConsecutiveTimeouts))")
        f.completion?(nil)
        if case .connected = state, timeouts >= maxConsecutiveTimeouts {
            linkLost("The radio stopped answering CAT commands. Is it switched off?")
            return
        }
        pump()
    }

    private func received(_ data: Data) {
        guard let s = String(data: data, encoding: .ascii) else { return }
        rxBuffer += s
        if rxBuffer.count > 4096 { rxBuffer = String(rxBuffer.suffix(256)) }
        let (answers, rest) = YaesuCAT.split(rxBuffer)
        rxBuffer = rest
        for a in answers { handle(a) }
    }

    private func handle(_ raw: String) {
        let answer = YaesuCAT.parse(raw)
        let isPollAnswer = inFlight?.isPoll ?? false
        if !isPollAnswer || logPolling { diag(.debug, "cat", "← \(raw);") }
        apply(answer)
        guard let f = inFlight else { return }
        if answer == .rejected {
            diag(.warning, "cat", "Radio rejected \(f.command)")
            finish(f, nil)
        } else if let e = f.expect, answer.prefix == e {
            timeouts = 0
            finish(f, answer)
        }
    }

    private func finish(_ f: Request, _ answer: CATAnswer?) {
        timeoutItem?.cancel()
        inFlight = nil
        f.completion?(answer)
        pump()
    }

    private func apply(_ a: CATAnswer) {
        var r = radio
        switch a {
        case .frequencyA(let hz): r.frequencyHz = hz
        case .modeMain(let c): r.mode = profile.mode(fromCode: c)
        case .transmit(let v): r.transmitting = v != 0
        case .keySpeed(let w): r.keyerWPM = w
        case .breakIn(let b): r.breakIn = b
        case .cwPitch(let hz): r.cwPitchHz = hz
        case .information(let hz, let c): r.frequencyHz = hz; r.mode = profile.mode(fromCode: c)
        default: return
        }
        radio = r
    }
}

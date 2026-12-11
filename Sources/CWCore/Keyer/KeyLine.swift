import Foundation

/// Something that can key the transmitter. Implementations must be safe to call from any thread
/// and must make `setKey(false)` take effect immediately.
public protocol KeyLine: AnyObject {
    func setKey(_ down: Bool)
    var name: String { get }
}

public enum KeyingSignal: String, CaseIterable, Codable, Identifiable {
    case dtr = "DTR", rts = "RTS"
    public var id: String { rawValue }
}

/// Keys CW on the DTR or RTS line of the radio's Standard COM port (FTDX10 menu PC KEYING).
/// The other line is held low so it can't trigger PTT.
public final class SerialKeyLine: KeyLine {
    public let port: SerialPort
    public let signal: KeyingSignal
    public var name: String { "\(signal.rawValue) on \((port.path as NSString).lastPathComponent)" }

    public init(path: String, signal: KeyingSignal) throws {
        port = SerialPort(path: path)
        self.signal = signal
        // Baud rate is irrelevant for line keying; open exclusively so nothing else can toggle the lines.
        try port.open(baud: 9600, stopBits: 1, exclusive: true, lineControlOnly: true)
        port.setDTR(false)
        port.setRTS(false)
    }

    /// Number of key-downs where reading the line back didn't show it raised.
    public private(set) var verifyFailures = 0
    private var reportedFailure = false

    public func setKey(_ down: Bool) {
        switch signal {
        case .dtr: port.setDTR(down)
        case .rts: port.setRTS(down)
        }
        guard down else { return }
        // Read the line back so a driver that ignores DTR/RTS shows up in Diagnostics.
        let lines = port.modemLines()
        let raised = signal == .dtr ? lines?.dtr : lines?.rts
        if raised != true {
            verifyFailures += 1
            if !reportedFailure {
                reportedFailure = true
                diag(.error, "keyer", "Set \(signal.rawValue) high on \(port.path) but the driver reports it is \(raised == nil ? "unreadable" : "still low")")
            }
        }
    }

    public func close() {
        port.setDTR(false)
        port.setRTS(false)
        port.close()
    }

    deinit { close() }
}

/// Records key transitions with timestamps. Used by tests and by "practice" (no radio) mode.
public final class RecordingKeyLine: KeyLine {
    public struct Transition { public let down: Bool; public let time: TimeInterval }
    public let name = "Practice (no transmitter)"
    private let lock = NSLock()
    private var _transitions: [Transition] = []
    private var _isDown = false
    public var onChange: ((Bool) -> Void)?

    public init() {}

    public func setKey(_ down: Bool) {
        lock.lock()
        if down != _isDown {
            _isDown = down
            _transitions.append(Transition(down: down, time: ProcessInfo.processInfo.systemUptime))
        }
        lock.unlock()
        onChange?(down)
    }

    public var transitions: [Transition] { lock.lock(); defer { lock.unlock() }; return _transitions }
    public var isDown: Bool { lock.lock(); defer { lock.unlock() }; return _isDown }
}

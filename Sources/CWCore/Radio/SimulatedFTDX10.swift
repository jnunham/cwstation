import Foundation

/// A fake FTDX10 CAT port. Used by unit tests and by the app's Demo mode (Settings → Radio → Demo radio)
/// so the interface can be exercised without hardware.
public final class SimulatedFTDX10: ByteTransport {
    public var onData: ((Data) -> Void)?
    public var onClose: ((String) -> Void)?

    public var frequencyHz = 14_062_000
    public var modeCode = "3"
    public var keySpeed = 22
    public var breakIn = true
    public var pitchCode = 30          // 600 Hz
    public var transmitting = false
    public var identification = "0761"
    /// When true the radio ignores everything, like a radio that has been switched off.
    public var silent = false
    public var responseDelay: TimeInterval = 0.005
    /// Every command received, for assertions in tests.
    public var received: [String] { lock.lock(); defer { lock.unlock() }; return _received }
    private var _received: [String] = []
    private let lock = NSLock()

    private let queue = DispatchQueue(label: "sim.ftdx10")
    private var buffer = ""
    private var closed = false

    public init() {}

    public func write(_ data: Data) throws {
        if closed { throw SerialError.closed }
        guard let s = String(data: data, encoding: .ascii) else { return }
        queue.async { self.consume(s) }
    }

    public func close() { closed = true }

    /// "Plug the cable back in": the transport factory calls this each time the port is opened.
    @discardableResult
    public func reopen() -> SimulatedFTDX10 {
        closed = false
        queue.sync { buffer = "" }
        return self
    }

    /// Simulates pulling the USB cable.
    public func unplug() {
        closed = true
        onClose?("device disconnected")
    }

    private func consume(_ s: String) {
        buffer += s
        let (cmds, rest) = YaesuCAT.split(buffer)
        buffer = rest
        for c in cmds {
            lock.lock(); _received.append(c + ";"); lock.unlock()
            if silent || closed { continue }
            if let reply = respond(to: c) {
                queue.asyncAfter(deadline: .now() + responseDelay) { [weak self] in
                    guard let self, !self.closed else { return }
                    self.onData?(Data(reply.utf8))
                }
            }
        }
    }

    private func respond(to c: String) -> String? {
        let cmd = String(c.prefix(2)), body = String(c.dropFirst(2))
        switch (cmd, body) {
        case ("ID", ""): return "ID\(identification);"
        case ("FA", ""): return String(format: "FA%09ld;", frequencyHz)
        case ("FA", _):
            guard body.count == 9, let hz = Int(body) else { return "?;" }
            frequencyHz = hz; return nil
        case ("MD", "0"): return "MD0\(modeCode);"
        case ("MD", _):
            guard body.count == 2 else { return "?;" }
            modeCode = String(body.last!); return nil
        case ("TX", ""): return transmitting ? "TX2;" : "TX0;"
        case ("KS", ""): return String(format: "KS%03ld;", keySpeed)
        case ("KS", _):
            guard let v = Int(body), (4...60).contains(v) else { return "?;" }
            keySpeed = v; return nil
        case ("BI", ""): return breakIn ? "BI1;" : "BI0;"
        case ("BI", _): breakIn = body == "1"; return nil
        case ("KP", ""): return String(format: "KP%02ld;", pitchCode)
        case ("AI", _): return nil
        default: return "?;"
        }
    }
}

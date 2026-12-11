import Darwin
import Foundation

/// Byte stream to a radio. Implemented by `SerialPort` and by `SimulatedFTDX10` for tests.
public protocol ByteTransport: AnyObject {
    var onData: ((Data) -> Void)? { get set }
    /// Called once if the device goes away or a read fails.
    var onClose: ((String) -> Void)? { get set }
    func write(_ data: Data) throws
    func close()
}

public enum SerialError: Error, LocalizedError {
    case open(String, Int32)
    case configure(String, Int32)
    case io(String, Int32)
    case lineControl(String, Int32)
    case closed

    public var errorDescription: String? {
        switch self {
        case .open(let p, let e):
            if e == EBUSY { return "\(p) is in use by another application. Quit other radio software (WSJT-X, WRL, flrig) and try again." }
            if e == EACCES { return "No permission to open \(p)." }
            if e == ENOENT { return "\(p) no longer exists. Is the radio switched on and the USB cable connected?" }
            return "Could not open \(p): \(String(cString: strerror(e)))"
        case .configure(let p, let e): return "Could not configure \(p): \(String(cString: strerror(e))) (error \(e))"
        case .io(let p, let e): return "Serial I/O error on \(p): \(String(cString: strerror(e)))"
        case .lineControl(let p, let e):
            return "\(p) doesn't allow DTR/RTS control (\(String(cString: strerror(e)))). It may not be the radio's Standard COM port; choose the keying port in Settings → Radio."
        case .closed: return "The serial port is closed."
        }
    }
}

/// Modem-control ioctls. Spelled out because Swift can't import the _IOW/_IOR function-like macros.
enum SerialIoctl {
    static let TIOCEXCL: UInt = 0x2000_740D   // _IO('t', 13)
    static let TIOCMGET: UInt = 0x4004_746A   // _IOR('t', 106, int)
    static let TIOCMBIC: UInt = 0x8004_746B   // _IOW('t', 107, int)
    static let TIOCMBIS: UInt = 0x8004_746C   // _IOW('t', 108, int)
    static let TIOCM_DTR: Int32 = 0x002
    static let TIOCM_RTS: Int32 = 0x004
    static let hardwareFlowControl: tcflag_t = 0x0003_0000   // CCTS_OFLOW | CRTS_IFLOW
}

/// POSIX serial port (8 data bits, no parity, configurable stop bits, no flow control).
///
/// Safety: DTR and RTS are cleared immediately after open, before any configuration, because on the
/// FTDX10's Standard COM port either line may be assigned to CW keying or PTT. HUPCL is set so the
/// driver drops both lines when the port closes, including when this process exits or crashes.
public final class SerialPort: ByteTransport {
    public let path: String
    public var onData: ((Data) -> Void)?
    public var onClose: ((String) -> Void)?

    private var fd: Int32 = -1
    private var readSource: DispatchSourceRead?
    private let queue: DispatchQueue
    private let lock = NSLock()

    public var isOpen: Bool { lock.lock(); defer { lock.unlock() }; return fd >= 0 }

    public init(path: String) {
        self.path = path
        self.queue = DispatchQueue(label: "serial.\(path)", qos: .userInitiated)
    }

    deinit { close() }

    /// Opens the port.
    /// - Parameter lineControlOnly: for a port used only to drive DTR/RTS (CW keying). Data settings
    ///   are then best-effort: some USB serial drivers refuse them on the second port of a dual UART,
    ///   and keying doesn't need them. Line control itself is verified and must work.
    public func open(baud: Int, stopBits: Int = 2, exclusive: Bool = true, lineControlOnly: Bool = false) throws {
        let f = Darwin.open(path, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard f >= 0 else { throw SerialError.open(path, errno) }
        // Lines low first, before anything else can happen.
        var bits = SerialIoctl.TIOCM_DTR | SerialIoctl.TIOCM_RTS
        let lineControlWorks = ioctl(f, SerialIoctl.TIOCMBIC, &bits) == 0
        let lineError = errno

        if exclusive && ioctl(f, SerialIoctl.TIOCEXCL) != 0 {
            let e = errno; Darwin.close(f); throw SerialError.open(path, e == 0 ? EBUSY : e)
        }

        if lineControlOnly {
            guard lineControlWorks else {
                Darwin.close(f)
                throw SerialError.lineControl(path, lineError)
            }
            // Ask the driver to drop DTR/RTS when the port closes (also on crash). Not fatal if refused:
            // close() clears both lines explicitly, and macOS ports default to HUPCL.
            var t = termios()
            if tcgetattr(f, &t) == 0 {
                t.c_cflag |= tcflag_t(CLOCAL | HUPCL)
                t.c_cflag &= ~SerialIoctl.hardwareFlowControl
                if tcsetattr(f, TCSANOW, &t) != 0 {
                    diag(.warning, "serial", "\(path): driver refused port settings (\(String(cString: strerror(errno)))); continuing, keying only needs DTR/RTS")
                }
            } else {
                diag(.warning, "serial", "\(path): couldn't read port settings (\(String(cString: strerror(errno)))); continuing")
            }
            _ = ioctl(f, SerialIoctl.TIOCMBIC, &bits)
            lock.lock(); fd = f; lock.unlock()
            diag(.info, "serial", "Opened \(path) for line control")
            return
        }

        var t = termios()
        guard tcgetattr(f, &t) == 0 else { let e = errno; Darwin.close(f); throw SerialError.configure(path, e) }
        cfmakeraw(&t)
        t.c_cflag |= tcflag_t(CLOCAL | CREAD | HUPCL)
        t.c_cflag &= ~SerialIoctl.hardwareFlowControl
        if stopBits == 2 { t.c_cflag |= tcflag_t(CSTOPB) } else { t.c_cflag &= ~tcflag_t(CSTOPB) }
        cfsetspeed(&t, speed_t(baud))
        guard tcsetattr(f, TCSANOW, &t) == 0 else { let e = errno; Darwin.close(f); throw SerialError.configure(path, e) }
        _ = ioctl(f, SerialIoctl.TIOCMBIC, &bits)   // some drivers re-assert on reconfigure
        tcflush(f, TCIOFLUSH)

        lock.lock(); fd = f; lock.unlock()

        let src = DispatchSource.makeReadSource(fileDescriptor: f, queue: queue)
        src.setEventHandler { [weak self] in self?.readAvailable() }
        readSource = src
        src.resume()
        diag(.info, "serial", "Opened \(path) at \(baud) baud, \(stopBits) stop bits")
    }

    private func readAvailable() {
        var buf = [UInt8](repeating: 0, count: 1024)
        let f = currentFD()
        guard f >= 0 else { return }
        let n = read(f, &buf, buf.count)
        if n > 0 {
            onData?(Data(buf[0..<n]))
        } else if n == 0 || (errno != EAGAIN && errno != EINTR) {
            let reason = n == 0 ? "device disconnected" : String(cString: strerror(errno))
            diag(.warning, "serial", "\(path): \(reason)")
            let cb = onClose
            close()
            cb?(reason)
        }
    }

    private func currentFD() -> Int32 { lock.lock(); defer { lock.unlock() }; return fd }

    public func write(_ data: Data) throws {
        let f = currentFD()
        guard f >= 0 else { throw SerialError.closed }
        try data.withUnsafeBytes { raw in
            var offset = 0
            var spins = 0
            while offset < raw.count {
                let n = Darwin.write(f, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if n > 0 { offset += n; continue }
                if errno == EAGAIN && spins < 100 { spins += 1; usleep(1000); continue }
                throw SerialError.io(path, errno)
            }
        }
    }

    // MARK: Modem lines

    public func setDTR(_ on: Bool) { setLine(SerialIoctl.TIOCM_DTR, on) }
    public func setRTS(_ on: Bool) { setLine(SerialIoctl.TIOCM_RTS, on) }

    @discardableResult
    private func setLine(_ line: Int32, _ on: Bool) -> Bool {
        let f = currentFD()
        guard f >= 0 else { return false }
        var bits = line
        return ioctl(f, on ? SerialIoctl.TIOCMBIS : SerialIoctl.TIOCMBIC, &bits) == 0
    }

    public func modemLines() -> (dtr: Bool, rts: Bool)? {
        let f = currentFD()
        guard f >= 0 else { return nil }
        var bits: Int32 = 0
        guard ioctl(f, SerialIoctl.TIOCMGET, &bits) == 0 else { return nil }
        return (bits & SerialIoctl.TIOCM_DTR != 0, bits & SerialIoctl.TIOCM_RTS != 0)
    }

    public func close() {
        lock.lock()
        let f = fd
        fd = -1
        let src = readSource
        readSource = nil
        lock.unlock()
        guard f >= 0 else { return }
        var bits = SerialIoctl.TIOCM_DTR | SerialIoctl.TIOCM_RTS
        _ = ioctl(f, SerialIoctl.TIOCMBIC, &bits)
        if let src {
            src.setCancelHandler { Darwin.close(f) }   // close only after the read handler can't run
            src.cancel()
        } else {
            Darwin.close(f)
        }
        diag(.info, "serial", "Closed \(path)")
    }
}

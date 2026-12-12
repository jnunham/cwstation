import Foundation

public enum OperatingMode: String, CaseIterable, Codable {
    case lsb = "LSB", usb = "USB", cw = "CW", cwR = "CW-R", fm = "FM", am = "AM"
    case rttyL = "RTTY-L", rttyU = "RTTY-U", dataL = "DATA-L", dataU = "DATA-U"
    case dataFM = "DATA-FM", fmN = "FM-N", amN = "AM-N", psk = "PSK", dataFMN = "DATA-FM-N"
    case unknown = "?"

    public var isCW: Bool { self == .cw || self == .cwR }
}

public struct RadioState: Equatable {
    public var frequencyHz: Int?
    public var mode: OperatingMode?
    public var transmitting: Bool?
    public var keyerWPM: Int?
    public var breakIn: Bool?
    /// CW pitch (sidetone / receive offset) in Hz, from KP.
    public var cwPitchHz: Int?
    public init() {}
}

/// What a radio model supports. Add a new conforming type to support another rig.
public protocol RadioProfile {
    var name: String { get }
    /// Answer to "ID;" (digits only).
    var identification: String { get }
    /// Baud rates to try, most likely first.
    var baudRates: [Int] { get }
    var stopBits: Int { get }
    var keyerSpeedRange: ClosedRange<Int> { get }
    var frequencyRangeHz: ClosedRange<Int> { get }
    func modeCode(_ mode: OperatingMode) -> String?
    func mode(fromCode code: String) -> OperatingMode
    /// Where the menu for USB keying lives, shown in setup instructions.
    var keyingMenuHint: String { get }
}

/// One parsed answer from a Yaesu "new CAT" radio.
public enum CATAnswer: Equatable {
    case frequencyA(Int)
    case modeMain(String)
    case transmit(Int)          // 0 = RX, 1 = CAT TX, 2 = radio TX
    case keySpeed(Int)
    case breakIn(Bool)
    case cwPitch(Int)           // Hz
    case identification(String)
    case information(frequencyHz: Int, modeCode: String)
    case rejected               // "?;" — command not accepted
    case other(String)

    /// Two-letter prefix used to match an answer to the read command that requested it.
    public var prefix: String? {
        switch self {
        case .frequencyA: return "FA"
        case .modeMain: return "MD"
        case .transmit: return "TX"
        case .keySpeed: return "KS"
        case .breakIn: return "BI"
        case .cwPitch: return "KP"
        case .identification: return "ID"
        case .information: return "IF"
        case .rejected: return nil
        case .other(let s): return s.count >= 2 ? String(s.prefix(2)) : nil
        }
    }
}

/// Command builders and answer parser shared by Yaesu radios using the semicolon-terminated protocol.
/// Formats verified against the FTDX10 CAT Operation Reference Manual.
public enum YaesuCAT {
    public static let readID = "ID;"
    public static let readFrequencyA = "FA;"
    public static let readMode = "MD0;"
    public static let readTransmit = "TX;"
    public static let readKeySpeed = "KS;"
    public static let readBreakIn = "BI;"
    /// CW pitch: answer KP00…KP75 = 300…1050 Hz in 10 Hz steps.
    public static let readPitch = "KP;"
    public static let readInformation = "IF;"
    public static let autoInformationOff = "AI0;"

    public static func setFrequencyA(_ hz: Int) -> String { String(format: "FA%09ld;", hz) }
    public static func setMode(code: String) -> String { "MD0\(code);" }
    public static func setKeySpeed(_ wpm: Int) -> String { String(format: "KS%03ld;", wpm) }
    public static func setBreakIn(_ on: Bool) -> String { on ? "BI1;" : "BI0;" }

    /// Splits a receive buffer into complete answers; returns the unconsumed remainder.
    public static func split(_ buffer: String) -> (answers: [String], rest: String) {
        var parts = buffer.components(separatedBy: ";")
        let rest = parts.removeLast()
        return (parts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }, rest)
    }

    /// Parses one answer without its terminating ";".
    public static func parse(_ s: String) -> CATAnswer {
        if s == "?" { return .rejected }
        guard s.count >= 2 else { return .other(s) }
        let cmd = String(s.prefix(2)), body = String(s.dropFirst(2))
        switch cmd {
        case "FA":
            if body.count == 9, let hz = Int(body) { return .frequencyA(hz) }
        case "MD":
            if body.count == 2, body.first == "0" { return .modeMain(String(body.last!)) }
        case "TX":
            if body.count == 1, let v = Int(body) { return .transmit(v) }
        case "KS":
            if body.count == 3, let v = Int(body) { return .keySpeed(v) }
        case "BI":
            if body == "0" || body == "1" { return .breakIn(body == "1") }
        case "KP":
            if body.count == 2, let v = Int(body), (0...75).contains(v) { return .cwPitch(300 + 10 * v) }
        case "ID":
            if !body.isEmpty { return .identification(body) }
        case "IF":
            // P1 memory ch (3) | P2 freq (9) | P3 clarifier (5) | P4 | P5 | P6 mode (1) | …
            let c = Array(body)
            if c.count >= 20, let hz = Int(String(c[3..<12])) { return .information(frequencyHz: hz, modeCode: String(c[19])) }
        default: break
        }
        return .other(s)
    }
}

import Foundation

/// Yaesu FTDX10, from the FTDX10 CAT Operation Reference Manual.
///
/// CW transmit notes (why this app keys over the Standard COM port instead of CAT):
/// * `KY` only plays stored memories (KY1–5 keyer memories, KY6–9/KYA message memories). Free text
///   needs `KM` to load ≤ 50 characters first.
/// * The manual documents no command that stops `KY` playback once it starts.
/// * The Standard COM port's DTR or RTS line can key CW directly (menu CW SETTING → PC KEYING),
///   so the app controls every element and can stop within a millisecond.
public struct FTDX10Profile: RadioProfile {
    public init() {}
    public let name = "Yaesu FTDX10"
    public let identification = "0761"
    // CAT RATE menu offers 4800/9600/19200/38400.
    public let baudRates = [38400, 4800, 9600, 19200]
    // Sending 2 stop bits is harmless to a receiver expecting 1, and correct if it expects 2.
    public let stopBits = 2
    public let keyerSpeedRange = 4...60
    public let frequencyRangeHz = 30_000...75_000_000
    public let keyingMenuHint = "MENU → OPERATION SETTING → CW SETTING → PC KEYING (02-16): set to DTR"

    private static let codes: [(OperatingMode, String)] = [
        (.lsb, "1"), (.usb, "2"), (.cw, "3"), (.fm, "4"), (.am, "5"), (.rttyL, "6"), (.cwR, "7"),
        (.dataL, "8"), (.rttyU, "9"), (.dataFM, "A"), (.fmN, "B"), (.dataU, "C"), (.amN, "D"),
        (.psk, "E"), (.dataFMN, "F"),
    ]

    public func modeCode(_ mode: OperatingMode) -> String? { Self.codes.first { $0.0 == mode }?.1 }
    public func mode(fromCode code: String) -> OperatingMode { Self.codes.first { $0.1 == code }?.0 ?? .unknown }
}

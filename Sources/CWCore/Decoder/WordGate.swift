import Foundation

/// Decides which decoded words are reliable enough to show. Mirrors `WordGate` in
/// Tools/decoder_quality.py.
///
/// Each character arrives with the mean signal-to-noise of its marks (dB above the detector's noise
/// level) and how far its elements were from ideal dit/dah lengths. A word is shown only when the
/// whole word is in:
/// * Known words, callsigns, park references, numbers and contest exchanges need a moderate signal.
/// * Anything else needs a clean, strong signal with tidy timing.
/// * Short runs of E/T/I/A/N/M/S (what noise and static decode as) need a very strong signal.
///
/// `squelch`: 0 = off (show everything as it's decoded), 2 = default, 10 = only solid copy.
public final class WordGate {
    public var squelch: Double
    /// Accepted text, a word at a time (word + " "), or characters as they come when squelch is off.
    public var onText: ((String) -> Void)?
    /// The word being decoded right now (not yet judged), for showing dimmed.
    public var onPending: ((String) -> Void)?

    private var chars: [(ch: String, snr: Double, timingError: Double)] = []

    public init(squelch: Double = 2) { self.squelch = squelch }

    public func character(_ ch: String, snr: Double, timingError: Double) {
        if squelch <= 0 { onText?(ch); return }
        chars.append((ch, snr, timingError))
        onPending?(chars.map(\.ch).joined())
    }

    public func space() {
        if squelch <= 0 { onText?(" "); return }
        guard !chars.isEmpty else { return }
        let word = chars.map(\.ch).joined()
        if Self.accept(chars, squelch: squelch) {
            onText?(word.replacingOccurrences(of: "*", with: "") + " ")
        }
        chars.removeAll()
        onPending?("")
    }

    /// Judge whatever is pending (e.g. on a change of station).
    public func flush() { space() }

    // MARK: Rules

    static func accept(_ chars: [(ch: String, snr: Double, timingError: Double)], squelch q: Double) -> Bool {
        if q <= 0 { return true }
        let word = chars.map(\.ch).joined()
        let n = Double(chars.count)
        let unknown = Double(word.filter { $0 == "*" }.count)
        let snr = chars.map(\.snr).reduce(0, +) / n
        let terr = chars.map(\.timingError).reduce(0, +) / n
        if unknown > 0 && (unknown / n > 0.25 || n <= 3) { return false }
        if isPlausible(word) { return snr >= 2 + 0.7 * q && terr <= 0.45 }
        if n <= 3 && word.allSatisfy({ noisy.contains($0) }) && snr < 13 + q { return false }
        return snr >= 6 + q && terr <= 0.30
    }

    static let noisy: Set<Character> = Set("ETIANMS")

    static let vocabulary: Set<String> = Set("""
    CQ DE K KN BK SK AR TU TNX TKS 73 72 88 GM GA GE GN UR RST NAME QTH RIG ANT PWR WX HR ES FB OM YL XYL
    DR OP AGN PSE QSL QRZ QRL QRM QRN QSB QRP QRO QRS QRQ QSY QSO QRT QRV QRX QRU QSK CFM CUL BURO LOTW EQSL
    POTA SOTA WWFF IOTA TEST CONTEST NR R RR ROGER ABT ALL BTU CPY COPY FER GUD HPE HW INFO MNI NIL NW SRI
    TEMP WID WKD WRK YRS VY 5NN 599 59 579 589 559 569 549 539 529 449 TU DX P2P REF PARK SIG HI
    UP DN DWN TIA <BT> <AR> <SK> <KN> <BK> <AS>
    """.split(whereSeparator: { $0 == " " || $0 == "\n" }).map(String.init))

    static let regions: Set<String> = Set("""
    AL AK AZ AR CA CO CT DE FL GA HI ID IL IN IA KS KY LA ME MD MA MI MN MS MO MT NE NV NH NJ NM NY NC ND OH OK OR
    PA RI SC SD TN TX UT VT VA WA WV WI WY DC AB BC MB NB NL NS ON PE QC SK NT NU YT
    """.split(whereSeparator: { $0 == " " || $0 == "\n" }).map(String.init))

    private static let callsign = try! NSRegularExpression(pattern: "^([A-Z0-9]{1,3}/)?[A-Z]{0,2}[0-9]?[A-Z]{1,2}[0-9][A-Z0-9]{0,3}[A-Z](/[A-Z0-9]{1,4})?$")
    private static let park = try! NSRegularExpression(pattern: "^[A-Z]{1,2}-?[0-9]{4,5}$")
    private static let number = try! NSRegularExpression(pattern: "^[0-9NTOA]{1,4}$")   // incl. cut numbers

    static func isPlausible(_ raw: String) -> Bool {
        let w = raw.trimmingCharacters(in: CharacterSet(charactersIn: "?/.,="))
        guard !w.isEmpty else { return raw.contains("?") }      // "?" alone = "repeat" in contests
        if vocabulary.contains(w) || regions.contains(w) { return true }
        if matches(callsign, w) || matches(park, w) { return true }
        if matches(number, w) && w.contains(where: \.isNumber) { return true }
        return w.allSatisfy(\.isNumber)
    }

    private static func matches(_ re: NSRegularExpression, _ s: String) -> Bool {
        re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }
}

import Foundation

/// Timing settings for transmitted CW.
public struct SendTiming: Equatable, Codable {
    /// Character speed in WPM (PARIS standard: one dit = 1.2 / wpm seconds).
    public var wpm: Double
    /// Effective (Farnsworth) speed. Equal to `wpm` for normal spacing.
    public var effectiveWPM: Double
    /// Extra inter-character space in dit units, added on top of the standard 3 (operator preference).
    public var extraCharacterSpace: Double
    /// Dah length in dits. 3.0 is standard; some operators like 3.2–3.4 ("heavier" weight).
    public var dahRatio: Double

    public init(wpm: Double = 22, effectiveWPM: Double? = nil, extraCharacterSpace: Double = 0, dahRatio: Double = 3.0) {
        self.wpm = wpm
        self.effectiveWPM = effectiveWPM ?? wpm
        self.extraCharacterSpace = extraCharacterSpace
        self.dahRatio = dahRatio
    }

    public var ditSeconds: Double { 1.2 / max(5, min(60, wpm)) }

    /// Farnsworth gap unit (ARRL formula). Equals the dit when effective speed == character speed.
    public var gapUnitSeconds: Double {
        let c = max(5, min(60, wpm)), s = max(5, min(c, effectiveWPM))
        if s >= c { return ditSeconds }
        let ta = (60 * c - 37.2 * s) / (c * s)   // total delay for one word, seconds
        return ta / 19
    }
}

/// A key-down or key-up interval.
public struct KeyEvent: Equatable {
    public let down: Bool
    public let seconds: Double
}

public enum MorseTiming {
    /// Key events for one token (no trailing space). The keyer inserts gaps between tokens.
    public static func events(forPattern pattern: String, timing: SendTiming) -> [KeyEvent] {
        let dit = timing.ditSeconds
        var out: [KeyEvent] = []
        for (i, el) in pattern.enumerated() {
            if i > 0 { out.append(KeyEvent(down: false, seconds: dit)) }
            out.append(KeyEvent(down: true, seconds: el == "-" ? dit * timing.dahRatio : dit))
        }
        return out
    }

    /// Gap after a character, before the next character in the same word.
    public static func characterGap(_ t: SendTiming) -> Double { 3 * t.gapUnitSeconds + t.extraCharacterSpace * t.ditSeconds }
    /// Gap that a word space adds *on top of* the character gap already sent (7 units total).
    public static func wordGapExtra(_ t: SendTiming) -> Double { 4 * t.gapUnitSeconds }

    /// Total duration of a text at the given timing; used for queue time estimates and tests.
    public static func duration(of text: String, timing: SendTiming) -> Double {
        let toks = MorseCode.tokenize(text).tokens
        var total = 0.0
        for (i, t) in toks.enumerated() {
            if let p = t.pattern {
                total += events(forPattern: p, timing: timing).reduce(0) { $0 + $1.seconds }
                if i < toks.count - 1 { total += characterGap(timing) }
            } else {
                total += wordGapExtra(timing)
            }
        }
        return total
    }
}

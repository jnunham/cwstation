import Foundation

/// Morse alphabet, prosigns, and conversion between text and element patterns.
public enum MorseCode {
    /// Character → pattern ("." dit, "-" dah).
    public static let table: [Character: String] = [
        "A": ".-", "B": "-...", "C": "-.-.", "D": "-..", "E": ".", "F": "..-.", "G": "--.",
        "H": "....", "I": "..", "J": ".---", "K": "-.-", "L": ".-..", "M": "--", "N": "-.",
        "O": "---", "P": ".--.", "Q": "--.-", "R": ".-.", "S": "...", "T": "-", "U": "..-",
        "V": "...-", "W": ".--", "X": "-..-", "Y": "-.--", "Z": "--..",
        "0": "-----", "1": ".----", "2": "..---", "3": "...--", "4": "....-",
        "5": ".....", "6": "-....", "7": "--...", "8": "---..", "9": "----.",
        ".": ".-.-.-", ",": "--..--", "?": "..--..", "/": "-..-.", "=": "-...-",
        "+": ".-.-.", "-": "-....-", "'": ".----.", "(": "-.--.", ")": "-.--.-",
        ":": "---...", ";": "-.-.-.", "\"": ".-..-.", "@": ".--.-.", "!": "-.-.--",
    ]

    /// Prosigns written as <XX> in transmit text. Sent as one run-together character.
    public static let prosigns: [String: String] = [
        "AR": ".-.-.", "SK": "...-.-", "BT": "-...-", "KN": "-.--.", "BK": "-...-.-",
        "AS": ".-...", "CT": "-.-.-", "HH": "........", "SN": "...-.", "VE": "...-.",
    ]

    /// Pattern → displayed text for the decoder. Prosigns that collide with a punctuation
    /// pattern keep the more common amateur reading (= is shown as <BT>, + as <AR>, ( as <KN>).
    public static let reverse: [String: String] = {
        var r: [String: String] = [:]
        for (c, p) in table { r[p] = String(c) }
        r["-...-"] = "<BT>"; r[".-.-."] = "<AR>"; r["-.--."] = "<KN>"
        r["...-.-"] = "<SK>"; r["-...-.-"] = "<BK>"; r[".-..."] = "<AS>"
        r["........"] = "<HH>"; r["-.-.-"] = "<CT>"
        return r
    }()

    public static func decode(_ pattern: String) -> String? { reverse[pattern] }

    /// One sendable unit of transmit text.
    public struct Token: Equatable {
        public let display: String   // what the operator sees ("A", "<SK>", " ")
        public let pattern: String?  // nil for a word space
    }

    /// Splits transmit text into tokens. `<SK>` style prosigns are recognised; unknown characters
    /// are dropped (and reported) rather than sent as garbage.
    public static func tokenize(_ text: String) -> (tokens: [Token], rejected: [Character]) {
        var tokens: [Token] = []
        var rejected: [Character] = []
        let chars = Array(text.uppercased())
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c == "<", let close = chars[i...].firstIndex(of: ">"), close - i <= 4 {
                let name = String(chars[(i + 1)..<close])
                if let p = prosigns[name] {
                    tokens.append(Token(display: "<\(name)>", pattern: p))
                    i = close + 1
                    continue
                }
            }
            if c == " " || c == "\n" || c == "\t" {
                if tokens.last?.pattern != nil { tokens.append(Token(display: " ", pattern: nil)) }
            } else if let p = table[c] {
                tokens.append(Token(display: String(c), pattern: p))
            } else {
                rejected.append(c)
            }
            i += 1
        }
        return (tokens, rejected)
    }
}

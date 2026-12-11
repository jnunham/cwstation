import Foundation

public struct Macro: Identifiable, Codable, Equatable {
    public var id: UUID
    public var label: String
    public var text: String
    /// 1…12 for F1…F12, nil for no shortcut.
    public var functionKey: Int?

    public init(id: UUID = UUID(), label: String, text: String, functionKey: Int? = nil) {
        self.id = id; self.label = label; self.text = text; self.functionKey = functionKey
    }
}

/// Values substituted into macros. Variable names are written in braces: {CALL}, {MYCALL}, …
public struct MacroContext: Codable, Equatable {
    public var myCall = ""
    public var myName = ""
    public var myQTH = ""
    public var myState = ""
    public var myPark = ""
    public var theirCall = ""
    public var theirName = ""
    public var report = "5NN"
    public init() {}

    public var values: [String: String] {
        [
            "MYCALL": myCall, "NAME": myName, "MYNAME": myName, "QTH": myQTH, "STATE": myState,
            "PARK": myPark, "MYPARK": myPark, "CALL": theirCall, "THEIRNAME": theirName,
            "RST": report, "REPORT": report,
        ]
    }
}

public enum MacroExpander {
    public static let variables = ["MYCALL", "CALL", "RST", "PARK", "NAME", "QTH", "STATE", "THEIRNAME"]

    /// What to call a variable when telling the operator it's empty.
    public static func friendlyName(_ v: String) -> String {
        switch v {
        case "MYCALL": return "your callsign (My call)"
        case "CALL": return "their callsign (Their call)"
        case "RST", "REPORT": return "the signal report (RST)"
        case "PARK", "MYPARK": return "your park (My park)"
        case "NAME", "MYNAME": return "your name (Settings → Station)"
        case "QTH": return "your QTH (Settings → Station)"
        case "STATE": return "your state (State)"
        case "THEIRNAME": return "their name (Name)"
        default: return "{\(v)}, which isn't a known variable"
        }
    }

    /// Expands {VARIABLES}. Returns the text and the names of variables that were empty or unknown,
    /// so the UI can warn before sending "TU  73" with a missing callsign.
    public static func expand(_ template: String, context: MacroContext) -> (text: String, missing: [String]) {
        let values = context.values
        var out = ""
        var missing: [String] = []
        var i = template.startIndex
        while i < template.endIndex {
            if template[i] == "{", let close = template[i...].firstIndex(of: "}") {
                let name = template[template.index(after: i)..<close].uppercased()
                if let v = values[name], !v.isEmpty {
                    out += v.uppercased()
                } else {
                    missing.append(name)
                }
                i = template.index(after: close)
            } else {
                out.append(template[i])
                i = template.index(after: i)
            }
        }
        // Collapse double spaces left by empty variables.
        while out.contains("  ") { out = out.replacingOccurrences(of: "  ", with: " ") }
        return (out.trimmingCharacters(in: .whitespaces), missing)
    }

    public static let defaults: [Macro] = [
        Macro(label: "CQ POTA", text: "CQ POTA CQ POTA DE {MYCALL} {MYCALL} K", functionKey: 1),
        Macro(label: "CQ", text: "CQ CQ CQ DE {MYCALL} {MYCALL} K", functionKey: 2),
        Macro(label: "My call", text: "{MYCALL}", functionKey: 3),
        Macro(label: "Report", text: "{CALL} TU UR {RST} {RST} {STATE} {STATE} <BK>", functionKey: 4),
        Macro(label: "TU", text: "<BK> TU {RST} 73 <SK> EE", functionKey: 5),
        Macro(label: "QRZ", text: "QRZ? DE {MYCALL} K", functionKey: 6),
        Macro(label: "AGN", text: "AGN? AGN?", functionKey: 7),
        Macro(label: "73", text: "TU {CALL} 73 DE {MYCALL} <SK> EE", functionKey: 8),
        Macro(label: "QTH", text: "QTH {QTH} {QTH} PARK {PARK} {PARK}", functionKey: 9),
        Macro(label: "Park", text: "{PARK} {PARK}", functionKey: 10),
    ]
}

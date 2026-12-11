import XCTest
@testable import CWCore

final class MorseTests: XCTestCase {
    func testTokenizeLettersSpacesAndProsigns() {
        let (tokens, rejected) = MorseCode.tokenize("cq de w1aw <SK>  k~")
        XCTAssertEqual(tokens.map(\.display), ["C", "Q", " ", "D", "E", " ", "W", "1", "A", "W", " ", "<SK>", " ", "K"])
        XCTAssertEqual(tokens.first { $0.display == "<SK>" }?.pattern, "...-.-")
        XCTAssertEqual(rejected, ["~"])
    }

    func testUnknownProsignFallsBackToCharacters() {
        let (tokens, rejected) = MorseCode.tokenize("<ZZ>")
        XCTAssertEqual(tokens.map(\.display), ["Z", "Z"])
        XCTAssertEqual(rejected, ["<", ">"])
    }

    func testReverseTableShowsProsigns() {
        XCTAssertEqual(MorseCode.decode("-...-"), "<BT>")
        XCTAssertEqual(MorseCode.decode("...-.-"), "<SK>")
        XCTAssertEqual(MorseCode.decode("-.-"), "K")
    }

    func testParisIsFiftyUnits() {
        // "PARIS " is 50 dit units by definition; at 20 WPM one word takes 3 s.
        let t = SendTiming(wpm: 20)
        let paris = MorseTiming.duration(of: "PARIS", timing: t) + MorseTiming.characterGap(t) + MorseTiming.wordGapExtra(t)
        XCTAssertEqual(paris, 3.0, accuracy: 1e-9)
    }

    func testFarnsworthStretchesGapsOnly() {
        let normal = SendTiming(wpm: 20), farns = SendTiming(wpm: 20, effectiveWPM: 10)
        XCTAssertEqual(normal.ditSeconds, farns.ditSeconds)
        XCTAssertGreaterThan(MorseTiming.characterGap(farns), MorseTiming.characterGap(normal))
        // One PARIS word at 10 WPM effective takes 6 s.
        let word = MorseTiming.duration(of: "PARIS", timing: farns) + MorseTiming.characterGap(farns) + MorseTiming.wordGapExtra(farns)
        XCTAssertEqual(word, 6.0, accuracy: 1e-6)
    }

    func testDahRatio() {
        let ev = MorseTiming.events(forPattern: ".-", timing: SendTiming(wpm: 20, dahRatio: 3.2))
        XCTAssertEqual(ev.count, 3)
        XCTAssertEqual(ev[2].seconds / ev[0].seconds, 3.2, accuracy: 1e-9)
    }
}

final class MacroTests: XCTestCase {
    func testExpandsVariablesAndReportsMissing() {
        var ctx = MacroContext()
        ctx.myCall = "k1abc"; ctx.myPark = "US-1234"
        let (text, missing) = MacroExpander.expand("{CALL} TU UR {RST} DE {MYCALL} AT {PARK} <BK>", context: ctx)
        XCTAssertEqual(text, "TU UR 5NN DE K1ABC AT US-1234 <BK>")
        XCTAssertEqual(missing, ["CALL"])
    }

    func testDefaultMacrosHaveUniqueFunctionKeys() {
        let keys = MacroExpander.defaults.compactMap(\.functionKey)
        XCTAssertEqual(keys.count, Set(keys).count)
    }
}

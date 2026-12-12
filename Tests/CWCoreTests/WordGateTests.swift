import XCTest
@testable import CWCore

final class WordGateTests: XCTestCase {
    private func run(_ word: String, snr: Double, terr: Double = 0.1, squelch: Double = 3) -> String {
        let g = WordGate(squelch: squelch)
        var out = ""
        g.onText = { out += $0 }
        for ch in word { g.character(String(ch), snr: snr, timingError: terr) }
        g.space()
        return out
    }

    func testPlausibleWords() {
        for w in ["CQ", "W1AW", "K8ABC/P", "VE3XYZ", "5NN", "599", "MI", "ON", "US-1234", "K-4567", "73", "TU", "1T", "2A"] {
            XCTAssertTrue(WordGate.isPlausible(w), w)
        }
        for w in ["ETE", "XQZJ", "TTIOI", "WJEAR"] { XCTAssertFalse(WordGate.isPlausible(w), w) }
    }

    func testKnownWordsNeedOnlyModerateSignal() {
        XCTAssertEqual(run("CQ", snr: 8), "CQ ")
        XCTAssertEqual(run("W1AW", snr: 8), "W1AW ")
        XCTAssertEqual(run("CQ", snr: 3), "", "too weak")
        XCTAssertEqual(run("?", snr: 6), "? ", "a lone ? is a contest repeat request")
    }

    func testNoiseLikeWordsAreHidden() {
        XCTAssertEqual(run("ETE", snr: 12), "")
        XCTAssertEqual(run("TTIOI", snr: 8), "")
        XCTAssertEqual(run("E", snr: 10), "", "a lone E is what noise decodes as")
        XCTAssertEqual(run("ETE", snr: 20), "ETE ", "a very strong signal is believed")
    }

    func testUnknownCharacters() {
        XCTAssertEqual(run("C*Q", snr: 20), "")
        XCTAssertEqual(run("HELLO*THERE", snr: 20), "HELLOTHERE ")
    }

    func testBadTimingHidesUnknownWords() {
        XCTAssertEqual(run("RIGAA", snr: 15, terr: 0.5), "")
        XCTAssertEqual(run("RIGAA", snr: 15, terr: 0.1), "RIGAA ")
    }

    func testSquelchLevels() {
        XCTAssertEqual(run("ETE", snr: 0, squelch: 0), "ETE ", "squelch off shows everything")
        XCTAssertEqual(run("CQ", snr: 8, squelch: 3), "CQ ")
        XCTAssertEqual(run("CQ", snr: 7, squelch: 8), "", "high squelch wants a stronger signal")
    }

    func testPendingWordReported() {
        let g = WordGate(squelch: 3)
        var pending: [String] = []
        g.onPending = { pending.append($0) }
        g.character("C", snr: 10, timingError: 0.1)
        g.character("Q", snr: 10, timingError: 0.1)
        g.space()
        XCTAssertEqual(pending, ["C", "CQ", ""])
    }
}

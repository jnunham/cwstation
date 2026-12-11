import XCTest
@testable import CWCore

final class KeyerTests: XCTestCase {
    private func waitUntil(_ timeout: TimeInterval, _ cond: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end { if cond() { return true }; usleep(2000) }
        return cond()
    }

    func testSendsCorrectElementsWithAccurateTiming() {
        let line = RecordingKeyLine()
        let keyer = CWKeyer(keyLine: line, timing: SendTiming(wpm: 40))
        defer { keyer.shutdown() }
        keyer.enqueue("PARIS")
        XCTAssertTrue(waitUntil(5) { !keyer.snapshot.isSending })
        let t = line.transitions
        XCTAssertEqual(t.filter(\.down).count, 14, "PARIS has 14 elements")   // P4 A2 R3 I2 S3
        XCTAssertFalse(line.isDown)
        // Mark lengths should be dits (30 ms) or dahs (90 ms) within a few ms.
        var marks: [Double] = []
        for i in stride(from: 0, to: t.count - 1, by: 2) where t[i].down { marks.append(t[i + 1].time - t[i].time) }
        // Shared CI virtual machines occasionally stall a thread; allow one outlier there, none locally.
        let allowedOutliers = ProcessInfo.processInfo.environment["CI"] == nil ? 0 : 1
        let outliers = marks.filter { min(abs($0 - 0.03), abs($0 - 0.09)) > 0.006 }
        XCTAssertLessThanOrEqual(outliers.count, allowedOutliers, "off-time elements (ms): \(outliers.map { Int($0 * 1000) })")
        XCTAssertEqual(keyer.snapshot.sent, "PARIS")
    }

    func testStopKeysUpImmediatelyAndClearsQueue() {
        let line = RecordingKeyLine()
        let keyer = CWKeyer(keyLine: line, timing: SendTiming(wpm: 10))   // 360 ms dahs
        defer { keyer.shutdown() }
        keyer.enqueue("TTTTTTTTTT")
        XCTAssertTrue(waitUntil(2) { line.isDown })
        let before = ProcessInfo.processInfo.systemUptime
        keyer.stop()
        XCTAssertFalse(line.isDown, "stop() must drop the key line synchronously")
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - before, 0.005)
        XCTAssertEqual(keyer.snapshot.pending, "")
        // And it must stay up: the keyer thread must not re-key after the stop.
        usleep(600_000)
        XCTAssertFalse(line.isDown)
        XCTAssertEqual(line.transitions.last?.down, false)
        XCTAssertFalse(keyer.snapshot.isSending)
    }

    func testEditingPendingTextChangesWhatIsSent() {
        let line = RecordingKeyLine()
        let keyer = CWKeyer(keyLine: line, timing: SendTiming(wpm: 40))
        defer { keyer.shutdown() }
        keyer.enqueue("EEEEEEEEEEEEEEEEEEEE")
        XCTAssertTrue(waitUntil(1) { !keyer.snapshot.sent.isEmpty })
        keyer.setPending("T")
        XCTAssertTrue(waitUntil(3) { !keyer.snapshot.isSending })
        XCTAssertTrue(keyer.snapshot.sent.hasSuffix("T"))
        XCTAssertLessThan(keyer.snapshot.sent.count, 10)
    }

    func testProsignSentAsOneCharacter() {
        let line = RecordingKeyLine()
        let keyer = CWKeyer(keyLine: line, timing: SendTiming(wpm: 40))
        defer { keyer.shutdown() }
        keyer.enqueue("<SK>")
        XCTAssertTrue(waitUntil(3) { !keyer.snapshot.isSending })
        XCTAssertEqual(line.transitions.filter(\.down).count, 6)   // ...-.-
        XCTAssertEqual(keyer.snapshot.sent, "<SK>")
    }

    func testWatchdogForcesKeyUpWhenKeyerThreadStalls() {
        let line = RecordingKeyLine()
        let keyer = CWKeyer(keyLine: line, timing: SendTiming(wpm: 60))   // watchdog limit 0.5 s
        defer { keyer.shutdown() }
        keyer.testStallAfterKeyDown = 3
        let fired = expectation(description: "watchdog")
        keyer.onWatchdog = { fired.fulfill() }
        keyer.enqueue("T")
        XCTAssertTrue(waitUntil(0.3) { line.isDown })
        wait(for: [fired], timeout: 1.0)
        XCTAssertFalse(line.isDown, "watchdog must drop the key even though the keyer thread is stuck")
        XCTAssertLessThan(line.transitions.last!.time - line.transitions.first!.time, 0.6)
    }

    func testUnknownCharactersAreSkipped() {
        let line = RecordingKeyLine()
        let keyer = CWKeyer(keyLine: line, timing: SendTiming(wpm: 40))
        defer { keyer.shutdown() }
        keyer.enqueue("E~E")
        XCTAssertTrue(waitUntil(2) { !keyer.snapshot.isSending })
        XCTAssertEqual(keyer.snapshot.sent, "EE")
    }
}

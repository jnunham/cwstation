import XCTest
@testable import CWCore

final class YaesuCATParserTests: XCTestCase {
    func testCommandFormats() {
        XCTAssertEqual(YaesuCAT.setFrequencyA(14_062_500), "FA014062500;")
        XCTAssertEqual(YaesuCAT.setKeySpeed(7), "KS007;")
        XCTAssertEqual(YaesuCAT.setMode(code: "7"), "MD07;")
    }

    func testParseAnswers() {
        XCTAssertEqual(YaesuCAT.parse("FA014062500"), .frequencyA(14_062_500))
        XCTAssertEqual(YaesuCAT.parse("MD03"), .modeMain("3"))
        XCTAssertEqual(YaesuCAT.parse("TX2"), .transmit(2))
        XCTAssertEqual(YaesuCAT.parse("KS025"), .keySpeed(25))
        XCTAssertEqual(YaesuCAT.parse("BI1"), .breakIn(true))
        XCTAssertEqual(YaesuCAT.parse("ID0761"), .identification("0761"))
        XCTAssertEqual(YaesuCAT.parse("KP30"), .cwPitch(600))
        XCTAssertEqual(YaesuCAT.parse("KP75"), .cwPitch(1050))
        XCTAssertEqual(YaesuCAT.parse("?"), .rejected)
        XCTAssertEqual(YaesuCAT.parse("IF001014062500+000000300000"), .information(frequencyHz: 14_062_500, modeCode: "3"))
    }

    func testSplitKeepsPartialAnswer() {
        let (a, rest) = YaesuCAT.split("FA014062500;MD03;KS0")
        XCTAssertEqual(a, ["FA014062500", "MD03"])
        XCTAssertEqual(rest, "KS0")
    }

    func testFTDX10ModeCodes() {
        let p = FTDX10Profile()
        XCTAssertEqual(p.modeCode(.cw), "3")
        XCTAssertEqual(p.modeCode(.cwR), "7")
        XCTAssertEqual(p.mode(fromCode: "C"), .dataU)
        XCTAssertEqual(p.mode(fromCode: "Z"), .unknown)
    }
}

final class CATControllerTests: XCTestCase {
    private func makeController(_ sim: SimulatedFTDX10, ports: [SerialPortInfo]? = nil) -> CATController {
        let list = ports ?? [SerialPortInfo(path: "/dev/cu.sim0", vendorID: 0x10C4, productID: 0xEA70, usbSerial: "A", interfaceNumber: 0),
                             SerialPortInfo(path: "/dev/cu.sim1", vendorID: 0x10C4, productID: 0xEA70, usbSerial: "A", interfaceNumber: 1)]
        let c = CATController(profile: FTDX10Profile(), transportFactory: { path, _, _ in
            XCTAssertNotEqual(path, "/dev/cu.sim1", "Discovery must never open the keying port")
            return sim.reopen()
        }, portLister: { list })
        c.pollInterval = 0.05
        c.responseTimeout = 0.1
        return c
    }

    private func wait(for c: CATController, timeout: TimeInterval = 2, until predicate: @escaping (CATController.State, RadioState) -> Bool) -> Bool {
        let exp = expectation(description: "state")
        var state = CATController.State.disconnected, radio = RadioState()
        let lock = NSLock()
        var fulfilled = false
        func check() {
            lock.lock(); defer { lock.unlock() }
            if !fulfilled && predicate(state, radio) { fulfilled = true; exp.fulfill() }
        }
        c.onStateChange = { s in lock.lock(); state = s; lock.unlock(); check() }
        c.onRadioState = { r in lock.lock(); radio = r; lock.unlock(); check() }
        return XCTWaiter().wait(for: [exp], timeout: timeout) == .completed
    }

    func testConnectsAndReadsState() {
        let sim = SimulatedFTDX10()
        sim.frequencyHz = 7_030_000
        let c = makeController(sim)
        c.connect()
        XCTAssertTrue(wait(for: c) { s, r in
            if case .connected = s { return r.frequencyHz == 7_030_000 && r.mode == .cw && r.keyerWPM == 22 && r.cwPitchHz == 600 }
            return false
        })
        XCTAssertTrue(sim.received.contains("AI0;"))
        XCTAssertFalse(sim.received.contains { $0.hasPrefix("TX1") || $0.hasPrefix("MX") || $0.hasPrefix("KY") },
                       "Connecting must never send anything that transmits")
        c.disconnect()
    }

    func testSetFrequencyAndMode() {
        let sim = SimulatedFTDX10()
        let c = makeController(sim)
        c.connect()
        XCTAssertTrue(wait(for: c) { s, _ in if case .connected = s { return true }; return false })
        c.setFrequency(14_058_000)
        c.setMode(.cwR)
        XCTAssertTrue(wait(for: c) { _, r in r.frequencyHz == 14_058_000 && r.mode == .cwR })
        XCTAssertEqual(sim.frequencyHz, 14_058_000)
        c.disconnect()
    }

    func testWrongRadioIsRejected() {
        let sim = SimulatedFTDX10()
        sim.identification = "0650"   // FT-891
        let c = makeController(sim)
        c.connect()
        XCTAssertTrue(wait(for: c) { s, _ in
            if case .failed(let msg) = s { return msg.contains("0650") }
            return false
        })
    }

    func testDetectsRadioSwitchedOffAndReconnects() {
        let sim = SimulatedFTDX10()
        let c = makeController(sim)
        c.connect()
        XCTAssertTrue(wait(for: c) { s, _ in if case .connected = s { return true }; return false })
        sim.silent = true
        XCTAssertTrue(wait(for: c, timeout: 3) { s, _ in if case .lost = s { return true }; return false })
        sim.silent = false
        XCTAssertTrue(wait(for: c, timeout: 8) { s, _ in if case .connected = s { return true }; return false })
        c.disconnect()
    }

    func testNoCandidatesGivesUnderstandableError() {
        let c = makeController(SimulatedFTDX10(), ports: [SerialPortInfo(path: "/dev/cu.Bluetooth-Modem")])
        c.connect()
        XCTAssertTrue(wait(for: c) { s, _ in
            if case .failed(let msg) = s { return msg.contains("No Yaesu USB CAT port") }
            return false
        })
    }

    func testKeyingPortIsSiblingInterfaceOne() {
        let ports = [SerialPortInfo(path: "/dev/cu.usbserial-X0", vendorID: 0x10C4, productID: 0xEA70, usbSerial: "X", interfaceNumber: 0),
                     SerialPortInfo(path: "/dev/cu.usbserial-X1", vendorID: 0x10C4, productID: 0xEA70, usbSerial: "X", interfaceNumber: 1),
                     SerialPortInfo(path: "/dev/cu.usbserial-Y1", vendorID: 0x10C4, productID: 0xEA70, usbSerial: "Y", interfaceNumber: 1)]
        XCTAssertEqual(SerialPortScanner.catCandidates(ports).map(\.path), ["/dev/cu.usbserial-X0"])
        XCTAssertEqual(SerialPortScanner.keyingPort(for: ports[0], in: ports)?.path, "/dev/cu.usbserial-X1")
    }
}

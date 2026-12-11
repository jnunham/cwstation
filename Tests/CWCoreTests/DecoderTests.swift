import XCTest
@testable import CWCore

/// Decoder accuracy on synthetic signals. Thresholds come from the NumPy reference model
/// (Tools/decoder_reference.py), which this Swift implementation mirrors.
final class DecoderTests: XCTestCase {
    static let text = "CQ POTA DE W1AW K W1AW 5NN K/1234 TU 73"

    private func decode(_ audio: [Float], settings: DecoderSettings = DecoderSettings(), configure: ((CWDecoder) -> Void)? = nil) -> (String, CWDecoder) {
        let d = CWDecoder(sampleRate: 8000, settings: settings)
        configure?(d)
        var out = ""
        d.onText = { out += $0 }
        var i = 0
        while i < audio.count {
            d.process(Array(audio[i..<min(i + 256, audio.count)]))
            i += 256
        }
        return (out.trimmingCharacters(in: .whitespacesAndNewlines), d)
    }

    /// Character error rate (Levenshtein distance / reference length).
    static func cer(_ ref: String, _ hyp: String) -> Double {
        let a = Array(ref), b = Array(hyp)
        if a.isEmpty { return b.isEmpty ? 0 : 1 }
        var d = Array(0...b.count)
        for i in 1...a.count {
            let prev = d
            d[0] = i
            for j in stride(from: 1, through: b.count, by: 1) {
                d[j] = min(prev[j] + 1, d[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
        }
        return Double(d[b.count]) / Double(a.count)
    }

    private func synth(wpm: Double, snr: Double, jitter: Double = 0, seed: UInt64 = 1, tone: Double = 600) -> [Float] {
        var s = SignalSynth()
        s.wpm = wpm; s.snrDB = snr; s.jitter = jitter; s.seed = seed; s.toneHz = tone
        return s.render(Self.text)
    }

    func testCleanSignalAcrossSpeeds() {
        for wpm in [12.0, 20, 30, 40] {
            let (out, d) = decode(synth(wpm: wpm, snr: 20))
            XCTAssertLessThanOrEqual(Self.cer(Self.text, out), 0.03, "\(wpm) WPM decoded as: \(out)")
            XCTAssertEqual(d.status.wpm ?? 0, wpm, accuracy: wpm * 0.12, "speed estimate at \(wpm) WPM")
            XCTAssertEqual(d.status.toneHz ?? 0, 600, accuracy: 8)
        }
    }

    func testWeakSignal() {
        // 0 dB SNR in 2.5 kHz ≈ +14 dB in the 100 Hz detector bandwidth.
        var total = 0.0
        for seed in 1...3 { total += Self.cer(Self.text, decode(synth(wpm: 20, snr: 0, seed: UInt64(seed))).0) }
        XCTAssertLessThanOrEqual(total / 3, 0.05)
    }

    func testVeryWeakSignalStillMostlyReadable() {
        var total = 0.0
        for seed in 1...3 { total += Self.cer(Self.text, decode(synth(wpm: 20, snr: -3, seed: UInt64(seed))).0) }
        XCTAssertLessThanOrEqual(total / 3, 0.20)
    }

    func testHumanFist() {
        var total = 0.0
        for seed in 1...4 { total += Self.cer(Self.text, decode(synth(wpm: 18, snr: 6, jitter: 0.15, seed: UInt64(seed))).0) }
        XCTAssertLessThanOrEqual(total / 4, 0.12)
    }

    func testNoiseAloneProducesNoText() {
        var s = SignalSynth(); s.snrDB = -30; s.leadSeconds = 15
        let (out, _) = decode(s.render(""), configure: { $0.select(toneHz: 700) })
        XCTAssertEqual(out, "", "decoder printed garbage from noise: \(out)")
    }

    func testManualToneAndSpeed() {
        var settings = DecoderSettings()
        settings.autoTone = false; settings.toneHz = 750
        settings.autoSpeed = false; settings.manualWPM = 25
        let (out, _) = decode(synth(wpm: 25, snr: 10, tone: 750), settings: settings)
        XCTAssertLessThanOrEqual(Self.cer(Self.text, out), 0.03, out)
    }

    func testIgnoresOtherSignalWhenToneSelected() {
        var a = SignalSynth(); a.toneHz = 500; a.wpm = 22; a.snrDB = 10
        var b = SignalSynth(); b.toneHz = 900; b.wpm = 28; b.snrDB = 10; b.seed = 7
        let x = a.render("TEST DE K1ABC"), y = b.render("CQ CQ DE N0XYZ N0XYZ K")
        var mix = [Float](repeating: 0, count: max(x.count, y.count))
        for i in 0..<x.count { mix[i] += x[i] }
        for i in 0..<y.count { mix[i] += y[i] }
        let (out, _) = decode(mix, configure: { $0.select(toneHz: 900) })
        XCTAssertTrue(out.contains("N0XYZ"), out)
        XCTAssertFalse(out.contains("K1ABC"), out)
    }
}

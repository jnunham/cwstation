import XCTest
@testable import CWCore

/// Decoder accuracy without any operator adjustment. Thresholds have margin over the NumPy reference
/// model (Tools/decoder_reference.py), which this implementation mirrors.
final class DecoderTests: XCTestCase {
    static let text = "CQ POTA DE W1AW K W1AW 5NN K/1234 TU 73"

    // MARK: Helpers

    private func decode(_ audio: [Float], settings: DecoderSettings = DecoderSettings(),
                        at clickBlock: Int? = nil, click hz: Double = 0) -> (String, CWDecoder) {
        let d = CWDecoder(sampleRate: 8000, settings: settings)
        var out = ""
        d.onText = { out += $0 }
        var i = 0, block = 0
        while i < audio.count {
            d.process(Array(audio[i..<min(i + 256, audio.count)]))
            if block == clickBlock { d.select(toneHz: hz) }
            i += 256; block += 1
        }
        return (out.trimmingCharacters(in: .whitespacesAndNewlines), d)
    }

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

    private func synth(_ text: String = text, wpm: Double, snr: Double, jitter: Double = 0, seed: UInt64 = 1, tone: Double = 600) -> [Float] {
        var s = SignalSynth()
        s.wpm = wpm; s.snrDB = snr; s.jitter = jitter; s.seed = seed; s.toneHz = tone
        return s.render(text)
    }

    /// Noise-free keyed tone.
    private func clean(_ text: String, wpm: Double, tone: Double, seed: UInt64 = 1, amplitude: Float = 1) -> [Float] {
        synth(text, wpm: wpm, snr: 300, seed: seed, tone: tone).map { $0 * amplitude }
    }

    /// Sum of signals plus white noise over the full length (SNR in 2.5 kHz relative to amplitude 1).
    private func band(_ signals: [[Float]], snr: Double, seed: UInt64 = 5) -> [Float] {
        let n = signals.map(\.count).max() ?? 0
        var rng = SplitMix64(seed: seed)
        let sigma = sqrt(0.5 / pow(10, snr / 10) * 4000 / 2500)
        var out = (0..<n).map { _ in Float(sigma * rng.gaussian()) }
        for s in signals { for i in 0..<s.count { out[i] += s[i] } }
        return out
    }

    /// Receiver AGC: peak follower, 2 ms attack, 80 ms decay (like FAST AGC).
    private func agc(_ x: [Float]) -> [Float] {
        let att = 1 - exp(-1 / (0.002 * 8000)), dec = 1 - exp(-1 / (0.08 * 8000))
        var env = 1e-3
        return x.map { v in
            let a = Double(abs(v))
            env += (a > env ? att : dec) * (a - env)
            return Float(Double(v) * 0.3 / max(env, 1e-3))
        }
    }

    /// Static crashes: Poisson bursts of decaying broadband noise, 15–35 dB above the noise.
    private func crashes(count n: Int, snr: Double, rate: Double, seed: UInt64) -> [Float] {
        var rng = SplitMix64(seed: seed)
        let sigma = sqrt(0.5 / pow(10, snr / 10) * 4000 / 2500)
        var out = [Float](repeating: 0, count: n)
        var t = 0.0
        while true {
            t += -log(max(1e-12, rng.uniform())) / rate
            let i = Int(t * 8000)
            if i >= n { break }
            let tau = (0.001 + 0.005 * rng.uniform()) * 8000
            let amp = sigma * pow(10, (15 + 20 * rng.uniform()) / 20)
            for j in 0..<min(240, n - i) { out[i + j] += Float(rng.gaussian() * amp * exp(-Double(j) / tau)) }
        }
        return out
    }

    /// (correct characters shown, reference length, characters shown), ignoring spaces.
    static func alignment(_ ref: String, _ hyp: String) -> (match: Int, ref: Int, shown: Int) {
        let a = Array(ref.replacingOccurrences(of: " ", with: "")), b = Array(hyp.replacingOccurrences(of: " ", with: ""))
        let n = a.count, m = b.count
        var D = [[Int]](repeating: [Int](repeating: 0, count: m + 1), count: n + 1)
        for i in 0...n { D[i][0] = i }
        for j in 0...m { D[0][j] = j }
        if n > 0 && m > 0 {
            for i in 1...n { for j in 1...m { D[i][j] = min(D[i - 1][j] + 1, D[i][j - 1] + 1, D[i - 1][j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1)) } }
        }
        var i = n, j = m, match = 0
        while i > 0 && j > 0 {
            if D[i][j] == D[i - 1][j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1) { if a[i - 1] == b[j - 1] { match += 1 }; i -= 1; j -= 1 }
            else if D[i][j] == D[i - 1][j] + 1 { i -= 1 } else { j -= 1 }
        }
        return (match, n, m)
    }

    // MARK: Tests

    func testCleanSignalAcrossSpeeds() {
        for wpm in [12.0, 20, 30, 40] {
            let (out, d) = decode(synth(wpm: wpm, snr: 20))
            XCTAssertLessThanOrEqual(Self.cer(Self.text, out), 0.03, "\(wpm) WPM decoded as: \(out)")
            XCTAssertEqual(d.status.wpm ?? 0, wpm, accuracy: wpm * 0.1, "speed estimate at \(wpm) WPM")
            XCTAssertEqual(d.status.toneHz ?? 0, 600, accuracy: 3)
        }
    }

    func testWeakSignal() {
        var total = 0.0
        for seed in 1...3 { total += Self.cer(Self.text, decode(synth(wpm: 20, snr: 0, seed: UInt64(seed))).0) }
        XCTAssertLessThanOrEqual(total / 3, 0.06)
    }

    func testVeryWeakSignal() {
        var total = 0.0
        for seed in 1...3 { total += Self.cer(Self.text, decode(synth(wpm: 20, snr: -3, seed: UInt64(seed))).0) }
        XCTAssertLessThanOrEqual(total / 3, 0.20)
    }

    func testHumanFist() {
        var total = 0.0
        for seed in 1...4 { total += Self.cer(Self.text, decode(synth(wpm: 18, snr: 6, jitter: 0.15, seed: UInt64(seed))).0) }
        XCTAssertLessThanOrEqual(total / 4, 0.10)
    }

    func testNoiseAloneProducesNoText() {
        var s = SignalSynth(); s.snrDB = -30; s.leadSeconds = 15
        let noise = s.render("")
        XCTAssertEqual(decode(noise).0, "", "decoder printed text from noise")
        XCTAssertEqual(decode(noise, at: 20, click: 700).0, "", "decoder printed text from noise after a click")
    }

    func testManualSpeed() {
        var settings = DecoderSettings()
        settings.autoSpeed = false; settings.manualWPM = 25
        let (out, _) = decode(synth(wpm: 25, snr: 10), settings: settings)
        XCTAssertLessThanOrEqual(Self.cer(Self.text, out), 0.03, out)
    }

    /// The station on the radio's pitch wins over a louder one 180 Hz away.
    func testDecodesStationOnPitchDespiteStrongerNeighbour() {
        let mix = band([clean("TEST DE K1ABC K1ABC", wpm: 22, tone: 600),
                        clean("CQ CQ DE N0XYZ N0XYZ K", wpm: 26, tone: 780, seed: 7, amplitude: 2)], snr: 10)
        let (out, _) = decode(mix)
        XCTAssertTrue(out.contains("K1ABC"), out)
        XCTAssertFalse(out.contains("N0XYZ"), out)
    }

    /// Same, with receiver AGC pumping from the stronger station.
    func testNeighbourWithAGC() {
        let mix = agc(band([clean("TEST DE K1ABC K1ABC", wpm: 22, tone: 600, seed: 2),
                            clean("CQ CQ DE N0XYZ N0XYZ K", wpm: 26, tone: 780, seed: 9, amplitude: 2)], snr: 10, seed: 6))
        let (out, _) = decode(mix)
        XCTAssertTrue(out.contains("K1ABC"), out)
    }

    func testAGCOnOpenBand() {
        var total = 0.0
        for seed: UInt64 in 1...3 {
            total += Self.cer(Self.text, decode(agc(band([clean(Self.text, wpm: 20, tone: 600, seed: seed)], snr: 6, seed: seed + 10))).0)
        }
        XCTAssertLessThanOrEqual(total / 3, 0.05)
    }

    func testFindsSignalAwayFromPitch() {
        let (out, d) = decode(synth(wpm: 20, snr: 8, tone: 900))
        XCTAssertLessThanOrEqual(Self.cer(Self.text, out), 0.03, out)
        XCTAssertEqual(d.status.toneHz ?? 0, 900, accuracy: 3)
    }

    func testClickSelectsAnotherSignal() {
        let a = clean("TEST DE K1ABC", wpm: 22, tone: 500)
        let b = clean("CQ CQ DE N0XYZ N0XYZ K", wpm: 28, tone: 900, seed: 7)
        let (out, d) = decode(band([a, b], snr: 10), at: 40, click: 900)
        XCTAssertTrue(out.contains("N0XYZ"), out)
        XCTAssertFalse(out.contains("K1ABC"), out)
        XCTAssertEqual(d.status.pitchHz, 900)
    }

    /// Static crashes must not turn into extra dits, and copy must survive them.
    func testStaticCrashes() {
        var wrong = 0, matched = 0, total = 0
        for seed: UInt64 in 0..<3 {
            let sig = band([clean(Self.text, wpm: 20, tone: 600, seed: seed + 1)], snr: 8, seed: seed + 10)
            let qrn = crashes(count: sig.count, snr: 8, rate: 4, seed: seed + 20)
            let (out, d) = decode(zip(sig, qrn).map { $0 + $1 })
            let a = Self.alignment(Self.text, out)
            wrong += a.shown - a.match; matched += a.match; total += a.ref
            XCTAssertTrue(d.status.staticCrashes, "static crashes should be detected")
        }
        XCTAssertLessThanOrEqual(wrong, 12, "too many wrong characters shown")
        XCTAssertGreaterThanOrEqual(Double(matched) / Double(total), 0.7, "too much good copy lost")
    }

    func testStaticCrashesAloneShowNothing() {
        var s = SignalSynth(); s.snrDB = 0; s.leadSeconds = 10
        let noise = s.render("")
        let qrn = crashes(count: noise.count, snr: 0, rate: 4, seed: 3)
        XCTAssertEqual(decode(zip(noise, qrn).map { $0 + $1 }).0, "")
    }

    /// Squelch off streams every character as decoded (no word delay, nothing hidden).
    func testSquelchOffShowsEverythingImmediately() {
        var settings = DecoderSettings(); settings.squelch = 0
        let d = CWDecoder(sampleRate: 8000, settings: settings)
        var pieces: [String] = []
        d.onText = { pieces.append($0) }
        let audio = synth(wpm: 20, snr: 20)
        for i in stride(from: 0, to: audio.count, by: 256) { d.process(Array(audio[i..<min(i + 256, audio.count)])) }
        XCTAssertTrue(pieces.allSatisfy { $0.count == 1 || $0.hasPrefix("<") }, "expected single characters, got \(pieces.prefix(5))")
        XCTAssertLessThanOrEqual(Self.cer(Self.text, pieces.joined().trimmingCharacters(in: .whitespaces)), 0.03)
    }

    /// Contest band: three louder stations keying on and off 200–550 Hz away, plus fast AGC.
    func testCrowdedContestBand() {
        let exchange = "W1AW 5NN CT TU K8ABC 5NN MI ? AGN 5NN MI TU"
        var matched = 0, total = 0, wrong = 0
        for seed: UInt64 in 1...2 {
            let target = clean(exchange, wpm: 30, tone: 600, seed: seed)
            var others: [[Float]] = []
            for (j, (tone, amp)) in [(380.0, Float(3)), (810, 2), (1150, 4)].enumerated() {
                var track = [Float](repeating: 0, count: target.count)
                var pos = 4000 * (j + 1)
                var k = 0
                while pos < target.count {
                    let burst = clean(["CQ TEST N2XX", "K9ZZ 5NN IL", "TU W4YY TEST", "5NN OH"][(k + j) % 4],
                                      wpm: 26 + Double(4 * j), tone: tone, seed: seed * 10 + UInt64(k), amplitude: amp)
                    for i in 0..<burst.count where pos + i < track.count { track[pos + i] += burst[i] }
                    pos += burst.count + 3000 + 2000 * j
                    k += 1
                }
                others.append(track)
            }
            let (out, _) = decode(agc(band([target] + others, snr: 15, seed: seed + 30)))
            let a = Self.alignment(exchange, out)
            matched += a.match; total += a.ref; wrong += a.shown - a.match
        }
        XCTAssertGreaterThanOrEqual(Double(matched) / Double(total), 0.6, "too little copy on a crowded band")
        XCTAssertLessThanOrEqual(wrong, 16)
    }

    /// Radio's CW filter narrowed to about 100 Hz, with AGC and QSB.
    func testNarrowRadioFilter() {
        let exchange = "W1AW 5NN CT TU K8ABC 5NN MI ? AGN 5NN MI TU"
        var matched = 0, total = 0
        for seed: UInt64 in 1...2 {
            var x = band([clean(exchange, wpm: 28, tone: 600, seed: seed)], snr: 15, seed: seed + 40)
            // three cascaded band-pass biquads at 600 Hz ≈ a 100 Hz-wide radio filter
            for _ in 0..<3 { x = bandpass(x, center: 600, q: 4) }
            x = x.enumerated().map { i, v in v * Float(pow(10, (-6 + 6 * sin(2 * Double.pi * 0.25 * Double(i) / 8000)) / 20)) }
            let (out, _) = decode(agc(x))
            let a = Self.alignment(exchange, out)
            matched += a.match; total += a.ref
        }
        XCTAssertGreaterThanOrEqual(Double(matched) / Double(total), 0.6, "too little copy through a narrow filter")
    }

    private func bandpass(_ x: [Float], center: Double, q: Double) -> [Float] {
        let w0 = 2 * Double.pi * center / 8000, alpha = sin(w0) / (2 * q), a0 = 1 + alpha
        let b0 = alpha / a0, b2 = -alpha / a0, a1 = -2 * cos(w0) / a0, a2 = (1 - alpha) / a0
        var s1 = 0.0, s2 = 0.0
        return x.map { v in
            let xi = Double(v), y = b0 * xi + s1
            s1 = -a1 * y + s2
            s2 = b2 * xi - a2 * y
            return Float(y)
        }
    }

    func testFilterIsFourthOrderButterworth() {
        // −3 dB at the cut-off, ≈ −48 dB one decade… check two points of the magnitude response.
        let (a, b) = Biquad.butterworth4(fc: 50, fs: 8000)
        func mag(_ f: Double) -> Double {
            func one(_ q: Biquad) -> Double {
                let w = 2 * Double.pi * f / 8000
                let nr = q.b0 + q.b1 * cos(w) + q.b2 * cos(2 * w), ni = -(q.b1 * sin(w) + q.b2 * sin(2 * w))
                let dr = 1 + q.a1 * cos(w) + q.a2 * cos(2 * w), di = -(q.a1 * sin(w) + q.a2 * sin(2 * w))
                return ((nr * nr + ni * ni) / (dr * dr + di * di)).squareRoot()
            }
            return 20 * log10(one(a) * one(b))
        }
        XCTAssertEqual(mag(50), -3.01, accuracy: 0.1)
        XCTAssertLessThan(mag(180), -40)
    }
}

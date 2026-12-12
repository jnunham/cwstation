import Accelerate
import Foundation

// MARK: - Settings and status

public struct DecoderSettings: Equatable, Codable {
    /// Where to look first: the radio's CW pitch (read over CAT), or wherever the operator clicked.
    public var pitchHz: Double = 600
    public var autoSpeed = true
    public var manualWPM: Double = 20
    /// 0 = off (show everything), 3 = default, 10 = only solid copy. Raises both the word-quality bar
    /// and, above 3, the detector's noise gate.
    public var squelch: Double = 3

    public init() {}

    enum CodingKeys: String, CodingKey { case pitchHz, autoSpeed, manualWPM, squelch }

    /// Tolerant decoding so settings saved by older versions (which had other fields) still load.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        pitchHz = try c.decodeIfPresent(Double.self, forKey: .pitchHz) ?? 600
        autoSpeed = try c.decodeIfPresent(Bool.self, forKey: .autoSpeed) ?? true
        manualWPM = try c.decodeIfPresent(Double.self, forKey: .manualWPM) ?? 20
        squelch = (try? c.decodeIfPresent(Double.self, forKey: .squelch)) ?? 3
    }
}

public struct DecoderStatus: Equatable {
    /// Exact tone being decoded, nil when no signal has been found yet.
    public var toneHz: Double?
    /// The preferred pitch the decoder is anchored to.
    public var pitchHz: Double = 600
    public var wpm: Double?
    public var snrDB: Double = 0
    public var keyDown = false
    /// 0…1: signal-to-noise, timing fit and unknown-character rate combined.
    public var confidence: Double = 0
    /// 0…1 for a level meter.
    public var level: Double = 0
    /// Other CW signals currently visible in the passband (Hz).
    public var candidates: [Double] = []
    /// "sensitive" on an open band, "robust" with a narrow filter or a strong neighbour.
    public var detector = "sensitive"
    /// Static crashes detected recently; the noise blanker is working.
    public var staticCrashes = false
    public init() {}
}

// MARK: - Decoder

/// Hands-off streaming CW decoder (8 kHz input). `Tools/decoder_reference.py` is the NumPy model it
/// mirrors; `Tools/realsim.py` is the receive-chain simulator used to tune it (radio filter, AGC,
/// neighbouring stations, QSB, drift, weak signals).
///
/// * A 51-channel filterbank (250–1250 Hz) finds keyed signals and measures the noise floor.
/// * The decoder anchors on the preferred pitch (the radio's CW pitch): a signal within ±60 Hz is
///   chosen at once and kept between overs; other signals are used only when nothing is on the pitch.
/// * The exact tone comes from a 16k-point FFT of the last 1.5 s; the last 1.5 s is replayed on a change.
/// * Two detectors run on that tone. "Sensitive" (gentle filter, absolute level) is best for weak
///   signals on an open band. "Robust" (sharp filter, noise-referenced level, key-up debounce)
///   survives AGC pumping from a strong neighbour and the radio's narrow CW filter. The decoder picks
///   one from what it sees, switching only at word gaps.
public final class CWDecoder {
    public let sampleRate: Double
    public var settings: DecoderSettings { didSet { settingsChanged(from: oldValue) } }
    /// Text that passed the quality gate: a word at a time ("CQ "), or each character when squelch is off.
    public var onText: ((String) -> Void)? {
        get { gate.onText }
        set { gate.onText = newValue }
    }
    /// The word being decoded right now, before it's judged (show it dimmed); "" when cleared.
    public var onPending: ((String) -> Void)? {
        get { gate.onPending }
        set { gate.onPending = newValue }
    }
    private let gate: WordGate
    public private(set) var status = DecoderStatus()

    static let hop = 16
    static let f0 = 250.0, fStep = 20.0, channels = 51
    static let zoneHz = 60.0
    let dt: Double

    private let bank: FilterBank
    private var paths: [DetectorPath]
    private var active = 0          // index into paths: 0 sensitive, 1 robust
    private var wanted = 0
    private var timing: TimingClassifier
    private let fine: FineTone

    // Audio history for replay and fine tone measurement.
    private var ring: [Float]
    private var ringPos = 0
    private var ringCount = 0
    private var samplesInFrame = 0

    // Noise reference.
    private var refHist: [Double] = []
    private var refRing: [Double] = []
    private var slow: [Double]
    private var sig: [Bool]
    private var narrow = false
    private var crowded = false

    // Noise blanker (static crashes).
    private var instRing: [Double] = []
    private var jumpRing: [Bool] = []
    private var blankBaseline = 0.0
    private var jumpFrames: [Int] = []
    private var blankLeft = 0
    private var staticActive = false
    static let blankJump = 8.0        // quiet channels jump ≥ 9 dB within 8 ms
    static let blankHold = 12         // frames (24 ms)

    // Activity history (10 ms smoothed, noise-referenced dB) per channel.
    private let histLen: Int
    private var hist: [Float]
    private var hp = 0
    private var filled = 0
    private var smBuf: [[Double]]
    private var smPos = 0
    private var frames = 0
    private var activity: [Double]

    // Selection.
    private var pitch: Double
    private var target: Int?
    private var tone: Double?
    private var seen: [Int: Int] = [:]
    private var challenger: Int?
    private var challengerFrames = 0
    private var inactiveFrames = 0
    private var stableCandidates: [Int] = []

    public init(sampleRate: Double = 8000, settings: DecoderSettings = DecoderSettings()) {
        precondition(sampleRate == 8000, "CWDecoder expects 8 kHz audio")
        self.sampleRate = sampleRate
        self.settings = settings
        dt = Double(Self.hop) / sampleRate
        bank = FilterBank(f0: Self.f0, step: Self.fStep, count: Self.channels, sampleRate: sampleRate)
        paths = [DetectorPath(robust: false, sampleRate: sampleRate), DetectorPath(robust: true, sampleRate: sampleRate)]
        timing = TimingClassifier(manualWPM: settings.autoSpeed ? nil : settings.manualWPM)
        fine = FineTone(sampleRate: sampleRate)
        ring = [Float](repeating: 0, count: Int(1.5 * sampleRate))
        slow = [Double](repeating: 0, count: Self.channels)
        sig = [Bool](repeating: false, count: Self.channels)
        histLen = Int(2.5 / dt)
        hist = [Float](repeating: 0, count: Self.channels * histLen)
        smBuf = Array(repeating: [Double](repeating: 0, count: Self.channels), count: 5)
        activity = [Double](repeating: 0, count: Self.channels)
        pitch = settings.pitchHz
        gate = WordGate(squelch: settings.squelch)
        status.pitchHz = pitch
        applySquelch()
        wireTiming()
    }

    private func wireTiming() {
        timing.emitChar = { [weak self] ch, snr, terr in self?.character(ch, snr: snr, timingError: terr) }
        timing.emitSpace = { [weak self] in self?.gate.space() }
    }

    private func applySquelch() {
        gate.squelch = settings.squelch
        for p in paths { p.extraGate = max(0, settings.squelch - 3) * 0.5 }
    }

    // MARK: Control

    /// The operator clicked a signal: prefer this pitch and decode there now.
    public func select(toneHz hz: Double) {
        pitch = hz
        settings.pitchHz = hz
        let k = nearestChannel(hz)
        switchTo(k, tone: ringCount > 2048 ? fine.measure(ringChronological(), near: hz, span: 25) : hz)
    }

    /// New preferred pitch (e.g. the radio's CW pitch changed). The decoder moves there if a signal is present.
    public func setPreferredPitch(_ hz: Double) {
        pitch = hz
        if settings.pitchHz != hz { settings.pitchHz = hz }
        status.pitchHz = hz
    }

    public func reset() {
        bank.reset()
        paths.forEach { $0.reset() }
        timing = TimingClassifier(manualWPM: settings.autoSpeed ? nil : settings.manualWPM)
        wireTiming()
        gate.flush()
        instRing.removeAll(); jumpRing.removeAll(); jumpFrames.removeAll(); blankLeft = 0; staticActive = false
        ringPos = 0; ringCount = 0; samplesInFrame = 0
        refHist.removeAll(); refRing.removeAll()
        slow = [Double](repeating: 0, count: Self.channels)
        hp = 0; filled = 0; frames = 0; smPos = 0
        target = nil; tone = nil; seen = [:]; challenger = nil; challengerFrames = 0; inactiveFrames = 0
        status = DecoderStatus(); status.pitchHz = pitch
    }

    // MARK: Processing

    public func process(_ samples: [Float]) {
        for s in samples {
            ring[ringPos] = s
            ringPos = (ringPos + 1) % ring.count
            ringCount = min(ring.count, ringCount + 1)
            let x = Double(s)
            bank.push(x)
            if let t = tone { for p in paths { p.push(x, tone: t) } }
            samplesInFrame += 1
            if samplesInFrame == Self.hop {
                samplesInFrame = 0
                frame()
            }
        }
    }

    private func frame() {
        frames += 1
        let p = bank.takeFrame()
        let ref = noiseReference(p)
        let jumped = detectStaticCrash()

        // Activity history.
        let K = Self.channels
        for k in 0..<K { smBuf[smPos][k] = p[k] / ref }
        smPos = (smPos + 1) % 5
        for k in 0..<K {
            var s = 0.0
            for j in 0..<5 { s += smBuf[j][k] }
            hist[k * histLen + hp] = Float(10 * log10(s / 5 + 1e-12))
        }
        hp = (hp + 1) % histLen
        filled = min(histLen, filled + 1)

        var replayed = false
        if frames % 50 == 0 && filled > 400 { replayed = selectSignal() }

        if tone != nil && !replayed {
            if jumped { blankLeft = Self.blankHold }
            let blank = blankLeft > 0
            if blankLeft > 0 { blankLeft -= 1 }
            for (i, path) in paths.enumerated() {
                let pw = path.takeFrame()
                path.level(pw, ref: ref, unit: timing.unit, blank: blank) { [unowned self] mark, d, snr in
                    if i == self.active { self.deliver(mark, d, snr) }
                }
            }
            maybeChangeDetector()
        }
        if frames % 25 == 0 { updateStatus() }
    }

    private func deliver(_ isMark: Bool?, _ d: Double, _ snr: Double?) {
        if let m = isMark { timing.interval(m, d, snr: snr) } else { timing.gapRunning(d) }
    }

    /// A static crash lifts the quiet channels by ≥ 9 dB within 8 ms; AGC recovery and CW never do.
    /// Returns true on the frame a crash starts. Three crashes in 5 s also select the robust detector.
    private func detectStaticCrash() -> Bool {
        let inst = refHist.last ?? 0
        instRing.append(inst)
        if instRing.count > 800 { instRing.removeFirst(instRing.count - 800) }
        if frames % 10 == 0 || frames == 1 { blankBaseline = median(Array(instRing.suffix(100))) }
        var jump = false
        if instRing.count > 5 {
            let prev = instRing[(instRing.count - 5)..<(instRing.count - 1)].min() ?? inst
            jump = inst > Self.blankJump * prev && inst > Self.blankJump / 2 * blankBaseline
        }
        jumpRing.append(jump)
        if jumpRing.count > 800 { jumpRing.removeFirst(jumpRing.count - 800) }
        if jump && (jumpFrames.last.map { frames - $0 > 10 } ?? true) { jumpFrames.append(frames) }
        jumpFrames.removeAll { frames - $0 >= 2500 }
        let wasActive = staticActive
        staticActive = jumpFrames.count >= 3
        if staticActive != wasActive { updateWanted() }
        return jump
    }

    private func maybeChangeDetector() {
        guard wanted != active else { return }
        let cur = paths[active]
        // only at a word gap or between overs, never inside a character
        if !cur.keyDown && Double(cur.run) * dt > max(0.3, 5 * timing.unit) { active = wanted }
    }

    // MARK: Noise reference

    private func noiseReference(_ p: [Double]) -> Double {
        let K = Self.channels
        if frames == 1 { slow = p } else { for k in 0..<K { slow[k] += 0.002 * (p[k] - slow[k]) } }
        // Passband noise floor = the level shared by the most channels (3 dB window).
        let ls = slow.map { 10 * log10($0 + 1e-30) }.sorted()
        var bestN = 0, bestLevel = ls[0], j = 0
        for i in 0..<K {
            while ls[j] < ls[i] - 3 { j += 1 }
            if i - j + 1 >= bestN { bestN = i - j + 1; bestLevel = median(Array(ls[j...i])) }
        }
        let noise = pow(10, bestLevel / 10)
        var passband = [Bool](repeating: false, count: K)
        for k in 0..<K { passband[k] = slow[k] > noise / 2.5; sig[k] = slow[k] > 4 * noise }
        var quiet = [Double](), inBand = [Double]()
        for k in 0..<K where passband[k] {
            inBand.append(p[k])
            var nearSignal = false
            for d in -6...6 where k + d >= 0 && k + d < K && sig[k + d] { nearSignal = true; break }
            if !nearSignal { quiet.append(p[k]) }
        }
        let r: Double
        if quiet.count >= 5 { r = percentile(quiet, 40) }
        else if inBand.count >= 5 { r = percentile(inBand, 20) }
        else { r = percentile(p, 20) }
        refHist.append(r)
        if refHist.count > 10 { refHist.removeFirst() }
        let ref = median(refHist) + 1e-20
        refRing.append(ref)
        if refRing.count > Int(1.6 / dt) { refRing.removeFirst(refRing.count - Int(1.6 / dt)) }
        narrow = Double(inBand.count) < 0.6 * Double(K)
        updateWanted()
        return ref
    }

    private func updateWanted() {
        if let t = tone {
            crowded = false
            for k in 0..<Self.channels where sig[k] && abs(channelHz(k) - t) > 150 { crowded = true; break }
        }
        wanted = (narrow || crowded || staticActive) ? 1 : 0
    }

    // MARK: Signal selection

    /// Returns true if it switched station (and replayed audio).
    private func selectSignal() -> Bool {
        let K = Self.channels
        var col = [Float](repeating: 0, count: filled)
        for k in 0..<K {
            for i in 0..<filled { col[i] = hist[k * histLen + i] }
            col.sort()
            activity[k] = Double(percentileSorted(col, 90) - percentileSorted(col, 15))
        }
        let floor = median(activity)
        func peak(_ k: Int) -> Bool { activity[k] >= activity[max(0, k - 1)] && activity[k] >= activity[min(K - 1, k + 1)] }
        func inZone(_ k: Int) -> Bool { abs(channelHz(k) - pitch) <= Self.zoneHz }
        func strong(_ k: Int) -> Bool {
            inZone(k) ? activity[k] >= floor + 4 : (activity[k] >= floor + 6.5 && activity[k] >= 9)
        }
        let cand = (0..<K).filter { strong($0) && peak($0) }
        var newSeen: [Int: Int] = [:]
        for k in cand { newSeen[k] = (seen[k] ?? 0) + 1 }
        seen = newSeen
        func stable(_ k: Int) -> Bool { [k - 1, k, k + 1].contains { (seen[$0] ?? 0) >= 3 } }
        let zone = cand.filter { inZone($0) && stable($0) }
        let outside = cand.filter { stable($0) && !inZone($0) }
        stableCandidates = cand.filter(stable)

        var cur = target
        if var c = cur {
            for nb in [c - 1, c + 1] where nb >= 0 && nb < K && activity[nb] > activity[c] + 1.5 && peak(nb) {
                c = nb; target = nb; break
            }
            cur = c
            if frames % 500 == 0, let t = tone, ringCount > 2048 {   // AFC once a second
                let f = fine.measure(ringChronological(), near: t, span: 25)
                if abs(f - t) < 25 { tone = t + 0.5 * (f - t) }
            }
            inactiveFrames = activity[c] >= floor + 4 ? 0 : inactiveFrames + 50
        }

        if !zone.isEmpty {
            let best = zone.max { activity[$0] < activity[$1] }!
            if cur == nil || !inZone(cur!) { switchTo(best); return true }
            if abs(best - cur!) > 2 && inactiveFrames > 500 && activity[best] > activity[cur!] + 3 { switchTo(best); return true }
            return false
        }
        if let c = cur, inZone(c), inactiveFrames < 5000 || outside.isEmpty { return false }
        guard !outside.isEmpty else { return false }
        let best = outside.max { activity[$0] < activity[$1] }!
        guard let c = cur else { switchTo(best); return true }
        if abs(best - c) <= 3 { return false }
        if inactiveFrames > 750 || activity[best] > activity[c] + 6 {
            if challenger == best { challengerFrames += 50 } else { challenger = best; challengerFrames = 50 }
            if challengerFrames >= 300 { switchTo(best); return true }
        } else {
            challengerFrames = 0
        }
        return false
    }

    private func switchTo(_ k: Int, tone exact: Double? = nil) {
        target = k; challenger = nil; challengerFrames = 0; inactiveFrames = 0
        let audio = ringChronological()
        tone = exact ?? (audio.count > 2048 ? fine.measure(audio, near: channelHz(k), span: 45) : channelHz(k))
        paths.forEach { $0.reset() }
        gate.flush()
        timing = TimingClassifier(manualWPM: settings.autoSpeed ? nil : settings.manualWPM)
        wireTiming()
        updateWanted()
        active = wanted
        replay(audio)
    }

    /// Runs the last 1.5 s through fresh detectors so the first characters of the station aren't lost.
    private func replay(_ audio: [Float]) {
        guard let t = tone else { return }
        var powers: [[Double]] = [[], []]
        var n = 0
        for s in audio {
            let x = Double(s)
            for p in paths { p.push(x, tone: t) }
            n += 1
            if n == Self.hop {
                n = 0
                for (i, p) in paths.enumerated() { powers[i].append(p.takeFrame()) }
            }
        }
        let count = powers[0].count
        var refs = Array(refRing.suffix(count))
        if refs.count < count { refs = Array(repeating: refs.first ?? 1, count: count - refs.count) + refs }
        var jumps = Array(jumpRing.suffix(count))
        if jumps.count < count { jumps = Array(repeating: false, count: count - jumps.count) + jumps }
        var hold = 0
        for f in 0..<count {
            if jumps[f] { hold = Self.blankHold }
            let blank = hold > 0
            if hold > 0 { hold -= 1 }
            for (i, p) in paths.enumerated() {
                p.level(powers[i][f], ref: refs[f], unit: timing.unit, blank: blank) { [unowned self] mark, d, snr in
                    if i == self.active { self.deliver(mark, d, snr) }
                }
            }
        }
        blankLeft = hold
    }

    // MARK: Output and status

    private var recentKnown: [Bool] = []

    private func character(_ ch: String, snr: Double, timingError: Double) {
        recentKnown.append(ch != "*")
        if recentKnown.count > 30 { recentKnown.removeFirst() }
        gate.character(ch, snr: snr, timingError: timingError)
    }

    private func updateStatus() {
        let p = paths[active]
        status.toneHz = tone
        status.pitchHz = pitch
        status.wpm = timing.dot.map { 1.2 / $0 }
        status.snrDB = max(0, p.hi - p.lo)
        status.keyDown = p.keyDown
        status.level = max(0, min(1, (p.lastLevel - p.lo) / 30))
        status.detector = active == 1 ? "robust" : "sensitive"
        status.candidates = stableCandidates.map(channelHz)
        status.staticCrashes = staticActive
        let silent = Double(p.sinceMark) * dt
        if tone == nil || silent > 5 {
            status.confidence = max(0, status.confidence - 0.02)
        } else {
            let snr = max(0, min(1, (status.snrDB - 6) / 14))
            let fit = max(0, 1 - timing.fit)
            let known = recentKnown.isEmpty ? 0.5 : Double(recentKnown.filter { $0 }.count) / Double(recentKnown.count)
            status.confidence += 0.2 * ((0.4 * snr + 0.4 * fit + 0.2 * known) - status.confidence)
        }
    }

    private func settingsChanged(from old: DecoderSettings) {
        if old.pitchHz != settings.pitchHz { pitch = settings.pitchHz; status.pitchHz = pitch }
        if old.autoSpeed != settings.autoSpeed || old.manualWPM != settings.manualWPM {
            gate.flush()
            timing = TimingClassifier(manualWPM: settings.autoSpeed ? nil : max(5, min(60, settings.manualWPM)))
            wireTiming()
        }
        if old.squelch != settings.squelch {
            if settings.squelch <= 0 { gate.flush() }
            applySquelch()
        }
    }

    // MARK: Helpers

    private func channelHz(_ k: Int) -> Double { Self.f0 + Double(k) * Self.fStep }
    private func nearestChannel(_ hz: Double) -> Int { max(0, min(Self.channels - 1, Int(((hz - Self.f0) / Self.fStep).rounded()))) }

    private func ringChronological() -> [Float] {
        if ringCount < ring.count { return Array(ring[0..<ringCount]) }
        return Array(ring[ringPos...] + ring[..<ringPos])
    }
}

// MARK: - Numeric helpers (NumPy-compatible linear interpolation)

func percentile(_ v: [Double], _ q: Double) -> Double {
    let s = v.sorted()
    guard !s.isEmpty else { return 0 }
    let pos = q / 100 * Double(s.count - 1)
    let i = Int(pos), f = pos - Double(i)
    return i + 1 < s.count ? s[i] * (1 - f) + s[i + 1] * f : s[i]
}

func percentileSorted(_ s: [Float], _ q: Float) -> Float {
    guard !s.isEmpty else { return 0 }
    let pos = q / 100 * Float(s.count - 1)
    let i = Int(pos), f = pos - Float(i)
    return i + 1 < s.count ? s[i] * (1 - f) + s[i + 1] * f : s[i]
}

func median(_ v: [Double]) -> Double { percentile(v, 50) }

// MARK: - Filters

/// RBJ biquad low-pass. Two in cascade with Q = 0.5412 and 1.3066 form a 4th-order Butterworth
/// (same as scipy.signal.butter(4, fc), bilinear with pre-warping).
struct Biquad {
    var b0 = 0.0, b1 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0

    static func lowpass(fc: Double, q: Double, fs: Double) -> Biquad {
        let w0 = 2 * Double.pi * fc / fs, cw = cos(w0), alpha = sin(w0) / (2 * q), a0 = 1 + alpha
        return Biquad(b0: (1 - cw) / 2 / a0, b1: (1 - cw) / a0, b2: (1 - cw) / 2 / a0, a1: -2 * cw / a0, a2: (1 - alpha) / a0)
    }

    static func butterworth4(fc: Double, fs: Double) -> (Biquad, Biquad) {
        (lowpass(fc: fc, q: 0.541_196_100_146_197, fs: fs), lowpass(fc: fc, q: 1.306_562_964_876_376_5, fs: fs))
    }
}

/// Complex quadrature channels sharing one 4th-order Butterworth design. Hot loop: unsafe buffers.
final class FilterBank {
    let count: Int
    private let f1: Biquad, f2: Biquad
    private let stepRe: UnsafeMutablePointer<Double>, stepIm: UnsafeMutablePointer<Double>
    private let phRe: UnsafeMutablePointer<Double>, phIm: UnsafeMutablePointer<Double>
    private let st: UnsafeMutablePointer<Double>   // per channel: 8 states (2 biquads × 2 × re/im)
    private let acc: UnsafeMutablePointer<Double>
    private var n = 0

    init(f0: Double, step: Double, count: Int, sampleRate: Double) {
        self.count = count
        let bq = Biquad.butterworth4(fc: 50, fs: sampleRate)
        f1 = bq.0; f2 = bq.1
        stepRe = .allocate(capacity: count); stepIm = .allocate(capacity: count)
        phRe = .allocate(capacity: count); phIm = .allocate(capacity: count)
        st = .allocate(capacity: count * 8); acc = .allocate(capacity: count)
        for k in 0..<count {
            let w = 2 * Double.pi * (f0 + Double(k) * step) / sampleRate
            stepRe[k] = cos(w); stepIm[k] = -sin(w)
        }
        reset()
    }

    deinit { [stepRe, stepIm, phRe, phIm, st, acc].forEach { $0.deallocate() } }

    func reset() {
        for k in 0..<count { phRe[k] = 1; phIm[k] = 0; acc[k] = 0 }
        st.initialize(repeating: 0, count: count * 8)
        n = 0
    }

    @inline(__always) func push(_ x: Double) {
        let a = f1, b = f2
        for k in 0..<count {
            let pr = phRe[k] * stepRe[k] - phIm[k] * stepIm[k]
            let pi = phRe[k] * stepIm[k] + phIm[k] * stepRe[k]
            phRe[k] = pr; phIm[k] = pi
            let s = st + k * 8
            let xr = x * pr, xi = x * pi
            let yr = a.b0 * xr + s[0], yi = a.b0 * xi + s[1]
            s[0] = a.b1 * xr - a.a1 * yr + s[2]; s[1] = a.b1 * xi - a.a1 * yi + s[3]
            s[2] = a.b2 * xr - a.a2 * yr;        s[3] = a.b2 * xi - a.a2 * yi
            let zr = b.b0 * yr + s[4], zi = b.b0 * yi + s[5]
            s[4] = b.b1 * yr - b.a1 * zr + s[6]; s[5] = b.b1 * yi - b.a1 * zi + s[7]
            s[6] = b.b2 * yr - b.a2 * zr;        s[7] = b.b2 * yi - b.a2 * zi
            acc[k] += zr * zr + zi * zi
        }
        n += 1
    }

    /// Mean power per channel since the last call; renormalises the phasors.
    func takeFrame() -> [Double] {
        var out = [Double](repeating: 0, count: count)
        let d = Double(max(1, n))
        for k in 0..<count {
            out[k] = acc[k] / d
            acc[k] = 0
            let m = (phRe[k] * phRe[k] + phIm[k] * phIm[k]).squareRoot()
            phRe[k] /= m; phIm[k] /= m
        }
        n = 0
        return out
    }
}

/// One detector at the target tone: filter, level tracker, noise gate. Port of `Path` in the reference.
final class DetectorPath {
    let robust: Bool
    private let f1: Biquad, f2: Biquad
    private let alpha: Double
    private var phase = 0.0
    private var s = [Double](repeating: 0, count: 8)
    private var acc = 0.0
    private var n = 0

    private(set) var lo = 0.0, hi = 0.0
    private var npk = 0.0
    private var settle = 0
    private(set) var keyDown = false
    private(set) var run = 0
    private(set) var sinceMark = 0
    private var markPeak = -999.0
    private var offRun = 0
    private var lh: [Double] = []
    private var lsm: [Double] = []
    private(set) var lastLevel = 0.0
    /// Squelch above the default raises the noise gate by this many dB.
    var extraGate = 0.0
    private var snrAcc = 0.0
    private var snrN = 0

    init(robust: Bool, sampleRate: Double) {
        self.robust = robust
        let bq = Biquad.butterworth4(fc: 35, fs: sampleRate)       // 70 Hz detector
        f1 = bq.0; f2 = bq.1
        alpha = 1 - exp(-2 * Double.pi * 50 / sampleRate)          // two one-poles at 50 Hz (100 Hz)
    }

    func reset() {
        phase = 0; s = [Double](repeating: 0, count: 8); acc = 0; n = 0
        lo = 0; hi = 0; npk = 0; settle = 0; keyDown = false; run = 0; sinceMark = 0
        markPeak = -999; offRun = 0; lh = []; lsm = []; snrAcc = 0; snrN = 0
    }

    @inline(__always) func push(_ x: Double, tone: Double) {
        phase += 2 * Double.pi * tone / 8000
        if phase > Double.pi { phase -= 2 * Double.pi }
        var xr = x * cos(phase), xi = -x * sin(phase)
        if robust {
            let a = f1, b = f2
            let yr = a.b0 * xr + s[0], yi = a.b0 * xi + s[1]
            s[0] = a.b1 * xr - a.a1 * yr + s[2]; s[1] = a.b1 * xi - a.a1 * yi + s[3]
            s[2] = a.b2 * xr - a.a2 * yr;        s[3] = a.b2 * xi - a.a2 * yi
            let zr = b.b0 * yr + s[4], zi = b.b0 * yi + s[5]
            s[4] = b.b1 * yr - b.a1 * zr + s[6]; s[5] = b.b1 * yi - b.a1 * zi + s[7]
            s[6] = b.b2 * yr - b.a2 * zr;        s[7] = b.b2 * yi - b.a2 * zi
            xr = zr; xi = zi
        } else {
            s[0] += alpha * (xr - s[0]); s[1] += alpha * (xi - s[1])
            s[2] += alpha * (s[0] - s[2]); s[3] += alpha * (s[1] - s[3])
            xr = s[2]; xi = s[3]
        }
        acc += xr * xr + xi * xi
        n += 1
    }

    func takeFrame() -> Double {
        let p = acc / Double(max(1, n))
        acc = 0; n = 0
        return p
    }

    /// `sink(true, seconds, markSNR)` / `sink(false, seconds, nil)` for a finished mark/gap,
    /// `sink(nil, gapSoFar, nil)` while in a gap. `blank`: a static crash is passing; hold the state.
    func level(_ pw: Double, ref: Double, unit u: Double, blank: Bool, sink: (Bool?, Double, Double?) -> Void) {
        let dt = 16.0 / 8000
        if blank && settle > 25 {
            run += 1
            if !keyDown { sink(nil, Double(run) * dt, nil) }
            return
        }
        withoutActuallyEscaping(sink) { out in
            let emit: (Bool?, Double) -> Void = { mark, d in
                if mark == true {
                    let snr = self.snrN > 0 ? self.snrAcc / Double(self.snrN) : 0
                    self.snrAcc = 0; self.snrN = 0
                    out(true, d, snr)
                } else {
                    out(mark, d, nil)
                }
            }
            step(pw, ref: ref, unit: u, sink: emit)
        }
        if keyDown, let last = lh.last { snrAcc += last - lo; snrN += 1 }
    }

    private func step(_ pw: Double, ref: Double, unit u: Double, sink: (Bool?, Double) -> Void) {
        let dt = 16.0 / 8000
        let z = 10 * log10((robust ? pw / ref : pw) + 1e-20)
        let k = max(1, Int((min(0.012, max(0.002, 0.25 * u)) / dt).rounded()))
        lsm.append(pow(10, z / 10))
        if lsm.count > k { lsm.removeFirst(lsm.count - k) }
        let L = 10 * log10(lsm.reduce(0, +) / Double(lsm.count))
        lastLevel = L
        lh.append(L)
        if lh.count > 5 { lh.removeFirst() }
        let ls = lh.min()!
        settle += 1
        if settle <= 25 {
            lo = settle == 1 ? L : lo + (L - lo) / Double(settle)
            hi = lo + 3; npk = lo + 6
            return
        }
        let span = hi - lo
        let aHi = pow(10, hi / 20), aLo = pow(10, lo / 20), a = pow(10, L / 20)
        let mid = aLo + 0.5 * (aHi - aLo), h = 0.1 * (aHi - aLo)
        var on = keyDown
        if hi < npk + (keyDown ? 1 : 3) + extraGate || span < 6 { on = false }
        else if a > mid + h { on = true }
        else if a < mid - h { on = false }
        if on {
            hi += ls > hi ? 0.3 * (ls - hi) : 0.02 * (L - hi)
            sinceMark = 0
            markPeak = max(markPeak, ls)
        } else {
            lo += 0.02 * (L - lo)
            npk += ls > npk ? 0.01 : -0.0002
            npk = min(max(npk, lo + 3), lo + 10)
            if ls > hi { hi += 0.3 * (ls - hi) }
            sinceMark += 1
            if Double(sinceMark) * dt > 4 * u { hi += 0.002 * (npk - hi) }
        }
        hi = max(hi, lo + 3)
        if keyDown && !on && Double(run) * dt > 0.012 { hi += 0.5 * (markPeak - hi) }
        if !on { markPeak = -999 }
        if robust && keyDown && !on {
            // Debounce key-up: a dip shorter than 0.3 dit (AGC reacting to a neighbour) isn't a gap.
            let hold = max(2, Int(0.3 * u / dt))
            offRun += 1
            if offRun < hold { run += 1; return }
            sink(true, Double(run + 1 - offRun) * dt)
            keyDown = false; run = offRun; offRun = 0
            return
        }
        offRun = 0
        if on == keyDown {
            run += 1
            if !on { sink(nil, Double(run) * dt) }
        } else {
            sink(keyDown, Double(run) * dt)
            keyDown = on
            run = 1
        }
    }
}

/// Mark/space classifier: speed by grid search, dit/dah and gap boundaries adapted to the sender.
final class TimingClassifier {
    /// (character, mean mark SNR dB, mean element timing error) — "*" for an unknown pattern.
    var emitChar: ((String, Double, Double) -> Void)?
    var emitSpace: (() -> Void)?
    private var elements: [(snr: Double, terr: Double)] = []
    private(set) var dot: Double?
    private(set) var fit = 1.0
    private let manual: Bool
    private var marks: [Double] = []
    private var gaps: [Double] = []
    private var warm: [(Bool, Double, Double?)]?
    private var symbol = ""
    private var spaceEmitted = 2
    private var markSplit: Double?
    private var charSplit: Double?
    /// 80 candidate dit lengths, log-spaced from 20 ms (60 WPM) to 240 ms (5 WPM).
    private static let grid: [Double] = {
        let lo: Double = log(0.02), hi: Double = log(0.24)
        var g: [Double] = []
        for i in 0..<80 {
            let f: Double = Double(i) / 79
            g.append(exp(lo + (hi - lo) * f))
        }
        return g
    }()

    init(manualWPM: Double?) {
        manual = manualWPM != nil
        dot = manualWPM.map { 1.2 / $0 }
        warm = manual ? nil : []
    }

    var unit: Double { dot ?? 0.06 }

    func interval(_ isMark: Bool, _ d: Double, snr: Double? = nil) {
        if warm != nil {
            if isMark && d < 0.012 { return }
            warm!.append((isMark, d, snr))
            if isMark { marks.append(d) } else { gaps.append(d) }
            if marks.count >= 6 {
                dot = 0.06
                update(force: true)
                let events = warm!
                warm = nil
                for (m, x, q) in events { if m { mark(x, snr: q ?? 0) } else { gapRunning(x) } }
            }
            return
        }
        if isMark {
            if d < 0.35 * unit { return }
            marks.append(d)
            if marks.count > 24 { marks.removeFirst(marks.count - 24) }
            if !manual { update(force: false) }
            mark(d, snr: snr ?? 0)
        } else {
            if d < 10 * unit {
                gaps.append(d)
                if gaps.count > 30 { gaps.removeFirst(gaps.count - 30) }
            }
            gapRunning(d)
        }
    }

    private func mark(_ d: Double, snr: Double) {
        symbol += d < (markSplit ?? 2 * unit) ? "." : "-"
        let u = unit
        elements.append((snr, min(abs(log(d / u)), abs(log(d / (3 * u))))))
        spaceEmitted = 0
    }

    func gapRunning(_ g: Double) {
        guard warm == nil, dot != nil else { return }
        let u = unit
        let cs = charSplit ?? 2 * u
        if !symbol.isEmpty && g > cs {
            let decoded = symbol.count <= 8 ? MorseCode.decode(symbol) : nil
            let n = Double(max(1, elements.count))
            let snr = elements.isEmpty ? 0 : elements.map(\.snr).reduce(0, +) / n
            let terr = elements.isEmpty ? 1 : elements.map(\.terr).reduce(0, +) / n
            emitChar?(decoded ?? "*", snr, terr)
            elements.removeAll()
            symbol = ""
            spaceEmitted = 1
        }
        let ws = charSplit != nil ? min(max(2.4 * cs, 4 * u), 6.5 * u) : 5 * u
        if spaceEmitted == 1 && g > ws {
            emitSpace?()
            spaceEmitted = 2
        }
    }

    private func update(force: Bool) {
        let m = marks.filter { $0 >= 0.012 }
        guard m.count >= 3 else { return }
        let lm = m.map { log($0) }, ln3 = log(3.0)
        var bestCost = Double.infinity, best = 0.06
        for g in Self.grid {
            let lg = log(g)
            var cost = 0.0
            for l in lm {
                let e = min(abs(l - lg), abs(l - lg - ln3))
                cost += min(e * e / 0.09, 1)
            }
            if !force, let d = dot { cost += 0.3 * abs(lg - log(d)) }
            if cost < bestCost { bestCost = cost; best = g }
        }
        fit = bestCost / Double(m.count)
        let r = best / (dot ?? best)
        if force || r > 1.4 || r < 0.7 { dot = best } else { dot = 0.7 * dot! + 0.3 * best }
        dot = min(0.24, max(0.02, dot!))
        let u = dot!
        let dits = m.filter { $0 < 2 * u }, dahs = m.filter { $0 >= 2 * u }
        if dits.count >= 3 && dahs.count >= 3 {
            markSplit = min(max((median(dits) * median(dahs)).squareRoot(), 1.6 * u), 2.6 * u)
        }
        let gs = gaps.filter { $0 >= 0.4 * u }
        if gs.count >= 8 {
            let intra = gs.filter { $0 < 2 * u }, inter = gs.filter { $0 >= 2 * u && $0 < 5 * u }
            if intra.count >= 3 && inter.count >= 2 {
                charSplit = min(max((median(intra) * median(inter)).squareRoot(), 1.6 * u), 2.6 * u)
            }
        }
    }
}

/// Exact carrier frequency from a 16384-point FFT (0.49 Hz bins) with parabolic interpolation.
final class FineTone {
    private let size = 16384
    private let fs: Double
    private let setup: vDSP_DFT_Setup
    private var re: [Float], im: [Float], outRe: [Float], outIm: [Float]

    init(sampleRate: Double) {
        fs = sampleRate
        setup = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(16384), .FORWARD)!
        re = [Float](repeating: 0, count: 16384); im = re; outRe = re; outIm = re
    }

    deinit { vDSP_DFT_DestroySetup(setup) }

    func measure(_ x: [Float], near f0: Double, span: Double) -> Double {
        let n = min(x.count, size)
        guard n > 64 else { return f0 }
        for i in 0..<size { re[i] = 0; im[i] = 0 }
        for i in 0..<n {
            let phase: Double = 2 * Double.pi * Double(i) / Double(n - 1)
            let w = Float(0.5 - 0.5 * cos(phase))
            re[i] = x[x.count - n + i] * w
        }
        vDSP_DFT_Execute(setup, re, im, &outRe, &outIm)
        let df = fs / Double(size)
        let lo = max(1, Int((f0 - span) / df)), hi = min(size / 2 - 2, Int((f0 + span) / df))
        guard hi > lo else { return f0 }
        var best = lo, bestP: Float = -1
        for k in lo...hi {
            let p = outRe[k] * outRe[k] + outIm[k] * outIm[k]
            if p > bestP { bestP = p; best = k }
        }
        func lp(_ k: Int) -> Double { log(Double(outRe[k] * outRe[k] + outIm[k] * outIm[k]) + 1e-30) }
        let a = lp(best - 1), b = lp(best), c = lp(best + 1), den = a - 2 * b + c
        let off = den < 0 ? max(-0.5, min(0.5, 0.5 * (a - c) / den)) : 0
        return (Double(best) + off) * df
    }
}

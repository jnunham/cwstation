import Accelerate
import Foundation

// MARK: - Settings and status

public struct DecoderSettings: Equatable, Codable {
    /// Where to look first: the radio's CW pitch (read over CAT), or wherever the operator clicked.
    public var pitchHz: Double = 600
    public var autoSpeed = true
    public var manualWPM: Double = 20
    /// 0 = off (show everything), 2 = default, 10 = only solid copy. Raises the word-quality bar and,
    /// above 3, the detectors' noise gate.
    public var squelch: Double = 2

    public init() {}

    enum CodingKeys: String, CodingKey { case pitchHz, autoSpeed, manualWPM, squelch }

    /// Tolerant decoding so settings saved by older versions (which had other fields) still load.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        pitchHz = try c.decodeIfPresent(Double.self, forKey: .pitchHz) ?? 600
        autoSpeed = try c.decodeIfPresent(Bool.self, forKey: .autoSpeed) ?? true
        manualWPM = try c.decodeIfPresent(Double.self, forKey: .manualWPM) ?? 20
        squelch = (try? c.decodeIfPresent(Double.self, forKey: .squelch)) ?? 2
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
    /// Which of the three detectors is being shown: "sensitive", "sharp" or "levelled".
    public var detector = "sensitive"
    /// Static crashes detected recently; the noise blanker is working.
    public var staticCrashes = false
    public init() {}
}

// MARK: - Decoder

/// Hands-off streaming CW decoder (8 kHz input). Mirrors `Tools/decoder_parallel.py` (with
/// `decoder_quality.py` and `decoder_reference.py`); `Tools/realsim.py` simulates the FTDX10 receive
/// chain used to tune it: radio filters down to 50 Hz, AGC, crowded contest bands, QSB, static.
///
/// * A 51-channel filterbank (250–1250 Hz) finds keyed signals. Activity is measured against the
///   median of all channels in the same frame, which stays consistent for any filter width.
/// * It anchors on the preferred pitch (the radio's CW pitch); the exact tone comes from a 16k FFT.
/// * Three detectors decode the tone in parallel, each with its own timing and word gate:
///   sensitive (gentle filter, absolute level: weak signals, narrow filters),
///   sharp (sharp filter, absolute level: crowded bands),
///   levelled (sharp filter, noise-referenced: AGC ducking from one strong neighbour, static).
///   Every finished word is scored on how much it looks like real traffic; the detector with the best
///   score over the last 8 s is shown, switching only between words.
/// * Static crashes (most channels jump ≥ 9 dB within 8 ms) are blanked, except behind a narrow
///   radio filter, which has already confined them.
public final class CWDecoder {
    public let sampleRate: Double
    public var settings: DecoderSettings { didSet { settingsChanged(from: oldValue) } }
    /// Text that passed the quality gate: a word at a time ("CQ "), or each character when squelch is off.
    public var onText: ((String) -> Void)?
    /// The word being decoded right now, before it's judged (show it dimmed); "" when cleared.
    public var onPending: ((String) -> Void)?
    public private(set) var status = DecoderStatus()

    static let hop = 16
    static let f0 = 250.0, fStep = 20.0, channels = 51
    static let zoneHz = 60.0
    static let names = ["sensitive", "sharp", "levelled"]
    let dt: Double

    private let bank: FilterBank
    private var chains: [DecodeChain] = []
    private var leader = 0
    private let fine: FineTone

    // Audio history for replay and fine tone measurement.
    private var ring: [Float]
    private var ringPos = 0
    private var ringCount = 0
    private var samplesInFrame = 0

    // Noise reference and band shape.
    private var refHist: [Double] = []
    private var refRing: [Double] = []
    private var slow: [Double]
    private var passband: [Bool]
    private var narrow = false
    private var pHist: [[Double]] = []

    // Noise blanker (static crashes).
    private var jumpRing: [Bool] = []
    private var jumpFrames: [Int] = []
    private var blankLeft = 0
    private var staticActive = false
    static let blankJump = 8.0        // ≥ 9 dB within 8 ms
    static let blankHold = 12         // frames (24 ms)

    // Activity history (10 ms smoothed, relative to the frame's median channel) per channel.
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
        fine = FineTone(sampleRate: sampleRate)
        ring = [Float](repeating: 0, count: Int(1.5 * sampleRate))
        slow = [Double](repeating: 0, count: Self.channels)
        passband = [Bool](repeating: true, count: Self.channels)
        histLen = Int(2.5 / dt)
        hist = [Float](repeating: 0, count: Self.channels * histLen)
        smBuf = Array(repeating: [Double](repeating: 0, count: Self.channels), count: 5)
        activity = [Double](repeating: 0, count: Self.channels)
        pitch = settings.pitchHz
        status.pitchHz = pitch
        makeChains()
    }

    private func makeChains() {
        let paths = [DetectorPath(sharp: false, normalise: false, sampleRate: sampleRate),
                     DetectorPath(sharp: true, normalise: false, sampleRate: sampleRate),
                     DetectorPath(sharp: true, normalise: true, sampleRate: sampleRate)]
        chains = paths.enumerated().map { i, p in
            let c = DecodeChain(index: i, path: p, squelch: settings.squelch,
                                manualWPM: settings.autoSpeed ? nil : max(5, min(60, settings.manualWPM)))
            c.onStream = { [weak self] idx, text in      // squelch off: live characters from the shown detector
                guard let self, idx == self.leader else { return }
                self.onText?(text)
            }
            c.onPending = { [weak self] idx, word in
                guard let self, idx == self.leader else { return }
                self.onPending?(word)
            }
            c.onWord = { [weak self] idx, raw, accepted in self?.wordFinished(idx, raw: raw, accepted: accepted) }
            return c
        }
        applySquelch()
    }

    private func applySquelch() {
        for c in chains {
            c.gate.squelch = settings.squelch
            c.path.extraGate = max(0, settings.squelch - 3) * 0.5
        }
    }

    // MARK: Voting

    /// Words from the three chains that end within 0.3 s of each other form a slot.
    private struct Slot { let first: Int; var words: [Int: (raw: String, accepted: String)] }
    private var slots: [Slot] = []
    static let slotFrames = 150

    private func wordFinished(_ idx: Int, raw: String, accepted: String) {
        chooseLeader()
        guard settings.squelch > 0 else { return }       // squelch off streams characters instead
        if let i = slots.firstIndex(where: { $0.words[idx] == nil && frames - $0.first <= Self.slotFrames }) {
            slots[i].words[idx] = (raw, accepted)
        } else {
            slots.append(Slot(first: frames, words: [idx: (raw, accepted)]))
        }
        resolveSlots(force: false)
    }

    /// A word two detectors agree on wins (it's almost certainly right); otherwise the leader's version.
    private func resolveSlots(force: Bool) {
        while let slot = slots.first {
            if !force && slot.words.count < chains.count && frames - slot.first <= Self.slotFrames { break }
            slots.removeFirst()
            var votes: [String: [Int]] = [:]
            for (i, w) in slot.words.sorted(by: { $0.key < $1.key }) { votes[w.raw, default: []].append(i) }
            if let agreed = votes.first(where: { $0.value.count >= 2 }) {
                let order = agreed.value.contains(leader) ? [leader] + agreed.value : agreed.value
                if let text = order.compactMap({ slot.words[$0]?.accepted }).first(where: { !$0.isEmpty }) { onText?(text) }
            } else if let w = slot.words[leader], !w.accepted.isEmpty {
                onText?(w.accepted)
            }
        }
    }

    /// Show the detector whose recent words look most like real traffic (needs a clear lead to switch).
    private func chooseLeader() {
        let scores = chains.map { $0.score(now: frames) }
        let best = scores.indices.max { scores[$0] < scores[$1] }!
        if best != leader && scores[best] > scores[leader] + 2 {
            leader = best
            onPending?(chains[best].pendingWord)
        }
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
        flushAll()
        makeChains()
        jumpRing.removeAll(); jumpFrames.removeAll(); blankLeft = 0; staticActive = false
        ringPos = 0; ringCount = 0; samplesInFrame = 0
        refHist.removeAll(); refRing.removeAll(); pHist.removeAll()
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
            if let t = tone { for c in chains { c.path.push(x, tone: t) } }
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
        let jumped = detectStaticCrash(p)

        // Activity history, relative to this frame's median channel.
        let K = Self.channels
        let med = median(p) + 1e-30
        for k in 0..<K { smBuf[smPos][k] = p[k] / med }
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
            for c in chains { c.feed(c.path.takeFrame(), ref: ref, blank: blank) }
        }
        if frames % 10 == 0 && !slots.isEmpty { resolveSlots(force: false) }
        if frames % 25 == 0 { updateStatus() }
    }

    /// Static crash: most passband channels jump ≥ 9 dB within 8 ms (a station keying lifts only a few,
    /// AGC recovery is far slower). Not used behind a narrow radio filter.
    private func detectStaticCrash(_ p: [Double]) -> Bool {
        pHist.append(p)
        if pHist.count > 5 { pHist.removeFirst() }
        var jump = false
        if !narrow && pHist.count == 5 {
            var jumpedCount = 0, bandCount = 0
            for k in 0..<Self.channels where passband[k] {
                bandCount += 1
                let prev = min(pHist[0][k], pHist[1][k], pHist[2][k], pHist[3][k])
                if p[k] > Self.blankJump * prev { jumpedCount += 1 }
            }
            jump = Double(jumpedCount) >= 0.6 * Double(max(1, bandCount))
        }
        jumpRing.append(jump)
        if jumpRing.count > 800 { jumpRing.removeFirst(jumpRing.count - 800) }
        if jump && (jumpFrames.last.map { frames - $0 > 10 } ?? true) { jumpFrames.append(frames) }
        jumpFrames.removeAll { frames - $0 >= 2500 }
        staticActive = jumpFrames.count >= 3
        return jump
    }

    // MARK: Noise reference

    private func noiseReference(_ p: [Double]) -> Double {
        let K = Self.channels
        if frames == 1 { slow = p } else { for k in 0..<K { slow[k] += 0.002 * (p[k] - slow[k]) } }
        // Passband (for the blanker): the level shared by the most channels is the noise floor.
        let ls = slow.map { 10 * log10($0 + 1e-30) }.sorted()
        var bestN = 0, bestLevel = ls[0], j = 0
        for i in 0..<K {
            while ls[j] < ls[i] - 3 { j += 1 }
            if i - j + 1 >= bestN { bestN = i - j + 1; bestLevel = median(Array(ls[j...i])) }
        }
        let noise = pow(10, bestLevel / 10)
        for k in 0..<K { passband[k] = slow[k] > noise / 2.5 }
        // Narrow radio filter: most channels far below the upper quartile (250–500 Hz filters),
        // or a few channels towering > 40 dB over the rest (50–100 Hz filters).
        let p75 = percentile(slow, 75), medSlow = median(slow)
        let near75 = slow.filter { $0 > p75 / 100 }.count
        narrow = Double(near75) < 0.6 * Double(K) || (slow.max() ?? 0) > 1e4 * medSlow
        // Reference for the levelled detector: the quietest 10 % of channels this frame. Stays on noise
        // even with several stations keying, and moves with the AGC.
        let r = percentile(p, 10)
        refHist.append(r)
        if refHist.count > 10 { refHist.removeFirst() }
        let ref = median(refHist) + 1e-20
        refRing.append(ref)
        if refRing.count > Int(1.6 / dt) { refRing.removeFirst(refRing.count - Int(1.6 / dt)) }
        return ref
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
        flushAll()
        makeChains()
        replay(audio)
    }

    /// Runs the last 1.5 s through fresh detectors so the first characters of the station aren't lost.
    private func replay(_ audio: [Float]) {
        guard let t = tone else { return }
        var powers: [[Double]] = Array(repeating: [], count: chains.count)
        var n = 0
        for s in audio {
            let x = Double(s)
            for c in chains { c.path.push(x, tone: t) }
            n += 1
            if n == Self.hop {
                n = 0
                for (i, c) in chains.enumerated() { powers[i].append(c.path.takeFrame()) }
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
            for (i, c) in chains.enumerated() { c.feed(powers[i][f], ref: refs[f], blank: blank) }
        }
        blankLeft = hold
    }

    // MARK: Status

    private func updateStatus() {
        let c = chains[leader], p = c.path
        status.toneHz = tone
        status.pitchHz = pitch
        // Speed shown = median of the three detectors' estimates (one filter can skew its own).
        let speeds = chains.compactMap { $0.timing.dot.map { 1.2 / $0 } }
        status.wpm = speeds.isEmpty ? nil : median(speeds)
        status.snrDB = max(0, p.hi - p.lo)
        status.keyDown = p.keyDown
        status.level = max(0, min(1, (p.lastLevel - p.lo) / 30))
        status.detector = Self.names[leader]
        status.candidates = stableCandidates.map(channelHz)
        status.staticCrashes = staticActive
        let silent = Double(p.sinceMark) * dt
        if tone == nil || silent > 5 {
            status.confidence = max(0, status.confidence - 0.02)
        } else {
            let snr = max(0, min(1, (status.snrDB - 6) / 14))
            let fit = max(0, 1 - c.timing.fit)
            let quality = max(0, min(1, (c.score(now: frames) + 4) / 20))
            status.confidence += 0.2 * ((0.3 * snr + 0.3 * fit + 0.4 * quality) - status.confidence)
        }
    }

    private func settingsChanged(from old: DecoderSettings) {
        if old.pitchHz != settings.pitchHz { pitch = settings.pitchHz; status.pitchHz = pitch }
        if old.autoSpeed != settings.autoSpeed || old.manualWPM != settings.manualWPM {
            flushAll()
            makeChains()
        }
        if old.squelch != settings.squelch {
            if settings.squelch <= 0 { chains.forEach { $0.gate.flush() } }
            applySquelch()
        }
    }

    /// Finish every pending word and show the result (before a change of station or settings).
    private func flushAll() {
        chains.forEach { $0.flush() }
        resolveSlots(force: true)
    }

    // MARK: Helpers

    private func channelHz(_ k: Int) -> Double { Self.f0 + Double(k) * Self.fStep }
    private func nearestChannel(_ hz: Double) -> Int { max(0, min(Self.channels - 1, Int(((hz - Self.f0) / Self.fStep).rounded()))) }

    private func ringChronological() -> [Float] {
        if ringCount < ring.count { return Array(ring[0..<ringCount]) }
        return Array(ring[ringPos...] + ring[..<ringPos])
    }
}

/// One detector's full decoding chain: detector → timing → word gate, plus a record of how much its
/// recent words look like real traffic.
final class DecodeChain {
    let index: Int
    let path: DetectorPath
    let gate: WordGate
    let timing: TimingClassifier
    /// Characters as decoded, when squelch is off.
    var onStream: ((Int, String) -> Void)?
    var onPending: ((Int, String) -> Void)?
    /// A finished word: (chain, raw word, text the gate accepted or "").
    var onWord: ((Int, String, String) -> Void)?
    private(set) var pendingWord = ""
    private var acceptedBuffer = ""
    private var word: [(ch: String, terr: Double)] = []
    private var history: [(frame: Int, score: Double)] = []
    private var frame = 0

    init(index: Int, path: DetectorPath, squelch: Double, manualWPM: Double?) {
        self.index = index
        self.path = path
        gate = WordGate(squelch: squelch)
        timing = TimingClassifier(manualWPM: manualWPM)
        gate.onText = { [weak self] t in
            guard let self else { return }
            if self.gate.squelch <= 0 { self.onStream?(self.index, t) } else { self.acceptedBuffer += t }
        }
        gate.onPending = { [weak self] w in
            guard let self else { return }
            self.pendingWord = w
            self.onPending?(self.index, w)
        }
        timing.emitChar = { [weak self] ch, snr, terr in
            guard let self else { return }
            self.word.append((ch, terr))
            self.gate.character(ch, snr: snr, timingError: terr)
        }
        timing.emitSpace = { [weak self] in self?.wordEnded() }
    }

    func feed(_ pw: Double, ref: Double, blank: Bool) {
        frame += 1
        path.level(pw, ref: ref, unit: timing.unit, blank: blank) { [unowned self] mark, d, snr in
            if let m = mark { self.timing.interval(m, d, snr: snr) } else { self.timing.gapRunning(d) }
        }
    }

    private func wordEnded() {
        guard !word.isEmpty else { gate.space(); return }
        let w = word.map(\.ch).joined()
        let terr = word.map(\.terr).reduce(0, +) / Double(word.count)
        history.append((frame, Self.score(w, timingError: terr)))
        history.removeAll { frame - $0.frame >= 4000 }
        word.removeAll()
        acceptedBuffer = ""
        gate.space()
        let accepted = acceptedBuffer
        acceptedBuffer = ""
        onWord?(index, w, accepted)
    }

    func flush() {
        if !word.isEmpty { wordEnded() } else { gate.flush() }
    }

    /// Sum of word scores over the last 8 s.
    func score(now: Int) -> Double {
        history.filter { frame - $0.frame < 4000 }.reduce(0) { $0 + $1.score }
    }

    /// Words that look like real traffic score positive; fragments and unknowns cost, so garbage can't
    /// add up to a high score.
    static func score(_ w: String, timingError: Double) -> Double {
        let unknown = Double(w.filter { $0 == "*" }.count)
        var s: Double
        if WordGate.isPlausible(w) && unknown == 0 {
            s = 3 + 0.3 * Double(min(w.count, 6))
        } else if w.count <= 2 && w.allSatisfy({ WordGate.noisy.contains($0) }) {
            s = -2
        } else {
            s = -1
        }
        s -= 2 * unknown
        if timingError > 0.35 { s -= 1 }
        return s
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
    /// Sharp 70 Hz Butterworth + key-up debounce (else two gentle one-poles, 100 Hz).
    let sharp: Bool
    /// Divide by the noise reference (cancels AGC ducking and static); else absolute level.
    let normalise: Bool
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

    init(sharp: Bool, normalise: Bool, sampleRate: Double) {
        self.sharp = sharp
        self.normalise = normalise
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
        if sharp {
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
            let emit: (Bool?, Double) -> Void = { mark, raw in
                // The sharp filter shortens marks and lengthens gaps by about 4 ms; undo that.
                let d = self.sharp ? (mark == true ? raw + 0.004 : max(0, raw - 0.004)) : raw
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
        let z = 10 * log10((normalise ? pw / ref : pw) + 1e-20)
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
        if sharp && keyDown && !on {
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

import Foundation

public struct DecoderSettings: Equatable, Codable {
    public var autoTone = true
    /// Used when `autoTone` is false, or as the initial value after a click on the waterfall.
    public var toneHz: Double = 600
    /// Detector bandwidth. Narrower = better weak-signal performance, but slower edges.
    public var bandwidthHz: Double = 100
    public var autoSpeed = true
    public var manualWPM: Double = 20
    /// Extra dB the signal must clear above the noise gate. 0 = default sensitivity.
    public var squelchDB: Double = 0
    public init() {}
}

public struct DecoderStatus: Equatable {
    public var toneHz: Double?
    public var wpm: Double?
    public var snrDB: Double = 0
    public var keyDown = false
    /// 0…1. Blends signal-to-noise, how well element timing fits a dit/dah model, and unknown-character rate.
    public var confidence: Double = 0
    /// 0…1 for a level meter.
    public var level: Double = 0
    public init() {}
}

/// Streaming CW decoder.
///
/// Pipeline (all at 8 kHz):
/// 1. Tone acquisition: persistent spectral peak (ToneDetector), or the operator's chosen tone.
/// 2. Quadrature mix to baseband + two cascaded one-pole low-pass filters (bandwidth set by user).
/// 3. 2 ms power frames, short smoothing (~¼ dit), converted to dB.
/// 4. Decision-directed level tracking: `lo` (noise), `hi` (mark level, updated element by element so
///    it follows QSB), and a ~98th-percentile noise gate so noise alone never opens the decoder.
///    Threshold is the amplitude midpoint with hysteresis (dB-midpoint would stretch marks at high SNR).
/// 5. Speed: robust grid search for the dit length that best explains the last 20 marks as dits or dahs
///    (tolerant of glitches and heavy/light weighting). First 6 marks are buffered and replayed once the
///    speed is known, so the first characters aren't lost.
/// 6. Classification: mark < 2 dits → dit; gap > 2 dits → end of char; > 5 dits → word space.
///
/// `Tools/decoder_reference.py` is the NumPy model this file mirrors; it was used to tune the constants.
public final class CWDecoder {
    public let sampleRate: Double
    public var settings: DecoderSettings { didSet { settingsChanged(from: oldValue) } }
    /// Receives decoded text as it is produced (characters, " ", "\n").
    public var onText: ((String) -> Void)?
    public private(set) var status = DecoderStatus()

    // Constants (see reference model).
    private let hop = 16
    private let frameDT: Double
    private static let warmupMarks = 6
    private static let minMark = 0.012
    private static let grid: [Double] = (0..<80).map { exp(log(0.02) + (log(0.24) - log(0.02)) * Double($0) / 79) }

    // Tone / demodulator state.
    private let toneDetector: ToneDetector
    private var tone: Double?
    private var phase = 0.0
    private var alpha = 0.0
    private var i1 = 0.0, q1 = 0.0, i2 = 0.0, q2 = 0.0
    private var acc = 0.0
    private var accN = 0
    private var preBuffer: [Float] = []

    // Level tracking.
    private var hist: [Double] = []
    private var recentL: [Double] = []
    private var lo = 0.0, hi = 0.0, npk = 0.0
    private var settleFrames = 0
    private var markPeak = -999.0

    // Timing.
    private var keyState = false
    private var run = 0
    private var sinceMark = 0
    private var dot: Double?
    private var marks: [Double] = []
    private var warm: [(Bool, Double)]? = nil
    private var symbol = ""
    private var spaceEmitted = 0
    private var newlineEmitted = true
    private var recentChars: [Bool] = []   // true = recognised
    private var fitCost = 1.0

    public init(sampleRate: Double = 8000, settings: DecoderSettings = DecoderSettings()) {
        self.sampleRate = sampleRate
        self.settings = settings
        self.frameDT = Double(hop) / sampleRate
        self.toneDetector = ToneDetector(sampleRate: sampleRate)
        configureFilter()
        if !settings.autoTone { tone = settings.toneHz }
        if !settings.autoSpeed { dot = 1.2 / settings.manualWPM }
    }

    // MARK: Public control

    /// Lock onto a tone chosen by the operator (e.g. a click on the waterfall).
    /// Switches automatic tone tracking off so the decoder stays on this signal.
    public func select(toneHz: Double) {
        var s = settings
        s.autoTone = false
        s.toneHz = toneHz
        settings = s
        lock(to: toneHz)
    }

    /// Clears all adaptive state (keeps settings).
    public func reset() {
        tone = settings.autoTone ? nil : settings.toneHz
        toneDetector.reset()
        preBuffer.removeAll()
        resetDemod()
        resetLevels()
        dot = settings.autoSpeed ? nil : 1.2 / settings.manualWPM
        marks.removeAll(); warm = nil; symbol = ""; spaceEmitted = 0
        recentChars.removeAll(); fitCost = 1
        status = DecoderStatus()
    }

    // MARK: Processing

    public func process(_ samples: [Float]) {
        if settings.autoTone {
            let detected = toneDetector.process(samples)
            if tone == nil {
                preBuffer.append(contentsOf: samples)
                let keep = Int(1.5 * sampleRate)
                if preBuffer.count > keep { preBuffer.removeFirst(preBuffer.count - keep) }
                guard let d = detected else { return }
                lock(to: d)
                let replay = preBuffer
                preBuffer.removeAll()
                demodulate(replay)
                return
            } else if let d = detected, let t = tone, toneDetector.framesSinceDetection == 0 {
                if abs(d - t) <= settings.bandwidthHz / 2 {
                    tone = t + 0.05 * (d - t)                 // gentle AFC
                } else if Double(sinceMark) * frameDT > 4 {    // quiet for a while and a new signal appeared
                    lock(to: d)
                }
            }
        }
        guard tone != nil else { return }
        demodulate(samples)
    }

    private func demodulate(_ samples: [Float]) {
        guard let t = tone else { return }
        let w = 2 * Double.pi * t / sampleRate
        let a = alpha
        for s in samples {
            phase += w
            if phase > Double.pi { phase -= 2 * Double.pi }
            let x = Double(s)
            let i = x * cos(phase), q = -x * sin(phase)
            i1 += a * (i - i1); q1 += a * (q - q1)
            i2 += a * (i1 - i2); q2 += a * (q1 - q2)
            acc += i2 * i2 + q2 * q2
            accN += 1
            if accN == hop {
                frame(acc / Double(hop))
                acc = 0; accN = 0
            }
        }
    }

    private var unit: Double { dot ?? 0.06 }

    private func frame(_ p: Double) {
        let k = max(1, Int((min(0.012, max(0.002, 0.25 * unit)) / frameDT).rounded()))
        hist.append(p)
        if hist.count > 64 { hist.removeFirst(hist.count - 64) }
        let tail = hist.suffix(k)
        let L = 10 * log10(tail.reduce(0, +) / Double(tail.count) + 1e-12)
        recentL.append(L)
        if recentL.count > 5 { recentL.removeFirst() }
        let Ls = recentL.min() ?? L   // sustained over ~10 ms: ignores noise spikes

        settleFrames += 1
        if settleFrames <= 50 {        // 100 ms: learn the noise floor, decide nothing
            lo = settleFrames == 1 ? L : lo + (L - lo) / Double(settleFrames)
            hi = lo + 3; npk = lo + 6
            return
        }

        let span = hi - lo
        let aHi = pow(10, hi / 20), aLo = pow(10, lo / 20), aL = pow(10, L / 20)
        let mid = aLo + 0.5 * (aHi - aLo), hyst = 0.1 * (aHi - aLo)
        var on = keyState
        let gate = npk + settings.squelchDB + (keyState ? 1 : 3)
        if hi < gate || span < 6 { on = false }
        else if aL > mid + hyst { on = true }
        else if aL < mid - hyst { on = false }

        if on {
            hi += Ls > hi ? 0.3 * (Ls - hi) : 0.02 * (L - hi)
            sinceMark = 0
            markPeak = max(markPeak, Ls)
        } else {
            lo += 0.02 * (L - lo)
            npk += Ls > npk ? 0.01 : -0.0002              // ~98th-percentile noise tracker
            npk = min(max(npk, lo + 3), lo + 10)
            if Ls > hi { hi += 0.3 * (Ls - hi) }
            sinceMark += 1
            if Double(sinceMark) * frameDT > 4 * unit { hi += 0.002 * (npk - hi) }
        }
        hi = max(hi, lo + 3)
        if keyState && !on && Double(run) * frameDT > Self.minMark {
            hi += 0.5 * (markPeak - hi)                    // follow QSB element by element
        }
        if !on { markPeak = -999 }

        if on == keyState {
            run += 1
            if !on { checkSpace() }
        } else {
            transition(duration: Double(run) * frameDT)
            keyState = on
            run = 1
        }
        updateStatus(L: L, span: span)
    }

    // MARK: Timing and classification

    private func transition(duration: Double) {
        if settings.autoSpeed && (dot == nil || warm != nil) {
            if warm == nil { warm = [] }
            if keyState && duration < Self.minMark { return }
            warm!.append((keyState, duration))
            if keyState { marks.append(duration) }
            if marks.count >= Self.warmupMarks {
                dot = 0.06
                updateDot(force: true)
                let events = warm!
                warm = nil
                for (isMark, d) in events {
                    if isMark { classifyMark(d) } else { classifyGap(d) }
                }
            }
            return
        }
        guard keyState else { return }      // gaps are handled continuously in checkSpace()
        if duration < 0.35 * unit { return } // glitch
        marks.append(duration)
        if marks.count > 20 { marks.removeFirst(marks.count - 20) }
        if settings.autoSpeed { updateDot(force: false) }
        classifyMark(duration)
    }

    private func classifyMark(_ d: Double) {
        symbol += d < 2 * unit ? "." : "-"
        spaceEmitted = 0
    }

    private func classifyGap(_ gap: Double) {
        let u = unit
        if !symbol.isEmpty && gap > 2 * u {
            let decoded = symbol.count <= 8 ? MorseCode.decode(symbol) : nil
            emit(decoded ?? "*")
            recentChars.append(decoded != nil)
            if recentChars.count > 30 { recentChars.removeFirst() }
            symbol = ""
            spaceEmitted = 1
        }
        if spaceEmitted == 1 && gap > 5 * u {
            emit(" ")
            spaceEmitted = 2
        }
        if spaceEmitted == 2 && gap > 4.0 && !newlineEmitted {
            emit("\n")
            spaceEmitted = 3
        }
    }

    private func checkSpace() {
        if dot == nil || warm != nil { return }
        classifyGap(Double(run) * frameDT)
    }

    private func emit(_ s: String) {
        newlineEmitted = (s == "\n")
        onText?(s)
    }

    private func updateDot(force: Bool) {
        let m = marks.filter { $0 >= Self.minMark }
        guard m.count >= 3 else { return }
        let lm = m.map { log($0) }
        let prev = log(dot ?? 0.06)
        let ln3 = log(3.0)
        var bestCost = Double.infinity, best = 0.06
        for g in Self.grid {
            let lg = log(g)
            var cost = 0.0
            for l in lm {
                let e = min(abs(l - lg), abs(l - lg - ln3))
                cost += min(e * e / 0.09, 1)
            }
            if !force { cost += 0.3 * abs(lg - prev) }
            if cost < bestCost { bestCost = cost; best = g }
        }
        fitCost = bestCost / Double(m.count)
        let r = best / (dot ?? best)
        if force || r > 1.4 || r < 0.7 { dot = best } else { dot = 0.7 * dot! + 0.3 * best }
    }

    // MARK: Status

    private func updateStatus(L: Double, span: Double) {
        status.toneHz = tone
        status.wpm = dot.map { 1.2 / $0 }
        status.snrDB = max(0, span)
        status.keyDown = keyState
        status.level = max(0, min(1, (L - lo) / 30))
        let silentFor = Double(sinceMark) * frameDT
        if marks.isEmpty || silentFor > 5 {
            status.confidence = max(0, status.confidence - 0.002)
        } else {
            let snrScore = max(0, min(1, (span - 6) / 14))
            let timingScore = max(0, 1 - fitCost)
            let known = recentChars.isEmpty ? 0.5 : Double(recentChars.filter { $0 }.count) / Double(recentChars.count)
            let target = 0.4 * snrScore + 0.4 * timingScore + 0.2 * known
            status.confidence += 0.02 * (target - status.confidence)
        }
    }

    // MARK: Helpers

    private func lock(to hz: Double) {
        tone = hz
        resetDemod()
        resetLevels()
    }

    private func configureFilter() {
        alpha = 1 - exp(-2 * Double.pi * (settings.bandwidthHz / 2) / sampleRate)
    }

    private func resetDemod() {
        phase = 0; i1 = 0; q1 = 0; i2 = 0; q2 = 0; acc = 0; accN = 0
    }

    private func resetLevels() {
        hist.removeAll(); recentL.removeAll(); settleFrames = 0
        keyState = false; run = 0; sinceMark = 0; markPeak = -999
    }

    private func settingsChanged(from old: DecoderSettings) {
        if old.bandwidthHz != settings.bandwidthHz { configureFilter() }
        if old.autoTone != settings.autoTone || (!settings.autoTone && old.toneHz != settings.toneHz) {
            if settings.autoTone { tone = nil; toneDetector.reset() } else { lock(to: settings.toneHz) }
        }
        if old.autoSpeed != settings.autoSpeed || (!settings.autoSpeed && old.manualWPM != settings.manualWPM) {
            if settings.autoSpeed { dot = nil; marks.removeAll(); warm = nil }
            else { dot = 1.2 / max(5, min(60, settings.manualWPM)); warm = nil }
        }
    }
}

import Foundation

/// Generates CW audio for tests, decoder evaluation and (later) practice mode.
/// SNR is quoted in a 2500 Hz noise bandwidth, the usual amateur convention.
public struct SignalSynth {
    public var sampleRate: Double = 8000
    public var toneHz: Double = 600
    public var wpm: Double = 20
    public var snrDB: Double = 20
    /// Random relative timing error per element (0.15 = sloppy human fist).
    public var jitter: Double = 0
    public var dahRatio: Double = 3
    public var leadSeconds: Double = 0.5
    public var seed: UInt64 = 1

    public init() {}

    public func render(_ text: String) -> [Float] {
        var rng = SplitMix64(seed: seed)
        let dot = 1.2 / wpm
        func j(_ d: Double) -> Double { max(0.2 * dot, d * (1 + jitter * rng.gaussian())) }
        var segs: [(Bool, Double)] = [(false, leadSeconds)]
        let words = text.uppercased().split(separator: " ", omittingEmptySubsequences: true)
        for (wi, word) in words.enumerated() {
            if wi > 0 { segs.append((false, j(7 * dot))) }
            for (ci, ch) in word.enumerated() {
                if ci > 0 { segs.append((false, j(3 * dot))) }
                guard let pattern = MorseCode.table[ch] else { continue }
                for (ei, el) in pattern.enumerated() {
                    if ei > 0 { segs.append((false, j(dot))) }
                    segs.append((true, j(el == "-" ? dahRatio * dot : dot)))
                }
            }
        }
        segs.append((false, leadSeconds))

        var env: [Double] = []
        for (on, d) in segs { env.append(contentsOf: repeatElement(on ? 1.0 : 0.0, count: Int(d * sampleRate))) }
        // 5 ms moving-average edge shaping (avoids key clicks in the synthetic signal).
        let k = max(1, Int(0.005 * sampleRate))
        var shaped = [Double](repeating: 0, count: env.count)
        var sum = 0.0
        for i in 0..<env.count {
            sum += env[i]
            if i >= k { sum -= env[i - k] }
            shaped[i] = sum / Double(k)
        }
        let noiseSigma = sqrt(0.5 / pow(10, snrDB / 10) * (sampleRate / 2) / 2500)
        let w = 2 * Double.pi * toneHz / sampleRate
        var out = [Float](repeating: 0, count: shaped.count)
        for i in 0..<shaped.count {
            out[i] = Float(shaped[i] * sin(w * Double(i)) + noiseSigma * rng.gaussian())
        }
        return out
    }
}

/// Small deterministic RNG so decoder tests are reproducible.
public struct SplitMix64 {
    private var state: UInt64
    private var spare: Double?
    public init(seed: UInt64) { state = seed &+ 0x9E3779B97F4A7C15 }
    public mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
    public mutating func uniform() -> Double { Double(next() >> 11) / Double(1 << 53) }
    public mutating func gaussian() -> Double {
        if let s = spare { spare = nil; return s }
        var u = 0.0
        repeat { u = uniform() } while u <= 1e-300
        let v = uniform()
        let r = sqrt(-2 * log(u)), t = 2 * Double.pi * v
        spare = r * sin(t)
        return r * cos(t)
    }
}

import Accelerate
import Foundation

/// Streaming power spectrum (Hann window, 50 % overlap) using vDSP's DFT.
/// Used both for the waterfall and for automatic tone acquisition.
public final class SpectrumAnalyzer {
    public let size: Int
    public let sampleRate: Double
    private let hop: Int
    private let window: [Float]
    private let setup: vDSP_DFT_Setup
    private var buffer: [Float] = []
    private var re: [Float], im: [Float], outRe: [Float], outIm: [Float]

    /// Bin spacing in Hz.
    public var binHz: Double { sampleRate / Double(size) }

    public init(size: Int = 1024, sampleRate: Double = 8000, overlap: Double = 0.5) {
        precondition(size >= 64 && (size & (size - 1)) == 0, "size must be a power of two")
        self.size = size
        self.sampleRate = sampleRate
        self.hop = max(1, Int(Double(size) * (1 - overlap)))
        self.window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: size, isHalfWindow: false)
        guard let s = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(size), .FORWARD) else {
            fatalError("vDSP_DFT_zop_CreateSetup failed for size \(size)")
        }
        self.setup = s
        re = [Float](repeating: 0, count: size)
        im = [Float](repeating: 0, count: size)
        outRe = re; outIm = re
        buffer.reserveCapacity(size * 2)
    }

    deinit { vDSP_DFT_DestroySetup(setup) }

    /// Feeds samples; calls `onSpectrum` with linear power for bins 0..<size/2 for every completed frame.
    public func process(_ samples: [Float], onSpectrum: ([Float]) -> Void) {
        buffer.append(contentsOf: samples)
        while buffer.count >= size {
            for i in 0..<size { re[i] = buffer[i] * window[i]; im[i] = 0 }
            vDSP_DFT_Execute(setup, re, im, &outRe, &outIm)
            var power = [Float](repeating: 0, count: size / 2)
            for k in 0..<(size / 2) { power[k] = outRe[k] * outRe[k] + outIm[k] * outIm[k] }
            buffer.removeFirst(hop)
            onSpectrum(power)
        }
    }

    public func reset() { buffer.removeAll(keepingCapacity: true) }
}

/// Finds a CW carrier: a narrow spectral peak that stays in the same place across several frames.
public final class ToneDetector {
    public var minHz: Double = 250
    public var maxHz: Double = 1200
    /// Peak must exceed the band median by this factor (linear power).
    public var peakFactor: Float = 10
    /// Consecutive frames the peak must persist.
    public var persistence = 4

    private let analyzer: SpectrumAnalyzer
    private var averaged: [Float]? = nil
    private var candidateBin: Int? = nil
    private var candidateCount = 0
    public private(set) var detectedHz: Double? = nil
    /// Spectrum frames since `detectedHz` was last confirmed (64 ms per frame at 8 kHz).
    public private(set) var framesSinceDetection = 0

    public init(sampleRate: Double = 8000) {
        analyzer = SpectrumAnalyzer(size: 1024, sampleRate: sampleRate)
    }

    public func reset() {
        analyzer.reset(); averaged = nil; candidateBin = nil; candidateCount = 0; detectedHz = nil; framesSinceDetection = 0
    }

    /// Returns the current detection (if any) after consuming `samples`.
    @discardableResult
    public func process(_ samples: [Float]) -> Double? {
        analyzer.process(samples) { p in
            if var a = averaged {
                for i in 0..<a.count { a[i] = 0.7 * a[i] + 0.3 * p[i] }
                averaged = a
            } else {
                averaged = p
            }
            evaluate()
        }
        return detectedHz
    }

    private func evaluate() {
        guard let s = averaged else { return }
        framesSinceDetection += 1
        let lo = max(1, Int(minHz / analyzer.binHz)), hi = min(s.count - 2, Int(maxHz / analyzer.binHz))
        guard hi > lo + 4 else { return }
        var best = lo
        for k in lo...hi where s[k] > s[best] { best = k }
        let band = Array(s[lo...hi]).sorted()
        let median = band[band.count / 2]
        let strong = s[best] > peakFactor * max(median, 1e-20)
        if strong, let c = candidateBin, abs(c - best) <= 1 {
            candidateCount += 1
        } else {
            candidateBin = strong ? best : nil
            candidateCount = strong ? 1 : 0
        }
        if candidateCount >= persistence {
            // Parabolic interpolation on log power for sub-bin accuracy.
            let a = log(Double(s[best - 1]) + 1e-20), b = log(Double(s[best]) + 1e-20), c = log(Double(s[best + 1]) + 1e-20)
            let denom = a - 2 * b + c
            let offset = denom != 0 ? 0.5 * (a - c) / denom : 0
            detectedHz = (Double(best) + max(-0.5, min(0.5, offset))) * analyzer.binHz
            framesSinceDetection = 0
        }
    }
}

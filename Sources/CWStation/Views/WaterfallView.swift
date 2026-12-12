import AppKit
import CWCore
import SwiftUI

/// Audio waterfall, 200–1400 Hz. Click a trace to decode it; the band shows the decoder bandwidth.
struct WaterfallView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        WaterfallCanvas(waterfall: model.waterfall, tone: model.decoderStatus.toneHz,
                        pitch: model.decoderStatus.pitchHz, candidates: model.decoderStatus.candidates,
                        bandwidth: 70, keyDown: model.decoderStatus.keyDown) { hz in
            model.selectTone(hz)
        }
    }
}

private struct WaterfallCanvas: View {
    @ObservedObject var waterfall: WaterfallModel
    let tone: Double?
    let pitch: Double
    let candidates: [Double]
    let bandwidth: Double
    let keyDown: Bool
    let onSelect: (Double) -> Void

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                Image(decorative: render(), scale: 1)
                    .resizable()
                    .interpolation(.medium)
                    .frame(width: geo.size.width, height: geo.size.height)

                // Pitch window: where the decoder looks first (±60 Hz).
                let pz = xFor(pitch - 60, width: geo.size.width), pw = xFor(pitch + 60, width: geo.size.width) - pz
                Rectangle()
                    .strokeBorder(Color.white.opacity(0.35), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                    .frame(width: max(2, pw), height: geo.size.height)
                    .offset(x: pz)
                // Other CW signals the decoder can see: click one to decode it.
                ForEach(candidates.filter { tone == nil || abs($0 - tone!) > 30 }, id: \.self) { c in
                    Image(systemName: "arrowtriangle.down.fill")
                        .font(.system(size: 8))
                        .foregroundStyle(.white.opacity(0.8))
                        .offset(x: xFor(c, width: geo.size.width) - 4, y: 1)
                }
                if let t = tone {
                    let x = xFor(t, width: geo.size.width)
                    let w = max(2, CGFloat(bandwidth / (waterfall.maxHz - waterfall.minHz)) * geo.size.width)
                    Rectangle()
                        .fill(Color.accentColor.opacity(0.18))
                        .frame(width: w, height: geo.size.height)
                        .offset(x: x - w / 2)
                    Rectangle()
                        .fill(keyDown ? Color.green : Color.accentColor)
                        .frame(width: 1.5, height: geo.size.height)
                        .offset(x: x)
                    Text("\(Int(t)) Hz")
                        .font(.caption2.monospacedDigit())
                        .padding(3)
                        .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 3))
                        .foregroundStyle(.white)
                        .offset(x: min(x + 4, geo.size.width - 60), y: 4)
                }
                scale(width: geo.size.width, height: geo.size.height)
            }
            .contentShape(Rectangle())
            .onTapGesture { location in
                let hz = waterfall.minHz + Double(location.x / geo.size.width) * (waterfall.maxHz - waterfall.minHz)
                onSelect(hz)
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .help("Click a signal to decode it")
        }
        .accessibilityLabel("Audio waterfall. Click a signal to select it for decoding.")
    }

    private func xFor(_ hz: Double, width: CGFloat) -> CGFloat {
        CGFloat((hz - waterfall.minHz) / (waterfall.maxHz - waterfall.minHz)) * width
    }

    private func scale(width: CGFloat, height: CGFloat) -> some View {
        ZStack(alignment: .bottomLeading) {
            ForEach(Array(stride(from: 400, through: 1200, by: 200)), id: \.self) { hz in
                Text("\(hz)")
                    .font(.system(size: 9).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.7))
                    .offset(x: xFor(Double(hz), width: width) - 10, y: height - 14)
            }
        }
    }

    /// Newest row at the top.
    private func render() -> CGImage {
        _ = waterfall.revision
        let rows = waterfall.snapshot()
        let w = rows.first?.count ?? 1, h = WaterfallModel.rows
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        for (r, row) in rows.reversed().enumerated() where r < h {
            for (c, v) in row.enumerated() where c < w {
                let (red, green, blue) = Self.palette(v)
                let i = (r * w + c) * 4
                pixels[i] = red; pixels[i + 1] = green; pixels[i + 2] = blue; pixels[i + 3] = 255
            }
        }
        for r in min(rows.count, h)..<h {   // empty area
            for c in 0..<w { let i = (r * w + c) * 4; pixels[i] = 12; pixels[i + 1] = 14; pixels[i + 2] = 22; pixels[i + 3] = 255 }
        }
        let provider = CGDataProvider(data: Data(pixels) as CFData)!
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                       space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)!
    }

    /// Dark navy → teal → yellow → white.
    private static func palette(_ v: Float) -> (UInt8, UInt8, UInt8) {
        let stops: [(Float, Float, Float)] = [(12, 14, 22), (20, 60, 110), (20, 160, 160), (240, 210, 60), (255, 255, 255)]
        let x = max(0, min(0.9999, v)) * Float(stops.count - 1)
        let i = Int(x), f = x - Float(i)
        let a = stops[i], b = stops[i + 1]
        return (UInt8(a.0 + (b.0 - a.0) * f), UInt8(a.1 + (b.1 - a.1) * f), UInt8(a.2 + (b.2 - a.2) * f))
    }
}

import AppKit
import CWCore
import SwiftUI

struct DecoderStatusBar: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        let st = model.decoderStatus
        HStack(spacing: 16) {
            Meter(label: "Signal", value: st.level, tint: st.keyDown ? .green : .accentColor)
            Meter(label: "Confidence", value: st.confidence, tint: st.confidence > 0.6 ? .green : st.confidence > 0.35 ? .yellow : .orange)

            Divider().frame(height: 18)

            // Where the decoder is listening, and why.
            HStack(spacing: 6) {
                Image(systemName: st.toneHz == nil ? "waveform.badge.magnifyingglass" : "waveform")
                    .foregroundStyle(.secondary)
                if let t = st.toneHz {
                    Text("\(Int(t.rounded())) Hz").font(.callout.monospacedDigit())
                } else {
                    Text("Listening…").font(.callout).foregroundStyle(.secondary)
                }
                Text(model.pitchFromRadio ? "radio pitch \(Int(st.pitchHz)) Hz" : "your pick")
                    .font(.caption).foregroundStyle(.secondary)
                if !model.pitchFromRadio {
                    Button("Back to radio pitch") { model.followRadioPitch() }
                        .buttonStyle(.borderless).font(.caption)
                }
            }
            .help("The decoder finds CW on the radio's pitch automatically. Click another trace on the waterfall to decode it instead.")

            Divider().frame(height: 18)

            // Speed: automatic unless the operator fixes it.
            Menu {
                Toggle("Automatic", isOn: $model.settings.decoder.autoSpeed)
                if !model.settings.decoder.autoSpeed {
                    Picker("Fixed speed", selection: $model.settings.decoder.manualWPM) {
                        ForEach([10.0, 13, 15, 18, 20, 22, 25, 28, 30, 35, 40], id: \.self) { Text("\(Int($0)) WPM").tag($0) }
                    }
                }
            } label: {
                Text(speedText(st)).font(.callout.monospacedDigit())
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Sending speed is detected automatically. Use this menu only to force a fixed speed.")

            Divider().frame(height: 18)

            SquelchControl(value: $model.settings.decoder.squelch)

            Spacer()

            if st.staticCrashes {
                Label("Static blanker", systemImage: "bolt.horizontal")
                    .font(.caption).foregroundStyle(.secondary)
                    .help("Static crashes detected: they're being blanked so they don't turn into dits.")
            } else if st.detector != "sensitive" {
                Label(st.detector == "sharp" ? "Crowded band mode" : "Levelled mode", systemImage: "shield.lefthalf.filled")
                    .font(.caption).foregroundStyle(.secondary)
                    .help("Three detectors decode in parallel; the one giving the cleanest copy is shown. This one copes with nearby stations and AGC pumping.")
            }
        }
        .font(.callout)
    }

    private func speedText(_ st: DecoderStatus) -> String {
        if !model.settings.decoder.autoSpeed { return "\(Int(model.settings.decoder.manualWPM)) WPM (fixed)" }
        return st.wpm.map { String(format: "%.0f WPM", $0) } ?? "— WPM"
    }
}

/// Squelch: 0 shows everything as it's decoded; higher values show only words the decoder is sure of.
struct SquelchControl: View {
    @Binding var value: Double

    var body: some View {
        HStack(spacing: 6) {
            Text("Squelch").font(.caption).foregroundStyle(.secondary)
            Slider(value: $value, in: 0...10, step: 1).frame(width: 110)
            Text(label).font(.caption.monospacedDigit()).frame(width: 34, alignment: .leading)
        }
        .help("Off: show everything as it's decoded, including guesses. Higher: only show words the decoder is confident about. 3 is the default.")
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Squelch")
        .accessibilityValue(label)
    }

    private var label: String { value <= 0 ? "Off" : "\(Int(value))" }
}

struct Meter: View {
    let label: String
    let value: Double
    let tint: Color

    var body: some View {
        HStack(spacing: 6) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.2))
                    Capsule().fill(tint).frame(width: max(3, g.size.width * CGFloat(max(0, min(1, value)))))
                }
            }
            .frame(width: 70, height: 7)
        }
        .accessibilityElement()
        .accessibilityLabel(label)
        .accessibilityValue("\(Int(value * 100)) percent")
    }
}

struct DecodedTextView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Received").font(.headline)
                Spacer()
                Button { model.copyDecoded() } label: { Image(systemName: "doc.on.doc") }.help("Copy (⇧⌘C)")
                Button { model.saveDecoded() } label: { Image(systemName: "square.and.arrow.down") }.help("Save (⌘S)")
                Button { model.clearDecoded() } label: { Image(systemName: "trash") }.help("Clear (⌘K)")
            }
            .buttonStyle(.borderless)

            ScrollViewReader { proxy in
                ScrollView {
                    (Text(model.decodedText) + Text(model.pendingWord).foregroundColor(.secondary))
                        .font(.system(size: 17, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        .padding(10)
                    Color.clear.frame(height: 1).id("end")
                }
                .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .textBackgroundColor)))
                .onChange(of: model.decodedText + model.pendingWord) { proxy.scrollTo("end", anchor: .bottom) }
            }
        }
    }
}

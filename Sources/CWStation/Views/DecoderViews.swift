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

            Toggle("Auto tone", isOn: $model.settings.decoder.autoTone).toggleStyle(.checkbox)
            HStack(spacing: 4) {
                TextField("Tone", value: $model.settings.decoder.toneHz, format: .number.precision(.fractionLength(0)))
                    .frame(width: 52).textFieldStyle(.roundedBorder)
                    .disabled(model.settings.decoder.autoTone)
                Text(st.toneHz.map { "\(Int($0)) Hz" } ?? "Hz").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }

            Divider().frame(height: 18)

            Toggle("Auto WPM", isOn: $model.settings.decoder.autoSpeed).toggleStyle(.checkbox)
            if model.settings.decoder.autoSpeed {
                Text(st.wpm.map { String(format: "%.0f WPM", $0) } ?? "— WPM").font(.callout.monospacedDigit()).frame(width: 64, alignment: .leading)
            } else {
                Stepper(value: $model.settings.decoder.manualWPM, in: 5...60, step: 1) {
                    Text("\(Int(model.settings.decoder.manualWPM)) WPM").font(.callout.monospacedDigit())
                }
            }

            Divider().frame(height: 18)

            HStack(spacing: 4) {
                Text("BW").font(.caption).foregroundStyle(.secondary)
                Picker("Bandwidth", selection: $model.settings.decoder.bandwidthHz) {
                    ForEach([50.0, 75, 100, 150, 250], id: \.self) { Text("\(Int($0)) Hz").tag($0) }
                }
                .labelsHidden().frame(width: 80)
            }
            HStack(spacing: 4) {
                Text("Squelch").font(.caption).foregroundStyle(.secondary)
                Slider(value: $model.settings.decoder.squelchDB, in: -3...12).frame(width: 80)
            }
            .help("Raise if noise prints random letters; lower to dig out weak signals")
            Spacer()
        }
        .font(.callout)
    }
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
                    Text(model.decodedText.isEmpty ? " " : model.decodedText)
                        .font(.system(size: 17, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        .padding(10)
                    Color.clear.frame(height: 1).id("end")
                }
                .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .textBackgroundColor)))
                .onChange(of: model.decodedText) { proxy.scrollTo("end", anchor: .bottom) }
            }
        }
    }
}

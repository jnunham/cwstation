import AppKit
import CWCore
import SwiftUI

struct MacroBar: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                QSOField(label: "Call", text: $model.settings.station.theirCall, width: 110)
                QSOField(label: "RST", text: $model.settings.station.report, width: 56)
                QSOField(label: "Name", text: $model.settings.station.theirName, width: 90)
                QSOField(label: "My park", text: $model.settings.station.myPark, width: 100)
                Button("Clear QSO") {
                    model.settings.station.theirCall = ""
                    model.settings.station.theirName = ""
                    model.settings.station.report = "5NN"
                }
                .buttonStyle(.borderless)
                Spacer()
                if model.settings.station.myCall.isEmpty {
                    SettingsLink { Text("Set your callsign in Settings → Station") }.font(.caption)
                }
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 6), spacing: 8) {
                ForEach(model.settings.macros) { m in
                    Button { model.runMacro(m) } label: {
                        VStack(spacing: 1) {
                            Text(m.label).font(.callout.weight(.medium)).lineLimit(1)
                            if let n = m.functionKey { Text("F\(n)").font(.caption2).foregroundStyle(.secondary) }
                        }
                        .frame(maxWidth: .infinity, minHeight: 34)
                    }
                    .help(MacroExpander.expand(m.text, context: model.settings.station).text)
                }
            }
        }
    }
}

struct QSOField: View {
    let label: String
    @Binding var text: String
    let width: CGFloat

    var body: some View {
        HStack(spacing: 4) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            TextField(label, text: Binding(get: { text }, set: { text = $0.uppercased() }))
                .font(.system(.body, design: .monospaced))
                .textFieldStyle(.roundedBorder)
                .frame(width: width)
        }
    }
}

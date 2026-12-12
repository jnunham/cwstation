import AppKit
import CWCore
import SwiftUI

struct MacroBar: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            let used = model.fieldsUsedByMacros
            HStack(spacing: 10) {
                QSOField(label: "My call", text: $model.settings.station.myCall, width: 100,
                         needed: used.contains("MYCALL"))
                QSOField(label: "My park", text: $model.settings.station.myPark, width: 96,
                         needed: used.contains("PARK") || used.contains("MYPARK"))
                QSOField(label: "State", text: $model.settings.station.myState, width: 44,
                         needed: used.contains("STATE"))
                Divider().frame(height: 20)
                QSOField(label: "Their call", text: $model.settings.station.theirCall, width: 100,
                         needed: used.contains("CALL"))
                QSOField(label: "RST", text: $model.settings.station.report, width: 52,
                         needed: used.contains("RST"))
                QSOField(label: "Name", text: $model.settings.station.theirName, width: 80,
                         needed: false)
                Button("Clear QSO") {
                    model.settings.station.theirCall = ""
                    model.settings.station.theirName = ""
                    model.settings.station.report = "5NN"
                }
                .buttonStyle(.borderless)
                Spacer()
                // Switch between everyday and contest macros in one click.
                Picker("Macros", selection: Binding(
                    get: { model.settings.macroSets[model.settings.activeMacroSetIndex].id },
                    set: { model.activateMacroSet($0) })) {
                    ForEach(model.settings.macroSets) { set in Text(set.name).tag(set.id) }
                }
                .frame(maxWidth: 240)
                .help("Macro set. Edit sets in Settings → Macros.")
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
                    .help("Sends: " + MacroExpander.expand(m.text, context: model.settings.station).text)
                }
            }
        }
    }
}

struct QSOField: View {
    let label: String
    @Binding var text: String
    let width: CGFloat
    /// Outlined when a macro uses this field and it's empty.
    var needed = false

    var body: some View {
        HStack(spacing: 4) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            TextField(label, text: Binding(get: { text }, set: { text = $0.uppercased() }))
                .font(.system(.body, design: .monospaced))
                .textFieldStyle(.roundedBorder)
                .frame(width: width)
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.orange, lineWidth: needed && text.isEmpty ? 1.5 : 0))
                .help(needed && text.isEmpty ? "A macro uses this field and it's empty" : label)
        }
    }
}

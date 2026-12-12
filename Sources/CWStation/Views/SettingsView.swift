import AppKit
import CWCore
import SwiftUI

struct SettingsView: View {
    var body: some View {
        TabView {
            RadioSettings().tabItem { Label("Radio", systemImage: "antenna.radiowaves.left.and.right") }
            StationSettings().tabItem { Label("Station", systemImage: "person.crop.circle") }
            SendingSettings().tabItem { Label("Sending", systemImage: "waveform") }
            MacroSettings().tabItem { Label("Macros", systemImage: "keyboard") }
            AudioSettings().tabItem { Label("Audio", systemImage: "speaker.wave.2") }
        }
        .frame(width: 620, height: 460)
        .padding()
    }
}

private struct RadioSettings: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Form {
            Section("CAT control") {
                Picker("CAT port", selection: $model.settings.catPortPath) {
                    Text("Automatic (FTDX10 Enhanced COM port)").tag(String?.none)
                    ForEach(model.ports) { p in Text(p.displayName).tag(String?.some(p.path)) }
                }
                Toggle("Demo radio (no hardware)", isOn: $model.settings.demoRadio)
                HStack {
                    Button("Rescan ports") { model.refreshDevices() }
                    Button("Reconnect") { model.connectRadio() }
                    Spacer()
                    Button("Diagnostics…") { openWindow(id: "diagnostics") }
                }
            }
            Section {
                Picker("Keying port", selection: $model.settings.keyingPortPath) {
                    Text("Automatic (Standard COM port of the same radio)").tag(String?.none)
                    ForEach(model.ports) { p in Text(p.displayName).tag(String?.some(p.path)) }
                }
                Picker("Keying line", selection: $model.settings.keyingSignal) {
                    ForEach(KeyingSignal.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
            } header: {
                Text("CW keying")
            } footer: {
                Text("On the radio: \(FTDX10Profile().keyingMenuHint). The keying line must match. Turn break-in (BK-IN) on to transmit; with it off you hear sidetone only. CW is keyed over the USB cable's second serial port; nothing else is needed.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

private struct StationSettings: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        Form {
            Section("Used by macros") {
                TextField("My callsign  {MYCALL}", text: upper(\.myCall))
                TextField("My name  {NAME}", text: upper(\.myName))
                TextField("QTH  {QTH}", text: upper(\.myQTH))
                TextField("State / province  {STATE}", text: upper(\.myState))
                TextField("Park reference  {PARK}", text: upper(\.myPark))
            }
        }
        .formStyle(.grouped)
    }

    private func upper(_ kp: WritableKeyPath<MacroContext, String>) -> Binding<String> {
        Binding(get: { model.settings.station[keyPath: kp] }, set: { model.settings.station[keyPath: kp] = $0.uppercased() })
    }
}

private struct SendingSettings: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        Form {
            Section("Timing") {
                LabeledContent("Character speed") {
                    Stepper("\(Int(model.settings.timing.wpm)) WPM", value: $model.settings.timing.wpm, in: 5...60, step: 1)
                }
                LabeledContent("Farnsworth (effective) speed") {
                    Stepper("\(Int(model.settings.timing.effectiveWPM)) WPM", value: $model.settings.timing.effectiveWPM, in: 5...60, step: 1)
                }
                LabeledContent("Extra character space") {
                    Slider(value: $model.settings.timing.extraCharacterSpace, in: 0...3, step: 0.25) {
                        Text(String(format: "%.2f dits", model.settings.timing.extraCharacterSpace))
                    }
                }
                LabeledContent("Weight (dah : dit)") {
                    Slider(value: $model.settings.timing.dahRatio, in: 2.8...3.6, step: 0.1) {
                        Text(String(format: "%.1f", model.settings.timing.dahRatio))
                    }
                }
            }
            Section("Radio") {
                Toggle("Keep the radio's keyer speed (KS) in step with this app", isOn: $model.settings.syncRadioSpeed)
            }
            Section("Prosigns") {
                Text("Type prosigns in angle brackets: <AR> <SK> <BT> <KN> <BK> <AS> <HH>. The characters + and = also send AR and BT.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

private struct MacroSettings: View {
    @EnvironmentObject var model: AppModel
    @State private var selection: UUID?

    private var setIndex: Int { model.settings.activeMacroSetIndex }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Picker("Macro set", selection: Binding(
                    get: { model.settings.macroSets[setIndex].id },
                    set: { model.activateMacroSet($0); selection = nil })) {
                    ForEach(model.settings.macroSets) { Text($0.name).tag($0.id) }
                }
                .frame(maxWidth: 280)
                TextField("Name", text: $model.settings.macroSets[setIndex].name)
                    .frame(maxWidth: 180)
                Menu("Add") {
                    ForEach(MacroSet.presets, id: \.name) { preset in
                        Button(preset.name) {
                            let set = preset.make()
                            model.settings.macroSets.append(set)
                            model.activateMacroSet(set.id)
                        }
                    }
                    Divider()
                    Button("Copy of this set") {
                        var set = model.settings.macroSets[setIndex]
                        set = MacroSet(name: set.name + " copy", macros: set.macros.map { Macro(label: $0.label, text: $0.text, functionKey: $0.functionKey, clearsCall: $0.clearsCall) })
                        model.settings.macroSets.append(set)
                        model.activateMacroSet(set.id)
                    }
                }
                .fixedSize()
                Button("Delete set") {
                    let id = model.settings.macroSets[setIndex].id
                    model.settings.macroSets.removeAll { $0.id == id }
                    model.settings.activeMacroSetID = model.settings.macroSets.first?.id
                    selection = nil
                }
                .disabled(model.settings.macroSets.count <= 1)
            }

            HStack(alignment: .top) {
                VStack {
                    List(selection: $selection) {
                        ForEach(model.settings.macros) { m in
                            HStack {
                                Text(m.label)
                                Spacer()
                                if let n = m.functionKey { Text("F\(n)").foregroundStyle(.secondary) }
                            }
                            .tag(m.id)
                        }
                        .onMove { model.settings.macros.move(fromOffsets: $0, toOffset: $1) }
                    }
                    HStack {
                        Button { let m = Macro(label: "New", text: ""); model.settings.macros.append(m); selection = m.id } label: { Image(systemName: "plus") }
                        Button { model.settings.macros.removeAll { $0.id == selection }; selection = nil } label: { Image(systemName: "minus") }
                            .disabled(selection == nil)
                        Spacer()
                    }
                    .buttonStyle(.borderless)
                }
                .frame(width: 200)

                if let i = model.settings.macros.firstIndex(where: { $0.id == selection }) {
                    Form {
                        TextField("Label", text: $model.settings.macros[i].label)
                        Picker("Shortcut", selection: $model.settings.macros[i].functionKey) {
                            Text("None").tag(Int?.none)
                            ForEach(1...12, id: \.self) { Text("F\($0)").tag(Int?.some($0)) }
                        }
                        TextField("Text", text: $model.settings.macros[i].text, axis: .vertical).lineLimit(3...6)
                        Toggle("Clear Their call after sending (end of QSO)", isOn: $model.settings.macros[i].clearsCall)
                        Text("Variables: " + MacroExpander.variables.map { "{\($0)}" }.joined(separator: " "))
                            .font(.caption).foregroundStyle(.secondary)
                        LabeledContent("Preview") {
                            Text(MacroExpander.expand(model.settings.macros[i].text, context: model.settings.station).text)
                                .font(.system(.body, design: .monospaced))
                        }
                    }
                    .formStyle(.grouped)
                } else {
                    Text("Select a macro to edit").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }
}

private struct AudioSettings: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        Form {
            Picker("Receive audio", selection: $model.settings.audioDeviceUID) {
                Text("System default input").tag(String?.none)
                ForEach(model.audioDevices) { d in
                    Text(d.isLikelyRadio ? "\(d.name)  (radio)" : d.name).tag(String?.some(d.uid))
                }
            }
            Button("Rescan devices") { model.refreshDevices() }
            Text("The FTDX10 appears as “USB Audio CODEC”. Its receive level is set in the radio's menu (USB OUT LEVEL); the decoder adapts to level, but avoid clipping.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
    }
}

struct DiagnosticsView: View {
    @State private var entries: [DiagnosticLog.Entry] = []
    private let timer = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                Text("Diagnostics").font(.headline)
                Spacer()
                Button("Copy all") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(DiagnosticLog.shared.exportText(), forType: .string)
                }
            }
            List(entries.reversed()) { e in
                HStack(alignment: .top) {
                    Text(e.date, format: .dateTime.hour().minute().second()).foregroundStyle(.secondary)
                    Text(e.category).foregroundStyle(.secondary).frame(width: 60, alignment: .leading)
                    Text(e.message).foregroundStyle(e.level == .error ? .red : e.level == .warning ? .orange : .primary)
                        .textSelection(.enabled)
                }
                .font(.system(.caption, design: .monospaced))
            }
        }
        .padding()
        .frame(minWidth: 700, minHeight: 400)
        .onReceive(timer) { _ in entries = DiagnosticLog.shared.snapshot() }
    }
}

import AppKit
import CWCore
import SwiftUI

struct RadioBar: View {
    @EnvironmentObject var model: AppModel
    @State private var editingFrequency = false
    @State private var frequencyText = ""

    var body: some View {
        HStack(spacing: 18) {
            ConnectionPill(state: model.connection) {
                if case .connected = model.connection { model.disconnectRadio() } else { model.connectRadio() }
            }

            frequency

            Picker("Mode", selection: Binding(
                get: { model.radio.mode == .cwR ? OperatingMode.cwR : OperatingMode.cw },
                set: { model.setMode($0) })) {
                Text("CW").tag(OperatingMode.cw)
                Text("CW-R").tag(OperatingMode.cwR)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 120)
            .disabled(!isConnected)
            .help(model.radio.mode.map { "Radio mode: \($0.rawValue)" } ?? "Mode")

            if model.radio.transmitting == true {
                Text("TX")
                    .font(.system(.caption, design: .rounded).weight(.heavy))
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Capsule().fill(.red))
                    .foregroundStyle(.white)
                    .accessibilityLabel("Radio is transmitting")
            }

            Spacer()

            SpeedControl()

            Toggle(isOn: Binding(get: { model.isArmed }, set: { $0 ? model.arm() : model.disarm() })) {
                Label(model.isArmed ? "TX armed" : "TX off", systemImage: model.isArmed ? "antenna.radiowaves.left.and.right" : "antenna.radiowaves.left.and.right.slash")
            }
            .toggleStyle(.switch)
            .tint(.red)
            .help(armHelp)

            SettingsLink { Image(systemName: "gearshape") }
                .buttonStyle(.borderless)
                .help("Settings")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var isConnected: Bool { if case .connected = model.connection { return true }; return false }

    private var armHelp: String {
        switch model.output {
        case .armed(let name): return "Keying with \(name). Esc stops sending."
        case .error(let e): return e
        case .disarmed: return "Arm to open the radio's keying port. Nothing is sent until you type or press a macro."
        }
    }

    @ViewBuilder private var frequency: some View {
        if editingFrequency {
            TextField("kHz", text: $frequencyText)
                .font(.system(size: 26, weight: .medium, design: .monospaced))
                .frame(width: 170)
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    if let k = Double(frequencyText.replacingOccurrences(of: ",", with: "")) { model.setFrequency(kHz: k) }
                    editingFrequency = false
                }
                .onExitCommand { editingFrequency = false }
        } else {
            Text(formattedFrequency)
                .font(.system(size: 26, weight: .medium, design: .monospaced))
                .foregroundStyle(isConnected ? .primary : .secondary)
                .onTapGesture {
                    guard isConnected else { return }
                    frequencyText = model.radio.frequencyHz.map { String(format: "%.2f", Double($0) / 1000) } ?? ""
                    editingFrequency = true
                }
                .help("Click to type a new frequency in kHz")
        }
    }

    private var formattedFrequency: String {
        guard let hz = model.radio.frequencyHz else { return "—.———.——" }
        let mhz = hz / 1_000_000, khz = (hz / 1000) % 1000, h = (hz % 1000) / 10
        return String(format: "%d.%03d.%02d", mhz, khz, h)
    }
}

struct ConnectionPill: View {
    let state: CATController.State
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Circle().fill(color).frame(width: 9, height: 9)
                Text(title).font(.callout.weight(.medium))
            }
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(Capsule().fill(Color.secondary.opacity(0.12)))
        }
        .buttonStyle(.plain)
        .help(detail)
    }

    private var title: String {
        switch state {
        case .disconnected: return "Not connected"
        case .searching: return "Connecting…"
        case .connected: return "FTDX10"
        case .lost: return "Reconnecting…"
        case .failed: return "Not found"
        }
    }

    private var detail: String {
        switch state {
        case .connected(let port, let baud): return "Connected on \(port) at \(baud) baud. Click to disconnect."
        case .lost(let why), .failed(let why): return why + " Click to retry."
        case .searching: return "Looking for the radio…"
        case .disconnected: return "Click to connect."
        }
    }

    private var color: Color {
        switch state {
        case .connected: return .green
        case .searching, .lost: return .yellow
        case .failed: return .red
        case .disconnected: return .gray
        }
    }
}

struct SpeedControl: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        HStack(spacing: 6) {
            Text("\(Int(model.settings.timing.wpm.rounded()))")
                .font(.system(.title3, design: .monospaced).weight(.semibold))
                .frame(width: 34, alignment: .trailing)
            Text("WPM").font(.caption).foregroundStyle(.secondary)
            Stepper("", value: Binding(
                get: { model.settings.timing.wpm },
                set: { model.settings.timing.wpm = max(5, min(60, $0.rounded())) }), in: 5...60, step: 1)
                .labelsHidden()
        }
        .help(model.settings.syncRadioSpeed ? "Sending speed (kept in step with the radio's keyer speed)" : "Sending speed")
    }
}

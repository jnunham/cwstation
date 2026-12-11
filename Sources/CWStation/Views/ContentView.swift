import AppKit
import CWCore
import SwiftUI

struct ContentView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            RadioBar()
            Divider()
            Banners()
            VStack(spacing: 10) {
                WaterfallView()
                    .frame(height: 150)
                DecoderStatusBar()
                DecodedTextView()
                    .frame(minHeight: 160)
                TransmitPanel()
                MacroBar()
            }
            .padding(12)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

/// Problems the operator needs to act on, shown inline rather than in modal alerts.
struct Banners: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            if model.watchdogTripped {
                Banner(kind: .danger, text: "The transmit watchdog forced key-up because the key was down longer than any Morse element. Sending stopped and the queue was cleared. Check Diagnostics.") {
                    Button("Dismiss") { model.watchdogTripped = false }
                }
            }
            if let msg = model.macroWarning {
                Banner(kind: .warning, text: msg) { Button("Dismiss") { model.macroWarning = nil } }
            }
            if let msg = model.txWarning {
                Banner(kind: .warning, text: msg) {
                    if model.radio.breakIn == false { Button("Turn on break-in") { model.enableBreakIn() } }
                    Button("Dismiss") { model.txWarning = nil }
                }
            }
            if case .error(let msg) = model.output {
                Banner(kind: .warning, text: msg) { Button("Dismiss") { model.output = .disarmed } }
            }
            if model.isArmed, model.radio.breakIn == false {
                Banner(kind: .warning, text: "Break-in is off on the radio, so keying will only produce sidetone. Turn on BK-IN to transmit.") {
                    Button("Turn on break-in") { model.enableBreakIn() }
                }
            }
            if model.isArmed, let mode = model.radio.mode, !mode.isCW {
                Banner(kind: .warning, text: "The radio is in \(mode.rawValue), not CW.") {
                    Button("Switch to CW") { model.setMode(.cw) }
                }
            }
            if let err = model.audioError {
                Banner(kind: .warning, text: err) { Button("Retry") { model.startAudio() } }
            }
        }
    }
}

struct Banner<Actions: View>: View {
    enum Kind { case warning, danger }
    let kind: Kind
    let text: String
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: kind == .danger ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(kind == .danger ? .red : .orange)
            Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer()
            actions()
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background((kind == .danger ? Color.red : Color.orange).opacity(0.12))
    }
}

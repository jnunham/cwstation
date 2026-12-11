import AppKit
import CWCore
import SwiftUI

struct TransmitPanel: View {
    @EnvironmentObject var model: AppModel
    @State private var input = ""
    @State private var editingPending = false
    @State private var pendingDraft = ""
    @FocusState private var inputFocused: Bool
    @State private var programmaticClear = false

    private func clearInput() {
        guard !input.isEmpty else { return }
        programmaticClear = true
        input = ""
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Transmit").font(.headline)
                    if model.keyer.isSending {
                        Text(String(format: "~%.0f s queued", MorseTiming.duration(of: model.keyer.pending, timing: model.settings.timing)))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle("Send as I type", isOn: $model.settings.liveTyping).toggleStyle(.checkbox).font(.caption)
                    Button("Clear sent") { model.clearSent() }.buttonStyle(.borderless).font(.caption)
                }

                queue
                    .frame(minHeight: 44)

                HStack {
                    TextField(model.settings.liveTyping ? "Type to send — characters key as you type. Esc stops." :
                                "Type a line and press Return to send. Esc stops.", text: $input)
                        .font(.system(size: 15, design: .monospaced))
                        .textFieldStyle(.roundedBorder)
                        .focused($inputFocused)
                        .onChange(of: input) { old, new in
                            if programmaticClear { programmaticClear = false; return }
                            guard model.settings.liveTyping else { return }
                            if new.hasPrefix(old) {
                                model.typed(String(new.dropFirst(old.count)))
                            } else if old.hasPrefix(new) {
                                // Backspace: remove from the unsent queue if it hasn't gone yet.
                                var p = model.keyer.pending
                                for _ in 0..<(old.count - new.count) where !p.isEmpty { p.removeLast() }
                                model.editPending(p)
                            }
                            if new.count > 60 { clearInput() }   // keep the field short; history is shown above
                        }
                        .onSubmit {
                            if !model.settings.liveTyping { model.send(input + " ") } else { model.typed(" ") }
                            clearInput()
                        }
                    Button("Send") {
                        if !model.settings.liveTyping { model.send(input + " ") }
                        clearInput()
                    }
                    .disabled(model.settings.liveTyping || input.isEmpty)
                }
            }

            StopButton(active: model.keyer.isSending) { model.stopTransmit() }
        }
    }

    /// Sent text (dim), the character on air (highlighted), and editable unsent text.
    @ViewBuilder private var queue: some View {
        let k = model.keyer
        HStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    Text(String(k.sent.suffix(120))).foregroundStyle(.secondary)
                    Text(k.current)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 2)
                        .background(RoundedRectangle(cornerRadius: 3).fill(k.keyDown ? Color.red : Color.red.opacity(0.6)))
                    if editingPending {
                        TextField("", text: $pendingDraft)
                            .textFieldStyle(.plain)
                            .onSubmit { model.editPending(pendingDraft); editingPending = false }
                            .frame(minWidth: 200)
                    } else {
                        Text(k.pending)
                            .foregroundStyle(.primary)
                            .onTapGesture { pendingDraft = k.pending; editingPending = true }
                            .help("Click to edit text that hasn't been sent yet")
                    }
                }
                .font(.system(size: 16, design: .monospaced))
                .padding(.horizontal, 10).padding(.vertical, 10)
            }
            .defaultScrollAnchor(.trailing)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .textBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(model.isArmed ? Color.red.opacity(0.5) : Color.clear, lineWidth: 1))
    }
}

struct StopButton: View {
    let active: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: "stop.fill").font(.system(size: 22, weight: .bold))
                Text("STOP").font(.system(size: 13, weight: .heavy))
                Text("Esc").font(.system(size: 10)).opacity(0.8)
            }
            .frame(width: 92, height: 92)
            .foregroundStyle(.white)
            .background(RoundedRectangle(cornerRadius: 14).fill(active ? Color.red : Color.red.opacity(0.55)))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Stop transmitting")
        .help("Stop sending immediately and clear the queue (Esc)")
    }
}

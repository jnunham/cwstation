import AppKit
import CWCore
import SwiftUI

@main
struct CWStationApp: App {
    @StateObject private var model = AppModel()

    init() {
        // Lets `swift run` behave like a normal app (Dock icon, keyboard focus) without a bundle.
        NSApplication.shared.setActivationPolicy(.regular)
    }

    var body: some Scene {
        WindowGroup("CW Station") {
            ContentView()
                .environmentObject(model)
                .frame(minWidth: 980, minHeight: 680)
                .onAppear { model.start() }
        }
        .windowToolbarStyle(.unifiedCompact)
        .commands {
            CommandGroup(after: .pasteboard) {
                Button("Copy Decoded Text") { model.copyDecoded() }.keyboardShortcut("c", modifiers: [.command, .shift])
                Button("Save Decoded Text…") { model.saveDecoded() }.keyboardShortcut("s", modifiers: [.command])
                Button("Clear Decoded Text") { model.clearDecoded() }.keyboardShortcut("k", modifiers: [.command])
            }
            CommandMenu("Transmit") {
                Button("Stop Sending (Esc)") { model.stopTransmit() }
                Button(model.isArmed ? "Disarm Transmit" : "Arm Transmit") { model.isArmed ? model.disarm() : model.arm() }
                    .keyboardShortcut("t", modifiers: [.command, .shift])
            }
        }

        Window("Diagnostics", id: "diagnostics") {
            DiagnosticsView()
        }

        Settings {
            SettingsView().environmentObject(model)
        }
    }
}

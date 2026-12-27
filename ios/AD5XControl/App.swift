// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI
import UserNotifications

/// iPadOS / iOS host: the same offline dashboard as the Android app, in a WKWebView, with the printer work
/// (polling, the command allowlist, job history) done natively in Swift.
@main
struct AD5XControlApp: App {
    @Environment(\.scenePhase) private var phase
    var body: some Scene {
        WindowGroup {
            PanelView().ignoresSafeArea(.container, edges: .bottom).background(Color(red: 0x10 / 255, green: 0x18 / 255, blue: 0x20 / 255))
                .preferredColorScheme(.dark)
        }
        .onChange(of: phase) { _, p in Panel.shared.visibility(p == .active) }
    }
}

struct PanelView: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> PanelController { Panel.shared.controller }
    func updateUIViewController(_ vc: PanelController, context: Context) {}
}

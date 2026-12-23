#if os(macOS)
import SwiftUI
import AppKit
import MessengerCore

struct OnSiteApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var controller = ServerController()

    var body: some Scene {
        Window("OnSite", id: "main") {
            ContentView()
                .environmentObject(controller)
                .frame(minWidth: 820, minHeight: 540)
                .onAppear { appDelegate.controller = controller }
        }
        .defaultSize(width: 1000, height: 680)

        MenuBarExtra {
            MenuBarContent().environmentObject(controller)
        } label: {
            Image(systemName: controller.isRunning ? "bubble.left.and.bubble.right.fill" : "bubble.left.and.bubble.right")
        }
    }
}

/// Keeps the server running when the window is closed, and stops it cleanly on Quit.
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var controller: ServerController?

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let controller else { return .terminateNow }
        Task { @MainActor in
            await controller.shutdown()
            NSApplication.shared.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

struct MenuBarContent: View {
    @EnvironmentObject var controller: ServerController
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(controller.isRunning ? "Server is running" : "Server is stopped")
        if let a = controller.addresses {
            Text("Phone setup: \(a.setupURL)")
        }
        Divider()
        Button("Open OnSite") {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        if controller.isRunning {
            Button("Stop Server") { Task { await controller.stop() } }
        } else {
            Button("Start Server") { controller.start() }
        }
        Divider()
        Button("Quit") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}
#endif

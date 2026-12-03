import AppKit
import MeetMindCore
import SwiftUI

@main
struct MeetMindApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var environment = AppEnvironment()

    var body: some Scene {
        WindowGroup("MeetMind AI", id: "main") {
            RootView()
                .environment(environment)
                .frame(minWidth: 1_100, minHeight: 720)
                .task {
                    appDelegate.environment = environment
                    await environment.bootstrap()
                    #if DEBUG
                    UISnapshotter.runIfRequested(environment)
                    MicDiagnostics.runIfRequested()
                    #endif
                }
        }
        .windowToolbarStyle(.unified)
        .commands { SidebarCommands() }

        Window("Teams Screen", id: "teams-screen") {
            TeamsScreenWindowView().environment(environment)
        }
        .defaultSize(width: 1280, height: 800)

        Window("MeetMind Presentation", id: "presentation") {
            PresentationWindowView().environment(environment)
        }
        .defaultSize(width: 1200, height: 760)

        Settings {
            SettingsScene()
                .environment(environment)
                .frame(width: 760, height: 600)
        }

        MenuBarExtra {
            MenuBarContent().environment(environment)
        } label: {
            Image(systemName: "brain.head.profile")
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var environment: AppEnvironment?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let environment else { return .terminateNow }
        Task {
            await environment.shutdown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

private struct SettingsScene: View {
    @Environment(AppEnvironment.self) private var env

    var body: some View {
        if let core = env.core {
            SettingsView(core: core)
        } else {
            ProgressView()
        }
    }
}

private struct MenuBarContent: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let ollama = env.services.first { $0.id == "ollama" }
        Text("Ollama: \(ollama?.state.summary ?? "starting…")")
        if let model = env.reasoningModel {
            Text("Model: \(model.name)")
        }
        if let r = env.resources {
            Text("Memory: \(r.memoryUsedBytes.byteString) of \(r.memoryTotalBytes.byteString)")
        }
        Divider()
        Button("Join with MeetMind") { Task { await env.activator.activate(env) } }
        Divider()
        Button("Open MeetMind AI") {
            openWindow(id: "main")
            NSApp.activate()
        }
        Divider()
        Button("Quit MeetMind AI") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}

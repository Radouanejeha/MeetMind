import AppKit
import MeetMindCore
import SwiftUI

/// First-run setup: shows what is installed, what each component is for, and where to fix gaps.
/// Nothing is installed automatically.
struct OnboardingView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @State private var deps: [DependencyStatus] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 56, height: 56)
                VStack(alignment: .leading) {
                    Text("Welcome to MeetMind AI").font(.largeTitle.weight(.semibold))
                    Text("Your AI Business Intelligence Agent. Reasoning, transcription, documents and analytics run on this Mac.")
                        .foregroundStyle(.secondary)
                }
            }
            Divider()
            check("Local AI (Ollama + reasoning model)", ok: env.reasoningModel != nil,
                  detail: env.reasoningModel.map { "Using \($0.name)" } ?? "Install Ollama from ollama.com and download a model in AI Models.",
                  action: ("AI Models", .aiModels))
            check("Embedding model for knowledge bases", ok: env.models.contains { $0.supports(.embedding) },
                  detail: "qwen3-embedding:0.6b (download in AI Models)", action: ("AI Models", .aiModels))
            ForEach(deps.filter { ["whisper"].contains($0.id) }) { d in
                check(d.name + " — " + d.purpose, ok: d.isInstalled, detail: d.location ?? d.installHint, action: nil)
            }
            check("Analytics runtime (Python)", ok: env.services.first { $0.id == "python" }?.state.isHealthy == true,
                  detail: "Private Python environment in Application Support/MeetMindAI/python", action: nil)
            check("Voice (Google Cloud TTS)", ok: env.ttsKeyConfigured,
                  detail: env.ttsKeyConfigured ? "Key stored in Keychain" : "Optional: add a key restricted to Text-to-Speech. Without it, the macOS voice is used.",
                  action: ("Voice & Speech", .voice))
            Text("Permissions are requested when first needed: Microphone and Screen & System Audio Recording (to hear meetings).")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Get started") { finish() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        }
        .padding(28)
        .frame(width: 640)
        .task { deps = DependencyProbe.probeAll() }
    }

    private func check(_ title: String, ok: Bool, detail: String, action: (String, SidebarItem)?) -> some View {
        HStack(alignment: .top) {
            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.circle").foregroundStyle(ok ? .green : .orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Spacer()
            if !ok, let action {
                Button(action.0) { env.navigate(to: action.1); finish() }.buttonStyle(.link)
            }
        }
    }

    private func finish() {
        var s = env.settings
        s.onboardingCompleted = true
        Task { try? await env.updateSettings(s) }
        dismiss()
    }
}

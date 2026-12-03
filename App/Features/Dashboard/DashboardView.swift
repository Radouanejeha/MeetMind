import MeetMindCore
import Observation
import SwiftUI

@MainActor
@Observable
final class DashboardViewModel {
    private let core: CoreContainer
    private(set) var runningModels: [RunningModel] = []
    private(set) var recentConversations: [Conversation] = []
    private(set) var dependencies: [DependencyStatus] = []
    private(set) var ttsKeyConfigured = false

    init(core: CoreContainer) { self.core = core }

    func load(ollama: OllamaClient) async {
        dependencies = DependencyProbe.probeAll()
        ttsKeyConfigured = core.keychain.contains(SecretKey.googleCloudTTSAPIKey)
        recentConversations = Array((try? await core.conversations.list())?.prefix(5) ?? [])
        runningModels = (try? await ollama.runningModels()) ?? []
    }
}

struct DashboardView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var model: DashboardViewModel
    let navigate: (SidebarItem) -> Void

    init(core: CoreContainer, navigate: @escaping (SidebarItem) -> Void) {
        _model = State(initialValue: DashboardViewModel(core: core))
        self.navigate = navigate
    }

    private let columns = [GridItem(.adaptive(minimum: 320), spacing: 16, alignment: .top)]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                LazyVGrid(columns: columns, alignment: .leading, spacing: 16) {
                    aiEngineCard
                    resourcesCard
                    servicesCard
                    dependenciesCard
                    conversationsCard
                    meetingsCard
                }
            }
            .padding(24)
        }
        .navigationTitle("Dashboard")
        .toolbar {
            Button {
                Task { await refresh() }
            } label: { Label("Refresh", systemImage: "arrow.clockwise") }
        }
        .task { await refresh() }
    }

    private func refresh() async {
        await env.refreshServices()
        await env.refreshModels()
        await model.load(ollama: env.ollama)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("MeetMind AI").font(.largeTitle.weight(.semibold))
            Text("Your AI Business Intelligence Agent — running locally on this Mac.")
                .foregroundStyle(.secondary)
        }
    }

    private var aiEngineCard: some View {
        Card(title: "AI Engine", systemImage: "brain") {
            let ollama = env.services.first { $0.id == "ollama" }
            HStack { StatusDot(state: ollama?.state ?? .unknown); Text("Ollama — \(ollama?.state.summary ?? "checking…")") }
                .font(.callout)
            if let error = env.modelsError { ErrorBanner(message: error) }
            if let m = env.reasoningModel {
                KeyValueRow(key: "Reasoning model", value: m.name)
                KeyValueRow(key: "Vision model", value: ModelCatalog.resolve(preferred: env.settings.models.visionModel, for: .vision, in: env.models)?.name ?? "None installed")
                KeyValueRow(key: "Embedding model", value: ModelCatalog.resolve(preferred: env.settings.models.embeddingModel, for: .embedding, in: env.models)?.name ?? "None installed")
                CapabilityChips(capabilities: m.capabilities)
            } else {
                Text("No reasoning model installed.").foregroundStyle(.secondary)
            }
            KeyValueRow(key: "Installed models", value: "\(env.models.count)")
            Button("Manage models") { navigate(.aiModels) }.buttonStyle(.link)
        }
    }

    private var resourcesCard: some View {
        Card(title: "System Resources", systemImage: "gauge.with.dots.needle.67percent") {
            if let r = env.resources {
                Gauge(value: r.cpuUsage ?? 0) { Text("CPU") } currentValueLabel: {
                    Text(r.cpuUsage.map { "\(Int($0 * 100))%" } ?? "—")
                }
                .gaugeStyle(.linearCapacity)
                Gauge(value: r.memoryUsedFraction) { Text("Memory") } currentValueLabel: {
                    Text("\(r.memoryUsedBytes.byteString) / \(r.memoryTotalBytes.byteString)")
                }
                .gaugeStyle(.linearCapacity)
                .tint(r.pressure == .normal ? .accentColor : .orange)
                KeyValueRow(key: "Memory pressure", value: r.pressure.rawValue.capitalized)
                KeyValueRow(key: "MeetMind footprint", value: r.appFootprintBytes.byteString)
            } else {
                ProgressView()
            }
            if model.runningModels.isEmpty {
                KeyValueRow(key: "Models in memory", value: "None")
            } else {
                ForEach(model.runningModels) { m in
                    KeyValueRow(key: m.name, value: m.size.byteString)
                }
            }
        }
    }

    private var servicesCard: some View {
        Card(title: "Services", systemImage: "server.rack") {
            ForEach(env.services) { service in
                HStack(alignment: .firstTextBaseline) {
                    StatusDot(state: service.state)
                    Text(service.name)
                    Spacer()
                    Text(service.state.summary).foregroundStyle(.secondary).lineLimit(2).multilineTextAlignment(.trailing)
                }
                .font(.callout)
            }
            let speech = env.speechDecision()
            HStack(alignment: .firstTextBaseline) {
                StatusDot(state: speech.mode == .googleCloud ? .running("") : .degraded(""))
                Text("Voice output")
                Spacer()
                Text(speech.mode == .googleCloud ? "Google Cloud TTS · \(env.settings.voice.voiceName ?? "")" : speech.mode.title)
                    .foregroundStyle(.secondary).lineLimit(1)
            }
            .font(.callout)
            if let reason = speech.reason {
                Text(reason).font(.caption).foregroundStyle(.orange)
            }
        }
    }

    private var dependenciesCard: some View {
        Card(title: "Local Dependencies", systemImage: "shippingbox") {
            ForEach(model.dependencies) { dep in
                HStack(alignment: .firstTextBaseline) {
                    Image(systemName: dep.isInstalled ? "checkmark.circle.fill" : "circle.dashed")
                        .foregroundStyle(dep.isInstalled ? .green : .secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(dep.name)
                        Text(dep.isInstalled ? dep.purpose : dep.installHint)
                            .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    Spacer()
                    Text("Phase \(dep.phase)").font(.caption).foregroundStyle(.tertiary)
                }
                .font(.callout)
            }
        }
    }

    private var conversationsCard: some View {
        Card(title: "Recent Assistant Conversations", systemImage: "bubble.left.and.text.bubble.right") {
            if model.recentConversations.isEmpty {
                Text("No conversations yet.").foregroundStyle(.secondary)
            }
            ForEach(model.recentConversations) { c in
                HStack {
                    Text(c.title).lineLimit(1)
                    Spacer()
                    Text(c.updatedAt, style: .relative).foregroundStyle(.secondary).font(.caption)
                }
                .font(.callout)
            }
            Button("Open Live AI Agent") { navigate(.liveAgent) }.buttonStyle(.link)
        }
    }

    private var meetingsCard: some View {
        Card(title: "Meetings", systemImage: "calendar") {
            Text("Meeting companion is ready.")
            Text("Open your Teams meeting, then use Live AI Agent → Start listening. Participants can ask “MeetMind, …”. Bot join and Outlook calendar need Microsoft setup (see Meetings).")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Button("Live AI Agent") { navigate(.liveAgent) }.buttonStyle(.link)
                Button("Details") { navigate(.meetings) }.buttonStyle(.link)
            }
        }
    }
}

import MeetMindCore
import SwiftUI

enum SidebarSection: String, CaseIterable, Identifiable {
    case workspace = "Workspace", knowledge = "Knowledge", analysis = "Analysis", system = "System"
    var id: String { rawValue }
}

enum SidebarItem: String, CaseIterable, Identifiable, Hashable {
    case dashboard, meetings, liveAgent, knowledgeBases, dataSources, webResearch
    case businessIntelligence, reports, meetingHistory, aiModels, voice, settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .dashboard: "Dashboard"
        case .meetings: "Meetings"
        case .liveAgent: "Live AI Agent"
        case .knowledgeBases: "Knowledge Bases"
        case .dataSources: "Data Sources"
        case .webResearch: "Web Research"
        case .businessIntelligence: "Business Intelligence"
        case .reports: "Reports"
        case .meetingHistory: "Meeting History"
        case .aiModels: "AI Models"
        case .voice: "Voice & Speech"
        case .settings: "Settings"
        }
    }

    var systemImage: String {
        switch self {
        case .dashboard: "square.grid.2x2"
        case .meetings: "calendar"
        case .liveAgent: "waveform.and.person.filled"
        case .knowledgeBases: "books.vertical"
        case .dataSources: "cylinder.split.1x2"
        case .webResearch: "globe"
        case .businessIntelligence: "chart.xyaxis.line"
        case .reports: "doc.richtext"
        case .meetingHistory: "clock.arrow.circlepath"
        case .aiModels: "cpu"
        case .voice: "speaker.wave.2"
        case .settings: "gearshape"
        }
    }

    /// Configuration screens (Meetings setup, Voice, AI Models) are tabs in Settings.
    var inSidebar: Bool { ![.meetings, .aiModels, .voice].contains(self) }

    var section: SidebarSection {
        switch self {
        case .dashboard, .meetings, .liveAgent, .meetingHistory: .workspace
        case .knowledgeBases, .dataSources, .webResearch: .knowledge
        case .businessIntelligence, .reports: .analysis
        case .aiModels, .voice, .settings: .system
        }
    }
}

struct RootView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        @Bindable var env = env
        let _ = { if env.openMainWindow == nil { let open = openWindow; env.openMainWindow = { open(id: "main") } } }()
        switch env.launchState {
        case .launching:
            ProgressView("Starting MeetMind AI…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            ContentUnavailableView("MeetMind AI could not start", systemImage: "exclamationmark.triangle",
                                   description: Text(message))
        case .ready(let core):
            NavigationSplitView {
                List(selection: $env.selection) {
                    ForEach(SidebarSection.allCases) { section in
                        Section(section.rawValue) {
                            ForEach(SidebarItem.allCases.filter { $0.section == section && $0.inSidebar }) { item in
                                Label(item.title, systemImage: item.systemImage).tag(item)
                            }
                        }
                    }
                }
                .navigationSplitViewColumnWidth(min: 210, ideal: 230)
                .safeAreaInset(edge: .bottom) { SidebarStatusFooter() }
            } detail: {
                detail(for: env.selection ?? .dashboard, core: core)
                    .id(env.selection)
            }
            .sheet(isPresented: Binding(get: { !env.settings.onboardingCompleted }, set: { _ in })) {
                OnboardingView()
            }
        }
    }

    @ViewBuilder
    private func detail(for item: SidebarItem, core: CoreContainer) -> some View {
        switch item {
        case .dashboard: DashboardView(core: core, navigate: { env.navigate(to: $0) })
        case .liveAgent:
            if let assistant = env.assistant, let session = env.meetingSession {
                LiveAgentView(assistant: assistant, session: session, core: core)
            }
        case .aiModels, .voice, .meetings: SettingsView(core: core).onAppear { env.navigate(to: item) }
        case .knowledgeBases: KnowledgeBasesView()
        case .businessIntelligence: BusinessIntelligenceView()
        case .dataSources: DataSourcesView()
        case .webResearch: WebResearchView()
        case .reports: ReportsView()
        case .meetingHistory: MeetingHistoryView()
        case .settings: SettingsView(core: core)
        default: PlannedFeatureView(item: item, core: core)
        }
    }
}

private struct SidebarStatusFooter: View {
    @Environment(AppEnvironment.self) private var env

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            let ollama = env.services.first { $0.id == "ollama" }
            HStack(spacing: 6) {
                StatusDot(state: ollama?.state ?? .unknown)
                Text(env.reasoningModel?.name ?? "No model").font(.caption).lineLimit(1)
            }
            if let r = env.resources {
                ProgressView(value: r.memoryUsedFraction) {
                    Text("Memory \(Int(r.memoryUsedFraction * 100))%").font(.caption2).foregroundStyle(.secondary)
                }
                .tint(r.pressure == .normal ? .accentColor : .orange)
            }
        }
        .padding(12)
    }
}

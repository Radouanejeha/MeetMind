import MeetMindCore
import SwiftUI

/// Shown for sections whose phase has not been implemented yet. It states the plan and
/// the real installation status of what that phase needs. It contains no simulated functionality.
struct PlannedFeatureView: View {
    let item: SidebarItem
    let core: CoreContainer
    @State private var dependencies: [DependencyStatus] = []
    @State private var ttsKeyConfigured = false

    private struct Plan {
        let phase: Int
        let summary: String
        let capabilities: [String]
        let prerequisites: [String]
        let dependencyIDs: [String]
    }

    private var plan: Plan {
        switch item {
        case .meetings:
            Plan(phase: 8, summary: "Discover Teams meetings from your Outlook calendar and join them as a clearly identified AI participant.",
                 capabilities: ["Microsoft Entra ID sign-in (OAuth 2.0 + PKCE)", "Upcoming meetings via Microsoft Graph calendarView",
                                "Join-URL import and manual entry", "Scheduled and manual join (with your explicit authorization)"],
                 prerequisites: ["Entra ID app registration (delegated Calendars.Read, OnlineMeetings.Read)",
                                 "For live media: Azure Bot + Windows Server media bridge (C#/.NET) with admin-consented Calls.* permissions"],
                 dependencyIDs: [])
        case .knowledgeBases:
            Plan(phase: 5, summary: "Local RAG over your documents with citations to file, page and section.",
                 capabilities: ["PDF, DOCX, XLSX, PPTX, CSV, TXT, MD, HTML, JSON, XML import", "OCR for scanned PDFs",
                                "Hybrid semantic + keyword search", "Grounded answers with verifiable citations"],
                 prerequisites: ["An embedding model in Ollama (e.g. qwen3-embedding:0.6b)"],
                 dependencyIDs: ["tesseract", "pdftotext"])
        case .dataSources:
            Plan(phase: 7, summary: "Read-only connectors to databases, REST APIs and enterprise repositories, with provenance.",
                 capabilities: ["PostgreSQL, MySQL, SQL Server, Oracle, SQLite (read-only)", "REST APIs with API key / OAuth2",
                                "SharePoint and OneDrive via Microsoft Graph", "Query audit log, limits and timeouts"],
                 prerequisites: ["Connection details and read-only credentials (stored in Keychain)"],
                 dependencyIDs: [])
        case .webResearch:
            Plan(phase: 7, summary: "Controlled external research with source URLs and publication dates.",
                 capabilities: ["Search-engine integration", "HTML and PDF extraction", "Internal vs external source labelling"],
                 prerequisites: ["Web research enabled in Settings → Privacy", "Internet connection"],
                 dependencyIDs: [])
        case .businessIntelligence:
            Plan(phase: 6, summary: "Deterministic statistics, anomaly detection and root-cause analysis. Python performs every calculation and the LLM only interprets the results.",
                 capabilities: ["Descriptive statistics, growth, MoM/YoY, correlation, regression", "Anomaly detection and forecasting",
                                "Five Whys, Ishikawa, Pareto templates", "Plotly charts with source and methodology notes"],
                 prerequisites: ["Python 3.12 virtual environment created with your consent (pandas, numpy, scipy, statsmodels, scikit-learn, plotly)"],
                 dependencyIDs: ["python"])
        case .reports:
            Plan(phase: 11, summary: "Professional reports that separate verified facts from AI interpretation.",
                 capabilities: ["Executive summary, minutes, RCA, KPI, recommendations, decision register",
                                "PDF, DOCX, XLSX, CSV, Markdown export"],
                 prerequisites: [], dependencyIDs: ["python"])
        case .meetingHistory:
            Plan(phase: 11, summary: "Searchable archive of meetings, decisions and action items, subject to retention policies.",
                 capabilities: ["Full-text and semantic search", "Decision and action tracking", "Meeting comparison", "Export and deletion"],
                 prerequisites: [], dependencyIDs: [])
        case .voice:
            Plan(phase: 3, summary: "Natural speech via Google Cloud Text-to-Speech, with a local macOS voice fallback and a text-only mode.",
                 capabilities: ["API key stored in Keychain, masked in the UI", "Dynamic voice discovery (English US/UK, Arabic when available)",
                                "Sentence-chunked synthesis, playback queue, instant interruption", "Privacy mode: no cloud speech for confidential meetings"],
                 prerequisites: ["A NEW Google Cloud API key restricted to the Cloud Text-to-Speech API (the previously shared key must be rotated)"],
                 dependencyIDs: [])
        default:
            Plan(phase: 0, summary: "", capabilities: [], prerequisites: [], dependencyIDs: [])
        }
    }

    var body: some View {
        let plan = plan
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 12) {
                    Image(systemName: item.systemImage).font(.system(size: 34)).foregroundStyle(.tint)
                    VStack(alignment: .leading) {
                        Text(item.title).font(.largeTitle.weight(.semibold))
                        Text("Not implemented yet — scheduled for Phase \(plan.phase)").foregroundStyle(.orange)
                    }
                }
                Text(plan.summary).font(.title3)
                Card(title: "Planned capabilities", systemImage: "list.bullet") {
                    ForEach(plan.capabilities, id: \.self) { Label($0, systemImage: "circle").font(.callout) }
                }
                if !plan.prerequisites.isEmpty || item == .voice {
                    Card(title: "Prerequisites", systemImage: "checklist") {
                        ForEach(plan.prerequisites, id: \.self) { Label($0, systemImage: "arrow.right.circle").font(.callout) }
                        if item == .voice {
                            KeyValueRow(key: "GOOGLE_CLOUD_TTS_API_KEY in Keychain", value: ttsKeyConfigured ? "Present" : "Not configured")
                        }
                    }
                }
                let deps = dependencies.filter { plan.dependencyIDs.contains($0.id) }
                if !deps.isEmpty {
                    Card(title: "Detected on this Mac", systemImage: "magnifyingglass") {
                        ForEach(deps) { d in
                            HStack {
                                Image(systemName: d.isInstalled ? "checkmark.circle.fill" : "xmark.circle")
                                    .foregroundStyle(d.isInstalled ? .green : .red)
                                Text(d.name)
                                Spacer()
                                Text(d.location ?? d.installHint).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                            }
                        }
                    }
                }
            }
            .padding(24)
            .frame(maxWidth: 820, alignment: .leading)
        }
        .navigationTitle(item.title)
        .task {
            dependencies = DependencyProbe.probeAll()
            ttsKeyConfigured = core.keychain.contains(SecretKey.googleCloudTTSAPIKey)
        }
    }
}

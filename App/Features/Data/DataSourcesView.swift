import AppKit
import MeetMindCore
import SwiftUI

struct DataSourcesView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var connectors: [ConnectorConfig] = []
    @State private var selectedID: UUID?
    @State private var editing: ConnectorConfig?
    @State private var secret = ""
    @State private var schema: [String: [String]] = [:]
    @State private var query = "SELECT * FROM transactions LIMIT 1000"
    @State private var restPath = "/"
    @State private var result: QueryResult?
    @State private var busy = false
    @State private var error: String?

    private var selected: ConnectorConfig? { connectors.first { $0.id == selectedID } }

    var body: some View {
        SplitPane(leadingWidth: 250) {
            List(selection: $selectedID) {
                Section("Connections") {
                    ForEach(connectors) { c in
                        Label(c.name, systemImage: c.kind == .rest ? "network" : "cylinder").tag(c.id)
                            .contextMenu {
                                Button("Edit…") { secret = ""; editing = c }
                                Button("Delete", role: .destructive) { Task { try? await env.connectorStore?.delete(c); await load() } }
                            }
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                Menu {
                    ForEach(ConnectorKind.allCases) { k in Button(k.title) { secret = ""; editing = ConnectorConfig(name: "New \(k.title)", kind: k) } }
                } label: { Label("Add Connection", systemImage: "plus") }
                .menuStyle(.borderlessButton).padding(10)
            }
            .listStyle(.inset)
        } trailing: {
            VStack(alignment: .leading, spacing: 12) {
                if let error { ErrorBanner(message: error) { self.error = nil } }
                if let c = selected { workspace(c) } else {
                    ContentUnavailableView("Connect your data", systemImage: "cylinder.split.1x2",
                                           description: Text("Add read-only connections to PostgreSQL, MySQL, SQL Server, Oracle, SQLite or REST APIs. Passwords and API keys are stored in the Keychain. Only SELECT queries are allowed, and every query is audited."))
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .navigationTitle("Data Sources")
        .task { await load() }
        .onChange(of: selectedID) { schema = [:]; result = nil }
        .sheet(item: $editing) { c in ConnectorEditor(config: c, secret: $secret) { saved in
            Task { try? await env.connectorStore?.save(saved, secret: secret); await load(); selectedID = saved.id }
        } }
    }

    private func load() async { connectors = (try? await env.connectorStore?.list()) ?? [] }

    @ViewBuilder
    private func workspace(_ c: ConnectorConfig) -> some View {
        HStack {
            VStack(alignment: .leading) {
                Text(c.name).font(.title2.weight(.semibold))
                Text("\(c.kind.title) · read-only · limit \(c.rowLimit) rows · timeout \(c.timeoutSeconds) s").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if c.kind.isDatabase {
                Button("Test & browse schema") { run { schema = try await env.dataConnectorService().schema(c) } }
            }
        }
        if !schema.isEmpty {
            ScrollView(.horizontal) {
                HStack(alignment: .top) {
                    ForEach(schema.keys.sorted(), id: \.self) { t in
                        VStack(alignment: .leading) {
                            Text(t).font(.caption.weight(.bold))
                            ForEach(schema[t] ?? [], id: \.self) { Text($0).font(.caption2.monospaced()) }
                        }
                        .padding(8).background(.background.secondary, in: RoundedRectangle(cornerRadius: 6))
                        .onTapGesture { query = "SELECT * FROM \(t) LIMIT 1000" }
                    }
                }
            }
            .frame(maxHeight: 150)
        }
        if c.kind.isDatabase {
            TextEditor(text: $query).font(.body.monospaced()).frame(height: 90)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.separator))
            HStack {
                Button("Run query") { run { result = try await env.dataConnectorService().query(c, sql: query) } }.buttonStyle(.borderedProminent)
                Text("Only a single SELECT/WITH statement is accepted.").font(.caption).foregroundStyle(.secondary)
            }
        } else {
            HStack {
                TextField("Path, e.g. /v1/transactions?from=2026-08-01", text: $restPath).textFieldStyle(.roundedBorder)
                Button("Fetch") { run { result = try await env.dataConnectorService().fetchREST(c, path: restPath) } }.buttonStyle(.borderedProminent)
            }
        }
        if busy { ProgressView().controlSize(.small) }
        if let r = result {
            HStack {
                Text("\(r.rowCount) rows\(r.truncated ? " (truncated at limit)" : "") · retrieved \(r.provenance["retrieved_at"].stringValue ?? "")").font(.caption)
                Spacer()
                Button("Analyse in Business Intelligence") {
                    env.pendingDataset = (DatasetSpec(datasetKey: r.datasetKey, sourceName: "\(c.name) query"), r.columns)
                    env.navigate(to: .businessIntelligence)
                }
            }
            resultTable(r)
        }
    }

    private func resultTable(_ r: QueryResult) -> some View {
        ScrollView([.horizontal, .vertical]) {
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 4) {
                GridRow { ForEach(r.columns, id: \.self) { Text($0).font(.caption.weight(.bold)) } }
                Divider()
                ForEach(Array(r.rows.prefix(200).enumerated()), id: \.offset) { _, row in
                    GridRow { ForEach(r.columns, id: \.self) { Text(row[$0].stringValue ?? "").font(.caption.monospaced()).lineLimit(1) } }
                }
            }
            .padding(8)
        }
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))
    }

    private func run(_ work: @escaping () async throws -> Void) {
        busy = true
        error = nil
        Task {
            do { try await work() } catch { self.error = error.localizedDescription }
            busy = false
        }
    }
}

private struct ConnectorEditor: View {
    @State var config: ConnectorConfig
    @Binding var secret: String
    let onSave: (ConnectorConfig) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Form {
            TextField("Name", text: $config.name)
            Text(config.kind.title).foregroundStyle(.secondary)
            if config.kind == .sqlite {
                HStack {
                    TextField("Database file", text: $config.path)
                    Button("Choose…") {
                        let p = NSOpenPanel()
                        if p.runModal() == .OK, let u = p.url { config.path = u.path }
                    }
                }
            } else if config.kind.isDatabase {
                TextField("Host", text: $config.host)
                TextField("Port", value: $config.port, format: .number.grouping(.never))
                TextField("Database / service", text: $config.database)
                TextField("User (read-only account recommended)", text: $config.user)
                SecureField("Password (stored in Keychain)", text: $secret)
            } else {
                TextField("Base URL", text: $config.baseURL)
                Picker("Authentication", selection: $config.auth) {
                    Text("None").tag(RESTAuth.none)
                    Text("API key header").tag(RESTAuth.apiKeyHeader)
                    Text("Bearer token").tag(RESTAuth.bearer)
                    Text("OAuth 2.0 client credentials").tag(RESTAuth.oauth2ClientCredentials)
                }
                if config.auth == .apiKeyHeader { TextField("Header name", text: $config.apiKeyHeader) }
                if config.auth == .oauth2ClientCredentials {
                    TextField("Token URL", text: $config.tokenURL)
                    TextField("Client ID", text: $config.clientID)
                }
                if config.auth != .none { SecureField("Secret (stored in Keychain)", text: $secret) }
                TextField("Records JSON path (e.g. data.items)", text: $config.recordsPath)
                TextField("Next-page JSON path (e.g. links.next)", text: $config.nextPagePath)
                Stepper("Max pages: \(config.maxPages)", value: $config.maxPages, in: 1...200)
                Stepper("Rate limit: \(config.requestsPerSecond, specifier: "%.1f") req/s", value: $config.requestsPerSecond, in: 0.2...20, step: 0.2)
            }
            Stepper("Timeout: \(config.timeoutSeconds) s", value: $config.timeoutSeconds, in: 5...600, step: 5)
            if config.kind.isDatabase { Stepper("Row limit: \(config.rowLimit)", value: $config.rowLimit, in: 100...1_000_000, step: 1_000) }
            if config.kind == .sqlserver {
                Text("SQL Server needs the Microsoft ODBC Driver 18 and `pip install pyodbc` in MeetMind's Python environment.").font(.caption).foregroundStyle(.orange)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") { onSave(config); dismiss() }.buttonStyle(.borderedProminent).disabled(config.name.isEmpty)
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .padding()
    }
}

struct WebResearchView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var question = ""
    @State private var includeInternal = true
    @State private var result: ResearchResult?
    @State private var history: [ResearchResult] = []
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        let blocked: String? = { do { try WebResearchService.check(env.settings); return nil } catch { return error.localizedDescription } }()
        VStack(alignment: .leading, spacing: 12) {
            if let blocked {
                HStack {
                    Label(blocked, systemImage: "hand.raised.fill").foregroundStyle(.orange)
                    Spacer()
                    Button("Open Settings") { env.navigate(to: .settings) }
                }
            }
            HStack {
                TextField("Research question, e.g. industry benchmark for card payment failure rates", text: $question)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(run)
                Toggle("Compare with internal documents", isOn: $includeInternal).toggleStyle(.checkbox)
                Button("Research", action: run).buttonStyle(.borderedProminent).disabled(blocked != nil || question.isEmpty || busy)
            }
            Text("The search query and page requests go to the public web (DuckDuckGo and the result sites). The answer is generated locally.")
                .font(.caption).foregroundStyle(.secondary)
            if busy { HStack { ProgressView().controlSize(.small); Text("Searching, reading sources and writing the answer…") } }
            if let error { ErrorBanner(message: error) { self.error = nil } }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let r = result { researchCard(r) }
                    if !history.isEmpty {
                        Text("Previous research").font(.headline).padding(.top, 8)
                        ForEach(Array(history.enumerated()), id: \.offset) { _, r in
                            DisclosureGroup(r.question) { researchCard(r) }
                        }
                    }
                }
            }
        }
        .padding(20)
        .navigationTitle("Web Research")
        .task { history = (try? await env.researchRepository?.recent()) ?? [] }
    }

    private func researchCard(_ r: ResearchResult) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(markdownText(r.answer)).textSelection(.enabled)
            Text("External sources").font(.caption.weight(.semibold))
            ForEach(Array(r.sources.enumerated()), id: \.offset) { i, s in
                HStack(alignment: .firstTextBaseline) {
                    Text("[\(i + 1)]").font(.caption.monospaced())
                    Link(s.title.isEmpty ? s.url : s.title, destination: URL(string: s.url)!).font(.caption)
                    Text([s.published.map { "published \($0)" }, "retrieved \(s.retrievedAt.formatted(date: .abbreviated, time: .omitted))"].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
        .padding(14)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
    }

    private func markdownText(_ s: String) -> AttributedString {
        (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(s)
    }

    private func run() {
        guard let model = env.reasoningModel, !question.isEmpty else { return }
        busy = true
        error = nil
        let q = question
        Task {
            defer { busy = false }
            do {
                try WebResearchService.check(env.settings)
                let internalText = includeInternal ? KnowledgeService.evidenceBlock(await env.retrieveKnowledge(for: q, limit: 4)) : nil
                let r = try await WebResearchService(ollama: env.ollama, model: model.name).research(q, internalContext: internalText)
                result = r
                try? await env.researchRepository?.save(r)
                try? await env.core?.audit.record(action: "web.research", detail: "\(r.sources.count) sources")
                history = (try? await env.researchRepository?.recent()) ?? []
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

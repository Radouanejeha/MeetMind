import AppKit
import MeetMindCore
import Observation
import SwiftUI

@MainActor
@Observable
final class WebsitesViewModel {
    enum DetailTab: String, CaseIterable, Identifiable {
        case overview = "Overview", pages = "Discovered Pages", content = "Indexed Content", failed = "Failed Pages", history = "Crawl History", settings = "Settings"
        var id: String { rawValue }
    }

    private(set) var websites: [WebsiteSource] = []
    private(set) var stats: [UUID: WebsiteStats] = [:]
    private(set) var pages: [WebsitePage] = []
    private(set) var jobs: [WebsiteCrawlJob] = []
    private(set) var history: [WebsiteHistoryEntry] = []
    private(set) var results: [RetrievedPassage] = []
    private(set) var running: Set<UUID> = []
    var selectedID: UUID?
    var tab: DetailTab = .overview
    var errorMessage: String?
    var draftConfiguration = WebsiteConfiguration()
    var draftName = ""
    var draftDescription = ""
    var pageFilter = ""
    var searchQuery = ""
    var inspectedPage: WebsitePage?
    private(set) var inspectedChunks: [(heading: String?, text: String)] = []

    var selected: WebsiteSource? { websites.first { $0.id == selectedID } }

    func load(_ env: AppEnvironment) async {
        guard let store = env.websiteStore() else { return }
        do {
            websites = try await store.websites()
            for w in websites { stats[w.id] = try await store.stats(websiteID: w.id) }
            if selectedID == nil { selectedID = websites.first?.id }
            if let crawler = env.websiteCrawler() {
                var r: Set<UUID> = []
                for w in websites where await crawler.isRunning(w.id) { r.insert(w.id) }
                running = r
            }
            await loadDetail(env)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func loadDetail(_ env: AppEnvironment) async {
        guard let store = env.websiteStore(), let site = selected else { pages = []; jobs = []; history = []; return }
        pages = (try? await store.pages(websiteID: site.id)) ?? []
        jobs = (try? await store.jobs(websiteID: site.id)) ?? []
        history = (try? await store.history(websiteID: site.id)) ?? []
    }

    func selectForEditing() {
        guard let site = selected else { return }
        draftConfiguration = site.configuration
        draftName = site.name
        draftDescription = site.description
    }

    /// Validates, registers and (optionally) starts crawling a website.
    func add(url: String, name: String, description: String, knowledgeBaseID: UUID?, configuration: WebsiteConfiguration,
             start: Bool, env: AppEnvironment) async -> Bool {
        var text = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.contains("://") { text = "https://" + text }
        guard let normalized = URLNormalizer.normalize(text), let host = normalized.host else {
            errorMessage = "Enter a valid website address, e.g. https://example.com"
            return false
        }
        do {
            let validator = CrawlSecurityValidator(approvedInternalHosts: configuration.approvedInternalHosts)
            try await Task.detached { try validator.validate(normalized) }.value
        } catch {
            errorMessage = error.localizedDescription + (configuration.approvedInternalHosts.isEmpty ? " Internal sites need an administrator-approved host in Settings → Internal network." : "")
            return false
        }
        guard env.models.contains(where: { $0.name == KnowledgeService.defaultEmbeddingModel }) else {
            errorMessage = "The embedding model \(KnowledgeService.defaultEmbeddingModel) is not installed. Download it in AI Models."
            return false
        }
        do {
            let service = try await env.knowledgeService()
            let siteName = name.trimmingCharacters(in: .whitespaces).isEmpty ? host : name
            var kbID = knowledgeBaseID
            var owns = false
            if kbID == nil {
                kbID = try await service.createKnowledgeBase(name: "Website: \(siteName)", description: "Pages crawled from \(normalized.absoluteString)").id
                owns = true
            }
            let site = WebsiteSource(id: UUID(), name: siteName, rootURL: normalized, host: host, description: description, knowledgeBaseID: kbID,
                                     ownsKnowledgeBase: owns, configuration: configuration, status: .idle, statusMessage: nil, createdAt: Date(),
                                     lastCrawlAt: nil, lastSuccessAt: nil, generation: 0)
            guard let store = env.websiteStore() else { return false }
            try await store.save(site)
            try? await env.core?.audit.record(action: "website.added", detail: normalized.absoluteString)
            selectedID = site.id
            if start { await env.websiteCrawler()?.start(site.id, mode: .full) }
            await load(env)
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func start(_ mode: WebsiteCrawler.Mode, env: AppEnvironment) async {
        guard let site = selected else { return }
        await env.websiteCrawler()?.start(site.id, mode: mode)
        try? await env.core?.audit.record(action: "website.crawl", detail: "\(site.rootURL.absoluteString) \(mode)")
        await load(env)
    }

    func pause(env: AppEnvironment) async { if let id = selectedID { await env.websiteCrawler()?.pause(id) } }
    func stop(env: AppEnvironment) async { if let id = selectedID { await env.websiteCrawler()?.stop(id) } }

    func deleteSelected(env: AppEnvironment) async {
        guard let site = selected else { return }
        do {
            try await env.websiteCrawler()?.deleteWebsite(site.id)
            try? await env.core?.audit.record(action: "website.deleted", detail: site.rootURL.absoluteString)
            selectedID = nil
            await load(env)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func saveSettings(env: AppEnvironment) async {
        guard var site = selected, let store = env.websiteStore() else { return }
        site.configuration = draftConfiguration
        site.name = draftName.isEmpty ? site.name : draftName
        site.description = draftDescription
        do { try await store.save(site); await load(env) } catch { errorMessage = error.localizedDescription }
    }

    func pageAction(_ page: WebsitePage, _ action: String, env: AppEnvironment) async {
        guard let crawler = env.websiteCrawler() else { return }
        do {
            switch action {
            case "recrawl": await crawler.start(page.websiteID, mode: .page(page.id))
            case "exclude": try await crawler.exclude(pageID: page.id)
            case "deindex": try await crawler.deleteIndexedContent(pageID: page.id)
            default: break
            }
        } catch {
            errorMessage = error.localizedDescription
        }
        await load(env)
    }

    func inspect(_ page: WebsitePage, env: AppEnvironment) async {
        inspectedPage = page
        inspectedChunks = []
        guard let doc = page.documentID, let store = env.websiteStore() else { return }
        inspectedChunks = (try? await store.chunkTexts(documentID: doc)) ?? []
    }

    func search(env: AppEnvironment) async {
        guard let site = selected, let kbID = site.knowledgeBaseID, !searchQuery.trimmingCharacters(in: .whitespaces).isEmpty else { results = []; return }
        do {
            let service = try await env.knowledgeService()
            guard let kb = try await service.knowledgeBase(kbID) else { return }
            let urls = Set(pages.map(\.url) + pages.compactMap(\.canonicalURL))
            results = try await service.search(searchQuery, in: [kb], limit: 12).filter { urls.contains($0.path) }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

struct WebsitesView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var model = WebsitesViewModel()
    @State private var adding = false
    @State private var confirmDelete = false

    var body: some View {
        SplitPane(leadingWidth: 270) { list } trailing: { detail }
            .task { await model.load(env) }
            .task {
                // Live refresh while anything is crawling.
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(2))
                    if !model.running.isEmpty || env.crawlProgress.values.contains(where: { $0.status == .crawling }) { await model.load(env) }
                }
            }
            .onChange(of: model.selectedID) { model.tab = .overview; model.selectForEditing(); Task { await model.loadDetail(env) } }
            .sheet(isPresented: $adding) { AddWebsiteSheet(model: model) }
            .sheet(item: Binding(get: { model.inspectedPage }, set: { model.inspectedPage = $0 })) { page in ExtractionSheet(page: page, chunks: model.inspectedChunks) }
            .confirmationDialog("Delete “\(model.selected?.name ?? "")”?", isPresented: $confirmDelete) {
                Button("Delete website and its indexed content", role: .destructive) { Task { await model.deleteSelected(env: env) } }
            } message: {
                Text("Crawled pages are removed from MeetMind's knowledge. The website itself is not affected.")
            }
    }

    // MARK: List (crawl activity)

    private var list: some View {
        List(selection: $model.selectedID) {
            ForEach(model.websites) { site in
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(site.name).lineLimit(1)
                        Spacer()
                        statusBadge(site)
                    }
                    Text(site.host).font(.caption).foregroundStyle(.secondary)
                    let s = model.stats[site.id] ?? WebsiteStats()
                    Text("\(s.indexed) indexed · \(s.discovered) discovered\(s.failed > 0 ? " · \(s.failed) failed" : "")").font(.caption2).foregroundStyle(.secondary)
                    if let p = env.crawlProgress[site.id], p.status == .crawling {
                        ProgressView(value: Double(p.processed), total: Double(max(p.discovered, p.processed, 1))).controlSize(.small)
                    }
                }
                .tag(site.id)
            }
        }
        .listStyle(.inset)
        .safeAreaInset(edge: .bottom) {
            VStack(alignment: .leading, spacing: 4) {
                let crawling = model.websites.filter { env.crawlProgress[$0.id]?.status == .crawling }.count
                Text("\(model.websites.count) website(s) · \(model.stats.values.reduce(0) { $0 + $1.indexed }) pages indexed\(crawling > 0 ? " · \(crawling) crawling" : "")")
                    .font(.caption2).foregroundStyle(.secondary)
                Button { adding = true } label: { Label("Add Website", systemImage: "plus") }.buttonStyle(.borderless)
            }
            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
        }
        .overlay {
            if model.websites.isEmpty {
                ContentUnavailableView("No websites", systemImage: "globe",
                                       description: Text("Add a website. MeetMind discovers its pages, indexes them on this Mac and uses them in meetings."))
            }
        }
    }

    private func statusBadge(_ site: WebsiteSource) -> some View {
        let status = env.crawlProgress[site.id]?.status ?? site.status
        let color: Color = switch status {
        case .completed: .green
        case .crawling: .blue
        case .partial, .paused, .stopped: .orange
        case .failed: .red
        case .idle: .secondary
        }
        return Text(status == .partial ? "Incomplete" : status.title).font(.caption2.weight(.medium)).foregroundStyle(color)
    }

    // MARK: Detail

    @ViewBuilder
    private var detail: some View {
        if let site = model.selected {
            let progress = env.crawlProgress[site.id]
            let crawling = progress?.status == .crawling
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(site.name).font(.title2.weight(.semibold))
                        Link(site.rootURL.absoluteString, destination: site.rootURL).font(.caption)
                    }
                    Spacer()
                    if crawling {
                        Button { Task { await model.pause(env: env) } } label: { Label("Pause", systemImage: "pause.fill") }
                        Button(role: .destructive) { Task { await model.stop(env: env) } } label: { Label("Stop", systemImage: "stop.fill") }
                    } else {
                        if site.status == .paused || site.status == .stopped {
                            Button { Task { await model.start(.resume, env: env) } } label: { Label("Resume", systemImage: "play.fill") }
                                .buttonStyle(.borderedProminent)
                        }
                        if site.lastCrawlAt == nil {
                            Button { Task { await model.start(.full, env: env) } } label: { Label("Start Crawling", systemImage: "play.fill") }
                                .buttonStyle(.borderedProminent)
                        } else {
                            Button { Task { await model.start(.sync, env: env) } } label: { Label("Refresh Changed Pages", systemImage: "arrow.triangle.2.circlepath") }
                                .buttonStyle(.borderedProminent)
                            Button("Re-crawl All") { Task { await model.start(.full, env: env) } }
                        }
                    }
                    Button(role: .destructive) { confirmDelete = true } label: { Image(systemName: "trash") }.help("Delete website and its indexed content")
                }
                if crawling, let p = progress {
                    ProgressView(value: Double(p.processed), total: Double(max(p.discovered, p.processed, 1))) {
                        Text("\(p.processed) of \(max(p.discovered, p.processed)) pages · \(p.indexed) indexed · \(p.unchanged) unchanged · \(p.failed) failed")
                            .font(.caption)
                    }
                    if let url = p.currentURL { Text(url).font(.caption2.monospaced()).foregroundStyle(.secondary).lineLimit(1) }
                }
                if let message = (crawling ? progress?.message : site.statusMessage) ?? site.statusMessage, !crawling || progress?.message != nil {
                    Label(message, systemImage: site.status == .partial ? "exclamationmark.triangle" : "info.circle")
                        .font(.callout).foregroundStyle(site.status == .partial || site.status == .failed ? .orange : .secondary)
                }
                if let e = model.errorMessage { ErrorBanner(message: e) { model.errorMessage = nil } }
                Picker("", selection: $model.tab) { ForEach(WebsitesViewModel.DetailTab.allCases) { Text($0.rawValue).tag($0) } }
                    .pickerStyle(.segmented).labelsHidden()
                switch model.tab {
                case .overview: overview(site)
                case .pages: pagesTable(model.pages.filter { $0.status != .failed })
                case .content: indexedContent
                case .failed: failedPages
                case .history: historyView
                case .settings: settingsForm
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            ContentUnavailableView("Website knowledge", systemImage: "globe",
                                   description: Text("Add a website to make its pages searchable in chat and meetings."))
        }
    }

    private func overview(_ site: WebsiteSource) -> some View {
        let s = model.stats[site.id] ?? WebsiteStats()
        return ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 6) {
                    GridRow { stat("Discovered pages", "\(s.discovered)"); stat("Indexed pages", "\(s.indexed)"); stat("Failed", "\(s.failed)") }
                    GridRow { stat("Skipped / excluded", "\(s.skipped)"); stat("Indexed passages", "\(s.chunks)"); stat("Queued", "\(s.queued)") }
                    GridRow {
                        stat("Last crawl", site.lastCrawlAt?.formatted(date: .abbreviated, time: .shortened) ?? "Never")
                        stat("Last successful sync", site.lastSuccessAt?.formatted(date: .abbreviated, time: .shortened) ?? "—")
                        stat("Storage", ByteCountFormatter.string(fromByteCount: Int64(s.contentBytes + s.indexBytes), countStyle: .file))
                    }
                }
                if !site.description.isEmpty { Text(site.description).font(.callout).foregroundStyle(.secondary) }
                Divider()
                Text("Search this website's indexed content").font(.headline)
                HStack {
                    TextField("e.g. Does the API support OAuth?", text: $model.searchQuery).textFieldStyle(.roundedBorder)
                        .onSubmit { Task { await model.search(env: env) } }
                    Button("Search") { Task { await model.search(env: env) } }.disabled(model.searchQuery.isEmpty)
                }
                ForEach(model.results) { r in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(r.documentTitle).font(.callout.weight(.semibold))
                            if let h = r.heading { Text("› \(h)").font(.caption).foregroundStyle(.secondary) }
                        }
                        if let url = URL(string: r.path) { Link(r.path, destination: url).font(.caption) }
                        Text(r.text.prefix(400)).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                    .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))
                }
                Text("During meetings, MeetMind uses this content automatically when it is relevant, and gives the page title and link when asked for the source.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func stat(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title3.weight(.semibold).monospacedDigit())
        }
    }

    private func pagesTable(_ rows: [WebsitePage]) -> some View {
        let filtered = model.pageFilter.isEmpty ? rows : rows.filter {
            $0.url.localizedCaseInsensitiveContains(model.pageFilter) || ($0.title ?? "").localizedCaseInsensitiveContains(model.pageFilter)
        }
        return VStack(alignment: .leading) {
            TextField("Filter pages", text: $model.pageFilter).textFieldStyle(.roundedBorder).frame(maxWidth: 300)
            Table(filtered) {
                TableColumn("Title") { Text($0.title ?? "—").lineLimit(1) }
                TableColumn("URL") { p in Text(p.url).font(.caption.monospaced()).lineLimit(1).help(p.url) }
                TableColumn("Status") { p in Text(p.status.title).foregroundStyle(p.status.isIndexed ? .green : p.status == .failed ? .red : .secondary) }.width(110)
                TableColumn("Last crawled") { Text($0.lastCrawledAt?.formatted(date: .numeric, time: .shortened) ?? "—") }.width(120)
                TableColumn("Last modified") { Text($0.lastModified ?? $0.publishedAt?.formatted(date: .numeric, time: .omitted) ?? "—").lineLimit(1) }.width(120)
                TableColumn("Size") { Text(ByteCountFormatter.string(fromByteCount: Int64($0.contentBytes), countStyle: .file)) }.width(70)
                TableColumn("Passages") { Text("\($0.chunkCount)") }.width(60)
                TableColumn("Details") { Text($0.errorMessage ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(1).help($0.errorMessage ?? "") }
            }
            .contextMenu(forSelectionType: WebsitePage.ID.self) { ids in
                if let id = ids.first, let page = model.pages.first(where: { $0.id == id }) {
                    Button("Open Source Page") { if let u = URL(string: page.url) { NSWorkspace.shared.open(u) } }
                    Button("View Extraction Result") { Task { await model.inspect(page, env: env) } }.disabled(page.documentID == nil)
                    Divider()
                    Button("Re-crawl Page") { Task { await model.pageAction(page, "recrawl", env: env) } }
                    Button("Delete Indexed Content") { Task { await model.pageAction(page, "deindex", env: env) } }.disabled(page.documentID == nil)
                    Button("Exclude Page") { Task { await model.pageAction(page, "exclude", env: env) } }
                }
            }
            Text("Right-click a page to open it, view what was extracted, re-crawl, delete its indexed content or exclude it.").font(.caption).foregroundStyle(.secondary)
        }
    }

    private var indexedContent: some View {
        let indexed = model.pages.filter { $0.status.isIndexed }
        return SplitPane(leadingWidth: 300) {
            List(indexed) { p in
                Button { Task { await model.inspect(p, env: env) } } label: {
                    VStack(alignment: .leading) {
                        Text(p.title ?? p.url).lineLimit(1)
                        Text("\(p.chunkCount) passages · \(p.kind == .document ? "document" : "page")").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
            }
        } trailing: {
            ScrollView {
                if let p = model.inspectedPage {
                    ExtractionContent(page: p, chunks: model.inspectedChunks).padding(8)
                } else {
                    Text("Select a page to see the passages indexed from it.").foregroundStyle(.secondary).padding()
                }
            }
        }
    }

    private var failedPages: some View {
        VStack(alignment: .leading) {
            HStack {
                Text("\(model.pages.filter { $0.status == .failed }.count) failed page(s)").font(.headline)
                Spacer()
                Button { Task { await model.start(.retryFailed, env: env) } } label: { Label("Retry Failed Pages", systemImage: "arrow.clockwise") }
                    .disabled(!model.pages.contains { $0.status == .failed })
            }
            pagesTable(model.pages.filter { $0.status == .failed })
        }
    }

    private var historyView: some View {
        VStack(alignment: .leading) {
            Table(model.jobs) {
                TableColumn("Started") { Text($0.startedAt.formatted(date: .abbreviated, time: .shortened)) }.width(140)
                TableColumn("Type") { Text($0.kind) }.width(130)
                TableColumn("Result") { Text($0.status) }.width(90)
                TableColumn("Indexed") { Text("\($0.processed)") }.width(60)
                TableColumn("Unchanged") { Text("\($0.unchanged)") }.width(70)
                TableColumn("Failed") { Text("\($0.failed)") }.width(50)
                TableColumn("Removed") { Text("\($0.removed)") }.width(60)
                TableColumn("Notes") { Text($0.notes ?? "").font(.caption).lineLimit(2).help($0.notes ?? "") }
            }
            .frame(minHeight: 160)
            Text("Recent page activity").font(.headline)
            List(model.history.prefix(200)) { h in
                HStack {
                    Text(h.timestamp.formatted(date: .omitted, time: .standard)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    Text(h.status).font(.caption.weight(.medium)).frame(width: 80, alignment: .leading)
                    Text(h.pageURL ?? h.action).font(.caption.monospaced()).lineLimit(1)
                    Spacer()
                    Text(h.details ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
    }

    private var settingsForm: some View {
        Form {
            Section("Website") {
                TextField("Name", text: $model.draftName)
                TextField("Description", text: $model.draftDescription, axis: .vertical).lineLimit(1...3)
            }
            WebsiteConfigurationFields(config: $model.draftConfiguration)
            Section {
                HStack {
                    Spacer()
                    Button("Revert") { model.selectForEditing() }
                    Button("Save Settings") { Task { await model.saveSettings(env: env) } }.buttonStyle(.borderedProminent)
                }
            } footer: {
                FormNote("Changes apply to the next crawl or refresh.")
            }
        }
        .formStyle(.grouped)
    }
}

/// Crawl controls shared by "Add Website" and the website's Settings tab.
struct WebsiteConfigurationFields: View {
    @Binding var config: WebsiteConfiguration

    var body: some View {
        Section {
            Stepper("Maximum pages: \(config.maxPages)", value: $config.maxPages, in: 10...20_000, step: config.maxPages < 200 ? 10 : 100)
            Stepper("Maximum depth: \(config.maxDepth)", value: $config.maxDepth, in: 1...20)
            Stepper("Concurrent requests: \(config.concurrency)", value: $config.concurrency, in: 1...8)
            Stepper("Delay between requests: \(config.requestDelayMs) ms", value: $config.requestDelayMs, in: 0...10_000, step: 250)
            Toggle("Respect robots.txt", isOn: $config.respectRobots)
        } header: {
            Text("Crawl limits")
        } footer: {
            FormNote(config.respectRobots ? "Limits protect the website from overload. A crawl stopped by a limit is reported as incomplete."
                     : "Only turn off robots.txt for websites you own or are authorised to index.")
        }
        Section("Scope") {
            Toggle("Include subdomains", isOn: $config.includeSubdomains)
            TextField("Approved subdomains (comma separated)", text: list($config.approvedSubdomains))
            TextField("Only URLs matching (regex, comma separated)", text: list($config.includePatterns))
            TextField("Exclude URLs matching (regex, comma separated)", text: list($config.excludePatterns))
            TextField("Preferred languages (e.g. en, ar — empty = all)", text: list($config.preferredLanguages))
        }
        Section("Content") {
            Picker("JavaScript rendering", selection: $config.rendering) { ForEach(WebsiteConfiguration.Rendering.allCases) { Text($0.title).tag($0) } }
            Toggle("Include linked documents", isOn: $config.includeDocuments)
            if config.includeDocuments {
                TextField("Allowed file types", text: list($config.allowedExtensions))
                Stepper("Maximum file size: \(config.maxDownloadMB) MB", value: $config.maxDownloadMB, in: 1...200)
            }
        }
        Section("Synchronisation and trust") {
            Picker("Refresh automatically", selection: $config.syncFrequency) {
                Text("Manually").tag(WebsiteConfiguration.SyncFrequency.manual)
                Text("Daily").tag(WebsiteConfiguration.SyncFrequency.daily)
                Text("Weekly").tag(WebsiteConfiguration.SyncFrequency.weekly)
            }
            Toggle("Refresh when MeetMind starts", isOn: $config.syncOnStartup)
            Toggle("Remove pages that disappear from the website", isOn: $config.deleteRemovedPages)
            Picker("Source trust", selection: $config.trust) {
                Text("Lower than internal documents").tag(WebsiteConfiguration.Trust.low)
                Text("Standard").tag(WebsiteConfiguration.Trust.standard)
                Text("High (approved source)").tag(WebsiteConfiguration.Trust.high)
            }
        }
        Section {
            TextField("Approved internal hosts (comma separated)", text: list($config.approvedInternalHosts))
        } header: {
            Text("Internal network (administrators)")
        } footer: {
            FormNote("By default MeetMind refuses local, private and cloud-metadata addresses. List an internal host here only if an administrator approved indexing it.")
        }
    }

    private func list(_ binding: Binding<[String]>) -> Binding<String> {
        Binding(get: { binding.wrappedValue.joined(separator: ", ") },
                set: { binding.wrappedValue = $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } })
    }
}

struct AddWebsiteSheet: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let model: WebsitesViewModel
    @State private var url = ""
    @State private var name = ""
    @State private var description = ""
    @State private var knowledgeBases: [KnowledgeBase] = []
    @State private var knowledgeBaseID: UUID?
    @State private var config = WebsiteConfiguration()
    @State private var working = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Add Website").font(.title2.weight(.semibold)).padding([.horizontal, .top], 20)
            Form {
                Section {
                    TextField("Website address", text: $url, prompt: Text("https://example.com"))
                    TextField("Name", text: $name, prompt: Text("e.g. Payments API documentation"))
                    TextField("Description", text: $description, axis: .vertical).lineLimit(1...3)
                    Picker("Knowledge collection", selection: $knowledgeBaseID) {
                        Text("New collection for this website").tag(UUID?.none)
                        ForEach(knowledgeBases) { Text($0.name).tag(Optional($0.id)) }
                    }
                } footer: {
                    FormNote("MeetMind discovers the site's pages (links, sitemap, robots.txt), extracts each page on this Mac and indexes it for chat and meetings. Nothing is sent to a cloud service.")
                }
                WebsiteConfigurationFields(config: $config)
            }
            .formStyle(.grouped)
            if let e = model.errorMessage { ErrorBanner(message: e) { model.errorMessage = nil }.padding(.horizontal, 20) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Add Only") { submit(start: false) }.disabled(url.isEmpty || working)
                Button("Add and Start Crawling") { submit(start: true) }.buttonStyle(.borderedProminent).disabled(url.isEmpty || working)
            }
            .padding(20)
        }
        .frame(width: 620, height: 720)
        .task { knowledgeBases = (try? await env.knowledgeService().knowledgeBases()) ?? [] }
    }

    private func submit(start: Bool) {
        working = true
        Task {
            defer { working = false }
            if await model.add(url: url, name: name, description: description, knowledgeBaseID: knowledgeBaseID, configuration: config, start: start, env: env) {
                dismiss()
            }
        }
    }
}

struct ExtractionContent: View {
    let page: WebsitePage
    let chunks: [(heading: String?, text: String)]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(page.title ?? page.url).font(.headline)
            if let u = URL(string: page.url) { Link(page.url, destination: u).font(.caption) }
            if let d = page.description { Text(d).font(.caption).foregroundStyle(.secondary) }
            HStack(spacing: 12) {
                if let l = page.language { Text("Language: \(l)") }
                Text("\(chunks.count) passages")
                if let c = page.canonicalURL, c != page.url { Text("Canonical: \(c)").lineLimit(1) }
            }
            .font(.caption2).foregroundStyle(.secondary)
            ForEach(Array(chunks.enumerated()), id: \.offset) { i, chunk in
                VStack(alignment: .leading, spacing: 4) {
                    Text("#\(i + 1)\(chunk.heading.map { " · \($0)" } ?? "")").font(.caption.weight(.semibold))
                    Text(chunk.text).font(.caption.monospaced()).textSelection(.enabled)
                }
                .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: 6))
            }
        }
    }
}

struct ExtractionSheet: View {
    @Environment(\.dismiss) private var dismiss
    let page: WebsitePage
    let chunks: [(heading: String?, text: String)]

    var body: some View {
        VStack(alignment: .leading) {
            ScrollView { ExtractionContent(page: page, chunks: chunks).padding() }
            HStack { Spacer(); Button("Close") { dismiss() }.keyboardShortcut(.defaultAction) }.padding()
        }
        .frame(width: 720, height: 640)
    }
}

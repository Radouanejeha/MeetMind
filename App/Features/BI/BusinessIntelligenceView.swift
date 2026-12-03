import AppKit
import MeetMindCore
import Observation
import SwiftUI
import UniformTypeIdentifiers

@MainActor
@Observable
final class BIViewModel {
    // Dataset & mapping
    var dataset: DatasetSpec?
    var columns: [String] = []
    var title = "Transaction failure investigation"
    var problem = ""
    var dateColumn = ""
    var metricKind = 0 // 0 = status column, 1 = numerator/denominator
    var statusColumn = ""
    var failureValues = "FAILED"
    var numeratorColumn = ""
    var denominatorColumn = ""
    var dimensions: Set<String> = []
    var errorCodeColumn = ""
    // Results
    private(set) var result: InvestigationResult?
    private(set) var narrative: AnalysisNarrative?
    private(set) var saved: [SavedAnalysis] = []
    private(set) var status: String?
    private(set) var busy = false
    var errorMessage: String?

    var canRun: Bool {
        dataset != nil && !dateColumn.isEmpty && (metricKind == 0 ? !statusColumn.isEmpty : !numeratorColumn.isEmpty && !denominatorColumn.isEmpty)
    }

    func load(_ env: AppEnvironment) async {
        saved = (try? await env.analysisRepository?.list()) ?? []
        if let p = env.pendingProblem { problem = p; title = String(p.prefix(70)); env.pendingProblem = nil }
        if let d = env.pendingDataset { apply(dataset: d.spec, columns: d.columns); env.pendingDataset = nil }
    }

    func chooseFile(_ env: AppEnvironment) async {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.commaSeparatedText, .json] + ["xlsx", "xls", "parquet", "txt"].compactMap { UTType(filenameExtension: $0) }
        panel.message = "Choose a data file (CSV, Excel, JSON, Parquet). It is analysed on this Mac."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        busy = true
        status = "Profiling \(url.lastPathComponent)…"
        defer { busy = false; status = nil }
        do {
            let spec = DatasetSpec(path: url.path)
            let profile = try await env.analyticsEngine().call("profile", ["dataset": spec.json()])
            apply(dataset: spec, columns: profile["columns"].arrayValue.compactMap { $0["name"].stringValue })
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func apply(dataset: DatasetSpec, columns: [String]) {
        self.dataset = dataset
        self.columns = columns
        let lower = columns.map { $0.lowercased() }
        func guess(_ keys: [String]) -> String { zip(columns, lower).first { c in keys.contains { c.1.contains($0) } }?.0 ?? "" }
        dateColumn = guess(["timestamp", "date", "time", "day", "month"])
        statusColumn = guess(["status", "result", "outcome", "state"])
        errorCodeColumn = guess(["error", "code", "reason"])
        numeratorColumn = guess(["fail"])
        denominatorColumn = guess(["transactions", "total", "volume", "count"])
        if statusColumn.isEmpty, !numeratorColumn.isEmpty { metricKind = 1 }
        dimensions = Set(columns.filter { c in ["channel", "type", "platform", "region", "segment", "product", "device"].contains { c.lowercased().contains($0) } })
        result = nil
        narrative = nil
    }

    func run(_ env: AppEnvironment) async {
        guard let dataset, canRun else { return }
        busy = true
        errorMessage = nil
        result = nil
        narrative = nil
        defer { busy = false; status = nil }
        let metric: MetricSpec = metricKind == 0
            ? .failureRate(statusColumn: statusColumn, failureValues: failureValues.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
            : .ratio(numerator: numeratorColumn, denominator: denominatorColumn)
        let request = InvestigationRequest(title: title, problemStatement: problem.isEmpty ? title : problem, dataset: dataset,
                                           dateColumn: dateColumn, metric: metric, dimensions: dimensions.sorted(),
                                           errorCodeColumn: errorCodeColumn.isEmpty ? nil : errorCodeColumn)
        do {
            guard let core = env.core else { return }
            status = "Calculating statistics in Python…"
            let r = try await InvestigationRunner(engine: env.analyticsEngine(), chartsDirectory: core.paths.url(.charts)).run(request)
            result = r
            if let model = env.reasoningModel {
                status = "Searching internal documents…"
                let passages = await env.retrieveKnowledge(for: request.problemStatement + " " + r.findings.map(\.statement).joined(separator: " "), limit: 5)
                status = "Interpreting results with \(model.name)…"
                narrative = try await RecommendationEngine(client: env.ollama, model: model.name, thinking: env.thinkingFlag(for: model))
                    .analyze(r, knowledge: passages.isEmpty ? nil : KnowledgeService.evidenceBlock(passages),
                             meetingContext: env.meetingSession.map { MeetingAssistant.transcriptContext($0.entries, budgetCharacters: 4_000) })
            }
            _ = try await env.analysisRepository?.save(r, narrative: narrative, meetingID: env.meetingSession?.meeting?.id)
            try? await core.audit.record(action: "analysis.run", detail: "\(request.title) on \(dataset.sourceName)")
            saved = (try? await env.analysisRepository?.list()) ?? []
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func open(_ a: SavedAnalysis, env: AppEnvironment) async {
        guard let (r, n) = try? await env.analysisRepository?.load(a.id) else { return }
        result = r
        narrative = n
        title = r.request.title
        problem = r.request.problemStatement
    }

    func delete(_ a: SavedAnalysis, env: AppEnvironment) async {
        try? await env.analysisRepository?.delete(a.id)
        saved = (try? await env.analysisRepository?.list()) ?? []
    }

    func exportReport(_ template: ReportTemplate, _ format: ReportFormat, env: AppEnvironment) async {
        guard let result, let core = env.core else { return }
        busy = true
        defer { busy = false }
        do {
            var content = ReportContent()
            content.analysis = result
            content.narrative = narrative
            let url = try await ReportBuilder(engine: env.analyticsEngine()).write(template, content: content, format: format, to: core.paths.url(.reports))
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func buildDeck(_ env: AppEnvironment) async {
        guard let result, let core = env.core else { return }
        busy = true
        defer { busy = false }
        do {
            let url = try await ReportBuilder(engine: env.analyticsEngine()).presentation(result, narrative: narrative, to: core.paths.url(.presentations))
            NSWorkspace.shared.open(url)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

struct BusinessIntelligenceView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.openWindow) private var openWindow
    @State private var model = BIViewModel()

    var body: some View {
        SplitPane(leadingWidth: 330) { setupPanel } trailing: { results }
        .navigationTitle("Business Intelligence")
        .task { await model.load(env) }
    }

    // MARK: Setup

    private var setupPanel: some View {
        Form {
            Section("Problem") {
                TextField("Title", text: $model.title)
                TextField("Problem", text: $model.problem, prompt: Text("e.g. failure rate increased this month"), axis: .vertical).lineLimit(2...4)
            }
            Section("Data") {
                HStack {
                    Text(model.dataset?.sourceName ?? "No dataset").lineLimit(1).foregroundStyle(model.dataset == nil ? .secondary : .primary)
                    Spacer()
                    Button("Choose File…") { Task { await model.chooseFile(env) } }
                }
                Button("Query a data source…") { env.navigate(to: .dataSources) }.buttonStyle(.link)
            }
            if !model.columns.isEmpty {
                Section("Column mapping") {
                    columnPicker("Date / time", $model.dateColumn)
                    Picker("Metric", selection: $model.metricKind) {
                        Text("Status column (row per transaction)").tag(0)
                        Text("Failures ÷ total columns").tag(1)
                    }
                    if model.metricKind == 0 {
                        columnPicker("Status", $model.statusColumn)
                        TextField("Failure values (comma-separated)", text: $model.failureValues)
                    } else {
                        columnPicker("Failures", $model.numeratorColumn)
                        columnPicker("Total", $model.denominatorColumn)
                    }
                    columnPicker("Error code (optional)", $model.errorCodeColumn, optional: true)
                }
                Section("Segment by") {
                    ForEach(model.columns, id: \.self) { c in
                        Toggle(c, isOn: Binding(get: { model.dimensions.contains(c) },
                                                set: { if $0 { model.dimensions.insert(c) } else { model.dimensions.remove(c) } }))
                    }
                }
            }
            Section {
                Button { Task { await model.run(env) } } label: {
                    Label("Run investigation", systemImage: "wand.and.stars").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(!model.canRun || model.busy)
                if let status = model.status { HStack { ProgressView().controlSize(.small); Text(status).font(.caption) } }
            } footer: {
                FormNote("Python calculates every figure. The local model only interprets the results, and any figure it adds that isn't in the data is flagged.")
            }
            if !model.saved.isEmpty {
                Section("Saved analyses") {
                    ForEach(model.saved) { a in
                        HStack {
                            Button(a.title) { Task { await model.open(a, env: env) } }.buttonStyle(.link).lineLimit(1)
                            Spacer()
                            Text(a.createdAt, format: .dateTime.day().month()).font(.caption).foregroundStyle(.secondary)
                        }
                        .contextMenu { Button("Delete", role: .destructive) { Task { await model.delete(a, env: env) } } }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func columnPicker(_ label: String, _ binding: Binding<String>, optional: Bool = false) -> some View {
        Picker(label, selection: binding) {
            if optional || binding.wrappedValue.isEmpty { Text("—").tag("") }
            ForEach(model.columns, id: \.self) { Text($0).tag($0) }
        }
    }

    // MARK: Results

    @ViewBuilder
    private var results: some View {
        if let r = model.result {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    actionBar
                    if let error = model.errorMessage { ErrorBanner(message: error) { model.errorMessage = nil } }
                    kpis(r)
                    Card(title: "Verified findings (computed in Python)", systemImage: "checkmark.seal") {
                        ForEach(r.findings) { f in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(f.statement).textSelection(.enabled)
                                Text(f.evidence).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    charts(r)
                    if let n = model.narrative { narrativeView(n) } else if model.busy {
                        HStack { ProgressView(); Text("Preparing interpretation and recommendations…") }
                    }
                    Card(title: "Provenance", systemImage: "doc.text.magnifyingglass") {
                        KeyValueRow(key: "Source", value: r.request.dataset.path ?? r.request.dataset.sourceName)
                        KeyValueRow(key: "SHA-256", value: String((r.provenance["dataset"]["sha256"].stringValue ?? "n/a").prefix(16)) + "…")
                        KeyValueRow(key: "Rows", value: r.provenance["rows"].stringValue ?? "?")
                        KeyValueRow(key: "Computed", value: r.computedAt.formatted(date: .abbreviated, time: .standard))
                    }
                }
                .padding(20)
            }
        } else {
            VStack {
                if let error = model.errorMessage { ErrorBanner(message: error) { model.errorMessage = nil }.padding() }
                ContentUnavailableView("Investigate a business problem", systemImage: "chart.xyaxis.line",
                                       description: Text("Choose transaction data, map the columns and run the investigation. MeetMind compares periods, tests significance, finds the segments and error codes behind a change, detects anomalies, draws charts and recommends next steps."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var actionBar: some View {
        HStack {
            Text(model.title).font(.title2.weight(.semibold))
            Spacer()
            Button { presentOnScreen() } label: { Label("Present", systemImage: "play.rectangle") }
            Button {
                if let r = model.result { env.speak(ReportBuilder.spokenBriefing(r, narrative: model.narrative)) }
            } label: { Label("Explain aloud", systemImage: "speaker.wave.2") }
            Menu {
                ForEach(ReportTemplate.allCases.filter(\.needsAnalysis)) { t in
                    Menu(t.title) {
                        ForEach(ReportFormat.allCases) { f in Button(f.title) { Task { await model.exportReport(t, f, env: env) } } }
                    }
                }
                Divider()
                Button("PowerPoint deck") { Task { await model.buildDeck(env) } }
            } label: { Label("Export", systemImage: "square.and.arrow.up") }
            .disabled(model.busy)
        }
    }

    private func presentOnScreen() {
        guard let r = model.result else { return }
        env.presentation = PresentationContent(result: r, narrative: model.narrative)
        openWindow(id: "presentation")
    }

    private func kpis(_ r: InvestigationResult) -> some View {
        let c = r.comparison
        return HStack(spacing: 12) {
            kpi("Current (\(c["current_period"].stringValue ?? ""))", Format.pct(c["current"]["value"].doubleValue))
            kpi("Previous (\(c["previous_period"].stringValue ?? ""))", Format.pct(c["previous"]["value"].doubleValue))
            kpi("Change", Format.pp(c["absolute_change"].doubleValue).replacingOccurrences(of: " percentage points", with: " pp"))
            kpi("Significance", Format.pValue(c["significance"]["p_value"].doubleValue))
        }
    }

    private func kpi(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title2.weight(.semibold).monospacedDigit())
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
    }

    private func charts(_ r: InvestigationResult) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 420), spacing: 12)], spacing: 12) {
            ForEach(r.charts) { chart in
                VStack(alignment: .leading, spacing: 6) {
                    if let png = chart.png, let image = NSImage(contentsOfFile: png) {
                        Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    } else {
                        Text("Static image unavailable; open the interactive chart.").font(.caption).foregroundStyle(.secondary)
                    }
                    HStack {
                        Text(chart.title).font(.caption.weight(.semibold))
                        Spacer()
                        Button("Interactive") { NSWorkspace.shared.open(URL(fileURLWithPath: chart.html)) }.buttonStyle(.link)
                        if let svg = chart.svg { Button("SVG") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: svg)]) }.buttonStyle(.link) }
                        if let csv = chart.csv { Button("CSV") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: csv)]) }.buttonStyle(.link) }
                    }
                    .font(.caption)
                }
                .padding(10)
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    private func narrativeView(_ n: AnalysisNarrative) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if !n.unverifiedFigures.isEmpty {
                ErrorBanner(message: "The AI interpretation mentions figures that are not in the computed results: \(n.unverifiedFigures.joined(separator: ", ")). Treat them as unverified.")
            }
            Card(title: "Executive summary — AI interpretation", systemImage: "sparkles") {
                Text(n.executiveSummary).textSelection(.enabled)
            }
            Card(title: "Hypotheses — not confirmed", systemImage: "questionmark.diamond") {
                ForEach(n.hypotheses, id: \.statement) { h in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(h.statement).fontWeight(.medium)
                        Text("Evidence: \(h.supportingEvidence)").font(.caption).foregroundStyle(.secondary)
                        Text("Verify: \(h.howToVerify)").font(.caption).foregroundStyle(.tint)
                    }
                }
            }
            if !n.fiveWhys.isEmpty || !n.fishbone.isEmpty {
                Card(title: "Root cause analysis", systemImage: "point.3.connected.trianglepath.dotted") {
                    if !n.fiveWhys.isEmpty {
                        Text("Five whys").font(.caption.weight(.semibold))
                        ForEach(Array(n.fiveWhys.enumerated()), id: \.offset) { i, w in Text("\(i + 1). \(w)").font(.callout) }
                    }
                    ForEach(n.fishbone.sorted { $0.key < $1.key }, id: \.key) { category, causes in
                        Text("\(category.replacingOccurrences(of: "_", with: " ").capitalized): \(causes.joined(separator: "; "))").font(.callout)
                    }
                }
            }
            Card(title: "Recommendations (ranked: impact × urgency × feasibility ÷ risk)", systemImage: "list.number") {
                ForEach(Array(n.rankedRecommendations.enumerated()), id: \.offset) { i, rec in
                    VStack(alignment: .leading, spacing: 3) {
                        Text("\(i + 1). \(rec.title)").fontWeight(.semibold)
                        Text(rec.rationale).font(.callout)
                        Text("Benefit: \(rec.expectedBenefit) · Complexity: \(rec.complexity) · Risk: \(rec.risk) · Depends on: \(rec.dependencies)")
                            .font(.caption).foregroundStyle(.secondary)
                        Text("Impact \(rec.businessImpact) · Feasibility \(rec.feasibility) · Urgency \(rec.urgency) · Risk \(rec.riskLevel) → score \(Int(rec.score))")
                            .font(.caption2.monospacedDigit()).foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 2)
                }
            }
            HStack(alignment: .top, spacing: 12) {
                Card(title: "Next steps", systemImage: "arrow.forward.circle") { ForEach(n.nextSteps, id: \.self) { Text("• \($0)").font(.callout) } }
                Card(title: "Missing information", systemImage: "exclamationmark.bubble") { ForEach(n.missingInformation, id: \.self) { Text("• \($0)").font(.callout) } }
            }
        }
    }
}

// MARK: - Presentation (screen-share fallback for Teams)

struct PresentationContent {
    let result: InvestigationResult
    let narrative: AnalysisNarrative?

    struct Slide: Identifiable {
        let id: Int
        let title: String
        let bullets: [String]
        let image: String?
        let note: String?
    }

    var slides: [Slide] {
        var s: [Slide] = [Slide(id: 0, title: result.request.title, bullets: [result.request.problemStatement], image: nil,
                                note: "Prepared by MeetMind AI (AI assistant) · Source: \(result.request.dataset.sourceName)")]
        if let n = narrative { s.append(Slide(id: s.count, title: "Executive summary", bullets: [n.executiveSummary], image: nil, note: "AI interpretation")) }
        s.append(Slide(id: s.count, title: "Key findings (verified)", bullets: result.findings.map(\.statement), image: nil, note: "Calculated in Python from the source data"))
        for c in result.charts { s.append(Slide(id: s.count, title: c.title, bullets: [], image: c.png, note: "Source: \(result.request.dataset.sourceName)")) }
        if let n = narrative {
            s.append(Slide(id: s.count, title: "Possible causes — hypotheses", bullets: n.hypotheses.map { "\($0.statement) (verify: \($0.howToVerify))" }, image: nil, note: "Not confirmed"))
            s.append(Slide(id: s.count, title: "Recommendations", bullets: n.rankedRecommendations.prefix(5).map { "\($0.title) — \($0.expectedBenefit)" }, image: nil, note: "AI recommendations for human decision"))
            s.append(Slide(id: s.count, title: "Next steps", bullets: n.nextSteps, image: nil, note: nil))
        }
        return s
    }
}

struct PresentationWindowView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var index = 0

    var body: some View {
        if let content = env.presentation {
            let slides = content.slides
            let slide = slides[min(index, slides.count - 1)]
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    Text(slide.title).font(.system(size: 34, weight: .bold))
                    Spacer()
                    Text("MeetMind AI · AI assistant").font(.callout.weight(.semibold)).foregroundStyle(.secondary)
                }
                if let image = slide.image, let ns = NSImage(contentsOfFile: image) {
                    Image(nsImage: ns).resizable().aspectRatio(contentMode: .fit).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(alignment: .leading, spacing: 14) {
                        ForEach(slide.bullets, id: \.self) { b in
                            HStack(alignment: .top) { Text("•"); Text(b) }.font(.system(size: slide.bullets.count > 4 ? 20 : 24))
                        }
                    }
                    Spacer()
                }
                HStack {
                    if let note = slide.note { Text(note).font(.callout).foregroundStyle(.secondary) }
                    Spacer()
                    Button { env.speak(slideSpeech(slide)) } label: { Label("Explain", systemImage: "speaker.wave.2") }
                    Button { index = max(0, index - 1) } label: { Image(systemName: "chevron.left") }.keyboardShortcut(.leftArrow, modifiers: [])
                    Text("\(index + 1) / \(slides.count)").monospacedDigit()
                    Button { index = min(slides.count - 1, index + 1) } label: { Image(systemName: "chevron.right") }.keyboardShortcut(.rightArrow, modifiers: [])
                }
            }
            .padding(40)
            .frame(minWidth: 960, minHeight: 600)
            .background(.background)
        } else {
            ContentUnavailableView("Nothing to present", systemImage: "play.rectangle", description: Text("Run an investigation and click Present."))
                .frame(minWidth: 600, minHeight: 400)
        }
    }

    private func slideSpeech(_ slide: PresentationContent.Slide) -> String {
        slide.bullets.isEmpty ? "This chart shows \(slide.title.lowercased())." : "\(slide.title). " + slide.bullets.joined(separator: " ")
    }
}

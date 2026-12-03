import AppKit
import MeetMindCore
import Observation
import SwiftUI
import UniformTypeIdentifiers

@MainActor
@Observable
final class KnowledgeBasesViewModel {
    private(set) var knowledgeBases: [KnowledgeBase] = []
    private(set) var documents: [KnowledgeDocument] = []
    var selectedID: UUID?
    private(set) var progress: IngestProgress?
    private(set) var isWorking = false
    private(set) var answer: GroundedAnswer?
    private(set) var results: [RetrievedPassage] = []
    private(set) var isAsking = false
    var errorMessage: String?
    var query = ""

    var selected: KnowledgeBase? { knowledgeBases.first { $0.id == selectedID } }

    func load(_ env: AppEnvironment) async {
        do {
            let service = try await env.knowledgeService()
            knowledgeBases = try await service.knowledgeBases()
            if selectedID == nil { selectedID = knowledgeBases.first?.id }
            if let kb = selected { documents = try await service.documents(in: kb) } else { documents = [] }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func create(name: String, env: AppEnvironment) async {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        guard env.models.contains(where: { $0.name == KnowledgeService.defaultEmbeddingModel }) else {
            errorMessage = "The embedding model \(KnowledgeService.defaultEmbeddingModel) is not installed. Download it in AI Models."
            return
        }
        do {
            let kb = try await env.knowledgeService().createKnowledgeBase(name: trimmed)
            try? await env.core?.audit.record(action: "kb.created", detail: trimmed)
            selectedID = kb.id
            await load(env)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func importItems(env: AppEnvironment) async {
        guard let kb = selected else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = DocumentParser.supportedExtensions.compactMap { UTType(filenameExtension: $0) } + [.folder]
        panel.message = "Choose documents or folders to add to “\(kb.name)”. They are processed on this Mac."
        guard panel.runModal() == .OK else { return }
        isWorking = true
        defer { isWorking = false; progress = nil }
        do {
            let service = try await env.knowledgeService()
            let docs = try await service.ingest(panel.urls, into: kb) { p in await MainActor.run { self.progress = p } }
            let failed = docs.filter { $0.status == .failed }
            if !failed.isEmpty {
                errorMessage = "\(failed.count) file(s) could not be indexed: " + failed.map { "\($0.title) (\($0.error ?? "error"))" }.joined(separator: "; ")
            }
            try? await env.core?.audit.record(action: "kb.ingest", detail: "\(kb.name): \(docs.count) files")
        } catch {
            errorMessage = error.localizedDescription
        }
        await load(env)
    }

    func reindex(env: AppEnvironment) async {
        guard let kb = selected else { return }
        isWorking = true
        defer { isWorking = false; progress = nil }
        do {
            try await env.knowledgeService().reindex(kb) { p in await MainActor.run { self.progress = p } }
        } catch {
            errorMessage = error.localizedDescription
        }
        await load(env)
    }

    func remove(_ doc: KnowledgeDocument, env: AppEnvironment) async {
        guard let kb = selected else { return }
        do { try await env.knowledgeService().removeDocument(doc, in: kb) } catch { errorMessage = error.localizedDescription }
        await load(env)
    }

    func deleteSelected(env: AppEnvironment) async {
        guard let kb = selected else { return }
        do {
            try await env.knowledgeService().deleteKnowledgeBase(kb)
            try? await env.core?.audit.record(action: "kb.deleted", detail: kb.name)
            selectedID = nil
        } catch {
            errorMessage = error.localizedDescription
        }
        await load(env)
    }

    func search(env: AppEnvironment) async {
        guard let kb = selected, !query.isEmpty else { return }
        isAsking = true
        defer { isAsking = false }
        answer = nil
        do { results = try await env.knowledgeService().search(query, in: [kb]) } catch { errorMessage = error.localizedDescription }
    }

    func ask(env: AppEnvironment) async {
        guard let kb = selected, !query.isEmpty, let model = env.reasoningModel else { return }
        isAsking = true
        defer { isAsking = false }
        do {
            let a = try await env.knowledgeService().answer(query, in: [kb], model: model.name,
                                                            thinking: model.capabilities.contains(.thinking) ? false : nil)
            answer = a
            results = a.retrieved
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

struct KnowledgeBasesView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var model = KnowledgeBasesViewModel()
    @State private var newName = ""
    @State private var creating = false
    @State private var confirmDelete = false
    @State private var section = "Documents"

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("", selection: $section) { Text("Documents").tag("Documents"); Text("Websites").tag("Websites") }
                    .pickerStyle(.segmented).labelsHidden().frame(width: 260)
                Spacer()
                if let maintenance = env.knowledgeMaintenance {
                    ProgressView().controlSize(.small)
                    Text(maintenance).font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            Divider()
            if section == "Websites" { WebsitesView() } else { documentsBody }
        }
        .navigationTitle("Knowledge Bases")
    }

    private var documentsBody: some View {
        SplitPane(leadingWidth: 250) { kbList } trailing: { detail }
        .task { await model.load(env) }
        .onChange(of: model.selectedID) { Task { await model.load(env) } }
        .alert("New knowledge base", isPresented: $creating) {
            TextField("Name (e.g. Banking Operations)", text: $newName)
            Button("Create") { Task { await model.create(name: newName, env: env); newName = "" } }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Delete “\(model.selected?.name ?? "")”?", isPresented: $confirmDelete) {
            Button("Delete knowledge base", role: .destructive) { Task { await model.deleteSelected(env: env) } }
        } message: {
            Text("The index is deleted. Your original files are not touched.")
        }
    }

    private var kbList: some View {
        List(selection: $model.selectedID) {
            ForEach(model.knowledgeBases) { kb in
                VStack(alignment: .leading, spacing: 2) {
                    Text(kb.name)
                    Text("\(kb.documentCount) documents · \(kb.chunkCount) passages").font(.caption).foregroundStyle(.secondary)
                }
                .tag(kb.id)
            }
        }
        .safeAreaInset(edge: .bottom) {
            Button { creating = true } label: { Label("New Knowledge Base", systemImage: "plus") }
                .buttonStyle(.borderless).padding(10).frame(maxWidth: .infinity, alignment: .leading)
        }
        .listStyle(.inset)
        .overlay {
            if model.knowledgeBases.isEmpty {
                ContentUnavailableView("No knowledge bases", systemImage: "books.vertical",
                                       description: Text("Create one, e.g. “Banking Operations”, then add documents."))
            }
        }
    }

    @ViewBuilder
    private var detail: some View {
        if let kb = model.selected {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    VStack(alignment: .leading) {
                        Text(kb.name).font(.title2.weight(.semibold))
                        Text("Embeddings: \(kb.embeddingModel) · SQLite vectors + keyword search, on this Mac").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button { Task { await model.importItems(env: env) } } label: { Label("Add Documents…", systemImage: "doc.badge.plus") }
                        .buttonStyle(.borderedProminent).disabled(model.isWorking)
                    Button("Re-index") { Task { await model.reindex(env: env) } }.disabled(model.isWorking || kb.documentCount == 0)
                    Button(role: .destructive) { confirmDelete = true } label: { Image(systemName: "trash") }.disabled(model.isWorking)
                }
                .padding(16)
                if let p = model.progress, p.total > 0 {
                    ProgressView(value: Double(p.completed), total: Double(p.total)) {
                        Text(p.file.isEmpty ? "Finishing…" : "Indexing \(p.file) (\(p.completed + 1)/\(p.total))").font(.caption)
                    }
                    .padding(.horizontal, 16)
                }
                if let error = model.errorMessage {
                    ErrorBanner(message: error) { model.errorMessage = nil }.padding(.horizontal, 16)
                }
                VSplitView {
                    documentsTable.frame(minHeight: 160)
                    askPanel.frame(minHeight: 220)
                }
            }
        } else {
            ContentUnavailableView("Select a knowledge base", systemImage: "books.vertical",
                                   description: Text("Or create one with “New Knowledge Base”."))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var documentsTable: some View {
        Table(model.documents) {
            TableColumn("Document") { d in
                Label(d.title, systemImage: d.status == .indexed ? "doc.text" : "exclamationmark.triangle")
                    .foregroundStyle(d.status == .failed ? .orange : .primary)
                    .help(d.error ?? d.path)
            }
            TableColumn("Passages") { d in Text("\(d.chunkCount)") }.width(70)
            TableColumn("Pages") { d in Text(d.pageCount.map(String.init) ?? "—") }.width(55)
            TableColumn("OCR") { d in Text(d.usedOCR ? "Yes" : "") }.width(40)
            TableColumn("Indexed") { d in Text(d.ingestedAt, format: .dateTime.day().month().hour().minute()) }.width(110)
            TableColumn("") { d in
                HStack {
                    Button { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: d.path)]) } label: { Image(systemName: "folder") }
                    Button { Task { await model.remove(d, env: env) } } label: { Image(systemName: "minus.circle") }
                }
                .buttonStyle(.borderless)
            }
            .width(60)
        }
        .overlay {
            if model.documents.isEmpty {
                ContentUnavailableView("No documents", systemImage: "doc",
                                       description: Text("Add PDF, Word, Excel, PowerPoint, CSV, text, Markdown, HTML, JSON or XML files."))
            }
        }
    }

    private var askPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                TextField("Ask a question or search this knowledge base…", text: $model.query)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { Task { await model.ask(env: env) } }
                Button("Ask") { Task { await model.ask(env: env) } }.buttonStyle(.borderedProminent)
                Button("Search") { Task { await model.search(env: env) } }
                if model.isAsking { ProgressView().controlSize(.small) }
            }
            .disabled(model.isAsking || model.isWorking)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if let a = model.answer {
                        Text(a.text).textSelection(.enabled)
                            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                        if a.insufficientEvidence {
                            Label("The documents may not fully answer this question.", systemImage: "info.circle").font(.caption).foregroundStyle(.orange)
                        }
                        if !a.citations.isEmpty {
                            Text("Cited sources").font(.caption.weight(.semibold))
                            ForEach(a.citations, id: \.number) { c in
                                Button("[\(c.number)] \(c.passage.citation)") { NSWorkspace.shared.open(URL(fileURLWithPath: c.passage.path)) }
                                    .buttonStyle(.link).font(.caption)
                            }
                        }
                    }
                    if !model.results.isEmpty {
                        Text(model.answer == nil ? "Matching passages" : "Retrieved passages").font(.caption.weight(.semibold)).padding(.top, 4)
                        ForEach(Array(model.results.enumerated()), id: \.offset) { i, p in
                            DisclosureGroup {
                                Text(p.text).font(.caption).textSelection(.enabled)
                            } label: {
                                Text("[\(i + 1)] \(p.citation)").font(.caption)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(16)
    }
}

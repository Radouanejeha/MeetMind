import MeetMindCore
import Observation
import SwiftUI

@MainActor
@Observable
final class ModelsViewModel {
    private let core: CoreContainer
    private(set) var running: [RunningModel] = []
    private(set) var benchmarks: [BenchmarkResult] = []
    private(set) var pullStatus: String?
    private(set) var pullFraction: Double?
    private(set) var isPulling = false
    private(set) var benchmarking: String?
    private(set) var busy: Set<String> = []
    var pullName = ""
    var errorMessage: String?
    private var pullTask: Task<Void, Never>?

    static let suggestions = [
        ("qwen3-embedding:0.6b", "Embeddings for RAG (Phase 5), ~0.6 GB"),
        ("nomic-embed-text", "Alternative embedding model, ~0.3 GB"),
        ("qwen3:14b", "Larger text reasoning model, ~9 GB"),
        ("qwen3-vl:8b", "Dedicated vision-language model, ~6 GB"),
    ]

    init(core: CoreContainer) { self.core = core }

    func refresh(_ env: AppEnvironment) async {
        await env.refreshModels()
        running = (try? await env.ollama.runningModels()) ?? []
        benchmarks = (try? await ModelBenchmark(client: env.ollama, database: core.database).history()) ?? []
    }

    /// Lightweight periodic refresh (loaded models only).
    func refreshRunning(_ env: AppEnvironment) async {
        if let r = try? await env.ollama.runningModels() { running = r }
    }

    func pull(_ env: AppEnvironment) {
        let name = pullName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !isPulling else { return }
        isPulling = true
        pullStatus = "Starting download of \(name)…"
        pullFraction = nil
        errorMessage = nil
        pullTask = Task {
            do {
                for try await progress in env.ollama.pull(name) {
                    pullStatus = progress.status
                    pullFraction = progress.fraction
                }
                try? await core.audit.record(action: "model.pulled", detail: name)
                pullName = ""
                pullStatus = "\(name) installed."
            } catch OllamaError.cancelled {
                pullStatus = "Download cancelled."
            } catch {
                pullStatus = nil
                errorMessage = error.localizedDescription
            }
            isPulling = false
            pullFraction = nil
            await refresh(env)
        }
    }

    func cancelPull() { pullTask?.cancel() }

    func unload(_ name: String, env: AppEnvironment) async {
        busy.insert(name)
        defer { busy.remove(name) }
        do { try await env.ollama.unload(name) } catch { errorMessage = error.localizedDescription }
        await refresh(env)
    }

    func delete(_ name: String, env: AppEnvironment) async {
        busy.insert(name)
        defer { busy.remove(name) }
        do {
            try await env.ollama.delete(name)
            try? await core.audit.record(action: "model.deleted", detail: name)
        } catch {
            errorMessage = error.localizedDescription
        }
        await refresh(env)
    }

    func benchmark(_ model: ModelDescriptor, env: AppEnvironment) async {
        benchmarking = model.name
        defer { benchmarking = nil }
        do {
            _ = try await ModelBenchmark(client: env.ollama, database: core.database)
                .run(model: model.name, contextTokens: env.settings.ollama.contextTokens,
                     supportsThinking: model.capabilities.contains(.thinking))
        } catch {
            errorMessage = error.localizedDescription
        }
        await refresh(env)
    }

    func assign(_ name: String?, to role: ModelRole, env: AppEnvironment) async {
        var settings = env.settings
        switch role {
        case .reasoning: settings.models.reasoningModel = name
        case .vision: settings.models.visionModel = name
        case .embedding: settings.models.embeddingModel = name
        }
        do { try await env.updateSettings(settings) } catch { errorMessage = error.localizedDescription }
    }
}

struct ModelsView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var model: ModelsViewModel
    @State private var pendingDelete: String?

    init(core: CoreContainer) { _model = State(initialValue: ModelsViewModel(core: core)) }

    var body: some View {
        Form {
            if let error = model.errorMessage ?? env.modelsError {
                ErrorBanner(message: error) { model.errorMessage = nil }
            }
            rolesSection
            installedSection
            runningSection
            downloadSection
            benchmarkSection
        }
        .formStyle(.grouped)
        .navigationTitle("AI Models")
        .toolbar {
            Button { Task { await model.refresh(env) } } label: { Label("Refresh", systemImage: "arrow.clockwise") }
        }
        .task {
            await model.refresh(env)
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                await model.refreshRunning(env)
            }
        }
        .confirmationDialog("Delete \(pendingDelete ?? "")?", isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } })) {
            Button("Delete model", role: .destructive) {
                if let name = pendingDelete { Task { await model.delete(name, env: env) } }
            }
        } message: {
            Text("The model files will be removed from Ollama. You can download them again later.")
        }
    }

    private var rolesSection: some View {
        Section {
            ForEach(ModelRole.allCases) { role in
                let candidates = ModelCatalog.candidates(for: role, in: env.models)
                Picker(role.title, selection: Binding<String?>(
                    get: { ModelCatalog.resolve(preferred: preferred(for: role), for: role, in: env.models)?.name },
                    set: { name in Task { await model.assign(name, to: role, env: env) } })) {
                    if candidates.isEmpty { Text("No compatible model installed").tag(String?.none) }
                    ForEach(candidates) { m in Text(m.name).tag(Optional(m.name)) }
                }
                .disabled(candidates.isEmpty)
            }
        } header: {
            Text("Model roles")
        } footer: {
                FormNote("Only models that report the required capability can be assigned. Images are never sent to text-only models.")
        }
    }

    private func preferred(for role: ModelRole) -> String? {
        switch role {
        case .reasoning: env.settings.models.reasoningModel
        case .vision: env.settings.models.visionModel
        case .embedding: env.settings.models.embeddingModel
        }
    }

    private var installedSection: some View {
        Section("Installed in Ollama") {
            if env.models.isEmpty {
                Text("No models installed.").foregroundStyle(.secondary)
            }
            ForEach(env.models) { m in
                let fit = ModelCatalog.memoryFit(m, contextTokens: env.settings.ollama.contextTokens,
                                                 physicalMemory: ProcessInfo.processInfo.physicalMemory)
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(m.name).font(.body.weight(.medium))
                        Text([m.parameterSize, m.quantization, m.sizeBytes.byteString,
                              m.contextLength.map { "\($0 / 1024)k ctx" }].compactMap { $0 }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary)
                        CapabilityChips(capabilities: m.capabilities)
                    }
                    Spacer()
                    fitBadge(fit)
                    if model.benchmarking == m.name {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("Benchmark") { Task { await model.benchmark(m, env: env) } }
                            .disabled(model.benchmarking != nil || !m.supports(.reasoning))
                            .help("Loads the model and measures load time, speed and resident memory.")
                    }
                    Button(role: .destructive) { pendingDelete = m.name } label: { Image(systemName: "trash") }
                        .buttonStyle(.borderless)
                        .disabled(model.busy.contains(m.name))
                }
            }
        }
    }

    private func fitBadge(_ fit: MemoryFit) -> some View {
        let (text, color): (String, Color) = switch fit {
        case .comfortable: ("Fits", .green)
        case .tight: ("Tight", .orange)
        case .tooLarge: ("Too large", .red)
        }
        return Text(text).font(.caption.weight(.medium)).foregroundStyle(color)
            .padding(.horizontal, 6).padding(.vertical, 2).background(color.opacity(0.12), in: Capsule())
            .help("Estimated at the configured context window against a 60% memory budget.")
    }

    private var runningSection: some View {
        Section("Loaded in memory") {
            if model.running.isEmpty {
                Text("No models are loaded. Models load on first use and unload after the keep-alive period.")
                    .foregroundStyle(.secondary)
            }
            ForEach(model.running) { r in
                HStack {
                    VStack(alignment: .leading) {
                        Text(r.name)
                        Text("Resident \(r.size.byteString)" + (r.contextLength.map { " · ctx \($0)" } ?? ""))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Unload") { Task { await model.unload(r.name, env: env) } }
                        .disabled(model.busy.contains(r.name))
                }
            }
        }
    }

    private var downloadSection: some View {
        Section {
            HStack {
                TextField("Model", text: $model.pullName, prompt: Text("Model name, e.g. qwen3-embedding:0.6b"))
                    .labelsHidden()
                    .onSubmit { model.pull(env) }
                    .disabled(model.isPulling)
                if model.isPulling {
                    Button("Cancel") { model.cancelPull() }
                } else {
                    Button("Download") { model.pull(env) }
                        .disabled(model.pullName.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            if let status = model.pullStatus {
                if let fraction = model.pullFraction {
                    ProgressView(value: fraction) { Text(status).font(.caption) }
                } else {
                    HStack {
                        if model.isPulling { ProgressView().controlSize(.small) }
                        Text(status).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            ForEach(ModelsViewModel.suggestions, id: \.0) { name, detail in
                HStack {
                    Text(name).font(.callout.monospaced())
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Use") { model.pullName = name }.buttonStyle(.link).disabled(model.isPulling)
                }
            }
        } header: {
            Text("Download a model")
        } footer: {
                FormNote("Downloads come from the Ollama registry. Check each model's license on ollama.com before you use it commercially. Nothing downloads without your action.")
        }
    }

    private var benchmarkSection: some View {
        Section("Benchmarks on this Mac") {
            if model.benchmarks.isEmpty {
                Text("No benchmarks yet.").foregroundStyle(.secondary)
            }
            ForEach(model.benchmarks) { b in
                HStack {
                    Text(b.model).font(.callout)
                    Spacer()
                    Text([b.tokensPerSecond.map { String(format: "%.1f tok/s", $0) },
                          b.residentBytes.map { "resident \($0.byteString)" },
                          b.loadMs.map { String(format: "load %.0f ms", $0) },
                          "ctx \(b.contextTokens)"].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary)
                    Text(b.measuredAt, format: .dateTime.day().month().hour().minute())
                        .font(.caption).foregroundStyle(.tertiary)
                }
            }
        }
    }
}

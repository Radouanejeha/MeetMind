import Foundation

public enum ServiceState: Sendable, Equatable {
    case unknown
    case starting
    case running(String)
    case degraded(String)
    case notInstalled(String)
    case notConfigured(String)
    case failed(String)
    case stopped

    public var isHealthy: Bool {
        if case .running = self { return true }
        return false
    }

    public var summary: String {
        switch self {
        case .unknown: "Unknown"
        case .starting: "Starting…"
        case .running(let d): d.isEmpty ? "Running" : d
        case .degraded(let d): d
        case .notInstalled(let d): d
        case .notConfigured(let d): d
        case .failed(let d): d
        case .stopped: "Stopped"
        }
    }
}

/// A long-lived component whose lifecycle is owned by `ServiceRegistry`.
public protocol ManagedService: Sendable {
    var id: String { get }
    var displayName: String { get }
    func start() async -> ServiceState
    func stop() async
    func health() async -> ServiceState
}

public extension ManagedService {
    func start() async -> ServiceState { await health() }
    func stop() async {}
}

public struct ServiceSnapshot: Sendable, Identifiable, Equatable {
    public let id: String
    public let name: String
    public let state: ServiceState
}

public actor ServiceRegistry {
    private var services: [String: any ManagedService] = [:]
    private var order: [String] = []
    private var states: [String: ServiceState] = [:]
    private let log = Log("services")

    public init() {}

    /// Registers or replaces a service (same `id`).
    public func register(_ service: any ManagedService) {
        if services[service.id] == nil { order.append(service.id) }
        services[service.id] = service
        states[service.id] = states[service.id] ?? .unknown
    }

    public func startAll() async {
        for id in order {
            guard let service = services[id] else { continue }
            states[id] = .starting
            let state = await service.start()
            states[id] = state
            log.info("service \(id) started: \(state.summary)")
        }
    }

    public func stopAll() async {
        for id in order.reversed() {
            guard let service = services[id] else { continue }
            await service.stop()
            states[id] = .stopped
        }
        log.info("all services stopped")
    }

    @discardableResult
    public func refreshHealth() async -> [ServiceSnapshot] {
        await withTaskGroup(of: (String, ServiceState).self) { group in
            for (id, service) in services {
                group.addTask { (id, await service.health()) }
            }
            for await (id, state) in group { states[id] = state }
        }
        return snapshot()
    }

    public func snapshot() -> [ServiceSnapshot] {
        order.compactMap { id in
            services[id].map { ServiceSnapshot(id: id, name: $0.displayName, state: states[id] ?? .unknown) }
        }
    }
}

// MARK: - Built-in services

public struct DatabaseService: ManagedService {
    public let id = "database"
    public let displayName = "Local database"
    let database: Database

    public init(database: Database) { self.database = database }

    public func health() async -> ServiceState {
        do {
            let version = try await database.userVersion()
            return .running("SQLite schema v\(version)")
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}

public struct OllamaService: ManagedService {
    public let id = "ollama"
    public let displayName = "Ollama"
    let client: OllamaClient

    public init(client: OllamaClient) { self.client = client }

    public func health() async -> ServiceState {
        do {
            let version = try await client.version()
            let models = try await client.listModels()
            return models.isEmpty
                ? .degraded("v\(version) – no models installed")
                : .running("v\(version) – \(models.count) model\(models.count == 1 ? "" : "s")")
        } catch {
            if DependencyProbe.locate("ollama") == nil {
                return .notInstalled("Ollama is not installed")
            }
            return .failed("Not reachable at \(client.baseURL.absoluteString). Launch Ollama.app.")
        }
    }
}

/// Reports whether an external tool needed by a later phase is present.
public struct DependencyService: ManagedService {
    public let id: String
    public let displayName: String
    let executables: [String]
    let readyDescription: String

    public init(id: String, displayName: String, executables: [String], readyDescription: String) {
        self.id = id
        self.displayName = displayName
        self.executables = executables
        self.readyDescription = readyDescription
    }

    public func health() async -> ServiceState {
        guard executables.contains(where: { DependencyProbe.locate($0) != nil }) else {
            return .notInstalled("Not installed")
        }
        return .degraded(readyDescription)
    }
}

public struct WhisperService: ManagedService {
    public let id = "whisper"
    public let displayName = "Speech recognition (whisper.cpp)"
    let paths: AppPaths

    public init(paths: AppPaths) { self.paths = paths }

    public func health() async -> ServiceState {
        guard DependencyProbe.locate("whisper-server") != nil else { return .notInstalled("Not installed (brew install whisper-cpp)") }
        guard FileManager.default.fileExists(atPath: WhisperServer.modelPath(in: paths).path) else {
            return .notConfigured("Speech model not downloaded")
        }
        return .running("Ready – large-v3-turbo, on device")
    }
}

public struct AnalyticsService: ManagedService {
    public let id = "python"
    public let displayName = "Analytics runtime (Python)"
    let paths: AppPaths

    public init(paths: AppPaths) { self.paths = paths }

    public func health() async -> ServiceState {
        FileManager.default.isExecutableFile(atPath: AnalyticsEngine.venvPython(paths: paths).path)
            ? .running("Ready – pandas, SciPy, statsmodels, Plotly")
            : .notInstalled("Python environment not set up")
    }
}

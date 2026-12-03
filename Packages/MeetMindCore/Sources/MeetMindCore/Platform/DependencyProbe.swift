import Foundation

/// Detects locally installed tools that later phases depend on. Never installs anything.
public struct DependencyStatus: Sendable, Identifiable, Equatable {
    public let id: String
    public let name: String
    public let purpose: String
    public let location: String?
    public let installHint: String
    public let phase: Int

    public var isInstalled: Bool { location != nil }
}

public enum DependencyProbe {
    /// MeetMind's own bin folder (Application Support/MeetMindAI/bin) is searched first.
    public static let searchPaths: [String] = {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("MeetMindAI/bin").path
        return [support, "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/Applications/Ollama.app/Contents/Resources"].compactMap { $0 }
    }()

    private struct Spec {
        let id: String, name: String, executables: [String], purpose: String, hint: String, phase: Int
    }

    private static let specs: [Spec] = [
        Spec(id: "ollama", name: "Ollama", executables: ["ollama"], purpose: "Local LLM runtime",
             hint: "Download from https://ollama.com/download and launch Ollama.app", phase: 2),
        Spec(id: "whisper", name: "whisper.cpp", executables: ["whisper-cli", "whisper-cpp"], purpose: "Local speech recognition",
             hint: "brew install whisper-cpp", phase: 4),
        Spec(id: "python", name: "Python 3.12", executables: ["python3.12"], purpose: "Analytics worker runtime",
             hint: "brew install python@3.12", phase: 6),
        Spec(id: "tesseract", name: "Tesseract OCR", executables: ["tesseract"], purpose: "OCR for scanned documents",
             hint: "brew install tesseract tesseract-lang", phase: 5),
        Spec(id: "pdftotext", name: "Poppler", executables: ["pdftotext"], purpose: "PDF text extraction",
             hint: "brew install poppler", phase: 5),
        Spec(id: "ffmpeg", name: "FFmpeg", executables: ["ffmpeg"], purpose: "Audio conversion for imported recordings",
             hint: "brew install ffmpeg", phase: 4),
    ]

    public static func locate(_ executable: String, fileManager: FileManager = .default) -> URL? {
        for directory in searchPaths {
            let path = (directory as NSString).appendingPathComponent(executable)
            if fileManager.isExecutableFile(atPath: path) { return URL(fileURLWithPath: path) }
        }
        return nil
    }

    public static func probeAll() -> [DependencyStatus] {
        specs.map { spec in
            let found = spec.executables.lazy.compactMap { locate($0) }.first
            return DependencyStatus(id: spec.id, name: spec.name, purpose: spec.purpose,
                                    location: found?.path, installHint: spec.hint, phase: spec.phase)
        }
    }
}

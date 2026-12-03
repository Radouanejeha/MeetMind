import AppKit
import MeetMindCore
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// Generates the meeting minutes (Word + PDF) automatically when a meeting ends.
@MainActor
@Observable
final class MeetingMinutesController {
    enum State: Equatable {
        case idle
        case preparing(String)
        case ready(Ready)
        case failed(String)
    }

    struct Ready: Equatable {
        let meetingTitle: String
        let files: [ReportFormat: URL]
    }

    private(set) var state: State = .idle
    private var task: Task<Void, Never>?
    private let log = Log("minutes")

    static let formats: [ReportFormat] = [.docx, .pdf]

    /// Called after the session has stopped. Waits for the knowledge consolidation (which
    /// produces the summary), then writes the minutes.
    func generate(meeting: MeetingRecord, entries: [TranscriptEntry], env: AppEnvironment) {
        task?.cancel()
        guard entries.contains(where: { $0.source != .agent }) else {
            state = .failed("Nothing was said in this meeting, so there are no minutes to create.")
            return
        }
        state = .preparing("Preparing the minutes of “\(meeting.title)”…")
        task = Task { [weak self] in
            guard let self else { return }
            do {
                let ready = try await self.build(meeting: meeting, entries: entries, env: env)
                guard !Task.isCancelled else { return }
                self.state = .ready(ready)
                try? await env.core?.audit.record(action: "minutes.generated", detail: meeting.id.uuidString)
            } catch {
                guard !Task.isCancelled else { return }
                self.log.error("minutes failed: \(error.localizedDescription)")
                self.state = .failed("The minutes could not be created: \(error.localizedDescription)")
            }
        }
    }

    private func build(meeting: MeetingRecord, entries: [TranscriptEntry], env: AppEnvironment) async throws -> Ready {
        guard let core = env.core else { throw AnalyticsError.startFailed("app not ready") }
        var summary: MeetingSummary?
        if let intelligence = env.intelligence {
            state = .preparing("Summarising the discussion with the local model…")
            await intelligence.drain()
            summary = intelligence.consolidated
        }
        if summary == nil { summary = try? await core.meetings.summary(for: meeting.id) }
        if summary == nil, let model = env.reasoningModel {
            state = .preparing("Summarising the discussion with the local model…")
            summary = try? await MeetingSummarizer(client: env.ollama, model: model.name, thinking: env.thinkingFlag(for: model))
                .summarize(entries, title: meeting.title)
            if let summary { try? await core.meetings.saveSummary(summary, for: meeting.id) }
        }

        state = .preparing("Writing the minutes document…")
        var record = meeting
        if record.endedAt == nil { record.endedAt = Date() }
        var content = ReportContent()
        content.meeting = record
        content.transcript = entries
        content.summary = summary
        content.agentName = env.agentName
        let builder = ReportBuilder(engine: try await env.analyticsEngine())
        let folder = core.paths.url(.reports)
        var files: [ReportFormat: URL] = [:]
        for format in Self.formats {
            files[format] = try await builder.write(.meetingMinutes, content: content, format: format, to: folder)
        }
        return Ready(meetingTitle: meeting.title, files: files)
    }

    func dismiss() {
        task?.cancel()
        state = .idle
    }

    /// Asks where to save a copy (defaults to Downloads).
    func download(_ format: ReportFormat) {
        guard case .ready(let ready) = state, let source = ready.files[format] else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = source.lastPathComponent
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        if let type = UTType(filenameExtension: format.fileExtension) { panel.allowedContentTypes = [type] }
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        do {
            if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
            try FileManager.default.copyItem(at: source, to: destination)
            NSWorkspace.shared.activateFileViewerSelecting([destination])
        } catch {
            state = .failed("Could not save the file: \(error.localizedDescription)")
        }
    }

    func open(_ format: ReportFormat) {
        guard case .ready(let ready) = state, let url = ready.files[format] else { return }
        NSWorkspace.shared.open(url)
    }
}

/// Card shown on the Live AI Agent screen after "End meeting".
struct MeetingMinutesSection: View {
    @Environment(AppEnvironment.self) private var env

    var body: some View {
        let minutes = env.minutes
        switch minutes.state {
        case .idle:
            EmptyView()
        case .preparing(let message):
            Section("Meeting minutes") {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(message).font(.callout)
                }
                FormNote("This takes up to a minute; everything is processed on this Mac.")
            }
        case .ready(let ready):
            Section {
                Label("Minutes of “\(ready.meetingTitle)” are ready", systemImage: "doc.text.fill")
                    .foregroundStyle(.green)
                ForEach(MeetingMinutesController.formats, id: \.self) { format in
                    HStack {
                        Button { minutes.download(format) } label: {
                            Label("Download \(format == .docx ? "Word" : "PDF")", systemImage: "arrow.down.doc")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        Button("Open") { minutes.open(format) }
                    }
                }
            } header: {
                HStack {
                    Text("Meeting minutes")
                    Spacer()
                    Button("Dismiss") { minutes.dismiss() }.buttonStyle(.link).font(.caption)
                }
            } footer: {
                FormNote("Meeting subject, discussion summary, actions to be done and risks. The full transcript stays in Meeting History.")
            }
        case .failed(let message):
            Section("Meeting minutes") {
                Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                Button("Dismiss") { minutes.dismiss() }
            }
        }
    }
}

import Foundation

public enum ParticipationMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case listenOnly, interactive, analyst

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .listenOnly: "Listen only"
        case .interactive: "Interactive assistant"
        case .analyst: "Business analyst"
        }
    }

    public var detail: String {
        switch self {
        case .listenOnly: "Transcribes and analyses. Never speaks."
        case .interactive: "Answers when someone says “MeetMind…”. Never interrupts."
        case .analyst: "Interactive, plus flags business problems it detects (shown on screen; it does not speak unprompted)."
        }
    }
}

public enum TranscriptSource: String, Codable, Sendable {
    case you, meeting, agent, file, screen

    public var label: String {
        switch self {
        case .you: "You"
        case .meeting: "Meeting"
        case .agent: "MeetMind"
        case .file: "Recording"
        case .screen: "Shared screen"
        }
    }
}

public struct MeetingRecord: Sendable, Identifiable, Hashable {
    public let id: UUID
    public var title: String
    public let startedAt: Date
    public var endedAt: Date?
    public var mode: ParticipationMode
    public var audioSource: String
    public var consentConfirmed: Bool
    public var kind: String
}

public struct TranscriptEntry: Sendable, Identifiable, Hashable {
    public let id: UUID
    public let meetingID: UUID
    public let source: TranscriptSource
    public let timestamp: Date
    /// Offset from the start of the meeting / recording.
    public let offset: TimeInterval
    public let duration: TimeInterval
    public var text: String

    public init(id: UUID = UUID(), meetingID: UUID, source: TranscriptSource, timestamp: Date = Date(),
                offset: TimeInterval, duration: TimeInterval, text: String) {
        self.id = id
        self.meetingID = meetingID
        self.source = source
        self.timestamp = timestamp
        self.offset = offset
        self.duration = duration
        self.text = text
    }
}

public struct MeetingRepository: Sendable {
    let database: Database

    public init(database: Database) { self.database = database }

    public func create(title: String, mode: ParticipationMode, audioSource: String, consent: Bool, kind: String = "live") async throws -> MeetingRecord {
        let m = MeetingRecord(id: UUID(), title: title, startedAt: Date(), endedAt: nil, mode: mode,
                              audioSource: audioSource, consentConfirmed: consent, kind: kind)
        try await database.execute(
            "INSERT INTO meetings (id, title, started_at, mode, audio_source, consent_confirmed, kind) VALUES (?, ?, ?, ?, ?, ?, ?)",
            [.text(m.id.uuidString), .text(title), SQLiteValue(m.startedAt), .text(mode.rawValue), .text(audioSource),
             SQLiteValue(consent), .text(kind)])
        return m
    }

    public func end(_ id: UUID) async throws {
        try await database.execute("UPDATE meetings SET ended_at = ? WHERE id = ?", [SQLiteValue(Date()), .text(id.uuidString)])
    }

    public func rename(_ id: UUID, to title: String) async throws {
        try await database.execute("UPDATE meetings SET title = ? WHERE id = ?", [.text(title), .text(id.uuidString)])
    }

    public func delete(_ id: UUID) async throws {
        try await database.execute("DELETE FROM meetings WHERE id = ?", [.text(id.uuidString)])
    }

    public func list(limit: Int = 200) async throws -> [MeetingRecord] {
        try await database.query("SELECT * FROM meetings ORDER BY started_at DESC LIMIT ?", [.integer(Int64(limit))]).compactMap(Self.meeting)
    }

    public func meeting(_ id: UUID) async throws -> MeetingRecord? {
        try await database.query("SELECT * FROM meetings WHERE id = ?", [.text(id.uuidString)]).first.flatMap(Self.meeting)
    }

    static func meeting(_ row: SQLiteRow) -> MeetingRecord? {
        guard let id = row.string("id").flatMap(UUID.init(uuidString:)) else { return nil }
        return MeetingRecord(id: id, title: row.string("title") ?? "", startedAt: row.date("started_at") ?? .distantPast,
                             endedAt: row.date("ended_at"),
                             mode: row.string("mode").flatMap(ParticipationMode.init(rawValue:)) ?? .listenOnly,
                             audioSource: row.string("audio_source") ?? "", consentConfirmed: row.int("consent_confirmed") == 1,
                             kind: row.string("kind") ?? "live")
    }

    public func append(_ e: TranscriptEntry) async throws {
        try await database.execute(
            """
            INSERT INTO transcript_entries (id, meeting_id, source, timestamp, offset_ms, duration_ms, text)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            """,
            [.text(e.id.uuidString), .text(e.meetingID.uuidString), .text(e.source.rawValue), SQLiteValue(e.timestamp),
             .integer(Int64(e.offset * 1_000)), .integer(Int64(e.duration * 1_000)), .text(e.text)])
    }

    public func entries(in meetingID: UUID) async throws -> [TranscriptEntry] {
        try await database.query("SELECT * FROM transcript_entries WHERE meeting_id = ? ORDER BY offset_ms, timestamp",
                                 [.text(meetingID.uuidString)]).compactMap(Self.entry)
    }

    /// Full-text search across all transcripts (FTS5).
    public func search(_ query: String, limit: Int = 50) async throws -> [(MeetingRecord, TranscriptEntry)] {
        let terms = query.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map { "\"\($0)\"" }.joined(separator: " ")
        guard !terms.isEmpty else { return [] }
        let rows = try await database.query(
            """
            SELECT e.*, m.title AS m_title, m.started_at AS m_started_at, m.ended_at AS m_ended_at, m.mode AS m_mode,
                   m.audio_source AS m_audio_source, m.consent_confirmed AS m_consent, m.kind AS m_kind
            FROM transcript_fts f JOIN transcript_entries e ON e.rowid = f.rowid
            JOIN meetings m ON m.id = e.meeting_id
            WHERE transcript_fts MATCH ? ORDER BY rank LIMIT ?
            """, [.text(terms), .integer(Int64(limit))])
        return rows.compactMap { row in
            guard let entry = Self.entry(row), let mid = row.string("meeting_id").flatMap(UUID.init(uuidString:)) else { return nil }
            let m = MeetingRecord(id: mid, title: row.string("m_title") ?? "", startedAt: row.date("m_started_at") ?? .distantPast,
                                  endedAt: row.date("m_ended_at"), mode: row.string("m_mode").flatMap(ParticipationMode.init(rawValue:)) ?? .listenOnly,
                                  audioSource: row.string("m_audio_source") ?? "", consentConfirmed: row.int("m_consent") == 1,
                                  kind: row.string("m_kind") ?? "live")
            return (m, entry)
        }
    }

    /// Deletes meetings older than `days` (retention policy). Returns the number removed.
    @discardableResult
    public func purge(olderThanDays days: Int) async throws -> Int {
        let cutoff = Date().addingTimeInterval(-Double(days) * 86_400)
        return try await database.execute("DELETE FROM meetings WHERE started_at < ?", [SQLiteValue(cutoff)])
    }

    static func entry(_ row: SQLiteRow) -> TranscriptEntry? {
        guard let id = row.string("id").flatMap(UUID.init(uuidString:)),
              let mid = row.string("meeting_id").flatMap(UUID.init(uuidString:)),
              let source = row.string("source").flatMap(TranscriptSource.init(rawValue:)) else { return nil }
        return TranscriptEntry(id: id, meetingID: mid, source: source, timestamp: row.date("timestamp") ?? .distantPast,
                               offset: Double(row.int("offset_ms") ?? 0) / 1_000, duration: Double(row.int("duration_ms") ?? 0) / 1_000,
                               text: row.string("text") ?? "")
    }
}

/// Detects “MeetMind, …” addressed to the agent and extracts the question. Tolerates common
/// speech-recognition variants of the name.
public enum WakeWord {
    /// Common speech-recognition spellings of “MeetMind”.
    public static let meetMindVariants = ["meetmind", "meet mind", "meat mind", "mid mind", "meet mine", "neat mind", "meetmine",
                                   "meet-mind", "mead mind", "meetminds", "meet minds", "mitmind", "metmind", "met mind"]
    static let variants = meetMindVariants

    /// Accepted spellings for a configured agent name (CamelCase is also split: “MeetMind” → “meet mind”).
    public static func variants(for name: String, extra: [String] = []) -> [String] {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return meetMindVariants }
        if trimmed.lowercased().replacingOccurrences(of: " ", with: "") == "meetmind" { return meetMindVariants + extra.map { $0.lowercased() } }
        let split = trimmed.replacingOccurrences(of: #"([a-z])([A-Z])"#, with: "$1 $2", options: .regularExpression)
        var out = [trimmed.lowercased(), split.lowercased(), trimmed.lowercased().replacingOccurrences(of: " ", with: ""),
                   trimmed.lowercased().replacingOccurrences(of: " ", with: "-")]
        out += extra.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty }
        var seen = Set<String>()
        return out.filter { seen.insert($0).inserted }
    }

    public struct Detection: Equatable, Sendable {
        /// Text after the wake word; empty when the speaker paused after saying the name.
        public let question: String
    }

    /// Earliest whole-word occurrence of any name (longest spelling wins on ties), so “Norah”
    /// is not read as “Nora” + “h”.
    public static func nameRange(in text: String, names: [String]) -> Range<String.Index>? {
        var best: Range<String.Index>?
        for name in names where !name.isEmpty {
            let pattern = "(?<![\\p{L}\\p{N}])" + NSRegularExpression.escapedPattern(for: name) + "(?![\\p{L}\\p{N}])"
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
            guard let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)), let r = Range(m.range, in: text) else { continue }
            if let b = best {
                if r.lowerBound < b.lowerBound || (r.lowerBound == b.lowerBound && r.upperBound > b.upperBound) { best = r }
            } else { best = r }
        }
        return best
    }

    public static func detect(_ text: String, names: [String] = meetMindVariants) -> Detection? {
        guard let range = nameRange(in: text, names: names) else { return nil }
        let question = String(text[range.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: " ,.:;!?-–—'\"").union(.whitespacesAndNewlines))
        return Detection(question: question)
    }
}

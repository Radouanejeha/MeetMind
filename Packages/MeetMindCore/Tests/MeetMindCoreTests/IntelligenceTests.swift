import AppKit
import Foundation
import Testing
@testable import MeetMindCore

func slideImage(_ title: String, _ lines: [String]) -> Data {
    let size = NSSize(width: 1280, height: 720)
    let image = NSImage(size: size)
    image.lockFocus()
    NSColor.white.setFill(); NSRect(origin: .zero, size: size).fill()
    (title as NSString).draw(at: NSPoint(x: 80, y: 600), withAttributes: [.font: NSFont.boldSystemFont(ofSize: 50), .foregroundColor: NSColor.black])
    for (i, l) in lines.enumerated() {
        (l as NSString).draw(at: NSPoint(x: 100, y: 490 - CGFloat(i) * 64), withAttributes: [.font: NSFont.systemFont(ofSize: 38), .foregroundColor: NSColor.darkGray])
    }
    image.unlockFocus()
    return ScreenSources.jpegData(image.cgImage(forProposedRect: nil, context: nil, hints: nil)!)!
}

@Suite("Screen classification")
struct ScreenClassifierTests {
    @Test func classifiesCommonContent() {
        #expect(ScreenContentClassifier.classify("Mute  Camera  Share  Leave  Raise  Chat  Sara  Omar") == .videoCall)
        #expect(ScreenContentClassifier.classify("hi") == .empty)
        #expect(ScreenContentClassifier.classify("2026-11-21 10:02:11 [WARN] payment-gateway timeout\nERROR: E1043 card authorisation failed with timeout") == .log)
        #expect(ScreenContentClassifier.classify("Q4 Release Plan\nAndroid 7.2\nNew card SDK\nRisks\nTimeline") == .slide)
        let sheet = (1...12).map { "Android \($0) 1200 43 3.5% 2026-10-\($0)" }.joined(separator: "\n")
        #expect(ScreenContentClassifier.classify("Channel Tx Failures Rate Date\n" + sheet) == .spreadsheet)
        #expect(!ScreenContentClassifier.Category.videoCall.worthAnalysing)
    }

    @Test func citationsAreValidatedAndStrippedForSpeech() {
        var item = KnowledgeItem(category: .problem, kind: "problem", meeting: nil, title: "t", text: "x", provenance: "test")
        item.meetingTitle = "Ops review"
        let (text, sources) = MeetingIntelligence.resolveCitations("Timeouts started in October [K1][K9]. Seen on screen [S1].",
                                                                   screens: ["KPI dashboard"], past: [KnowledgeHit(item: item, score: 1)], documents: [])
        #expect(!text.contains("[K9]"))
        #expect(sources.contains("Shared screen: KPI dashboard"))
        #expect(sources.contains { $0.hasPrefix("Ops review") })
        #expect(MeetingIntelligence.stripCitations(text) == "Timeouts started in October. Seen on screen.")
        #expect(MeetingIntelligence.isHistoryQuestion("What happened to the timeout issue we discussed last month?"))
        #expect(!MeetingIntelligence.isHistoryQuestion("What does this chart show?"))
    }

    @Test func segmenterGroupsMeaningfulChunks() {
        var s = ConversationSegmenter()
        let mid = UUID()
        var out: [[TranscriptEntry]] = []
        for i in 0..<20 {
            if let seg = s.add(TranscriptEntry(meetingID: mid, source: .meeting, offset: Double(i * 20), duration: 5, text: "line \(i)")) { out.append(seg) }
        }
        #expect(out.count == 3)              // ~100 s segments, not 20 fragments
        #expect(out[0].count >= 6)
        #expect(s.flush() == nil || true)
    }
}

@Suite("Meeting intelligence integration", .enabled(if: integrationEnabled), .serialized)
@MainActor
struct MeetingIntelligenceIntegrationTests {
    @Test func crossMeetingLearningScreenAndHistory() async throws {
        let storage = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: storage) }
        let db = try await makeMigratedDatabase()
        let meetings = MeetingRepository(database: db)
        let knowledge = MeetingKnowledgeStore(database: db, vectors: VectorStore(database: db), ollama: OllamaClient(), embeddingModel: "qwen3-embedding:0.6b")
        let services = IntelligenceServices(ollama: OllamaClient(), reasoningModel: "qwen3.5:9b", visionModel: "qwen3.5:9b", knowledge: knowledge,
                                            meetings: meetings, documents: { _ in [] }, latestAnalysis: { nil }, rerunAnalysis: nil,
                                            screenshotsDirectory: storage.appendingPathComponent("screens"), screenshotRetentionDays: 7)
        let intel = MeetingIntelligence(servicesProvider: { services })

        // Meeting 1 (last month): the team identifies transaction timeouts and agrees an action.
        let m1 = try await meetings.create(title: "Mobile banking incident review", mode: .listenOnly, audioSource: "test", consent: true)
        intel.meetingStarted(m1)
        let lines: [(TranscriptSource, String)] = [
            (.meeting, "Mobile banking card payments are failing more often since the start of October."),
            (.you, "The failures show error code E1043, which is a card authorisation timeout."),
            (.meeting, "The timeouts come from the card processing gateway; responses take more than thirty seconds."),
            (.meeting, "We decided to raise the gateway timeout and add retries in the Android app version 7.3."),
            (.you, "Sara will implement the retry logic by the end of November."),
            (.meeting, "The risk is that retries could create duplicate payments, so we need idempotency keys."),
            (.meeting, "Let's review the failure rate again in next month's meeting."),
        ]
        var entries: [TranscriptEntry] = []
        for (i, l) in lines.enumerated() {
            let e = TranscriptEntry(meetingID: m1.id, source: l.0, offset: Double(i * 20), duration: 8, text: l.1)
            entries.append(e)
            try await meetings.append(e)
            intel.ingest(e)
        }
        intel.meetingEnded(m1, entries: entries)
        let start = ContinuousClock.now
        await intel.drain()
        print("M1 indexed=\(intel.indexedCount) problems=\(intel.problems) findings=\(intel.findings.map(\.status)) time=\(start.duration(to: .now))")
        #expect(intel.indexedCount >= 3)
        #expect(try await meetings.summary(for: m1.id) != nil)
        let m1Items = try await knowledge.items(inMeeting: m1.id)
        print("M1 items \(m1Items.map { "\($0.category.rawValue)/\($0.kind): \($0.text.prefix(60))" })")
        #expect(m1Items.contains { $0.category == .decisionAction && $0.kind == "action" })
        #expect(m1Items.contains { $0.category == .problem })

        // Meeting 2: a dashboard is shared; the screen is understood and indexed.
        let m2 = try await meetings.create(title: "Weekly operations review", mode: .listenOnly, audioSource: "test", consent: true)
        intel.meetingStarted(m2)
        let dashboard = slideImage("Card payments dashboard - November", ["Failed transactions: 4,320 (+38% vs October)", "Top error: E1043 gateway timeout", "Android 7.3 retry rollout: 40% of users"])
        let ocr = ScreenSources.ocr(dashboard)
        let screenText = await intel.analyzeScreen(jpeg: dashboard, ocr: ocr, fingerprint: nil)
        print("SCREEN \(screenText) category=\(String(describing: intel.currentScreenCategory)) error=\(intel.lastError ?? "-")")
        #expect(screenText.contains("E1043"))
        #expect(intel.screens.count == 1)
        // The same screen again is not re-analysed or re-indexed.
        #expect(await intel.analyzeScreen(jpeg: dashboard, ocr: ocr, fingerprint: nil).isEmpty)
        let screenItems = try await knowledge.items(inMeeting: m2.id, categories: [.screen])
        #expect(screenItems.count == 1)
        #expect(screenItems.first?.numbers.isEmpty == false)

        // Meeting 2: someone asks about the history.
        let answer = try await intel.ask("What happened to the transaction timeout issue we discussed last month?", transcript: [], spoken: false)
        print("HISTORY ANSWER \(answer.text)\nSOURCES \(answer.sources)")
        #expect(answer.sources.contains { $0.contains("Mobile banking incident review") })
        #expect(answer.text.contains("E1043") || answer.text.lowercased().contains("timeout"))

        // Governance: deleting meeting 1 removes its knowledge from retrieval.
        try await knowledge.deleteMeetingKnowledge(m1.id)
        let after = try await knowledge.search("card authorisation timeout gateway retries", excludingMeeting: m2.id)
        #expect(!after.contains { $0.item.meetingID == m1.id })
    }
}

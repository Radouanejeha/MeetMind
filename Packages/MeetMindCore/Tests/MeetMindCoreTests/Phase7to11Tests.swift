import Foundation
import Testing
@testable import MeetMindCore

@Suite("Connectors & research (unit)")
struct ConnectorUnitTests {
    @Test func flattensNestedJSON() {
        let v: JSONValue = ["id": 1, "customer": ["segment": "retail", "country": "MA"], "tags": ["a", "b"]]
        let flat = DataConnectorService.flatten(v)
        #expect(flat["customer.segment"] == "retail")
        #expect(flat["tags"].stringValue == #"["a","b"]"#)
    }

    @Test func extractsJSONPath() {
        let v: JSONValue = ["data": ["items": [["x": 1]]], "links": ["next": "/p2"]]
        #expect(DataConnectorService.value(at: "data.items", in: v).arrayValue.count == 1)
        #expect(DataConnectorService.value(at: "links.next", in: v) == "/p2")
    }

    @Test func connectorConfigNeverContainsSecret() throws {
        var c = ConnectorConfig(name: "Core DB", kind: .postgresql)
        c.host = "db.local"
        let json = String(decoding: try JSONEncoder().encode(c), as: UTF8.self)
        #expect(!json.lowercased().contains("password"))
        #expect(c.workerJSON(secret: nil)["password"].isNull)
        #expect(c.workerJSON(secret: "s3cret")["password"] == "s3cret")
    }

    @Test func parsesDuckDuckGoResults() {
        let html = #"""
        <a rel="nofollow" class="result__a" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fwww.example.com%2Freport&amp;rut=x">Example <b>Report</b></a>
        <a rel="nofollow" class="result__a" href="https://other.org/page">Other page</a>
        """#
        let r = WebResearchService.parseResults(html, limit: 5)
        #expect(r.map(\.url) == ["https://www.example.com/report", "https://other.org/page"])
        #expect(r[0].title == "Example Report")
    }

    @Test func extractsPublicationDate() {
        #expect(WebResearchService.publicationDate(#"<meta property="article:published_time" content="2026-09-14T08:00:00Z">"#) == "2026-09-14")
        #expect(WebResearchService.publicationDate(#"<time class="x" datetime="2025-03-02">"#) == "2025-03-02")
    }

    @Test func webResearchRespectsPrivacy() {
        var s = AppSettings()
        #expect(throws: WebResearchError.self) { try WebResearchService.check(s) }
        s.privacy.webResearchEnabled = true
        #expect(throws: Never.self) { try WebResearchService.check(s) }
        s.privacy.localOnlyMode = true
        #expect(throws: WebResearchError.self) { try WebResearchService.check(s) }
    }

    @Test func problemSignalPrefilter() {
        #expect(ProblemDetector.mightContainProblem("Our failure rate has increased significantly this month"))
        #expect(!ProblemDetector.mightContainProblem("Good morning everyone, welcome to the weekly sync"))
    }

    @Test func markdownReportLabelsAIContent() {
        var content = ReportContent()
        content.summary = MeetingSummary(summary: "Discussed failures.", topics: ["Failures"], decisions: ["Review release 7.2"],
                                         actionItems: [ActionItem(task: "Check E1043", owner: "Card team", deadline: "Friday")],
                                         risks: [], problems: [], openQuestions: [])
        let md = ReportBuilder.markdown(ReportBuilder.blocks(.decisionRegister, content))
        #expect(md.contains("| Check E1043 | Card team | Friday |"))
        #expect(md.contains("Review release 7.2"))
    }

    @Test func meetingMinutesIncludeDetailsScreensAndAgentName() {
        let start = Date(timeIntervalSince1970: 1_790_000_000)
        let meeting = MeetingRecord(id: UUID(), title: "Card failures review", startedAt: start, endedAt: start.addingTimeInterval(1_800),
                                    mode: .interactive, audioSource: "teams", consentConfirmed: true, kind: "live")
        var content = ReportContent()
        content.meeting = meeting
        content.agentName = "Norah"
        content.sharedScreens = ["10:05 — Failure dashboard: October failure rate"]
        content.transcript = [
            TranscriptEntry(meetingID: meeting.id, source: .you, offset: 5, duration: 3, text: "Norah, what changed in October?"),
            TranscriptEntry(meetingID: meeting.id, source: .agent, offset: 12, duration: 4, text: "Failures rose after release 7.2."),
        ]
        content.summary = MeetingSummary(summary: "Reviewed card failures.", topics: ["Failures"], decisions: ["Roll back 7.2"],
                                         actionItems: [ActionItem(task: "Check E1043", owner: "Card team", deadline: "Friday")],
                                         risks: ["Customer churn"], problems: [], openQuestions: ["Is iOS affected?"])
        let md = ReportBuilder.markdown(ReportBuilder.blocks(.detailedMinutes, content))
        #expect(md.contains("Detailed Meeting Minutes"))
        #expect(md.contains("| Duration | 30 min |"))
        #expect(md.contains("Norah (AI assistant)"))
        #expect(md.contains("Failure dashboard"))
        #expect(md.contains("| Check E1043 | Card team | Friday |"))
        #expect(md.contains("| 00:12 | Norah | Failures rose after release 7.2. |"))

        let short = ReportBuilder.markdown(ReportBuilder.blocks(.meetingMinutes, content))
        #expect(short.contains("Meeting Minutes — Card failures review"))
        #expect(short.contains("## Meeting subject") && short.contains("- Failures"))
        #expect(short.contains("## Discussion summary") && short.contains("Reviewed card failures."))
        #expect(short.contains("## Actions to be done") && short.contains("| Check E1043 | Card team | Friday |"))
        #expect(short.contains("## Risks") && short.contains("- Customer churn"))
        #expect(!short.contains("Transcript") && !short.contains("Failures rose after release 7.2."))
        #expect(!short.contains("Failure dashboard"))

        var empty = ReportContent()
        empty.meeting = meeting
        empty.transcript = content.transcript
        #expect(ReportBuilder.markdown(ReportBuilder.blocks(.detailedMinutes, empty)).contains("No AI summary is available"))
        #expect(ReportBuilder.markdown(ReportBuilder.blocks(.meetingMinutes, empty)).contains("could not be generated"))
    }
}

@Suite("Reports & summaries integration", .enabled(if: integrationEnabled), .serialized)
struct ReportsIntegrationTests {
    @Test func writesAllReportFormatsAndDeck() async throws {
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let csv = try BIIntegrationTests.transactions(dir)
        let engine = try BIIntegrationTests.engine()
        let request = InvestigationRequest(title: "Mobile banking failures", problemStatement: "Failure rate increased this month.",
                                           dataset: DatasetSpec(path: csv.path), dateColumn: "timestamp",
                                           metric: .failureRate(statusColumn: "status", failureValues: ["FAILED"]),
                                           dimensions: ["channel"], errorCodeColumn: "error_code")
        let result = try await InvestigationRunner(engine: engine, chartsDirectory: dir.appendingPathComponent("charts")).run(request)

        let mid = UUID()
        let transcript = [
            TranscriptEntry(meetingID: mid, source: .meeting, offset: 5, duration: 4, text: "Our mobile banking failure rate has increased significantly this month."),
            TranscriptEntry(meetingID: mid, source: .you, offset: 12, duration: 5, text: "Agreed. Sara will check the E1043 errors with the card team by Friday."),
            TranscriptEntry(meetingID: mid, source: .meeting, offset: 20, duration: 4, text: "We decided to pause the Android 7.2 rollout until we know more."),
        ]
        let summary = try await MeetingSummarizer(client: OllamaClient(), model: "qwen3.5:9b", thinking: false).summarize(transcript, title: "Ops review")
        print("SUMMARY decisions=\(summary.decisions) actions=\(summary.actionItems.map { "\($0.task)|\($0.owner)|\($0.deadline)" })")
        #expect(!summary.decisions.isEmpty)
        #expect(summary.actionItems.contains { $0.owner.contains("Sara") })

        var content = ReportContent()
        content.analysis = result
        content.summary = summary
        content.transcript = transcript
        let builder = ReportBuilder(engine: engine)
        for (template, format) in [(ReportTemplate.rootCause, ReportFormat.pdf), (.kpiStatistics, .docx), (.recommendations, .xlsx),
                                   (.decisionRegister, .csv), (.detailedMinutes, .markdown)] {
            content.meeting = nil
            let url = try await builder.write(template, content: content, format: format, to: dir.appendingPathComponent("reports"))
            let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            print("REPORT \(format.rawValue) \(url.lastPathComponent) \(size) bytes")
            #expect(size > 300)
        }
        // Minutes written automatically at meeting end (Word + PDF).
        var minutes = ReportContent()
        minutes.meeting = MeetingRecord(id: mid, title: "Ops review", startedAt: Date().addingTimeInterval(-1_200), endedAt: Date(),
                                        mode: .interactive, audioSource: "teams", consentConfirmed: true, kind: "live")
        minutes.summary = summary
        minutes.transcript = transcript
        minutes.sharedScreens = ["Failure dashboard: October failure rate by platform"]
        minutes.agentName = "Norah"
        for format in [ReportFormat.docx, .pdf] {
            let url = try await builder.write(.meetingMinutes, content: minutes, format: format, to: dir.appendingPathComponent("minutes"))
            let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            print("MINUTES \(format.rawValue) \(url.lastPathComponent) \(size) bytes")
            #expect(size > 1_500)
        }
        let deck = try await builder.presentation(result, narrative: nil, to: dir.appendingPathComponent("decks"))
        #expect(FileManager.default.fileExists(atPath: deck.path))
        #expect(ReportBuilder.spokenBriefing(result, narrative: nil).contains("Android"))
        await engine.stop()
    }
}

@Suite("Web research live", .enabled(if: ProcessInfo.processInfo.environment["MEETMIND_WEB"] == "1"))
struct WebResearchLiveTests {
    @Test func researchesWithURLCitations() async throws {
        let r = try await WebResearchService(ollama: OllamaClient(), model: "qwen3.5:9b")
            .research("What is the ISO 20022 migration deadline for SWIFT cross-border payments?")
        print("WEB sources=\(r.sources.map(\.url)) cited=\(r.citedNumbers)\nANSWER \(r.answer.prefix(400))")
        #expect(!r.sources.isEmpty)
        #expect(!r.citedNumbers.isEmpty)
    }
}

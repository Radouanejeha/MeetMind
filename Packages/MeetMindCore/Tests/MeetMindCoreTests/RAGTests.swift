import Foundation
import Testing
@testable import MeetMindCore

@Suite("Document parsing & chunking")
struct DocumentParsingTests {
    @Test func parsesCSVWithQuotes() {
        let rows = DocumentParser.parseCSV("Channel,Note\nAndroid,\"Card, payment \"\"SDK\"\"\"\niOS,ok\n")
        #expect(rows == [["Channel", "Note"], ["Android", "Card, payment \"SDK\""], ["iOS", "ok"]])
    }

    @Test func markdownSectionsKeepHeadings() {
        let sections = DocumentParser.markdownSections("# Policy\nIntro text.\n## Escalation\nEscalate within 4 hours.")
        #expect(sections.map(\.heading) == ["Policy", "Escalation"])
        #expect(sections[1].text == "Escalate within 4 hours.")
    }

    @Test func htmlIsStripped() {
        let text = DocumentParser.htmlToText("<html><script>var x=1</script><h1>Title</h1><p>Rate &amp; volume</p></html>")
        #expect(!text.contains("var x"))
        #expect(text.contains("# Title"))
        #expect(text.contains("Rate & volume"))
    }

    @Test func tablesRepeatHeaderPerChunk() {
        let rows = [["Channel", "Failures"]] + (0..<200).map { ["Android \($0)", "\($0)"] }
        let sections = DocumentParser.tableSections(rows: rows, sheet: "October", maxCharacters: 300)
        #expect(sections.count > 1)
        #expect(sections.allSatisfy { $0.text.hasPrefix("Channel | Failures") && $0.heading == "October" && $0.kind == .table })
    }

    @Test func excelColumnIndex() {
        #expect(XLSXParser.columnIndex("A1") == 0)
        #expect(XLSXParser.columnIndex("Z9") == 25)
        #expect(XLSXParser.columnIndex("AB12") == 27)
    }

    @Test func chunkerKeepsProvenanceAndOverlaps() {
        let long = (1...60).map { "Sentence \($0) describes the incident escalation process in detail." }.joined(separator: " ")
        let chunks = TextChunker.chunks([ParsedSection(text: long, page: 7, heading: "Escalation")], targetCharacters: 400, overlap: 80)
        #expect(chunks.count > 3)
        #expect(chunks.allSatisfy { $0.page == 7 && $0.heading == "Escalation" && $0.text.count <= 520 })
    }

    @Test func invalidCitationNumbersAreRemoved() {
        let (text, used) = KnowledgeService.validateCitations("Escalate within 4 hours [1]. Owner is Card Processing [3][7].", sourceCount: 3)
        #expect(used == [1, 3])
        #expect(!text.contains("[7]"))
    }
}

// MARK: - Integration: SQLite vectors + Ollama embeddings + generated Office/PDF files

@Suite("RAG integration", .enabled(if: integrationEnabled), .serialized)
struct RAGIntegrationTests {
    static func fixtures() throws -> URL {
        let dir = try makeTemporaryDirectory()
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/make_fixtures.py")
        let p = Process()
        p.executableURL = try AppPaths.standard().root.appendingPathComponent("python/venv/bin/python")
        p.arguments = ["-I", script.path, dir.path]
        try p.run()
        p.waitUntilExit()
        #expect(p.terminationStatus == 0)
        return dir
    }

    @Test func parsesEveryFormat() throws {
        let dir = try Self.fixtures()
        defer { try? FileManager.default.removeItem(at: dir) }
        let docx = try DocumentParser.parse(dir.appendingPathComponent("incident_policy.docx"))
        #expect(docx.sections.contains { $0.heading == "Escalation" && $0.text.contains("2 percent") })
        #expect(docx.sections.contains { $0.kind == .table && $0.text.contains("E1043 card authorisation timeout | Card Processing") })
        let xlsx = try DocumentParser.parse(dir.appendingPathComponent("transactions_october.xlsx"))
        #expect(xlsx.sections.first?.text.contains("Android | Card payment | 120000 | 4320") == true)
        let pptx = try DocumentParser.parse(dir.appendingPathComponent("release_plan.pptx"))
        #expect(pptx.sections.map(\.page) == [1, 2])
        #expect(pptx.sections[1].heading == "Risks")
        let pdf = try DocumentParser.parse(dir.appendingPathComponent("sla_report.pdf"))
        #expect(pdf.pageCount == 2 && pdf.sections.last?.page == 2 && !pdf.usedOCR)
        let scanned = try DocumentParser.parse(dir.appendingPathComponent("scanned_memo.pdf"))
        print("OCR text=\(scanned.sections.first?.text ?? "")")
        #expect(scanned.usedOCR)
        #expect(scanned.sections.first?.text.lowercased().contains("gateway expires") == true)
    }

    @Test func ingestsSearchesAndAnswersWithCitations() async throws {
        let dir = KnowledgeService.canonical(try Self.fixtures())
        let storage = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir); try? FileManager.default.removeItem(at: storage) }
        let db = try await makeMigratedDatabase()
        let service = KnowledgeService(database: db, vectors: VectorStore(database: db), ollama: OllamaClient())

        var kb = try await service.createKnowledgeBase(name: "Mobile Banking")
        let start = ContinuousClock.now
        let docs = try await service.ingest([dir], into: kb)
        print("INGEST docs=\(docs.count) time=\(start.duration(to: .now)) statuses=\(docs.map { "\($0.title):\($0.status.rawValue):\($0.chunkCount)" })")
        #expect(docs.count == 5)
        #expect(docs.allSatisfy { $0.status == .indexed })
        kb = try #require(try await service.knowledgeBases().first)
        #expect(kb.documentCount == 5 && kb.chunkCount > 5)

        // Unchanged files are skipped (same id returned).
        let again = try await service.ingestFile(dir.appendingPathComponent("incident_policy.docx"), into: kb)
        #expect(again.id == docs.first { $0.title.contains("Incident") || $0.path.hasSuffix("incident_policy.docx") }?.id)

        let hits = try await service.search("Who owns card authorisation timeout errors?", in: [kb])
        print("SEARCH top=\(hits.prefix(3).map(\.citation))")
        #expect(hits.first?.path.hasSuffix("incident_policy.docx") == true)

        let pdfHits = try await service.search("What was the availability in September?", in: [kb])
        #expect(pdfHits.prefix(2).contains { $0.path.hasSuffix("sla_report.pdf") && $0.page == 2 })

        let answer = try await service.answer("When must an increase in the transaction failure rate be escalated, and to whom?",
                                              in: [kb], model: "qwen3.5:9b", thinking: false)
        print("ANSWER \(answer.text.replacingOccurrences(of: "\n", with: " ⏎ "))\nCITES \(answer.citations.map { "[\($0.number)] \($0.passage.citation)" })")
        #expect(answer.text.contains("4 hours") || answer.text.contains("four hours"))
        #expect(!answer.citations.isEmpty)
        #expect(answer.citations.allSatisfy { $0.passage.path.hasPrefix(dir.path) })

        // Removing a document removes it from retrieval.
        let policy = try #require(try await service.documents(in: kb).first { $0.path.hasSuffix("incident_policy.docx") })
        try await service.removeDocument(policy, in: kb)
        let after = try await service.search("Who owns card authorisation timeout errors?", in: [kb])
        #expect(!after.contains { $0.path.hasSuffix("incident_policy.docx") })
    }
}

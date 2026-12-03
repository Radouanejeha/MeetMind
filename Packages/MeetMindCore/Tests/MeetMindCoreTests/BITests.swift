import Foundation
import Testing
@testable import MeetMindCore

@Suite("BI unit")
struct BIUnitTests {
    @Test func groundingFlagsInventedFigures() {
        let evidence = "The metric moved from 1.03% in 2026-09 to 2.12% in 2026-10 (+1.09 percentage points). 4,320 of 120,000."
        let generated = "Failures rose to 2.12% from 1.03%, affecting 4,320 transactions. We estimate a loss of 37,500 dollars and 15% churn. Follow these 3 steps in 2026."
        let flagged = NumericGrounding.unverified(in: generated, allowedText: evidence)
        #expect(flagged == ["37,500", "15%"])
    }

    @Test func metricSpecJSON() {
        #expect(MetricSpec.failureRate(statusColumn: "status", failureValues: ["FAILED"]).json["type"] == "failure_rate")
        #expect(MetricSpec.ratio(numerator: "f", denominator: "t").json["denominator"] == "f" ? false : true)
    }

    @Test func findingsAreFormattedFromComputedNumbers() {
        let request = InvestigationRequest(title: "T", problemStatement: "P", dataset: DatasetSpec(path: "/x.csv"), dateColumn: "d",
                                           metric: .failureRate(statusColumn: "s", failureValues: ["FAILED"]), dimensions: ["channel"])
        let comparison: JSONValue = ["current_period": "2026-10", "previous_period": "2026-09",
                                     "current": ["value": 0.0212, "numerator": 100, "denominator": 4717],
                                     "previous": ["value": 0.0103, "numerator": 50, "denominator": 4854],
                                     "absolute_change": 0.0109, "relative_change": 1.058,
                                     "significance": ["p_value": 0.00001, "significant_at_5pct": true]]
        let segments: JSONValue = ["segments": ["channel": [["segment": "Android", "share_of_change": 0.97, "previous_rate": 0.011,
                                                             "current_rate": 0.031, "p_value": 0.0, "rate_effect": 0.0105, "mix_effect": 0.0001]]]]
        let anomalies: JSONValue = ["anomalies": [["period": "2026-10-03T00:00:00"]], "method": "z"]
        let f = InvestigationRunner.findings(request, comparison: comparison, segments: segments, pareto: nil, anomalies: anomalies)
        #expect(f[0].statement.contains("1.03%") && f[0].statement.contains("2.12%") && f[0].statement.contains("p < 0.001"))
        #expect(f[1].statement.contains("“Android” explains 97%"))
        #expect(f[2].statement.contains("2026-10-03"))
    }
}

// MARK: - Integration: real Python worker + real LLM. MEETMIND_INTEGRATION=1

@Suite("BI integration", .enabled(if: integrationEnabled), .serialized)
struct BIIntegrationTests {
    static let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    static func engine() throws -> AnalyticsEngine {
        try AnalyticsEngine.make(paths: try AppPaths.standard(),
                                 workerScript: repo.appendingPathComponent("python/meetmind_worker.py"))
    }

    static func transactions(_ dir: URL) throws -> URL {
        let out = dir.appendingPathComponent("transactions.csv")
        let p = Process()
        p.executableURL = AnalyticsEngine.venvPython(paths: try AppPaths.standard())
        p.arguments = ["-I", repo.appendingPathComponent("python/tests/make_transactions.py").path, out.path]
        p.standardOutput = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        return out
    }

    @Test func endToEndFailureInvestigation() async throws {
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let csv = try Self.transactions(dir)
        let engine = try Self.engine()
        let request = InvestigationRequest(
            title: "Mobile banking transaction failures",
            problemStatement: "Our mobile banking transaction failure rate has increased significantly this month. We need to understand why.",
            dataset: DatasetSpec(path: csv.path), dateColumn: "timestamp",
            metric: .failureRate(statusColumn: "status", failureValues: ["FAILED"]),
            dimensions: ["channel", "transaction_type"], errorCodeColumn: "error_code")
        let start = ContinuousClock.now
        let result = try await InvestigationRunner(engine: engine, chartsDirectory: dir.appendingPathComponent("charts")).run(request)
        print("BI computed in \(start.duration(to: .now))")
        for f in result.findings { print("FINDING \(f.statement)") }

        #expect(result.comparison["current_period"] == "2026-10")
        #expect(result.comparison["significance"]["significant_at_5pct"] == true)
        #expect(result.segments["segments"]["channel"][0]["segment"] == "Android")
        #expect(result.segments["segments"]["transaction_type"][0]["segment"] == "Card payment")
        #expect(result.pareto?["rows"][0]["category"] == "E1043")
        #expect(result.anomalies["anomalies"][0]["period"].stringValue?.hasPrefix("2026-10-03") == true)
        #expect(result.charts.count == 5)
        for chart in result.charts {
            #expect(FileManager.default.fileExists(atPath: chart.html))
            #expect(chart.png.map { FileManager.default.fileExists(atPath: $0) } == true)
        }
        #expect(result.provenance["dataset"]["sha256"].stringValue?.count == 64)

        let narrative = try await RecommendationEngine(client: OllamaClient(), model: "qwen3.5:9b", thinking: false)
            .analyze(result, knowledge: "[1] (incident_policy.docx — Error code ownership) E1043 card authorisation timeout | Card Processing")
        print("SUMMARY \(narrative.executiveSummary)")
        print("HYPOTHESES \(narrative.hypotheses.map(\.statement))")
        print("TOP RECOMMENDATIONS \(narrative.rankedRecommendations.prefix(3).map { "\($0.title) (score \(Int($0.score)))" })")
        print("UNVERIFIED FIGURES \(narrative.unverifiedFigures)")
        #expect(!narrative.executiveSummary.isEmpty)
        #expect(!narrative.hypotheses.isEmpty)
        #expect(!narrative.recommendations.isEmpty)
        await engine.stop()
    }

    @Test func databaseAccessIsReadOnly() async throws {
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("core.db")
        let db = try Database(url: dbURL)
        try await db.executeScript("CREATE TABLE tx (id INTEGER, status TEXT); INSERT INTO tx VALUES (1,'FAILED'),(2,'SUCCESS');")
        let engine = try Self.engine()
        let conn: JSONValue = ["type": "sqlite", "path": .string(dbURL.path), "name": "core banking (test)"]
        let ok = try await engine.call("sql_query", ["connection": conn, "sql": "SELECT status, COUNT(*) AS n FROM tx GROUP BY status"])
        #expect(ok["row_count"] == 2)
        #expect(ok["provenance"]["query"].stringValue?.hasPrefix("SELECT") == true)
        for bad in ["DELETE FROM tx", "SELECT 1; DROP TABLE tx", "UPDATE tx SET status='X'", "WITH x AS (SELECT 1) INSERT INTO tx SELECT 1,'a'",
                    "SELECT * FROM tx; PRAGMA writable_schema=1"] {
            await #expect(throws: AnalyticsError.self) { try await engine.call("sql_query", ["connection": conn, "sql": .string(bad)]) }
        }
        let schema = try await engine.call("sql_schema", ["connection": conn])
        #expect(schema["tables"]["tx"].arrayValue.count == 2)
        #expect(try await db.query("SELECT COUNT(*) AS c FROM tx").first?.int("c") == 2) // untouched
        await engine.stop()
    }
}

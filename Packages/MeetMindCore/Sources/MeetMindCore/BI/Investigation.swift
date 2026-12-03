import Foundation

public enum MetricSpec: Sendable, Equatable, Codable {
    /// Row-level log: share of rows whose status is one of `failureValues`.
    case failureRate(statusColumn: String, failureValues: [String])
    /// Aggregated data: sum(numerator) / sum(denominator).
    case ratio(numerator: String, denominator: String)

    public var json: JSONValue {
        switch self {
        case .failureRate(let col, let values): ["type": "failure_rate", "status_column": .string(col), "failure_values": JSONValue(values)]
        case .ratio(let n, let d): ["type": "ratio", "numerator": .string(n), "denominator": .string(d)]
        }
    }
}

public struct DatasetSpec: Sendable, Equatable, Codable {
    public var path: String?
    public var sheet: String?
    /// Key of a dataset already loaded in the worker (e.g. a database query result).
    public var datasetKey: String?
    public var sourceName: String

    public init(path: String, sheet: String? = nil) {
        self.path = path
        self.sheet = sheet
        self.sourceName = URL(fileURLWithPath: path).lastPathComponent
    }

    public init(datasetKey: String, sourceName: String) {
        self.datasetKey = datasetKey
        self.sourceName = sourceName
    }

    public func json(filters: [JSONValue] = []) -> JSONValue {
        var o: [String: JSONValue] = [:]
        if let datasetKey { o["dataset_key"] = .string(datasetKey) }
        if let path { o["path"] = .string(path) }
        if let sheet { o["sheet"] = .string(sheet) }
        if !filters.isEmpty { o["filters"] = .array(filters) }
        return .object(o)
    }
}

public struct InvestigationRequest: Sendable, Equatable, Codable {
    public var title: String
    public var problemStatement: String
    public var dataset: DatasetSpec
    public var dateColumn: String
    public var metric: MetricSpec
    public var dimensions: [String]
    public var errorCodeColumn: String?
    /// Pandas period alias: "M" month, "W" week.
    public var period: String = "M"

    public init(title: String, problemStatement: String, dataset: DatasetSpec, dateColumn: String, metric: MetricSpec,
                dimensions: [String], errorCodeColumn: String? = nil) {
        self.title = title
        self.problemStatement = problemStatement
        self.dataset = dataset
        self.dateColumn = dateColumn
        self.metric = metric
        self.dimensions = dimensions
        self.errorCodeColumn = errorCodeColumn
    }
}

/// A finding computed deterministically from data (never produced by the LLM).
public struct Finding: Sendable, Hashable, Codable, Identifiable {
    public var id: String { statement }
    public let statement: String
    public let evidence: String
}

public struct ChartArtifact: Sendable, Hashable, Codable, Identifiable {
    public var id: String { html }
    public let title: String
    public let html: String
    public let png: String?
    public let svg: String?
    public let csv: String?
}

public struct InvestigationResult: Sendable, Codable {
    public let request: InvestigationRequest
    public let comparison: JSONValue
    public let segments: JSONValue
    public let pareto: JSONValue?
    public let anomalies: JSONValue
    public let monthly: JSONValue
    public let findings: [Finding]
    public let charts: [ChartArtifact]
    public let provenance: JSONValue
    public let computedAt: Date

    /// All numeric results as text, for grounding checks and for prompting the LLM.
    public var evidenceText: String {
        findings.map { "- \($0.statement) [\($0.evidence)]" }.joined(separator: "\n")
    }
}

public enum Format {
    public static func pct(_ v: Double?, digits: Int = 2) -> String {
        guard let v else { return "n/a" }
        return String(format: "%.\(digits)f%%", v * 100)
    }

    public static func pp(_ v: Double?) -> String {
        guard let v else { return "n/a" }
        return String(format: "%+.2f percentage points", v * 100)
    }

    public static func number(_ v: Double?) -> String {
        guard let v else { return "n/a" }
        return v.rounded() == v ? Int(v).formatted() : v.formatted(.number.precision(.fractionLength(2)))
    }

    public static func pValue(_ p: Double?) -> String {
        guard let p else { return "n/a" }
        return p < 0.001 ? "p < 0.001" : String(format: "p = %.3f", p)
    }
}

/// Runs the deterministic part of a problem investigation: period comparison with significance,
/// change decomposition by segment, Pareto of error codes, anomaly detection and charts.
public struct InvestigationRunner: Sendable {
    let engine: AnalyticsEngine
    let chartsDirectory: URL

    public init(engine: AnalyticsEngine, chartsDirectory: URL) {
        self.engine = engine
        self.chartsDirectory = chartsDirectory
    }

    public func run(_ r: InvestigationRequest) async throws -> InvestigationResult {
        let metric = r.metric.json
        let ds = r.dataset.json()
        let profile = try await engine.call("profile", ["dataset": ds])
        let comparison = try await engine.call("compare_periods", ["dataset": ds, "metric": metric,
                                                                   "date_column": .string(r.dateColumn), "period": .string(r.period)])
        let monthly = try await engine.call("metric_by", ["dataset": ds, "metric": metric, "date_column": .string(r.dateColumn),
                                                          "period": .string(r.period)])
        let segments = r.dimensions.isEmpty ? JSONValue.null : try await engine.call(
            "segment_change", ["dataset": ds, "metric": metric, "date_column": .string(r.dateColumn),
                               "period": .string(r.period), "dimensions": JSONValue(r.dimensions)])
        let anomalies = try await engine.call("anomalies", ["dataset": ds, "metric": metric, "date_column": .string(r.dateColumn),
                                                            "frequency": "D", "method": "zscore", "threshold": 3.0, "window": 14])
        let currentPeriod = comparison["current_period"].stringValue ?? ""
        var pareto: JSONValue?
        if let codeColumn = r.errorCodeColumn, case .failureRate(let statusCol, let failValues) = r.metric,
           let start = periodStart(currentPeriod), let end = periodEnd(currentPeriod) {
            let filters: [JSONValue] = [
                ["column": .string(statusCol), "op": "in", "value": JSONValue(failValues)],
                ["column": .string(r.dateColumn), "op": ">=", "value": .string(start)],
                ["column": .string(r.dateColumn), "op": "<", "value": .string(end)],
            ]
            pareto = try await engine.call("pareto", ["dataset": r.dataset.json(filters: filters), "category_column": .string(codeColumn)])
        }

        let findings = Self.findings(r, comparison: comparison, segments: segments, pareto: pareto, anomalies: anomalies)
        let charts = try await makeCharts(r, comparison: comparison, monthly: monthly, segments: segments, pareto: pareto, anomalies: anomalies)
        return InvestigationResult(request: r, comparison: comparison, segments: segments, pareto: pareto, anomalies: anomalies,
                                   monthly: monthly, findings: findings, charts: charts,
                                   provenance: ["dataset": profile["provenance"], "rows": profile["rows"]], computedAt: Date())
    }

    private func periodStart(_ p: String) -> String? { p.count == 7 ? "\(p)-01" : nil }

    private func periodEnd(_ p: String) -> String? {
        guard p.count == 7, let y = Int(p.prefix(4)), let m = Int(p.suffix(2)) else { return nil }
        return m == 12 ? "\(y + 1)-01-01" : String(format: "%04d-%02d-01", y, m + 1)
    }

    // MARK: Deterministic findings

    static func findings(_ r: InvestigationRequest, comparison c: JSONValue, segments: JSONValue, pareto: JSONValue?, anomalies: JSONValue) -> [Finding] {
        var out: [Finding] = []
        let cur = c["current"]["value"].doubleValue, prev = c["previous"]["value"].doubleValue
        let curP = c["current_period"].stringValue ?? "", prevP = c["previous_period"].stringValue ?? ""
        let sig = c["significance"]
        var s = "The metric moved from \(Format.pct(prev)) in \(prevP) to \(Format.pct(cur)) in \(curP) (\(Format.pp(c["absolute_change"].doubleValue))"
        if let rel = c["relative_change"].doubleValue { s += String(format: ", %+.1f%% relative", rel * 100) }
        s += ")."
        if !sig.isNull {
            s += sig["significant_at_5pct"].boolValue == true
                ? " The change is statistically significant (\(Format.pValue(sig["p_value"].doubleValue)))."
                : " The change is not statistically significant (\(Format.pValue(sig["p_value"].doubleValue)))."
        }
        out.append(Finding(statement: s, evidence: "compare_periods: \(Format.number(c["current"]["numerator"].doubleValue)) of \(Format.number(c["current"]["denominator"].doubleValue)) in \(curP); \(Format.number(c["previous"]["numerator"].doubleValue)) of \(Format.number(c["previous"]["denominator"].doubleValue)) in \(prevP); two-proportion z-test"))

        for (dimension, rows) in segments.objectValue["segments"]?.objectValue.sorted(by: { $0.key < $1.key }) ?? [] {
            guard let top = rows.arrayValue.first else { continue }
            let seg = top["segment"].stringValue ?? "?"
            let share = top["share_of_change"].doubleValue
            out.append(Finding(
                statement: "By \(dimension): “\(seg)” explains \(share.map { String(format: "%.0f%%", $0 * 100) } ?? "n/a") of the change; its rate went from \(Format.pct(top["previous_rate"].doubleValue)) to \(Format.pct(top["current_rate"].doubleValue)) (\(Format.pValue(top["p_value"].doubleValue))).",
                evidence: "segment_change(\(dimension)): rate effect \(Format.pp(top["rate_effect"].doubleValue)), mix effect \(Format.pp(top["mix_effect"].doubleValue))"))
        }
        if let pareto, let first = pareto["rows"].arrayValue.first {
            let vital = pareto["vital_few"].arrayValue.compactMap(\.stringValue)
            out.append(Finding(
                statement: "In \(curP), error code \(first["category"].stringValue ?? "?") accounts for \(String(format: "%.0f%%", (first["share"].doubleValue ?? 0) * 100)) of failures (\(Format.number(first["value"].doubleValue)) of \(Format.number(pareto["total"].doubleValue))). Codes reaching 80% of failures: \(vital.joined(separator: ", ")).",
                evidence: "pareto(\(r.errorCodeColumn ?? "error code"))"))
        }
        let anomalyDates = anomalies["anomalies"].arrayValue.compactMap { $0["period"].stringValue.map { String($0.prefix(10)) } }
        if let first = anomalyDates.first {
            out.append(Finding(statement: "Daily anomaly detection flags \(anomalyDates.count) day(s), first on \(first): \(anomalyDates.prefix(5).joined(separator: ", ")).",
                               evidence: anomalies["method"].stringValue ?? "anomalies"))
        } else {
            out.append(Finding(statement: "No daily anomalies were detected.", evidence: anomalies["method"].stringValue ?? "anomalies"))
        }
        return out
    }

    // MARK: Charts

    private func makeCharts(_ r: InvestigationRequest, comparison: JSONValue, monthly: JSONValue, segments: JSONValue,
                            pareto: JSONValue?, anomalies: JSONValue) async throws -> [ChartArtifact] {
        let dir = chartsDirectory.appendingPathComponent(UUID().uuidString.prefix(8).lowercased(), isDirectory: true)
        let source = r.dataset.sourceName
        let periodLabel = "\(comparison["previous_period"].stringValue ?? "") – \(comparison["current_period"].stringValue ?? "")"
        var charts: [ChartArtifact] = []

        func chart(_ spec: JSONValue, title: String) async throws {
            let res = try await engine.call("chart", ["output_dir": .string(dir.path), "spec": spec])
            let f = res["files"]
            charts.append(ChartArtifact(title: title, html: f["html"].stringValue ?? "", png: f["png"].stringValue,
                                        svg: f["svg"].stringValue, csv: f["csv"].stringValue))
        }

        let monthlyRows = monthly["rows"].arrayValue.map { row -> JSONValue in ["period": row["period"], "rate": row["value"]] }
        try await chart(["type": "line", "data": .array(monthlyRows), "x": "period", "y": "rate", "y_format": "percent",
                         "title": .string("\(r.title): rate by period"), "period": .string("All periods in dataset"),
                         "units": "% of transactions", "x_label": "Period", "y_label": "Failure rate", "source": .string(source),
                         "methodology": "Failures ÷ transactions per period", "file_name": "01_trend"],
                        title: "Rate by period")

        let series = anomalies["series"].arrayValue.map { s -> JSONValue in ["day": .string(String((s["period"].stringValue ?? "").prefix(10))), "rate": s["value"]] }
        let highlights = anomalies["anomalies"].arrayValue.map { a -> JSONValue in
            ["x": .string(String((a["period"].stringValue ?? "").prefix(10))), "y": a["value"], "label": "Anomaly (|z| > 3)"]
        }
        try await chart(["type": "line", "data": .array(series), "x": "day", "y": "rate", "y_format": "percent",
                         "title": "Daily rate with detected anomalies", "period": "Daily", "units": "% of transactions",
                         "x_label": "Day", "y_label": "Failure rate", "source": .string(source), "highlight": .array(highlights),
                         "methodology": .string(anomalies["method"].stringValue ?? ""), "file_name": "02_anomalies"],
                        title: "Daily anomalies")

        for (index, (dimension, rows)) in (segments.objectValue["segments"]?.objectValue.sorted(by: { $0.key < $1.key }) ?? []).enumerated() {
            let data = rows.arrayValue.flatMap { row -> [JSONValue] in [
                ["segment": row["segment"], "period": .string(comparison["previous_period"].stringValue ?? "previous"), "rate": row["previous_rate"]],
                ["segment": row["segment"], "period": .string(comparison["current_period"].stringValue ?? "current"), "rate": row["current_rate"]],
            ] }
            try await chart(["type": "bar", "data": .array(data), "x": "segment", "y": "rate", "color": "period", "y_format": "percent",
                             "title": .string("Rate by \(dimension)"), "period": .string(periodLabel), "units": "% of transactions",
                             "x_label": .string(dimension), "y_label": "Failure rate", "source": .string(source),
                             "methodology": "Per-segment failures ÷ transactions", "file_name": .string("03_segment_\(index)")],
                            title: "Rate by \(dimension)")
        }

        if let pareto {
            let rows = pareto["rows"].arrayValue.prefix(10).map { row -> JSONValue in ["code": row["category"], "failures": row["value"]] }
            try await chart(["type": "bar", "data": .array(Array(rows)), "x": "code", "y": "failures",
                             "title": "Failures by error code (Pareto)", "period": .string(comparison["current_period"].stringValue ?? ""),
                             "units": "failed transactions", "x_label": "Error code", "y_label": "Failures", "source": .string(source),
                             "methodology": "Count of failed transactions per error code, sorted descending", "file_name": "04_pareto"],
                            title: "Error code Pareto")
        }
        return charts
    }
}

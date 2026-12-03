import Foundation
import PDFKit
import Vision

public struct ParsedSection: Sendable, Equatable {
    public enum Kind: String, Sendable { case text, table }
    public var text: String
    public var page: Int?
    public var heading: String?
    public var kind: Kind = .text
}

public struct ParsedDocument: Sendable {
    public var title: String
    public var sections: [ParsedSection]
    public var pageCount: Int?
    public var usedOCR = false
}

public enum DocumentParseError: Error, LocalizedError {
    case unsupported(String)
    case unreadable(String)

    public var errorDescription: String? {
        switch self {
        case .unsupported(let ext): "Unsupported file type: .\(ext)"
        case .unreadable(let m): "Could not read the document: \(m)"
        }
    }
}

/// Local document text extraction. PDFs use PDFKit with Vision OCR for scanned pages;
/// Office files are read from their Open XML parts; nothing leaves the Mac.
public enum DocumentParser {
    public static let supportedExtensions: Set<String> = ["pdf", "docx", "xlsx", "pptx", "csv", "txt", "md", "markdown",
                                                          "html", "htm", "json", "xml"]

    public static func parse(_ url: URL) throws -> ParsedDocument {
        let ext = url.pathExtension.lowercased()
        let title = url.deletingPathExtension().lastPathComponent
        switch ext {
        case "pdf": return try parsePDF(url, title: title)
        case "docx": return try parseDOCX(url, title: title)
        case "xlsx": return try parseXLSX(url, title: title)
        case "pptx": return try parsePPTX(url, title: title)
        case "csv": return ParsedDocument(title: title, sections: tableSections(rows: parseCSV(try readText(url)), sheet: nil), pageCount: nil)
        case "txt", "md", "markdown", "json", "xml":
            return ParsedDocument(title: title, sections: markdownSections(try readText(url)), pageCount: nil)
        case "html", "htm":
            return ParsedDocument(title: title, sections: markdownSections(htmlToText(try readText(url))), pageCount: nil)
        default:
            throw DocumentParseError.unsupported(ext)
        }
    }

    static func readText(_ url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        if let s = String(data: data, encoding: .utf8) { return s }
        if let s = String(data: data, encoding: .isoLatin1) { return s }
        throw DocumentParseError.unreadable("unknown text encoding")
    }

    // MARK: PDF

    static func parsePDF(_ url: URL, title: String) throws -> ParsedDocument {
        guard let pdf = PDFDocument(url: url) else { throw DocumentParseError.unreadable("invalid PDF") }
        var sections: [ParsedSection] = []
        var usedOCR = false
        for index in 0..<pdf.pageCount {
            guard let page = pdf.page(at: index) else { continue }
            var text = (page.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if text.count < 20, let ocr = ocrPage(page), !ocr.isEmpty { // scanned page
                text = ocr
                usedOCR = true
            }
            if !text.isEmpty { sections.append(ParsedSection(text: text, page: index + 1)) }
        }
        let embedded = (pdf.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String)?.trimmingCharacters(in: .whitespaces)
        let docTitle = embedded.flatMap { $0.isEmpty || $0.lowercased() == "untitled" ? nil : $0 } ?? title
        return ParsedDocument(title: docTitle, sections: sections, pageCount: pdf.pageCount, usedOCR: usedOCR)
    }

    static func ocrPage(_ page: PDFPage) -> String? {
        let bounds = page.bounds(for: .mediaBox)
        let scale = 2000 / max(bounds.width, bounds.height, 1)
        let image = page.thumbnail(of: CGSize(width: bounds.width * scale, height: bounds.height * scale), for: .mediaBox)
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        return ocr(cg)
    }

    /// On-device text recognition (Apple Vision).
    public static func ocr(_ image: CGImage) -> String? {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true
        let handler = VNImageRequestHandler(cgImage: image)
        guard (try? handler.perform([request])) != nil else { return nil }
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }

    // MARK: Office Open XML

    static func parseDOCX(_ url: URL, title: String) throws -> ParsedDocument {
        let xml = try ZipReader.read(url, entry: "word/document.xml")
        let items = DOCXParser.parse(xml)
        var sections: [ParsedSection] = []
        var heading: String?
        var buffer: [String] = []
        func flush() {
            let text = buffer.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { sections.append(ParsedSection(text: text, heading: heading)) }
            buffer = []
        }
        for item in items {
            switch item {
            case .heading(let h): flush(); heading = h
            case .paragraph(let p): buffer.append(p)
            case .table(let rows): flush(); sections.append(contentsOf: tableSections(rows: rows, sheet: nil, heading: heading))
            }
        }
        flush()
        return ParsedDocument(title: title, sections: sections, pageCount: nil)
    }

    static func parsePPTX(_ url: URL, title: String) throws -> ParsedDocument {
        let entries = try ZipReader.list(url)
            .filter { $0.hasPrefix("ppt/slides/slide") && $0.hasSuffix(".xml") }
            .sorted { slideNumber($0) < slideNumber($1) }
        var sections: [ParsedSection] = []
        for entry in entries {
            let texts = XMLTextCollector.collect(try ZipReader.read(url, entry: entry), elements: ["a:t"], paragraphElement: "a:p")
            guard !texts.isEmpty else { continue }
            sections.append(ParsedSection(text: texts.joined(separator: "\n"), page: slideNumber(entry), heading: texts.first))
        }
        return ParsedDocument(title: title, sections: sections, pageCount: entries.count)
    }

    private static func slideNumber(_ path: String) -> Int {
        Int(path.replacingOccurrences(of: "ppt/slides/slide", with: "").replacingOccurrences(of: ".xml", with: "")) ?? 0
    }

    static func parseXLSX(_ url: URL, title: String) throws -> ParsedDocument {
        let shared = (try? ZipReader.read(url, entry: "xl/sharedStrings.xml")).map(XLSXParser.sharedStrings) ?? []
        let workbook = try ZipReader.read(url, entry: "xl/workbook.xml")
        let rels = (try? ZipReader.read(url, entry: "xl/_rels/workbook.xml.rels")).map(XLSXParser.relationships) ?? [:]
        var sections: [ParsedSection] = []
        for (index, sheet) in XLSXParser.sheets(workbook).enumerated() {
            let target = rels[sheet.relationshipID].map { $0.hasPrefix("/") ? String($0.dropFirst()) : "xl/" + $0 }
                ?? "xl/worksheets/sheet\(index + 1).xml"
            guard let data = try? ZipReader.read(url, entry: target) else { continue }
            let rows = XLSXParser.rows(data, sharedStrings: shared)
            sections.append(contentsOf: tableSections(rows: rows, sheet: sheet.name))
        }
        return ParsedDocument(title: title, sections: sections, pageCount: nil)
    }

    // MARK: Tables & text

    /// Groups table rows into chunk-sized sections, repeating the header row in each.
    static func tableSections(rows: [[String]], sheet: String?, heading: String? = nil, maxCharacters: Int = 1_500) -> [ParsedSection] {
        let cleaned = rows.filter { $0.contains { !$0.isEmpty } }
        guard let header = cleaned.first else { return [] }
        let headerLine = header.joined(separator: " | ")
        var sections: [ParsedSection] = []
        var lines = [headerLine]
        for row in cleaned.dropFirst() {
            let line = row.joined(separator: " | ")
            if lines.joined(separator: "\n").count + line.count > maxCharacters, lines.count > 1 {
                sections.append(ParsedSection(text: lines.joined(separator: "\n"), heading: sheet ?? heading, kind: .table))
                lines = [headerLine]
            }
            lines.append(line)
        }
        sections.append(ParsedSection(text: lines.joined(separator: "\n"), heading: sheet ?? heading, kind: .table))
        return sections
    }

    static func markdownSections(_ text: String) -> [ParsedSection] {
        var sections: [ParsedSection] = []
        var heading: String?
        var buffer: [String] = []
        func flush() {
            let t = buffer.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { sections.append(ParsedSection(text: t, heading: heading)) }
            buffer = []
        }
        for line in text.components(separatedBy: .newlines) {
            if line.range(of: #"^#{1,6}\s+\S"#, options: .regularExpression) != nil {
                flush()
                heading = line.replacingOccurrences(of: #"^#{1,6}\s+"#, with: "", options: .regularExpression)
            } else {
                buffer.append(line)
            }
        }
        flush()
        return sections
    }

    public static func parseCSV(_ text: String) -> [[String]] {
        var rows: [[String]] = []
        var row: [String] = []
        var field = ""
        var inQuotes = false
        var iterator = text.makeIterator()
        var pending: Character?
        while let c = pending ?? iterator.next() {
            pending = nil
            if inQuotes {
                if c == "\"" {
                    if let next = iterator.next() {
                        if next == "\"" { field.append("\"") } else { inQuotes = false; pending = next }
                    } else { inQuotes = false }
                } else { field.append(c) }
            } else {
                switch c {
                case "\"": inQuotes = true
                case ",": row.append(field); field = ""
                case "\n", "\r\n", "\r":
                    row.append(field); field = ""
                    rows.append(row); row = []
                default: field.append(c)
                }
            }
        }
        if !field.isEmpty || !row.isEmpty { row.append(field); rows.append(row) }
        return rows.map { $0.map { $0.trimmingCharacters(in: .whitespaces) } }
    }

    static func htmlToText(_ html: String) -> String {
        var s = html.replacingOccurrences(of: #"(?is)<(script|style|noscript)[^>]*>.*?</\1>"#, with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: #"(?i)<h([1-6])[^>]*>"#, with: "\n# ", options: .regularExpression)
        s = s.replacingOccurrences(of: #"(?i)</(p|div|li|tr|h[1-6]|br)\s*>|<br\s*/?>"#, with: "\n", options: .regularExpression)
        s = s.replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
        for (entity, value) in ["&nbsp;": " ", "&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#39;": "'", "&apos;": "'"] {
            s = s.replacingOccurrences(of: entity, with: value)
        }
        return s.replacingOccurrences(of: #"[ \t]{2,}"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\n\s*\n+"#, with: "\n\n", options: .regularExpression)
    }
}

// MARK: - Zip & XML helpers

enum ZipReader {
    static func read(_ archive: URL, entry: String) throws -> Data {
        let (status, data) = run(["-p", archive.path, entry])
        guard status == 0, !data.isEmpty else { throw DocumentParseError.unreadable("missing part \(entry)") }
        return data
    }

    static func list(_ archive: URL) throws -> [String] {
        let (status, data) = run(["-Z1", archive.path])
        guard status == 0 else { throw DocumentParseError.unreadable("not a valid Office file") }
        return String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
    }

    private static func run(_ args: [String]) -> (Int32, Data) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return (-1, Data()) }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, data)
    }
}

/// Collects text of given elements, one string per paragraph element.
final class XMLTextCollector: NSObject, XMLParserDelegate {
    private let elements: Set<String>
    private let paragraphElement: String
    private var capturing = false
    private var paragraph = ""
    private(set) var paragraphs: [String] = []

    private init(elements: Set<String>, paragraphElement: String) {
        self.elements = elements
        self.paragraphElement = paragraphElement
    }

    static func collect(_ data: Data, elements: Set<String>, paragraphElement: String) -> [String] {
        let c = XMLTextCollector(elements: elements, paragraphElement: paragraphElement)
        let parser = XMLParser(data: data)
        parser.delegate = c
        parser.parse()
        return c.paragraphs
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
        if elements.contains(name) { capturing = true }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if capturing { paragraph += string }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if elements.contains(name) { capturing = false }
        if name == paragraphElement {
            let t = paragraph.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { paragraphs.append(t) }
            paragraph = ""
        }
    }
}

final class DOCXParser: NSObject, XMLParserDelegate {
    enum Item { case heading(String), paragraph(String), table([[String]]) }

    private var items: [Item] = []
    private var paragraph = ""
    private var style: String?
    private var inText = false
    private var tableDepth = 0
    private var rows: [[String]] = []
    private var row: [String] = []
    private var cell: [String] = []

    static func parse(_ data: Data) -> [Item] {
        let p = DOCXParser()
        let parser = XMLParser(data: data)
        parser.delegate = p
        parser.parse()
        return p.items
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
        switch name {
        case "w:t": inText = true
        case "w:tab": paragraph += " "
        case "w:pStyle": style = attributes["w:val"]
        case "w:tbl": tableDepth += 1; if tableDepth == 1 { rows = [] }
        case "w:tr": row = []
        case "w:tc": cell = []
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inText { paragraph += string }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        switch name {
        case "w:t": inText = false
        case "w:p":
            let text = paragraph.trimmingCharacters(in: .whitespacesAndNewlines)
            if tableDepth > 0 {
                if !text.isEmpty { cell.append(text) }
            } else if !text.isEmpty {
                let isHeading = (style ?? "").lowercased().hasPrefix("heading") || (style ?? "").lowercased() == "title"
                items.append(isHeading ? .heading(text) : .paragraph(text))
            }
            paragraph = ""
            style = nil
        case "w:tc": row.append(cell.joined(separator: " "))
        case "w:tr": rows.append(row)
        case "w:tbl":
            tableDepth -= 1
            if tableDepth == 0 { items.append(.table(rows)) }
        default: break
        }
    }
}

final class XLSXParser: NSObject, XMLParserDelegate {
    struct Sheet { let name: String; let relationshipID: String }

    static func sharedStrings(_ data: Data) -> [String] { SharedStringParser.parse(data) }

    static func sheets(_ workbook: Data) -> [Sheet] {
        final class P: NSObject, XMLParserDelegate {
            var sheets: [Sheet] = []
            func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
                if name == "sheet" { sheets.append(Sheet(name: attributes["name"] ?? "Sheet", relationshipID: attributes["r:id"] ?? "")) }
            }
        }
        let p = P()
        let parser = XMLParser(data: workbook)
        parser.delegate = p
        parser.parse()
        return p.sheets
    }

    static func relationships(_ data: Data) -> [String: String] {
        final class P: NSObject, XMLParserDelegate {
            var map: [String: String] = [:]
            func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
                if name == "Relationship", let id = attributes["Id"], let target = attributes["Target"] { map[id] = target }
            }
        }
        let p = P()
        let parser = XMLParser(data: data)
        parser.delegate = p
        parser.parse()
        return p.map
    }

    // Worksheet parsing
    private let shared: [String]
    private var rows: [[String]] = []
    private var row: [Int: String] = [:]
    private var cellRef = ""
    private var cellType = ""
    private var value = ""
    private var capturing = false

    private init(shared: [String]) { self.shared = shared }

    static func rows(_ data: Data, sharedStrings: [String]) -> [[String]] {
        let p = XLSXParser(shared: sharedStrings)
        let parser = XMLParser(data: data)
        parser.delegate = p
        parser.parse()
        return p.rows
    }

    static func columnIndex(_ ref: String) -> Int {
        var n = 0
        for ch in ref.uppercased() {
            guard let a = ch.asciiValue, a >= 65, a <= 90 else { break }
            n = n * 26 + Int(a - 64)
        }
        return max(0, n - 1)
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
        switch name {
        case "row": row = [:]
        case "c": cellRef = attributes["r"] ?? ""; cellType = attributes["t"] ?? ""; value = ""
        case "v", "t": capturing = true
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if capturing { value += string }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        switch name {
        case "v", "t": capturing = false
        case "c":
            var text = value
            if cellType == "s", let i = Int(value), i < shared.count { text = shared[i] }
            if cellType == "b" { text = value == "1" ? "TRUE" : "FALSE" }
            row[Self.columnIndex(cellRef)] = text
        case "row":
            if let maxCol = row.keys.max() { rows.append((0...maxCol).map { row[$0] ?? "" }) }
        default: break
        }
    }
}

/// sharedStrings.xml: one string per <si>, concatenating rich-text runs.
final class SharedStringParser: NSObject, XMLParserDelegate {
    private var strings: [String] = []
    private var current = ""
    private var inT = false
    private var inPhonetic = false

    static func parse(_ data: Data) -> [String] {
        let p = SharedStringParser()
        let parser = XMLParser(data: data)
        parser.delegate = p
        parser.parse()
        return p.strings
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
        if name == "si" { current = "" }
        if name == "rPh" { inPhonetic = true }
        if name == "t", !inPhonetic { inT = true }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inT { current += string }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if name == "t" { inT = false }
        if name == "rPh" { inPhonetic = false }
        if name == "si" { strings.append(current) }
    }
}

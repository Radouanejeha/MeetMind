import Foundation
import NaturalLanguage

// MARK: - Tolerant HTML parser (pure Swift, never executes anything)

/// Minimal DOM node produced by `HTMLParser`.
final class HTMLNode {
    let name: String                 // lowercased tag name; "#text" for text nodes
    var attributes: [String: String]
    var children: [HTMLNode] = []
    weak var parent: HTMLNode?
    var text: String                 // text nodes only

    init(name: String, attributes: [String: String] = [:], text: String = "") {
        self.name = name
        self.attributes = attributes
        self.text = text
    }

    var isText: Bool { name == "#text" }

    func attr(_ key: String) -> String? { attributes[key] }

    /// All descendant elements (depth-first).
    func descendants(_ body: (HTMLNode) -> Void) {
        for child in children {
            body(child)
            child.descendants(body)
        }
    }

    func first(where predicate: (HTMLNode) -> Bool) -> HTMLNode? {
        for child in children {
            if predicate(child) { return child }
            if let found = child.first(where: predicate) { return found }
        }
        return nil
    }

    func all(_ name: String) -> [HTMLNode] {
        var out: [HTMLNode] = []
        descendants { if $0.name == name { out.append($0) } }
        return out
    }

    /// Visible text with collapsed whitespace.
    var textContent: String {
        var parts: [String] = []
        collectText(&parts)
        return parts.joined(separator: " ").replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func collectText(_ parts: inout [String]) {
        if isText { parts.append(text); return }
        if HTMLParser.hiddenElements.contains(name) { return }
        for child in children { child.collectText(&parts) }
    }
}

enum HTMLParser {
    static let voidElements: Set<String> = ["area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta",
                                            "source", "track", "wbr", "param", "keygen"]
    static let rawTextElements: Set<String> = ["script", "style", "textarea", "title", "noscript", "template", "xmp", "iframe"]
    static let hiddenElements: Set<String> = ["script", "style", "noscript", "template", "head", "svg", "math", "iframe", "object"]
    /// Elements that implicitly close an open <p>.
    static let closesParagraph: Set<String> = ["p", "div", "ul", "ol", "dl", "table", "h1", "h2", "h3", "h4", "h5", "h6", "pre",
                                               "blockquote", "section", "article", "aside", "header", "footer", "nav", "main",
                                               "figure", "form", "hr", "address", "fieldset", "details"]

    static func parse(_ html: String) -> HTMLNode {
        let root = HTMLNode(name: "#document")
        var stack: [HTMLNode] = [root]
        let chars = Array(html.unicodeScalars)
        var i = 0
        var textBuffer = ""

        func flushText() {
            guard !textBuffer.isEmpty else { return }
            let node = HTMLNode(name: "#text", text: decodeEntities(textBuffer))
            node.parent = stack.last
            stack.last?.children.append(node)
            textBuffer = ""
        }
        func open(_ node: HTMLNode) {
            node.parent = stack.last
            stack.last?.children.append(node)
            if !voidElements.contains(node.name) { stack.append(node) }
        }
        func close(_ name: String) {
            guard let index = stack.lastIndex(where: { $0.name == name }), index > 0 else { return }
            stack.removeSubrange(index...)
        }
        func isOpen(_ name: String, within boundaries: Set<String> = []) -> Bool {
            for node in stack.reversed() {
                if node.name == name { return true }
                if boundaries.contains(node.name) { return false }
            }
            return false
        }
        func matches(_ s: String, at index: Int) -> Bool {
            let scalars = Array(s.unicodeScalars)
            guard index + scalars.count <= chars.count else { return false }
            for (k, c) in scalars.enumerated() where Character(chars[index + k]).lowercased() != Character(c).lowercased() { return false }
            return true
        }

        while i < chars.count {
            let c = chars[i]
            guard c == "<" else { textBuffer.unicodeScalars.append(c); i += 1; continue }
            // Comments, doctype, CDATA
            if matches("<!--", at: i) {
                flushText()
                var j = i + 4
                while j < chars.count, !matches("-->", at: j) { j += 1 }
                i = min(chars.count, j + 3)
                continue
            }
            if i + 1 < chars.count, chars[i + 1] == "!" || chars[i + 1] == "?" {
                flushText()
                var j = i + 2
                while j < chars.count, chars[j] != ">" { j += 1 }
                i = j + 1
                continue
            }
            // Tag
            let isEnd = i + 1 < chars.count && chars[i + 1] == "/"
            var j = i + (isEnd ? 2 : 1)
            var name = ""
            while j < chars.count, CharacterSet.alphanumerics.contains(chars[j]) || chars[j] == "-" || chars[j] == ":" {
                name.unicodeScalars.append(chars[j]); j += 1
            }
            guard !name.isEmpty else { textBuffer.unicodeScalars.append(c); i += 1; continue }
            name = name.lowercased()
            // Attributes
            var attributes: [String: String] = [:]
            var selfClosing = false
            while j < chars.count, chars[j] != ">" {
                if chars[j] == "/" { selfClosing = true; j += 1; continue }
                if CharacterSet.whitespacesAndNewlines.contains(chars[j]) { j += 1; continue }
                var key = ""
                while j < chars.count, !CharacterSet.whitespacesAndNewlines.contains(chars[j]), chars[j] != "=", chars[j] != ">", chars[j] != "/" {
                    key.unicodeScalars.append(chars[j]); j += 1
                }
                while j < chars.count, CharacterSet.whitespacesAndNewlines.contains(chars[j]) { j += 1 }
                var value = ""
                if j < chars.count, chars[j] == "=" {
                    j += 1
                    while j < chars.count, CharacterSet.whitespacesAndNewlines.contains(chars[j]) { j += 1 }
                    if j < chars.count, chars[j] == "\"" || chars[j] == "'" {
                        let quote = chars[j]; j += 1
                        while j < chars.count, chars[j] != quote { value.unicodeScalars.append(chars[j]); j += 1 }
                        j += 1
                    } else {
                        while j < chars.count, !CharacterSet.whitespacesAndNewlines.contains(chars[j]), chars[j] != ">" {
                            value.unicodeScalars.append(chars[j]); j += 1
                        }
                    }
                }
                if !key.isEmpty { attributes[key.lowercased()] = decodeEntities(value) }
                if key.isEmpty { j += 1 }
            }
            i = j + 1
            flushText()
            if isEnd {
                if name == "p", !isOpen("p") { open(HTMLNode(name: "p")); close("p") }  // stray </p>
                close(name)
                continue
            }
            // Implicit closes
            if closesParagraph.contains(name), isOpen("p", within: ["div", "td", "th", "li", "section", "article", "main", "blockquote"]) { close("p") }
            if name == "li", isOpen("li", within: ["ul", "ol"]) { close("li") }
            if name == "dt" || name == "dd" {
                if isOpen("dt", within: ["dl"]) { close("dt") }
                if isOpen("dd", within: ["dl"]) { close("dd") }
            }
            if name == "td" || name == "th" {
                if isOpen("td", within: ["tr", "table"]) { close("td") }
                if isOpen("th", within: ["tr", "table"]) { close("th") }
            }
            if name == "tr", isOpen("tr", within: ["table"]) { close("tr") }
            if name == "option", isOpen("option", within: ["select"]) { close("option") }
            let node = HTMLNode(name: name, attributes: attributes)
            if rawTextElements.contains(name), !selfClosing {
                // Raw text: everything up to the matching end tag (never parsed or executed).
                var k = i
                while k < chars.count, !matches("</\(name)", at: k) { k += 1 }
                var raw = ""
                raw.unicodeScalars.append(contentsOf: chars[i..<min(k, chars.count)])
                if name == "title" || name == "textarea" { raw = decodeEntities(raw) }
                let textNode = HTMLNode(name: "#text", text: raw)
                textNode.parent = node
                node.children.append(textNode)
                node.parent = stack.last
                stack.last?.children.append(node)
                while k < chars.count, chars[k] != ">" { k += 1 }
                i = k + 1
                continue
            }
            open(node)
            if selfClosing, !voidElements.contains(name) { close(name) }
        }
        flushText()
        return root
    }

    static let namedEntities: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ", "mdash": "—", "ndash": "–", "hellip": "…",
        "rsquo": "’", "lsquo": "‘", "rdquo": "”", "ldquo": "“", "copy": "©", "reg": "®", "trade": "™", "euro": "€", "pound": "£",
        "yen": "¥", "cent": "¢", "deg": "°", "times": "×", "divide": "÷", "middot": "·", "bull": "•", "laquo": "«", "raquo": "»",
        "rarr": "→", "larr": "←", "le": "≤", "ge": "≥", "ne": "≠", "plusmn": "±", "sect": "§", "para": "¶", "shy": "",
        "zwnj": "", "zwj": "", "thinsp": " ", "ensp": " ", "emsp": " ", "eacute": "é", "egrave": "è", "agrave": "à", "ccedil": "ç",
    ]

    static func decodeEntities(_ s: String) -> String {
        guard s.contains("&") else { return s }
        var out = ""
        var i = s.startIndex
        while i < s.endIndex {
            if s[i] == "&", let semi = s[i...].prefix(12).firstIndex(of: ";") {
                let entity = String(s[s.index(after: i)..<semi])
                var replacement: String?
                if entity.hasPrefix("#x") || entity.hasPrefix("#X"), let code = UInt32(entity.dropFirst(2), radix: 16), let u = Unicode.Scalar(code) {
                    replacement = String(Character(u))
                } else if entity.hasPrefix("#"), let code = UInt32(entity.dropFirst()), let u = Unicode.Scalar(code) {
                    replacement = String(Character(u))
                } else {
                    replacement = namedEntities[entity]
                }
                if let replacement { out += replacement; i = s.index(after: semi); continue }
            }
            out.append(s[i])
            i = s.index(after: i)
        }
        return out
    }
}

// MARK: - Extracted content

/// A structural unit of page content (headings stay connected to their content when chunking).
public enum ContentBlock: Sendable, Equatable {
    case heading(level: Int, text: String)
    case paragraph(String)
    case list(items: [String], ordered: Bool)
    case table(caption: String?, header: [String], rows: [[String]])
    case code(String, language: String?)
    case image(alt: String, caption: String?)

    /// Markdown representation (tables keep their header/row relationships).
    public var markdown: String {
        switch self {
        case .heading(let level, let text): return String(repeating: "#", count: min(max(level, 1), 6)) + " " + text
        case .paragraph(let text): return text
        case .list(let items, let ordered): return items.enumerated().map { (ordered ? "\($0.offset + 1)." : "-") + " " + $0.element }.joined(separator: "\n")
        case .table(let caption, let header, let rows):
            func row(_ cells: [String]) -> String { "| " + cells.map { $0.replacingOccurrences(of: "|", with: "\\|") }.joined(separator: " | ") + " |" }
            let width = max(header.count, rows.map(\.count).max() ?? 0)
            func pad(_ cells: [String]) -> [String] { cells + Array(repeating: "", count: max(0, width - cells.count)) }
            var lines: [String] = []
            if let caption, !caption.isEmpty { lines.append("Table: \(caption)") }
            if !header.isEmpty {
                lines.append(row(pad(header)))
                lines.append("| " + Array(repeating: "---", count: width).joined(separator: " | ") + " |")
            }
            lines += rows.map { row(pad($0)) }
            return lines.joined(separator: "\n")
        case .code(let code, let language): return "```\(language ?? "")\n\(code)\n```"
        case .image(let alt, let caption): return "[Image: \(alt)\(caption.map { " — \($0)" } ?? "")]"
        }
    }

    var textLength: Int {
        switch self {
        case .heading(_, let t), .paragraph(let t), .code(let t, _): t.count
        case .list(let items, _): items.reduce(0) { $0 + $1.count }
        case .table(_, let h, let rows): h.reduce(0) { $0 + $1.count } + rows.reduce(0) { $0 + $1.reduce(0) { $0 + $1.count } }
        case .image(let alt, let c): alt.count + (c?.count ?? 0)
        }
    }
}

public struct ExtractedPage: Sendable {
    public var title: String
    public var metaDescription: String?
    public var canonicalURL: URL?
    public var h1: String?
    public var subheadings: [String]
    public var language: String?
    public var publishedAt: Date?
    public var modifiedAt: Date?
    /// Every link on the page (navigation included — useful for discovery), absolute.
    public var links: [URL]
    /// Main content only (navigation, headers, footers, cookie banners and ads removed).
    public var blocks: [ContentBlock]
    public var noIndex: Bool
    public var noFollow: Bool
    /// Little text but an app shell / scripts: needs browser rendering.
    public var looksLikeScriptShell: Bool

    public var mainText: String { blocks.map(\.markdown).joined(separator: "\n\n") }
}

public enum HTMLContentExtractor {
    static let boilerplateTags: Set<String> = ["nav", "footer", "aside", "form", "button", "select", "dialog", "menu", "noscript", "template", "svg", "iframe", "script", "style"]
    static let boilerplatePattern = try! NSRegularExpression(
        pattern: #"(^|[\s_-])(cookie|consent|gdpr|banner|advert|ads?|sponsor|promo|sidebar|side-bar|menu|navbar|nav|breadcrumbs?|footer|header|masthead|social|share|sharing|newsletter|subscribe|popup|modal|overlay|related|recommend|comments?|skip-link|toolbar|pagination|pager)([\s_-]|$)"#,
        options: [.caseInsensitive])
    static let contentPattern = try! NSRegularExpression(pattern: #"(^|[\s_-])(content|main|article|post|entry|docs?|documentation|markdown-body|prose|page-body|body-content)([\s_-]|$)"#,
                                                         options: [.caseInsensitive])

    public static func extract(html: String, url: URL) -> ExtractedPage {
        let document = HTMLParser.parse(html)
        let head = document.first { $0.name == "head" }
        var base = url
        if let href = document.first(where: { $0.name == "base" })?.attr("href"), let b = URL(string: href, relativeTo: url)?.absoluteURL { base = b }

        let metas = document.all("meta")
        func meta(_ keys: [String]) -> String? {
            for m in metas {
                let key = (m.attr("name") ?? m.attr("property") ?? m.attr("itemprop") ?? "").lowercased()
                if keys.contains(key), let content = m.attr("content"), !content.isEmpty { return content }
            }
            return nil
        }
        let robots = (meta(["robots"]) ?? "").lowercased()
        let title = (head?.first { $0.name == "title" } ?? document.first { $0.name == "title" })?.textContent
            ?? meta(["og:title"]) ?? url.lastPathComponent
        let canonical = document.all("link").first { ($0.attr("rel") ?? "").lowercased().split(separator: " ").contains("canonical") }
            .flatMap { $0.attr("href") }.flatMap { URL(string: $0, relativeTo: base)?.absoluteURL }

        // Links: anchors, image maps, rel=next/prev (pagination).
        var links: [URL] = []
        document.descendants { node in
            if node.name == "a" || node.name == "area", let href = node.attr("href") {
                if let u = URL(string: href.trimmingCharacters(in: .whitespacesAndNewlines), relativeTo: base)?.absoluteURL { links.append(u) }
            } else if node.name == "link", let rel = node.attr("rel")?.lowercased(), rel == "next" || rel == "prev", let href = node.attr("href"),
                      let u = URL(string: href, relativeTo: base)?.absoluteURL {
                links.append(u)
            }
        }

        let body = document.first { $0.name == "body" } ?? document
        let root = mainContentRoot(body)
        var blocks: [ContentBlock] = []
        var walker = BlockWalker(base: base)
        walker.walk(root, isRoot: true)
        walker.flush()
        blocks = walker.blocks

        let h1 = document.first { $0.name == "h1" }?.textContent
        var subheadings: [String] = []
        root.descendants { if $0.name == "h2" || $0.name == "h3" { let t = $0.textContent; if !t.isEmpty { subheadings.append(t) } } }

        let text = blocks.map(\.markdown).joined(separator: " ")
        var language = (document.first { $0.name == "html" }?.attr("lang")).map { String($0.prefix(2)).lowercased() }
        if language == nil || language?.isEmpty == true, text.count > 40 {
            let recognizer = NLLanguageRecognizer()
            recognizer.processString(String(text.prefix(2_000)))
            language = recognizer.dominantLanguage?.rawValue
        }
        let scripts = document.all("script").count
        let shellMarkers = body.first { n in ["root", "app", "__next", "__nuxt", "svelte"].contains(n.attr("id") ?? "") } != nil
            || (document.first { $0.name == "noscript" }?.textContent.lowercased().contains("javascript") ?? false)
        let looksLikeShell = text.count < 200 && scripts > 0 && (shellMarkers || text.count < 60)

        return ExtractedPage(title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                             metaDescription: meta(["description", "og:description"]),
                             canonicalURL: canonical, h1: h1, subheadings: subheadings, language: language,
                             publishedAt: parseDate(meta(["article:published_time", "datepublished", "date", "dc.date"])
                                                    ?? document.first { $0.name == "time" }?.attr("datetime")),
                             modifiedAt: parseDate(meta(["article:modified_time", "datemodified", "last-modified"])),
                             links: links, blocks: blocks, noIndex: robots.contains("noindex"), noFollow: robots.contains("nofollow"),
                             looksLikeScriptShell: looksLikeShell)
    }

    static func classAndID(_ node: HTMLNode) -> String { [node.attr("class"), node.attr("id"), node.attr("role")].compactMap { $0 }.joined(separator: " ") }

    static func isBoilerplate(_ node: HTMLNode) -> Bool {
        if boilerplateTags.contains(node.name) { return true }
        if node.name == "header" { return node.first { ["h1", "h2"].contains($0.name) } == nil }
        if (node.attr("aria-hidden") ?? "") == "true" || node.attributes["hidden"] != nil { return true }
        if let role = node.attr("role")?.lowercased(), ["navigation", "banner", "contentinfo", "complementary", "search", "dialog", "alert"].contains(role) { return true }
        let tokens = classAndID(node)
        guard !tokens.isEmpty, !["main", "article"].contains(node.name) else { return false }
        let range = NSRange(tokens.startIndex..., in: tokens)
        return boilerplatePattern.firstMatch(in: tokens, range: range) != nil && contentPattern.firstMatch(in: tokens, range: range) == nil
    }

    /// <main>/<article>/role=main/content-like containers, preferring the one with the most text.
    static func mainContentRoot(_ body: HTMLNode) -> HTMLNode {
        var candidates: [HTMLNode] = []
        body.descendants { node in
            guard !node.isText else { return }
            if node.name == "main" || node.name == "article" || node.attr("role")?.lowercased() == "main" {
                candidates.append(node)
            } else if ["div", "section"].contains(node.name) {
                let tokens = classAndID(node)
                if !tokens.isEmpty, contentPattern.firstMatch(in: tokens, range: NSRange(tokens.startIndex..., in: tokens)) != nil,
                   boilerplatePattern.firstMatch(in: tokens, range: NSRange(tokens.startIndex..., in: tokens)) == nil {
                    candidates.append(node)
                }
            }
        }
        let scored = candidates.map { ($0, $0.textContent.count) }.filter { $0.1 >= 150 }
        // Prefer semantic <main>/<article> when they hold most of the text.
        if let semantic = scored.filter({ ["main", "article"].contains($0.0.name) || $0.0.attr("role") == "main" }).max(by: { $0.1 < $1.1 }),
           let best = scored.max(by: { $0.1 < $1.1 }), Double(semantic.1) >= Double(best.1) * 0.6 {
            return semantic.0
        }
        return scored.max(by: { $0.1 < $1.1 })?.0 ?? body
    }

    static func parseDate(_ s: String?) -> Date? {
        guard let s, !s.isEmpty else { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = iso.date(from: s) { return d }
        iso.formatOptions = [.withInternetDateTime]
        if let d = iso.date(from: s) { return d }
        iso.formatOptions = [.withFullDate]
        return iso.date(from: String(s.prefix(10)))
    }

    /// Walks the main content and emits structural blocks.
    struct BlockWalker {
        let base: URL
        var blocks: [ContentBlock] = []
        private var inline = ""

        init(base: URL) { self.base = base }

        mutating func flush() {
            let text = inline.replacingOccurrences(of: #"[ \t\r\f]+"#, with: " ", options: .regularExpression)
                .replacingOccurrences(of: #" *\n *"#, with: "\n", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { blocks.append(.paragraph(text)) }
            inline = ""
        }

        mutating func walk(_ node: HTMLNode, isRoot: Bool = false) {
            for child in node.children { visit(child) }
        }

        mutating func visit(_ node: HTMLNode) {
            if node.isText { inline += node.text; return }
            if HTMLParser.hiddenElements.contains(node.name) || isBoilerplate(node) { return }
            switch node.name {
            case "h1", "h2", "h3", "h4", "h5", "h6":
                flush()
                let text = node.textContent
                if !text.isEmpty { blocks.append(.heading(level: Int(String(node.name.dropFirst())) ?? 2, text: text)) }
            case "p", "div", "section", "article", "main", "header", "address", "details", "summary", "center", "fieldset":
                flush(); walk(node); flush()
            case "br": inline += "\n"
            case "hr": flush()
            case "ul", "ol":
                flush()
                let items = listItems(node, depth: 0)
                if !items.isEmpty { blocks.append(.list(items: items, ordered: node.name == "ol")) }
            case "dl":
                flush()
                var items: [String] = []
                var term = ""
                for child in node.children {
                    if child.name == "dt" { term = child.textContent }
                    if child.name == "dd" { items.append(term.isEmpty ? child.textContent : "\(term): \(child.textContent)"); term = "" }
                }
                if !items.isEmpty { blocks.append(.list(items: items, ordered: false)) }
            case "table":
                flush()
                if let table = Self.table(node) { blocks.append(table) }
            case "pre":
                flush()
                let codeNode = node.first { $0.name == "code" }
                let language = (codeNode?.attr("class") ?? node.attr("class"))?.split(separator: " ")
                    .first { $0.hasPrefix("language-") || $0.hasPrefix("lang-") }
                    .map { String($0.split(separator: "-", maxSplits: 1).last ?? "") }
                let code = Self.rawText(node).trimmingCharacters(in: .newlines)
                if !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { blocks.append(.code(code, language: language)) }
            case "blockquote":
                flush(); walk(node)
                let text = inline.trimmingCharacters(in: .whitespacesAndNewlines)
                inline = ""
                if !text.isEmpty { blocks.append(.paragraph("> " + text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression))) }
            case "figure":
                flush()
                let caption = node.first { $0.name == "figcaption" }?.textContent
                if let img = node.first(where: { $0.name == "img" }), let alt = img.attr("alt"), !alt.trimmingCharacters(in: .whitespaces).isEmpty {
                    blocks.append(.image(alt: alt.trimmingCharacters(in: .whitespaces), caption: caption))
                } else if let caption, !caption.isEmpty {
                    blocks.append(.image(alt: caption, caption: nil))
                }
                for child in node.children where child.name == "table" || child.name == "pre" { visit(child) }
            case "img":
                if let alt = node.attr("alt")?.trimmingCharacters(in: .whitespaces), alt.count >= 12 { flush(); blocks.append(.image(alt: alt, caption: nil)) }
            case "code":
                inline += "`" + node.textContent + "`"
            default:
                walk(node)
            }
        }

        func listItems(_ list: HTMLNode, depth: Int) -> [String] {
            var items: [String] = []
            for li in list.children where li.name == "li" {
                var own = ""
                var nested: [String] = []
                for child in li.children {
                    if child.name == "ul" || child.name == "ol" { nested += listItems(child, depth: depth + 1) }
                    else if child.isText { own += child.text } else if !HTMLParser.hiddenElements.contains(child.name) { own += " " + child.textContent }
                }
                let text = own.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
                if !text.isEmpty { items.append(String(repeating: "  ", count: depth) + text) }
                items += nested.map { "  " + $0 }
            }
            return items
        }

        static func table(_ node: HTMLNode) -> ContentBlock? {
            var rows: [[(text: String, header: Bool)]] = []
            func collect(_ n: HTMLNode) {
                for child in n.children {
                    if child.name == "tr" {
                        let cells = child.children.filter { $0.name == "td" || $0.name == "th" }.map { ($0.textContent, $0.name == "th") }
                        if !cells.isEmpty { rows.append(cells) }
                    } else if ["thead", "tbody", "tfoot"].contains(child.name) {
                        collect(child)
                    }
                }
            }
            collect(node)
            guard !rows.isEmpty else { return nil }
            let caption = node.first { $0.name == "caption" }?.textContent
            var header: [String] = []
            var body = rows
            if let first = rows.first, first.allSatisfy(\.header) || node.first(where: { $0.name == "thead" }) != nil {
                header = first.map(\.text)
                body = Array(rows.dropFirst())
            }
            return .table(caption: caption, header: header, rows: body.map { $0.map(\.text) })
        }

        static func rawText(_ node: HTMLNode) -> String {
            if node.isText { return node.text }
            if node.name == "br" { return "\n" }
            return node.children.map(rawText).joined()
        }
    }
}

// MARK: - Structure-aware chunking

/// A chunk of website content with its section context.
public struct WebChunk: Sendable, Equatable {
    public enum Kind: String, Sendable { case text, table, code }
    public var text: String
    public var sectionHeading: String?
    /// Heading path above the section, e.g. "API > Authentication".
    public var parentSection: String?
    public var kind: Kind

    public var headingPath: String? {
        [parentSection, sectionHeading].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " > ").nilIfEmpty
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

public enum SemanticChunker {
    public static let extractionVersion = "web-1"

    /// Headings stay with their content, paragraphs are kept whole where practical, tables are
    /// coherent units (split by rows with the header repeated when very large) and code stays
    /// with the explanation that precedes it.
    public static func chunks(_ blocks: [ContentBlock], target: Int = 1_200, maxCode: Int = 2_400, maxTable: Int = 3_000) -> [WebChunk] {
        var output: [WebChunk] = []
        var headings: [(level: Int, text: String)] = []
        var buffer: [String] = []
        var bufferLength = 0

        func context() -> (section: String?, parent: String?) {
            guard let last = headings.last else { return (nil, nil) }
            let parent = headings.dropLast().map(\.text).joined(separator: " > ")
            return (last.text, parent.isEmpty ? nil : parent)
        }
        func flush() {
            guard !buffer.isEmpty else { return }
            let c = context()
            output.append(WebChunk(text: buffer.joined(separator: "\n\n"), sectionHeading: c.section, parentSection: c.parent, kind: .text))
            buffer = []
            bufferLength = 0
        }
        func add(_ text: String) {
            if bufferLength + text.count > target, !buffer.isEmpty { flush() }
            if text.count > target * 2 {
                // A very long paragraph: split at sentence boundaries.
                var current = ""
                for sentence in SpeechText.sentences(in: text) {
                    if current.count + sentence.count > target, !current.isEmpty { buffer = [current]; bufferLength = current.count; flush(); current = "" }
                    current += (current.isEmpty ? "" : " ") + sentence
                }
                if !current.isEmpty { buffer.append(current); bufferLength += current.count }
                return
            }
            buffer.append(text)
            bufferLength += text.count
        }

        for block in blocks {
            switch block {
            case .heading(let level, let text):
                flush()
                headings.removeAll { $0.level >= level }
                headings.append((level, text))
            case .paragraph, .list, .image:
                add(block.markdown)
            case .code:
                let md = block.markdown
                if bufferLength + md.count <= maxCode {
                    buffer.append(md); bufferLength += md.count     // keep the example with its explanation
                } else {
                    flush()
                    let c = context()
                    output.append(WebChunk(text: md, sectionHeading: c.section, parentSection: c.parent, kind: .code))
                }
            case .table(let caption, let header, let rows):
                flush()
                let c = context()
                let md = block.markdown
                if md.count <= maxTable {
                    output.append(WebChunk(text: md, sectionHeading: c.section, parentSection: c.parent, kind: .table))
                } else {
                    var group: [[String]] = []
                    var length = 0
                    for row in rows {
                        let rowLength = row.reduce(0) { $0 + $1.count + 3 }
                        if length + rowLength > maxTable, !group.isEmpty {
                            output.append(WebChunk(text: ContentBlock.table(caption: caption, header: header, rows: group).markdown,
                                                   sectionHeading: c.section, parentSection: c.parent, kind: .table))
                            group = []; length = 0
                        }
                        group.append(row); length += rowLength
                    }
                    if !group.isEmpty {
                        output.append(WebChunk(text: ContentBlock.table(caption: caption, header: header, rows: group).markdown,
                                               sectionHeading: c.section, parentSection: c.parent, kind: .table))
                    }
                }
            }
        }
        flush()
        return output.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }
}

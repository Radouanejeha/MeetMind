import Darwin
import Foundation

// MARK: - URL normalisation

public enum URLNormalizer {
    static let trackingParameters: Set<String> = [
        "gclid", "dclid", "fbclid", "msclkid", "yclid", "igshid", "mc_cid", "mc_eid", "_ga", "_gl", "_hsenc", "_hsmi", "mkt_tok",
        "ref", "ref_src", "referrer", "source", "si", "spm", "trk", "trkcampaign", "cmpid", "s_kwcid", "ved", "ei", "oly_anon_id",
        "oly_enc_id", "vero_id", "wickedid", "sessionid", "sid", "phpsessid", "jsessionid", "replytocom", "share", "print", "amp",
    ]

    /// Absolute, canonical form: http(s) only, lowercased host, no default port, no fragment,
    /// resolved dot segments, no trailing slash (except the root), tracking parameters removed and
    /// remaining parameters sorted. Returns nil for anything that is not a crawlable web URL.
    public static func normalize(_ string: String, relativeTo base: URL? = nil) -> URL? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { return nil }
        guard let resolved = (URL(string: trimmed, relativeTo: base) ?? URL(string: trimmed.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed) ?? "", relativeTo: base))?.absoluteURL
        else { return nil }
        return normalize(resolved)
    }

    public static func normalize(_ url: URL) -> URL? {
        guard var c = URLComponents(url: url.absoluteURL, resolvingAgainstBaseURL: true),
              let scheme = c.scheme?.lowercased(), scheme == "http" || scheme == "https",
              var host = c.host?.lowercased(), !host.isEmpty else { return nil }
        if host.hasSuffix(".") { host.removeLast() }
        c.scheme = scheme
        c.host = host
        c.user = nil
        c.password = nil
        if (scheme == "http" && c.port == 80) || (scheme == "https" && c.port == 443) { c.port = nil }
        c.fragment = nil
        var path = (c.percentEncodedPath.isEmpty ? "/" : c.percentEncodedPath)
        path = (path as NSString).standardizingPath.isEmpty ? "/" : path
        var segments: [Substring] = []
        for segment in path.split(separator: "/", omittingEmptySubsequences: true) {
            if segment == "." { continue }
            if segment == ".." { _ = segments.popLast(); continue }
            segments.append(segment)
        }
        path = "/" + segments.joined(separator: "/")
        c.percentEncodedPath = path
        if let items = c.queryItems {
            let kept = items.filter { item in
                let name = item.name.lowercased()
                return !name.hasPrefix("utm_") && !trackingParameters.contains(name)
            }.sorted { ($0.name, $0.value ?? "") < ($1.name, $1.value ?? "") }
            c.queryItems = kept.isEmpty ? nil : kept
        }
        return c.url
    }

    /// Hostname without a leading "www.".
    public static func registrableHost(_ host: String) -> String {
        host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }
}

// MARK: - Crawl scope

/// Decides which discovered URLs are crawled: same site only (optionally approved subdomains),
/// no login/tracking/ads/traps, documents only when enabled, plus user include/exclude patterns.
public struct CrawlScope: Sendable {
    public enum Decision: Equatable, Sendable {
        case page
        case document(String)       // file extension
        case skip(String)           // reason
    }

    public let rootHost: String
    public var includeSubdomains: Bool
    public var approvedHosts: Set<String>
    public var includePatterns: [String]
    public var excludePatterns: [String]
    public var includeDocuments: Bool
    public var allowedExtensions: Set<String>

    public init(rootHost: String, configuration c: WebsiteConfiguration) {
        self.rootHost = rootHost.lowercased()
        includeSubdomains = c.includeSubdomains
        approvedHosts = Set(c.approvedSubdomains.map { $0.lowercased() })
        includePatterns = c.includePatterns.filter { !$0.isEmpty }
        excludePatterns = c.excludePatterns.filter { !$0.isEmpty }
        includeDocuments = c.includeDocuments
        allowedExtensions = Set(c.allowedExtensions.map { $0.lowercased() })
    }

    static let documentExtensions: Set<String> = ["pdf", "docx", "doc", "xlsx", "xls", "pptx", "ppt", "csv", "txt", "md", "markdown", "json", "xml"]
    static let ignoredExtensions: Set<String> = [
        "jpg", "jpeg", "png", "gif", "webp", "svg", "ico", "bmp", "tif", "tiff", "avif", "heic", "mp3", "mp4", "m4a", "m4v", "mov", "avi",
        "wmv", "webm", "ogg", "wav", "flac", "zip", "gz", "tgz", "rar", "7z", "tar", "dmg", "pkg", "exe", "msi", "apk", "iso", "bin",
        "css", "js", "mjs", "map", "woff", "woff2", "ttf", "otf", "eot", "rss", "atom", "ics", "vcf",
    ]
    static let sensitivePath = try! NSRegularExpression(
        pattern: #"(^|/)(log-?in|log-?out|sign-?in|sign-?out|sign-?up|register|auth|oauth2?|sso|saml|password|reset-password|forgot|cart|basket|checkout|wp-admin|wp-login\.php|my-?account|account|admin|user/edit|unsubscribe)(/|$|\.)"#,
        options: [.caseInsensitive])
    static let trapParameters: Set<String> = ["date", "day", "month", "year", "week", "calendar", "s", "q", "query", "search", "keyword",
                                              "keywords", "sort", "order", "orderby", "filter", "view", "format", "lang_switch", "action",
                                              "redirect", "redirect_to", "return", "returnurl", "next"]

    public func hostAllowed(_ host: String) -> Bool {
        let h = host.lowercased()
        let root = URLNormalizer.registrableHost(rootHost)
        if URLNormalizer.registrableHost(h) == root { return true }          // example.com ⇄ www.example.com
        if approvedHosts.contains(h) { return true }
        return includeSubdomains && h.hasSuffix("." + root)
    }

    public func classify(_ url: URL) -> Decision {
        guard let host = url.host, hostAllowed(host) else { return .skip("external website") }
        let path = url.path.isEmpty ? "/" : url.path
        let full = path + (url.query.map { "?" + $0 } ?? "")
        if Self.sensitivePath.firstMatch(in: path, range: NSRange(path.startIndex..., in: path)) != nil { return .skip("login, account or checkout page") }
        let segments = path.split(separator: "/")
        if segments.count > 12 { return .skip("URL too deep (possible trap)") }
        if Dictionary(grouping: segments, by: { $0 }).values.contains(where: { $0.count >= 3 }) { return .skip("repeating path (possible trap)") }
        if let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems, !items.isEmpty {
            if items.count > 4 { return .skip("too many query parameters (possible trap)") }
            if items.contains(where: { Self.trapParameters.contains($0.name.lowercased()) }) { return .skip("search, filter or calendar URL") }
            if let page = items.first(where: { ["page", "p", "pg"].contains($0.name.lowercased()) })?.value.flatMap(Int.init), page > 50 {
                return .skip("pagination beyond page 50")
            }
        }
        if path.range(of: #"/(\d{4})/(\d{1,2})/(\d{1,2})/?$"#, options: .regularExpression) != nil, path.lowercased().contains("calendar") {
            return .skip("calendar page")
        }
        for pattern in excludePatterns where full.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil {
            return .skip("excluded by pattern “\(pattern)”")
        }
        if !includePatterns.isEmpty, path != "/",
           !includePatterns.contains(where: { full.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil }) {
            return .skip("not matched by include patterns")
        }
        let ext = (path as NSString).pathExtension.lowercased()
        if Self.ignoredExtensions.contains(ext) { return .skip("media or binary file") }
        if Self.documentExtensions.contains(ext) {
            guard includeDocuments else { return .skip("document crawling is off") }
            guard allowedExtensions.contains(ext) else { return .skip("file type .\(ext) not allowed") }
            return .document(ext)
        }
        return .page
    }
}

// MARK: - robots.txt

public struct RobotsPolicy: Sendable, Equatable {
    struct Rule: Sendable, Equatable { let allow: Bool; let pattern: String }
    var rules: [Rule] = []
    public var sitemaps: [URL] = []
    public var crawlDelay: Double?

    public static let userAgent = "MeetMindBot"
    public static let allowAll = RobotsPolicy()

    public static func parse(_ text: String, userAgent: String = userAgent) -> RobotsPolicy {
        struct Group { var agents: [String] = []; var rules: [Rule] = []; var delay: Double? }
        var groups: [Group] = []
        var current = Group()
        var lastWasAgent = false
        var sitemaps: [URL] = []
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init)?
                .trimmingCharacters(in: .whitespaces) ?? ""
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].lowercased().trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            switch key {
            case "user-agent":
                if !lastWasAgent, !current.agents.isEmpty { groups.append(current); current = Group() }
                current.agents.append(value.lowercased())
                lastWasAgent = true
            case "allow", "disallow":
                lastWasAgent = false
                if key == "disallow", value.isEmpty { continue }            // "Disallow:" = allow everything
                current.rules.append(Rule(allow: key == "allow", pattern: value))
            case "crawl-delay":
                lastWasAgent = false
                current.delay = Double(value)
            case "sitemap":
                if let u = URL(string: value) { sitemaps.append(u) }
            default:
                lastWasAgent = false
            }
        }
        if !current.agents.isEmpty { groups.append(current) }
        let ua = userAgent.lowercased()
        let chosen = groups.first { $0.agents.contains { $0 != "*" && ua.contains($0) } } ?? groups.first { $0.agents.contains("*") }
        return RobotsPolicy(rules: chosen?.rules ?? [], sitemaps: sitemaps, crawlDelay: chosen?.delay)
    }

    /// Longest matching rule wins; Allow wins a tie. Supports `*` and `$`.
    public func allows(_ url: URL) -> Bool {
        let target = (url.path.isEmpty ? "/" : url.path) + (url.query.map { "?" + $0 } ?? "")
        var best: Rule?
        for rule in rules where Self.matches(rule.pattern, target) {
            if best == nil || rule.pattern.count > best!.pattern.count || (rule.pattern.count == best!.pattern.count && rule.allow) { best = rule }
        }
        return best?.allow ?? true
    }

    static func matches(_ pattern: String, _ path: String) -> Bool {
        var regex = "^"
        for ch in pattern {
            switch ch {
            case "*": regex += ".*"
            case "$": regex += "$"
            default: regex += NSRegularExpression.escapedPattern(for: String(ch))
            }
        }
        return path.range(of: regex, options: .regularExpression) != nil
    }
}

// MARK: - Sitemaps

public enum SitemapParser {
    public struct Result: Sendable, Equatable {
        public var pages: [(url: URL, lastModified: Date?)] = []
        public var sitemaps: [URL] = []
        public static func == (a: Result, b: Result) -> Bool { a.pages.map(\.url) == b.pages.map(\.url) && a.sitemaps == b.sitemaps }
    }

    /// Parses a sitemap or sitemap index (XML), or a plain-text list of URLs.
    public static func parse(_ data: Data) -> Result {
        let head = String(decoding: data.prefix(200), as: UTF8.self)
        guard head.contains("<") else {
            var r = Result()
            r.pages = String(decoding: data, as: UTF8.self).components(separatedBy: .newlines)
                .compactMap { URL(string: $0.trimmingCharacters(in: .whitespaces)) }.filter { $0.scheme?.hasPrefix("http") == true }.map { ($0, nil) }
            return r
        }
        let delegate = Delegate()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false     // no XXE
        parser.delegate = delegate
        parser.parse()
        return delegate.result
    }

    private final class Delegate: NSObject, XMLParserDelegate {
        var result = Result()
        private var element = ""
        private var container = ""
        private var loc = ""
        private var lastmod = ""

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
            let name = elementName.split(separator: ":").last.map(String.init)?.lowercased() ?? elementName
            element = name
            if name == "url" || name == "sitemap" { container = name; loc = ""; lastmod = "" }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if element == "loc" { loc += string } else if element == "lastmod" { lastmod += string }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
            let name = elementName.split(separator: ":").last.map(String.init)?.lowercased() ?? elementName
            if name == "url" || name == "sitemap", let u = URL(string: loc.trimmingCharacters(in: .whitespacesAndNewlines)) {
                if container == "sitemap" { result.sitemaps.append(u) } else { result.pages.append((u, HTMLContentExtractor.parseDate(lastmod.trimmingCharacters(in: .whitespacesAndNewlines)))) }
            }
            element = ""
        }
    }
}

// MARK: - SSRF protection

public enum CrawlSecurityError: Error, LocalizedError, Equatable {
    case blocked(String)
    public var errorDescription: String? {
        switch self { case .blocked(let reason): "Blocked for security: \(reason)" }
    }
}

/// Prevents the crawler from reaching this Mac, the local network or cloud metadata services
/// (SSRF). Every request and every redirect is validated; DNS is resolved and each address is
/// checked, so a public name pointing to a private address is refused too.
public struct CrawlSecurityValidator: Sendable {
    /// Administrator-approved internal hosts (internal-network mode). Empty = public internet only.
    public var approvedInternalHosts: Set<String>

    public init(approvedInternalHosts: [String] = []) {
        self.approvedInternalHosts = Set(approvedInternalHosts.map { $0.lowercased() })
    }

    static let blockedNames: Set<String> = ["localhost", "localhost.localdomain", "ip6-localhost", "ip6-loopback", "metadata",
                                            "metadata.google.internal", "metadata.goog", "instance-data", "instance-data.ec2.internal"]

    public func validate(_ url: URL) throws {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else { throw CrawlSecurityError.blocked("only http and https are allowed") }
        guard let host = url.host?.lowercased(), !host.isEmpty else { throw CrawlSecurityError.blocked("missing host") }
        if url.user != nil || url.password != nil { throw CrawlSecurityError.blocked("credentials in URLs are not allowed") }
        let approved = approvedInternalHosts.contains(host)
        if !approved {
            if Self.blockedNames.contains(host) || host.hasSuffix(".localhost") || host.hasSuffix(".local") || host.hasSuffix(".internal") {
                throw CrawlSecurityError.blocked("\(host) is a local or internal name")
            }
        }
        let addresses = Self.resolve(host)
        guard !addresses.isEmpty else { throw CrawlSecurityError.blocked("\(host) could not be resolved") }
        if !approved, let bad = addresses.first(where: { !Self.isPublic($0) }) {
            throw CrawlSecurityError.blocked("\(host) resolves to a private or reserved address (\(bad))")
        }
    }

    /// Numeric addresses for `host` (IP literals are returned as is).
    static func resolve(_ host: String) -> [String] {
        let h = host.hasPrefix("[") ? String(host.dropFirst().dropLast()) : host
        var hints = addrinfo(ai_flags: AI_ADDRCONFIG, ai_family: AF_UNSPEC, ai_socktype: SOCK_STREAM, ai_protocol: 0, ai_addrlen: 0,
                             ai_canonname: nil, ai_addr: nil, ai_next: nil)
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(h, nil, &hints, &result) == 0, let first = result else { return [] }
        defer { freeaddrinfo(first) }
        var out: [String] = []
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let info = cursor {
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(info.pointee.ai_addr, info.pointee.ai_addrlen, &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 {
                out.append(String(cString: buffer))
            }
            cursor = info.pointee.ai_next
        }
        return Array(Set(out))
    }

    /// False for loopback, private, link-local (incl. 169.254.169.254 metadata), CGNAT, multicast,
    /// reserved and unique-local addresses.
    public static func isPublic(_ address: String) -> Bool {
        var v4 = in_addr()
        if inet_pton(AF_INET, address, &v4) == 1 {
            let b = withUnsafeBytes(of: v4.s_addr) { Array($0) }
            return isPublicIPv4(b)
        }
        var v6 = in6_addr()
        let cleaned = address.split(separator: "%").first.map(String.init) ?? address
        guard inet_pton(AF_INET6, cleaned, &v6) == 1 else { return false }
        let b = withUnsafeBytes(of: v6) { Array($0) }
        if b.allSatisfy({ $0 == 0 }) { return false }                                   // ::
        if b[0..<15].allSatisfy({ $0 == 0 }) && b[15] == 1 { return false }             // ::1
        if b[0..<10].allSatisfy({ $0 == 0 }) && b[10] == 0xff && b[11] == 0xff {        // ::ffff:a.b.c.d
            return isPublicIPv4(Array(b[12..<16]))
        }
        if b[0] & 0xfe == 0xfc { return false }                                         // fc00::/7 unique local
        if b[0] == 0xfe && b[1] & 0xc0 == 0x80 { return false }                         // fe80::/10 link local
        if b[0] == 0xff { return false }                                                // multicast
        if b[0] == 0x20 && b[1] == 0x01 && b[2] == 0x0d && b[3] == 0xb8 { return false } // documentation
        if b[0] == 0x00 && b[1] == 0x64 && b[2] == 0xff && b[3] == 0x9b { return isPublicIPv4(Array(b[12..<16])) } // NAT64
        return true
    }

    static func isPublicIPv4(_ b: [UInt8]) -> Bool {
        guard b.count == 4 else { return false }
        switch (b[0], b[1]) {
        case (0, _), (10, _), (127, _): return false
        case (100, 64...127): return false                 // CGNAT
        case (169, 254): return false                      // link local / cloud metadata
        case (172, 16...31): return false
        case (192, 168): return false
        case (192, 0) where b[2] == 0 || b[2] == 2: return false
        case (198, 18...19): return false                  // benchmarking
        case (198, 51) where b[2] == 100: return false
        case (203, 0) where b[2] == 113: return false
        case (224...255, _): return false                  // multicast, reserved, broadcast
        default: return true
        }
    }
}

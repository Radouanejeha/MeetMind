import Foundation
import Testing
@testable import MeetMindCore

@Suite("Website crawler (unit)")
struct WebsiteCrawlerUnitTests {
    // MARK: URLs

    @Test func normalizesURLs() {
        let n = { URLNormalizer.normalize($0, relativeTo: URL(string: "https://Example.com/docs/guide/")!)?.absoluteString }
        #expect(n("HTTPS://WWW.Example.COM:443/About/?utm_source=x&b=2&a=1#team") == "https://www.example.com/About?a=1&b=2")
        #expect(n("../api/./auth") == "https://example.com/docs/api/auth")
        #expect(n("/pricing/") == "https://example.com/pricing")
        #expect(n("https://example.com") == "https://example.com/")
        #expect(n("?page=2&gclid=abc") == "https://example.com/docs/guide?page=2")
        #expect(n("mailto:info@example.com") == nil)
        #expect(n("javascript:void(0)") == nil)
        #expect(n("#top") == nil)
    }

    @Test func scopeFiltersLinks() {
        var config = WebsiteConfiguration()
        let scope = CrawlScope(rootHost: "example.com", configuration: config)
        func decide(_ s: String) -> CrawlScope.Decision { scope.classify(URL(string: s)!) }
        #expect(decide("https://www.example.com/about") == .page)
        #expect(decide("https://docs.example.com/api") == .skip("external website"))
        #expect(decide("https://other.org/") == .skip("external website"))
        #expect(decide("https://example.com/login") == .skip("login, account or checkout page"))
        #expect(decide("https://example.com/account/settings") == .skip("login, account or checkout page"))
        #expect(decide("https://example.com/search?q=loans") == .skip("search, filter or calendar URL"))
        #expect(decide("https://example.com/news?page=99") == .skip("pagination beyond page 50"))
        #expect(decide("https://example.com/news?page=2") == .page)
        #expect(decide("https://example.com/a/b/a/b/a/c") == .skip("repeating path (possible trap)"))
        #expect(decide("https://example.com/logo.png") == .skip("media or binary file"))
        #expect(decide("https://example.com/report.pdf") == .skip("document crawling is off"))

        config.includeDocuments = true
        config.includeSubdomains = true
        config.excludePatterns = ["/archive/"]
        let wide = CrawlScope(rootHost: "example.com", configuration: config)
        #expect(wide.classify(URL(string: "https://example.com/report.pdf")!) == .document("pdf"))
        #expect(wide.classify(URL(string: "https://docs.example.com/api")!) == .page)
        #expect(wide.classify(URL(string: "https://example.com/archive/2019")!) == .skip("excluded by pattern “/archive/”"))
    }

    @Test func robotsRules() {
        let robots = RobotsPolicy.parse("""
        # comment
        User-agent: Googlebot
        Disallow: /

        User-agent: *
        Disallow: /private
        Disallow: /*.pdf$
        Allow: /private/public-report
        Crawl-delay: 2
        Sitemap: https://example.com/sitemap_index.xml
        """)
        func allows(_ path: String) -> Bool { robots.allows(URL(string: "https://example.com" + path)!) }
        #expect(allows("/about"))
        #expect(!allows("/private/secret"))
        #expect(allows("/private/public-report"))          // longest match wins
        #expect(!allows("/files/annual.pdf"))
        #expect(allows("/files/annual.pdf?download=1"))     // $ anchors the end
        #expect(robots.crawlDelay == 2)
        #expect(robots.sitemaps == [URL(string: "https://example.com/sitemap_index.xml")!])
        #expect(RobotsPolicy.parse("User-agent: *\nDisallow:").allows(URL(string: "https://example.com/x")!))
    }

    @Test func sitemapsAndIndexes() {
        let urlset = SitemapParser.parse(Data("""
        <?xml version="1.0"?><urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">
          <url><loc>https://example.com/a</loc><lastmod>2026-10-01</lastmod></url>
          <url><loc> https://example.com/b </loc></url>
        </urlset>
        """.utf8))
        #expect(urlset.pages.map(\.url.absoluteString) == ["https://example.com/a", "https://example.com/b"])
        #expect(urlset.pages.first?.lastModified != nil)
        let index = SitemapParser.parse(Data("""
        <sitemapindex xmlns="http://www.sitemaps.org/schemas/sitemap/0.9"><sitemap><loc>https://example.com/s1.xml</loc></sitemap></sitemapindex>
        """.utf8))
        #expect(index.sitemaps == [URL(string: "https://example.com/s1.xml")!])
    }

    // MARK: Security

    @Test func ssrfProtection() {
        for address in ["127.0.0.1", "10.1.2.3", "172.16.0.1", "192.168.1.10", "169.254.169.254", "100.64.0.1", "0.0.0.0", "224.0.0.1",
                        "::1", "fe80::1", "fd00::1", "::ffff:10.0.0.1", "::ffff:127.0.0.1"] {
            #expect(!CrawlSecurityValidator.isPublic(address), "\(address) must be blocked")
        }
        for address in ["8.8.8.8", "1.1.1.1", "2606:4700:4700::1111"] { #expect(CrawlSecurityValidator.isPublic(address)) }
        let v = CrawlSecurityValidator()
        #expect(throws: CrawlSecurityError.self) { try v.validate(URL(string: "http://localhost:8080/")!) }
        #expect(throws: CrawlSecurityError.self) { try v.validate(URL(string: "http://169.254.169.254/latest/meta-data")!) }
        #expect(throws: CrawlSecurityError.self) { try v.validate(URL(string: "http://127.0.0.1/")!) }
        #expect(throws: CrawlSecurityError.self) { try v.validate(URL(string: "http://[::1]/")!) }
        #expect(throws: CrawlSecurityError.self) { try v.validate(URL(string: "http://metadata.google.internal/")!) }
        #expect(throws: CrawlSecurityError.self) { try v.validate(URL(string: "file:///etc/passwd")!) }
        #expect(throws: CrawlSecurityError.self) { try v.validate(URL(string: "https://user:pass@example.com/")!) }
        // Internal-network mode: only explicitly approved hosts.
        #expect(throws: Never.self) { try CrawlSecurityValidator(approvedInternalHosts: ["127.0.0.1"]).validate(URL(string: "http://127.0.0.1:9000/")!) }
    }

    // MARK: Extraction

    static let page = """
    <!DOCTYPE html><html lang="en"><head><title>API Security &amp; Auth | Example Bank</title>
    <meta name="description" content="How to authenticate">
    <link rel="canonical" href="/docs/security">
    </head><body>
    <div class="cookie-banner">We use cookies. <button>Accept</button></div>
    <header class="site-header"><nav><a href="/">Home</a> <a href="/docs">Docs</a> <a href="/login">Login</a></nav></header>
    <aside class="sidebar"><a href="/docs/payments">Payments</a></aside>
    <main>
      <h1>API security</h1>
      <p>The API supports <b>OAuth&nbsp;2.0</b> client credentials for server-to-server calls.<br>Tokens expire after 3600 seconds.</p>
      <h2>Authentication</h2>
      <p>Request a token, then send it in the Authorization header:</p>
      <pre><code class="language-bash">curl -X POST https://api.example.com/oauth/token \\
      -d grant_type=client_credentials</code></pre>
      <h3>Parameters</h3>
      <table><thead><tr><th>Name</th><th>Required</th><th>Description</th></tr></thead>
      <tbody><tr><td>client_id</td><td>Yes</td><td>Your client ID</td></tr><tr><td>scope</td><td>No</td><td>Space separated</td></tr></tbody></table>
      <ul><li>Rotate secrets every 90 days</li><li>Use TLS 1.2+<ul><li>TLS 1.3 preferred</li></ul></li></ul>
      <figure><img src="flow.png" alt="OAuth client credentials flow diagram"><figcaption>Token flow</figcaption></figure>
    </main>
    <footer class="footer">© 2026 Example Bank · <a href="/privacy">Privacy</a></footer>
    <script>var ignore = "<p>not content</p>";</script>
    </body></html>
    """

    @Test func extractsMainContentAndStructure() {
        let e = HTMLContentExtractor.extract(html: Self.page, url: URL(string: "https://example.com/docs/security?x=1")!)
        #expect(e.title == "API Security & Auth | Example Bank")
        #expect(e.metaDescription == "How to authenticate")
        #expect(e.canonicalURL?.absoluteString == "https://example.com/docs/security")
        #expect(e.h1 == "API security")
        #expect(e.language == "en")
        #expect(e.subheadings == ["Authentication", "Parameters"])
        let text = e.mainText
        #expect(text.contains("OAuth 2.0 client credentials"))
        #expect(!text.contains("cookies") && !text.contains("© 2026") && !text.contains("Payments") && !text.contains("not content"))
        #expect(text.contains("```bash\ncurl -X POST"))
        #expect(text.contains("| client_id | Yes | Your client ID |"))
        #expect(text.contains("| Name | Required | Description |"))
        #expect(text.contains("- Rotate secrets every 90 days"))
        #expect(text.contains("TLS 1.3 preferred"))
        #expect(text.contains("[Image: OAuth client credentials flow diagram — Token flow]"))
        // Navigation links are still used for discovery.
        #expect(Set(e.links.map(\.path)).isSuperset(of: ["/docs", "/login", "/docs/payments", "/privacy"]))
        #expect(!e.looksLikeScriptShell && !e.noIndex)
    }

    @Test func detectsScriptShellsAndNoIndex() {
        let shell = HTMLContentExtractor.extract(html: #"<html><head><meta name="robots" content="noindex, nofollow"></head><body><div id="root"></div><script src="/app.js"></script></body></html>"#,
                                                 url: URL(string: "https://example.com/app")!)
        #expect(shell.looksLikeScriptShell)
        #expect(shell.noIndex && shell.noFollow)
    }

    @Test func chunksKeepStructure() {
        let e = HTMLContentExtractor.extract(html: Self.page, url: URL(string: "https://example.com/docs/security")!)
        let chunks = SemanticChunker.chunks(e.blocks)
        let table = chunks.first { $0.kind == .table }
        #expect(table?.sectionHeading == "Parameters")
        #expect(table?.parentSection == "API security > Authentication")
        #expect(table?.text.hasPrefix("| Name | Required | Description |") == true)
        // Code example stays with its explanation.
        let auth = chunks.first { $0.sectionHeading == "Authentication" }
        #expect(auth?.text.contains("Authorization header") == true && auth?.text.contains("curl -X POST") == true)
        #expect(chunks.first?.sectionHeading == "API security")

        // A very large table is split by rows with the header repeated.
        let rows = (1...400).map { ["code \($0)", "description of error \($0) with some explanation"] }
        let big = SemanticChunker.chunks([.heading(level: 2, text: "Error codes"), .table(caption: nil, header: ["Code", "Meaning"], rows: rows)])
        #expect(big.count > 1)
        #expect(big.allSatisfy { $0.text.hasPrefix("| Code | Meaning |") && $0.sectionHeading == "Error codes" })
    }

    @Test func parserIsTolerant() {
        let e = HTMLContentExtractor.extract(html: "<body><main><p>First<p>Second <b>bold<i>nested</b> tail<li>stray</main><p>after &#8212; &#x2014; &unknown;", url: URL(string: "https://e.com")!)
        #expect(e.mainText.contains("First") && e.mainText.contains("Second bold"))
        #expect(HTMLParser.decodeEntities("a &amp; b &#8212; &#x2014; &unknown;") == "a & b — — &unknown;")
    }

    @Test func webCitationsUseTitleAndURL() {
        let p = RetrievedPassage(id: "1", documentID: UUID(), documentTitle: "API security", path: "https://example.com/docs/security",
                                 knowledgeBase: "Example", page: nil, heading: "Authentication", text: "…", score: 1)
        #expect(p.isWebSource)
        #expect(p.citation == "API security › Authentication — https://example.com/docs/security")
    }
}

// MARK: - End-to-end crawl against a local test website

import AppKit
import Network

/// Tiny HTTP/1.1 server for crawler tests (127.0.0.1 only). Supports ETag / If-None-Match.
final class TestWebsite: @unchecked Sendable {
    struct Response { var status = 200; var type = "text/html; charset=utf-8"; var body: Data; var headers: [String: String] = [:] }
    private let listener: NWListener
    private let queue = DispatchQueue(label: "test-website")
    private let lock = NSLock()
    private var routes: [String: Response] = [:]
    private(set) var requests: [String] = []
    var port: UInt16 { listener.port?.rawValue ?? 0 }
    var base: String { "http://127.0.0.1:\(port)" }

    init() throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: params)
        listener.newConnectionHandler = { [weak self] c in self?.handle(c) }
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 5)
    }

    deinit { listener.cancel() }

    func set(_ path: String, _ html: String, status: Int = 200, type: String = "text/html; charset=utf-8", headers: [String: String] = [:]) {
        set(path, Response(status: status, type: type, body: Data(html.utf8), headers: headers))
    }
    func set(_ path: String, _ response: Response) { lock.withLock { routes[path] = response } }
    func requestCount(_ path: String) -> Int { lock.withLock { requests.filter { $0 == path }.count } }

    private func handle(_ c: NWConnection) {
        c.start(queue: queue)
        c.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, _, _ in
            guard let self, let data, let request = String(data: data, encoding: .utf8) else { c.cancel(); return }
            let lines = request.components(separatedBy: "\r\n")
            let target = lines.first?.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
            let path = target.components(separatedBy: "?").first ?? target
            let ifNoneMatch = lines.first { $0.lowercased().hasPrefix("if-none-match:") }?.split(separator: ":", maxSplits: 1).last?.trimmingCharacters(in: .whitespaces)
            var response = self.lock.withLock { () -> Response in
                self.requests.append(path)
                return self.routes[target] ?? self.routes[path] ?? Response(status: 404, body: Data("<h1>Not found</h1>".utf8))
            }
            let etag = "\"\(response.body.hashValue)\""
            if response.status == 200, ifNoneMatch == etag { response = Response(status: 304, body: Data()) }
            var head = "HTTP/1.1 \(response.status) X\r\nContent-Type: \(response.type)\r\nContent-Length: \(response.body.count)\r\nConnection: close\r\n"
            if response.status == 200 { head += "ETag: \(etag)\r\n" }
            for (k, v) in response.headers { head += "\(k): \(v)\r\n" }
            c.send(content: Data((head + "\r\n").utf8) + response.body, completion: .contentProcessed { _ in c.cancel() })
        }
    }

    /// A one-page PDF containing `text` (rendered with AppKit).
    static func pdf(_ text: String) -> Data {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        let consumer = CGDataConsumer(data: data as CFMutableData)!
        let ctx = CGContext(consumer: consumer, mediaBox: &box, nil)!
        ctx.beginPDFPage(nil)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        (text as NSString).draw(in: CGRect(x: 50, y: 400, width: 500, height: 300), withAttributes: [.font: NSFont.systemFont(ofSize: 14)])
        NSGraphicsContext.restoreGraphicsState()
        ctx.endPDFPage()
        ctx.closePDF()
        return data as Data
    }
}

@Suite("Website crawler end-to-end", .enabled(if: integrationEnabled), .serialized)
struct WebsiteCrawlerIntegrationTests {
    static func page(_ title: String, _ body: String, nav: String = "") -> String {
        """
        <html lang="en"><head><title>\(title)</title></head><body>
        <div id="cookie-consent" class="cookie-banner">This site uses cookies to improve your experience.</div>
        <nav class="menu"><a href="/">Home</a> <a href="/about">About</a> <a href="/services">Services</a> <a href="/docs">Docs</a> \(nav)</nav>
        <main>\(body)</main>
        <footer class="site-footer">© 2026 Example Bank. All rights reserved.</footer></body></html>
        """
    }

    @Test @MainActor func crawlsIndexesSynchronisesAndProtects() async throws {
        let site = try TestWebsite()
        let b = site.base
        site.set("/robots.txt", "User-agent: *\nDisallow: /private\nSitemap: \(b)/sitemap.xml\n", type: "text/plain")
        site.set("/sitemap.xml", """
        <urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9"><url><loc>\(b)/hidden-from-navigation</loc></url><url><loc>\(b)/about</loc></url></urlset>
        """, type: "application/xml")
        site.set("/", Self.page("Example Bank", "<h1>Welcome to Example Bank</h1><p>We provide payment and card services for businesses across the region, with real-time settlement.</p>",
                                nav: """
                                <a href="/private/secret">Secret</a> <a href="/login">Login</a> <a href="https://external.example.org/">Partner</a>
                                <a href="/about?utm_source=newsletter">About again</a> <a href="/about#team">Team</a> <a href="/broken">Old page</a>
                                <a href="/report.pdf">Annual report</a> <a href="/app">Dashboard</a> <a href="/about-copy">About (print)</a>
                                <a href="/changing">Status</a> <a href="/redirect-out">Partner portal</a> <a href="/legacy.doc">Legacy</a>
                                """))
        site.set("/about", Self.page("About us", "<h1>About Example Bank</h1><p>Example Bank was founded in 1998 and serves 2 million customers through its digital channels.</p>"))
        site.set("/about-copy", "<html><head><title>About (print)</title><link rel=\"canonical\" href=\"/about\"></head><body><main><h1>About Example Bank</h1><p>Example Bank was founded in 1998 and serves 2 million customers.</p></main></body></html>")
        site.set("/services", Self.page("Services", "<h1>Services</h1><p>Card issuing, acquiring and treasury services for corporate clients.</p><a href=\"/services/consulting\">Consulting</a>"))
        site.set("/services/consulting", Self.page("Consulting", "<h1>Consulting</h1><p>Our payment consulting team reviews integration architectures.</p><a href=\"/services/consulting/detail\">Details</a>"))
        site.set("/services/consulting/detail", Self.page("Consulting detail", "<h1>Consulting engagement model</h1><p>Engagements last six to twelve weeks and include a fraud controls assessment.</p>"))
        site.set("/docs", Self.page("API documentation", """
        <h1>API documentation</h1><p>Version 3.2 of the payments API.</p>
        <h2>Authentication</h2><p>The API supports OAuth 2.0 client credentials. Tokens expire after one hour.</p>
        <pre><code>POST /oauth/token grant_type=client_credentials</code></pre>
        <h2>Rate limits</h2><table><tr><th>Plan</th><th>Requests per minute</th></tr><tr><td>Standard</td><td>600</td></tr><tr><td>Premium</td><td>3000</td></tr></table>
        """))
        site.set("/hidden-from-navigation", Self.page("Pricing", "<h1>Pricing</h1><p>Interchange-plus pricing starts at 0.2 percent per transaction for domestic cards.</p>"))
        site.set("/private/secret", Self.page("Secret", "<h1>Secret</h1><p>This must never be crawled because robots.txt disallows it.</p>"))
        site.set("/report.pdf", TestWebsite.Response(type: "application/pdf", body: TestWebsite.pdf("Annual report 2026. Net revenue grew by 14 percent driven by card acquiring volumes.")))
        site.set("/legacy.doc", TestWebsite.Response(type: "application/msword", body: Data("not really a word file".utf8)))
        site.set("/app", """
        <html><head><title>Dashboard</title></head><body><div id="root"></div>
        <script>document.getElementById('root').innerHTML = '<main><h1>Settlement dashboard</h1><p>Rendered by JavaScript: settlement volume grew 12 percent this quarter across all corporate accounts and regions.</p></main>';</script>
        </body></html>
        """)
        site.set("/changing", Self.page("Status", "<h1>Service status</h1><p>All payment systems are operating normally this morning.</p>"))
        site.set("/redirect-out", "", status: 302, headers: ["Location": "http://10.0.0.1/admin"])

        // Infrastructure: temporary SQLite database (text, keyword index and vectors), local embedding model.
        let storage = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: storage) }
        let db = try await makeMigratedDatabase()
        let knowledge = KnowledgeService(database: db, vectors: VectorStore(database: db), ollama: OllamaClient())
        let kb = try await knowledge.createKnowledgeBase(name: "Example Bank website")
        let store = WebsiteStore(database: db)
        let crawler = WebsiteCrawler(store: store, knowledgeProvider: { knowledge },
                                     renderer: { url, allow, isInternal in try await BrowserRenderer.shared.render(url, allow: allow, allowPrivateNetwork: isInternal) })

        var config = WebsiteConfiguration()
        config.approvedInternalHosts = ["127.0.0.1"]       // internal-network mode, test server only
        config.includeDocuments = true
        config.requestDelayMs = 0
        config.concurrency = 4
        let root = try #require(URL(string: b + "/"))
        var website = WebsiteSource(id: UUID(), name: "Example Bank", rootURL: root, host: "127.0.0.1", description: "", knowledgeBaseID: kb.id,
                                    ownsKnowledgeBase: true, configuration: config, status: .idle, statusMessage: nil, createdAt: Date(),
                                    lastCrawlAt: nil, lastSuccessAt: nil, generation: 0)
        try await store.save(website)

        // 1. Full crawl.
        await crawler.start(website.id, mode: .full)
        await crawler.wait(website.id)
        var pages = try await store.pages(websiteID: website.id)
        func status(_ path: String) -> WebsitePage? { pages.first { $0.url == b + path } }
        for p in pages { print("PAGE \(p.status.rawValue.padding(toLength: 10, withPad: " ", startingAt: 0)) d\(p.depth) \(p.url.replacingOccurrences(of: b, with: "")) \(p.chunkCount) chunks \(p.errorMessage ?? "")") }
        website = try #require(try await store.website(website.id))
        print("SITE \(website.status.rawValue): \(website.statusMessage ?? "")")

        #expect(status("/services/consulting/detail")?.status == .indexed)            // recursive discovery (depth 3)
        #expect(status("/hidden-from-navigation")?.status == .indexed)                // sitemap-only page
        #expect(status("/docs")?.status == .indexed)
        #expect(status("/report.pdf")?.status == .indexed)                            // linked PDF
        #expect(status("/app")?.status == .indexed)                                   // JavaScript-rendered
        #expect(status("/private/secret")?.status == .skipped)                        // robots.txt
        #expect(status("/private/secret")?.errorMessage == "Disallowed by robots.txt")
        #expect(site.requestCount("/private/secret") == 0)
        #expect(status("/broken")?.status == .failed)                                 // broken link
        #expect(status("/about-copy")?.status == .skipped)                            // canonical duplicate
        #expect(status("/redirect-out")?.status == .failed)                           // SSRF via redirect blocked
        #expect(status("/redirect-out")?.errorMessage?.contains("Redirect") == true)
        #expect(status("/legacy.doc") != nil)
        #expect(!pages.contains { $0.url.contains("login") || $0.url.contains("external") || $0.url.contains("utm_") || $0.url.contains("#") })
        #expect(pages.filter { $0.url == b + "/about" }.count == 1)                   // duplicates normalised
        #expect(site.requestCount("/about") == 1)
        #expect(website.status == .partial)                                           // robots/failed pages → never "complete"

        // 2. Hybrid retrieval with source URLs and section headings.
        let refreshedKB = try #require(try await knowledge.knowledgeBase(kb.id))
        let hits = try await knowledge.search("Does the API support OAuth authentication?", in: [refreshedKB], limit: 3)
        print("SEARCH \(hits.map(\.citation))")
        let top = try #require(hits.first)
        #expect(top.path == b + "/docs")
        #expect(top.citation.contains("API documentation") && top.citation.contains(b + "/docs"))
        #expect(top.text.contains("OAuth 2.0"))
        #expect(top.heading == "API documentation > Authentication")
        #expect(!hits.contains { $0.text.contains("cookies") || $0.text.contains("All rights reserved") })   // boilerplate removed
        let rates = try await knowledge.search("requests per minute premium plan", in: [refreshedKB], limit: 2)
        #expect(rates.contains { $0.text.contains("| Premium | 3000 |") })                                    // table preserved
        let js = try await knowledge.search("settlement volume grew this quarter", in: [refreshedKB], limit: 2)
        #expect(js.first?.path == b + "/app")
        let pdf = try await knowledge.search("annual report net revenue growth", in: [refreshedKB], limit: 2)
        #expect(pdf.first?.path == b + "/report.pdf")

        // 3. Incremental synchronisation: one page changes, one disappears; nothing else is re-embedded.
        site.set("/changing", Self.page("Status", "<h1>Service status</h1><p>Card authorisations are degraded since 09:40; the incident team is investigating.</p>"))
        site.set("/services", Self.page("Services", "<h1>Services</h1><p>Card issuing, acquiring and treasury services for corporate clients.</p>"))
        site.set("/services/consulting", "<h1>Not found</h1>", status: 404)
        let docsBefore = status("/docs")?.documentID
        await crawler.start(website.id, mode: .sync)
        await crawler.wait(website.id)
        pages = try await store.pages(websiteID: website.id)
        let job = try #require(try await store.jobs(websiteID: website.id).first)
        for p in pages where p.status == .indexed { print("SYNC-INDEXED \(p.url.replacingOccurrences(of: b, with: ""))") }
        print("SYNC processed=\(job.processed) unchanged=\(job.unchanged) removed=\(job.removed) skipped=\(job.skipped) failed=\(job.failed)")
        #expect(status("/changing")?.status == .indexed)
        #expect(status("/docs")?.status == .unchanged)
        #expect(status("/docs")?.documentID == docsBefore)                             // not re-embedded
        #expect(job.processed <= 2)                                                    // only /changing and /services
        #expect(job.removed == 1)
        #expect(status("/services/consulting")?.status == .removed)                    // no longer linked anywhere
        let degraded = try await knowledge.search("card authorisations degraded incident", in: [refreshedKB], limit: 1)
        #expect(degraded.first?.path == b + "/changing")

        // 4. Restart recovery: an interrupted crawl becomes resumable and finishes.
        try await db.execute("UPDATE website_pages SET crawl_status = 'fetching' WHERE url = ?", [.text(b + "/about")])
        try await db.execute("UPDATE website_sources SET status = 'crawling' WHERE id = ?", [.text(website.id.uuidString)])
        #expect(try await store.recoverInterruptedCrawls() == 1)
        #expect(try await store.website(website.id)?.status == .paused)
        #expect(try await store.page(websiteID: website.id, url: b + "/about")?.status == .queued)
        await crawler.start(website.id, mode: .resume)
        await crawler.wait(website.id)
        #expect(try await store.page(websiteID: website.id, url: b + "/about")?.status.isIndexed == true)

        // 5. Page limits: never reported as complete.
        for i in 1...40 { site.set("/item/\(i)", Self.page("Item \(i)", "<h1>Item \(i)</h1><p>Product description number \(i) with enough text to be indexed properly.</p>")) }
        site.set("/catalogue", Self.page("Catalogue", "<h1>Catalogue</h1>" + (1...40).map { "<a href=\"/item/\($0)\">Item \($0)</a>" }.joined()))
        var limited = website
        limited = WebsiteSource(id: UUID(), name: "Catalogue", rootURL: URL(string: b + "/catalogue")!, host: "127.0.0.1", description: "", knowledgeBaseID: kb.id,
                                ownsKnowledgeBase: false, configuration: { var c = config; c.maxPages = 10; c.includeDocuments = false; return c }(),
                                status: .idle, statusMessage: nil, createdAt: Date(), lastCrawlAt: nil, lastSuccessAt: nil, generation: 0)
        try await store.save(limited)
        await crawler.start(limited.id, mode: .full)
        await crawler.wait(limited.id)
        let limitedSite = try #require(try await store.website(limited.id))
        print("LIMIT \(limitedSite.status.rawValue): \(limitedSite.statusMessage ?? "")")
        #expect(limitedSite.status == .partial)
        #expect(limitedSite.statusMessage?.contains("page limit") == true)
        let stats = try await store.stats(websiteID: limited.id)
        #expect(stats.indexed <= 10 && stats.skipped >= 30)

        // 6. Deleting a website removes its content from the knowledge base.
        try await crawler.deleteWebsite(limited.id)
        #expect(try await store.website(limited.id) == nil)
        try await crawler.deleteWebsite(website.id)
        #expect(try await knowledge.knowledgeBase(kb.id) == nil)
    }
}

@Suite("SQLite vector store")
struct VectorStoreTests {
    @Test func cosineSearchDeleteAndIsolation() async throws {
        let db = try await makeMigratedDatabase()
        let store = VectorStore(database: db)
        try await store.upsert("kb_a", points: [
            (id: "x", vector: [1, 0, 0], payload: ["doc_id": "d1"]),
            (id: "y", vector: [0.9, 0.1, 0], payload: ["doc_id": "d1"]),
            (id: "z", vector: [0, 0, 5], payload: ["doc_id": "d2"]),
        ])
        try await store.upsert("kb_b", points: [(id: "other", vector: [1, 0, 0], payload: ["doc_id": "d9"])])
        let hits = try await store.search("kb_a", vector: [2, 0, 0], limit: 2)
        #expect(hits.map(\.id) == ["x", "y"])
        #expect(abs(hits[0].score - 1) < 0.0001)                       // cosine, scale-independent
        #expect(try await store.search("kb_a", vector: [0, 0, 1], limit: 1).first?.id == "z")
        try await store.upsert("kb_a", points: [(id: "x", vector: [0, 1, 0], payload: ["doc_id": "d1"])])   // replace
        #expect(try await store.search("kb_a", vector: [1, 0, 0], limit: 1).first?.id == "y")
        try await store.deletePoints("kb_a", documentID: "d1")
        #expect(try await store.count("kb_a") == 1)
        #expect(try await store.search("kb_a", vector: [1, 0, 0, 0], limit: 3).isEmpty)                    // other dimension
        try await store.deleteCollection("kb_a")
        #expect(try await store.count("kb_a") == 0)
        #expect(try await store.count("kb_b") == 1)
    }
}

/// Optional check against a real public website (MEETMIND_LIVE_WEB=1). Small and polite.
@Suite("Website crawler on a live site", .enabled(if: ProcessInfo.processInfo.environment["MEETMIND_LIVE_WEB"] == "1"), .serialized)
struct LiveWebsiteCrawlTests {
    @Test @MainActor func crawlsAPublicSite() async throws {
        let db = try await makeMigratedDatabase()
        let knowledge = KnowledgeService(database: db, vectors: VectorStore(database: db), ollama: OllamaClient())
        let kb = try await knowledge.createKnowledgeBase(name: "SQLite docs")
        let store = WebsiteStore(database: db)
        let crawler = WebsiteCrawler(store: store, knowledgeProvider: { knowledge },
                                     renderer: { url, allow, isInternal in try await BrowserRenderer.shared.render(url, allow: allow, allowPrivateNetwork: isInternal) })
        var config = WebsiteConfiguration()
        config.maxPages = 12
        config.maxDepth = 2
        let site = WebsiteSource(id: UUID(), name: "SQLite", rootURL: URL(string: "https://www.sqlite.org/")!, host: "www.sqlite.org", description: "",
                                 knowledgeBaseID: kb.id, ownsKnowledgeBase: true, configuration: config, status: .idle, statusMessage: nil,
                                 createdAt: Date(), lastCrawlAt: nil, lastSuccessAt: nil, generation: 0)
        try await store.save(site)
        await crawler.start(site.id, mode: .full)
        await crawler.wait(site.id)
        let pages = try await store.pages(websiteID: site.id)
        for p in pages where p.status != .skipped { print("LIVE \(p.status.rawValue) \(p.url) \(p.chunkCount) \(p.errorMessage ?? "")") }
        let s = try #require(try await store.website(site.id))
        print("LIVE SITE \(s.status.rawValue): \(s.statusMessage ?? "")")
        #expect(pages.filter { $0.status == .indexed }.count >= 5)
        let hits = try await knowledge.search("Does SQLite support full-text search?", in: [try #require(try await knowledge.knowledgeBase(kb.id))], limit: 3)
        print("LIVE SEARCH \(hits.map(\.citation))")
        #expect(!hits.isEmpty)
        #expect(hits.allSatisfy { $0.path.hasPrefix("https://www.sqlite.org/") || $0.path.hasPrefix("https://sqlite.org/") })
    }
}

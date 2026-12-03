import CryptoKit
import Foundation

/// Live progress of a crawl (for the UI).
public struct CrawlProgress: Sendable, Equatable {
    public var websiteID: UUID
    public var status: WebsiteSource.Status
    public var discovered = 0
    public var processed = 0
    public var indexed = 0
    public var unchanged = 0
    public var failed = 0
    public var skipped = 0
    public var currentURL: String?
    public var message: String?
}

/// Website crawler: discovery (links, sitemaps, robots.txt, canonical and pagination links),
/// page-by-page extraction (HTML or rendered DOM), structure-aware chunking, local embeddings
/// and indexing in the website's knowledge base, incremental synchronisation, pause/resume/stop.
/// The queue lives in SQLite, so crawls survive a restart.
public actor WebsiteCrawler {
    /// (url, approve navigation, internal-network mode) → rendered DOM and final URL.
    public typealias Renderer = @Sendable (URL, @escaping @Sendable (URL) -> Bool, Bool) async throws -> (html: String, url: URL)

    public enum Mode: Sendable, Equatable {
        /// Re-crawl everything and re-index every page.
        case full
        /// Refresh: conditional requests and content hashes, only new or changed pages are re-indexed.
        case sync
        /// Continue a paused or interrupted crawl.
        case resume
        case retryFailed
        case page(UUID)

        var title: String {
            switch self {
            case .full: "full crawl"
            case .sync: "synchronisation"
            case .resume: "resume"
            case .retryFailed: "retry failed pages"
            case .page: "single page"
            }
        }
    }

    private enum Control { case run, pause, stop }
    private enum Outcome { case indexed, unchanged, failed, removed, skipped(restricted: Bool) }

    private struct Context: Sendable {
        let site: WebsiteSource
        let kb: KnowledgeBase
        let scope: CrawlScope
        let validator: CrawlSecurityValidator
        let robots: RobotsPolicy
        let fetcher: HTTPPageFetcher
        let allow: @Sendable (URL) -> Bool
        let force: Bool
        let delay: Duration
    }

    let store: WebsiteStore
    let knowledgeProvider: @Sendable () async throws -> KnowledgeService
    let renderer: Renderer?
    let onProgress: @Sendable (CrawlProgress) async -> Void
    private var runs: [UUID: Task<Void, Never>] = [:]
    private var controls: [UUID: Control] = [:]
    private var nextRequestAt: [UUID: ContinuousClock.Instant] = [:]
    private var repeatedBlocks: [UUID: [Int: Int]] = [:]
    private var depthLimited: [UUID: Set<String>] = [:]
    private var progress: [UUID: CrawlProgress] = [:]
    private let log = Log("crawler")

    public init(store: WebsiteStore, knowledgeProvider: @escaping @Sendable () async throws -> KnowledgeService, renderer: Renderer?,
                onProgress: @escaping @Sendable (CrawlProgress) async -> Void = { _ in }) {
        self.store = store
        self.knowledgeProvider = knowledgeProvider
        self.renderer = renderer
        self.onProgress = onProgress
    }

    public func isRunning(_ websiteID: UUID) -> Bool { runs[websiteID] != nil }
    public func currentProgress(_ websiteID: UUID) -> CrawlProgress? { progress[websiteID] }

    // MARK: Controls

    public func start(_ websiteID: UUID, mode: Mode) async {
        if runs[websiteID] != nil {
            // Already running: single-page and retry requests join the running crawl.
            if case .page(let id) = mode { try? await store.requeue(pageID: id) }
            if mode == .retryFailed { _ = try? await store.setStatus(.queued, websiteID: websiteID, where: [.failed]) }
            return
        }
        controls[websiteID] = .run
        runs[websiteID] = Task { [weak self] in
            await self?.run(websiteID, mode: mode)
            await self?.finished(websiteID)
        }
    }

    public func pause(_ websiteID: UUID) { if runs[websiteID] != nil { controls[websiteID] = .pause } }
    public func stop(_ websiteID: UUID) { if runs[websiteID] != nil { controls[websiteID] = .stop } }

    /// Waits for a crawl to finish (tests).
    public func wait(_ websiteID: UUID) async { await runs[websiteID]?.value }

    private func finished(_ websiteID: UUID) {
        runs[websiteID] = nil
        controls[websiteID] = nil
        repeatedBlocks[websiteID] = nil
        depthLimited[websiteID] = nil
    }

    // MARK: Page actions

    public func exclude(pageID: UUID) async throws {
        guard var page = try await store.page(pageID) else { return }
        try await removeIndex(of: &page)
        page.status = .excluded
        page.errorMessage = "Excluded by the user"
        try await store.update(page)
        await store.log(websiteID: page.websiteID, page: page, action: "exclude", status: "excluded")
    }

    public func deleteIndexedContent(pageID: UUID) async throws {
        guard var page = try await store.page(pageID) else { return }
        try await removeIndex(of: &page)
        page.status = .deindexed
        try await store.update(page)
        await store.log(websiteID: page.websiteID, page: page, action: "delete-index", status: "deindexed")
    }

    /// Deletes the website, its pages and their indexed content (and its own knowledge base).
    public func deleteWebsite(_ websiteID: UUID) async throws {
        stop(websiteID)
        await runs[websiteID]?.value
        guard let site = try await store.website(websiteID) else { return }
        let knowledge = try await knowledgeProvider()
        if let kbID = site.knowledgeBaseID, let kb = try await knowledge.knowledgeBase(kbID) {
            if site.ownsKnowledgeBase {
                try await knowledge.deleteKnowledgeBase(kb)
            } else {
                for page in try await store.pages(websiteID: websiteID) where page.documentID != nil {
                    try await knowledge.removeDocument(id: page.documentID!, collection: kb.collection)
                }
            }
        }
        try await store.deleteWebsite(websiteID)
    }

    private func removeIndex(of page: inout WebsitePage) async throws {
        guard let doc = page.documentID, let site = try await store.website(page.websiteID), let kbID = site.knowledgeBaseID else { return }
        let knowledge = try await knowledgeProvider()
        if let kb = try await knowledge.knowledgeBase(kbID) { try await knowledge.removeDocument(id: doc, collection: kb.collection) }
        page.documentID = nil
        page.chunkCount = 0
    }

    /// Whether a scheduled synchronisation is due.
    public static func isSyncDue(_ site: WebsiteSource, now: Date = Date()) -> Bool {
        guard let interval = site.configuration.syncFrequency.interval, site.status != .crawling else { return false }
        guard let last = site.lastSuccessAt ?? site.lastCrawlAt else { return true }
        return now.timeIntervalSince(last) >= interval
    }

    // MARK: Crawl

    private func emit(_ websiteID: UUID, _ update: (inout CrawlProgress) -> Void) async {
        var p = progress[websiteID] ?? CrawlProgress(websiteID: websiteID, status: .crawling)
        update(&p)
        progress[websiteID] = p
        await onProgress(p)
    }

    private func run(_ websiteID: UUID, mode: Mode) async {
        guard var site = try? await store.website(websiteID) else { return }
        let config = site.configuration
        var job = WebsiteCrawlJob(id: UUID(), websiteID: websiteID, kind: mode.title, status: "running", startedAt: Date(), completedAt: nil,
                                  discovered: 0, processed: 0, failed: 0, skipped: 0, unchanged: 0, removed: 0, limitReached: false, notes: nil)
        progress[websiteID] = CrawlProgress(websiteID: websiteID, status: .crawling, message: "Preparing \(mode.title)…")
        await emit(websiteID) { _ in }

        func fail(_ message: String) async {
            site.status = .failed
            site.statusMessage = message
            site.lastCrawlAt = Date()
            try? await store.save(site)
            job.status = "failed"; job.notes = message; job.completedAt = Date()
            try? await store.saveJob(job, configuration: config)
            await store.log(websiteID: websiteID, page: nil, action: "crawl", status: "failed", details: message)
            await emit(websiteID) { $0.status = .failed; $0.message = message }
        }

        let knowledge: KnowledgeService
        let kb: KnowledgeBase
        do {
            knowledge = try await knowledgeProvider()
            guard let id = site.knowledgeBaseID, let found = try await knowledge.knowledgeBase(id) else {
                await fail("The knowledge base for this website no longer exists. Choose one in Settings.")
                return
            }
            kb = found
        } catch {
            await fail(error.localizedDescription)
            return
        }

        let validator = CrawlSecurityValidator(approvedInternalHosts: config.approvedInternalHosts)
        let scope = CrawlScope(rootHost: site.host, configuration: config)
        let allow: @Sendable (URL) -> Bool = { url in
            guard let n = URLNormalizer.normalize(url), let host = n.host, scope.hostAllowed(host) else { return false }
            return (try? validator.validate(n)) != nil
        }
        do {
            let rootURL = site.rootURL
            try await Task.detached { try validator.validate(rootURL) }.value
        } catch {
            await fail(error.localizedDescription)
            return
        }
        let fetcher = HTTPPageFetcher(allowRedirect: allow)

        // robots.txt
        var robots = RobotsPolicy.allowAll
        if let robotsURL = URL(string: "/robots.txt", relativeTo: site.rootURL)?.absoluteURL,
           let r = try? await fetcher.fetch(robotsURL, maxBytes: 512 * 1_024, accept: "text/plain", retries: 1), r.status == 200 {
            robots = RobotsPolicy.parse(HTTPPageFetcher.decodeText(r.data, contentType: r.contentType))
        }
        let delaySeconds = min(10, max(Double(config.requestDelayMs) / 1_000, config.respectRobots ? (robots.crawlDelay ?? 0) : 0))
        let force: Bool
        switch mode {
        case .full: force = true
        case .page: force = true
        default: force = false
        }
        let context = Context(site: site, kb: kb, scope: scope, validator: validator, robots: config.respectRobots ? robots : .allowAll,
                              fetcher: fetcher, allow: allow, force: force, delay: .milliseconds(Int(delaySeconds * 1_000)))

        // Seed the queue.
        switch mode {
        case .full, .sync:
            site.generation += 1
            if let root = URLNormalizer.normalize(site.rootURL) {
                if (try? await store.enqueue(websiteID: websiteID, url: root.absoluteString, depth: 0, via: "root", kind: .page, generation: site.generation)) == true { job.discovered += 1 }
            }
            // Re-check every known page (sync uses conditional requests; unchanged pages are not re-embedded).
            for page in (try? await store.pages(websiteID: websiteID, limit: 100_000)) ?? [] where page.status != .excluded {
                try? await store.enqueue(websiteID: websiteID, url: page.url, depth: page.depth, via: page.discoveredVia, kind: page.kind, generation: site.generation)
            }
            job.discovered += await discoverSitemaps(context, robots: robots, generation: site.generation)
        case .resume:
            break
        case .retryFailed:
            _ = try? await store.setStatus(.queued, websiteID: websiteID, where: [.failed])
        case .page(let id):
            try? await store.requeue(pageID: id)
        }
        site.status = .crawling
        site.statusMessage = nil
        try? await store.save(site)
        try? await store.saveJob(job, configuration: config)
        await store.log(websiteID: websiteID, page: nil, action: "crawl", status: "started", details: mode.title)

        var restricted = 0
        var stopped = false
        var paused = false
        while true {
            switch controls[websiteID] ?? .run {
            case .pause: paused = true
            case .stop: stopped = true
            case .run: break
            }
            if paused || stopped { break }
            let processed = (try? await store.processedCount(websiteID: websiteID, generation: site.generation)) ?? 0
            if processed >= config.maxPages, mode != .retryFailed {
                let skipped = (try? await store.setStatus(.skipped, websiteID: websiteID, where: [.queued], message: "Not crawled: page limit (\(config.maxPages)) reached")) ?? 0
                if skipped > 0 { job.limitReached = true; restricted += skipped; job.skipped += skipped }
                break
            }
            let batch = (try? await store.claim(websiteID: websiteID, limit: max(1, min(config.concurrency, config.maxPages - processed)))) ?? []
            if batch.isEmpty { break }
            let generation = site.generation
            await withTaskGroup(of: (Outcome, Int).self) { group in
                for page in batch {
                    group.addTask { [self] in await self.process(page, context, generation: generation) }
                }
                for await (outcome, discovered) in group {
                    job.discovered += discovered
                    switch outcome {
                    case .indexed: job.processed += 1
                    case .unchanged: job.unchanged += 1
                    case .failed: job.failed += 1
                    case .removed: job.removed += 1
                    case .skipped(let r): job.skipped += 1; if r { restricted += 1 }
                    }
                }
            }
            try? await store.saveJob(job)
            let snapshot = job
            await emit(websiteID) {
                $0.discovered = snapshot.discovered; $0.indexed = snapshot.processed; $0.unchanged = snapshot.unchanged
                $0.failed = snapshot.failed; $0.skipped = snapshot.skipped
                $0.processed = snapshot.processed + snapshot.unchanged + snapshot.failed + snapshot.skipped
            }
        }

        // Pages that disappeared from the website (only when the whole site was walked).
        if !stopped, !paused, mode == .full || mode == .sync, !job.limitReached, config.deleteRemovedPages {
            for var page in (try? await store.unseenIndexedPages(websiteID: websiteID, generation: site.generation)) ?? [] {
                try? await removeIndex(of: &page)
                page.status = .removed
                page.errorMessage = "No longer found on the website"
                try? await store.update(page)
                job.removed += 1
                await store.log(websiteID: websiteID, page: page, action: "remove", status: "removed")
            }
        }
        let depthSkipped = depthLimited[websiteID]?.count ?? 0
        if depthSkipped > 0 { restricted += depthSkipped }

        site = (try? await store.website(websiteID)) ?? site
        site.lastCrawlAt = Date()
        var notes: [String] = []
        if job.limitReached { notes.append("page limit of \(config.maxPages) reached") }
        if depthSkipped > 0 { notes.append("\(depthSkipped) link(s) beyond the maximum depth of \(config.maxDepth)") }
        if restricted - depthSkipped > 0 { notes.append("\(restricted - depthSkipped) page(s) skipped by limits or robots.txt") }
        if job.failed > 0 { notes.append("\(job.failed) page(s) failed") }
        if stopped {
            _ = try? await store.setStatus(.queued, websiteID: websiteID, where: [.fetching])
            site.status = .stopped
            site.statusMessage = "Stopped by the user."
        } else if paused {
            _ = try? await store.setStatus(.queued, websiteID: websiteID, where: [.fetching])
            site.status = .paused
            site.statusMessage = "Paused — resume to continue."
        } else if job.processed + job.unchanged == 0, job.failed > 0 {
            site.status = .failed
            site.statusMessage = "No page could be crawled. " + notes.joined(separator: "; ")
        } else {
            // Never report "complete" when limits or restrictions prevented full coverage.
            site.status = restricted > 0 || job.failed > 0 ? .partial : .completed
            site.lastSuccessAt = Date()
            site.statusMessage = notes.isEmpty ? "All discovered pages were processed." : "Incomplete: " + notes.joined(separator: "; ") + "."
        }
        try? await store.save(site)
        job.status = site.status.rawValue
        job.completedAt = Date()
        job.notes = site.statusMessage
        try? await store.saveJob(job)
        await store.log(websiteID: websiteID, page: nil, action: "crawl", status: site.status.rawValue, details: site.statusMessage)
        let final = site
        await emit(websiteID) { $0.status = final.status; $0.message = final.statusMessage; $0.currentURL = nil }
        log.info("crawl \(mode.title) finished: \(site.status.rawValue) indexed=\(job.processed) unchanged=\(job.unchanged) failed=\(job.failed) skipped=\(job.skipped)")
    }

    /// sitemap.xml, sitemap indexes and robots.txt sitemap declarations.
    private func discoverSitemaps(_ c: Context, robots: RobotsPolicy, generation: Int) async -> Int {
        var queue = robots.sitemaps
        if let defaultSitemap = URL(string: "/sitemap.xml", relativeTo: c.site.rootURL)?.absoluteURL { queue.append(defaultSitemap) }
        var seen = Set<String>()
        var discovered = 0
        var fetchedFiles = 0
        while let sitemap = queue.first, fetchedFiles < 25 {
            queue.removeFirst()
            guard seen.insert(sitemap.absoluteString).inserted, let host = sitemap.host, c.scope.hostAllowed(host),
                  (try? c.validator.validate(sitemap)) != nil else { continue }
            fetchedFiles += 1
            guard let r = try? await c.fetcher.fetch(sitemap, maxBytes: 20 * 1_048_576, accept: "application/xml,text/xml,text/plain", retries: 1),
                  r.status == 200 else { continue }
            let parsed = SitemapParser.parse(r.data)
            queue += parsed.sitemaps
            for entry in parsed.pages.prefix(c.site.configuration.maxPages * 2) {
                guard let url = URLNormalizer.normalize(entry.url) else { continue }
                switch c.scope.classify(url) {
                case .page:
                    if (try? await store.enqueue(websiteID: c.site.id, url: url.absoluteString, depth: 1, via: "sitemap", kind: .page, generation: generation)) == true { discovered += 1 }
                case .document:
                    if (try? await store.enqueue(websiteID: c.site.id, url: url.absoluteString, depth: 1, via: "sitemap", kind: .document, generation: generation)) == true { discovered += 1 }
                case .skip: continue
                }
            }
        }
        return discovered
    }

    /// Per-website rate limit: requests start at least `delay` apart.
    private func waitTurn(_ websiteID: UUID, delay: Duration) async {
        let now = ContinuousClock.now
        let slot = max(now, nextRequestAt[websiteID] ?? now)
        nextRequestAt[websiteID] = slot.advanced(by: delay)
        if slot > now { try? await Task.sleep(until: slot) }
    }

    private func enqueueLinks(_ links: [URL], from page: WebsitePage, _ c: Context, generation: Int) async -> Int {
        var discovered = 0
        var seen = Set<String>()
        for link in links {
            guard let url = URLNormalizer.normalize(link), seen.insert(url.absoluteString).inserted, url.absoluteString != page.url else { continue }
            let decision = c.scope.classify(url)
            let kind: WebsitePage.Kind
            switch decision {
            case .page: kind = .page
            case .document: kind = .document
            case .skip: continue
            }
            guard page.depth + 1 <= c.site.configuration.maxDepth else {
                depthLimited[c.site.id, default: []].insert(url.absoluteString)
                continue
            }
            if (try? await store.enqueue(websiteID: c.site.id, url: url.absoluteString, depth: page.depth + 1, via: "link", kind: kind, generation: generation)) == true {
                discovered += 1
            }
        }
        return discovered
    }

    /// Short blocks repeated on many pages (navigation remnants, footers) are dropped.
    private func removeRepeatedBlocks(_ blocks: [ContentBlock], websiteID: UUID) -> [ContentBlock] {
        var counts = repeatedBlocks[websiteID] ?? [:]
        var output: [ContentBlock] = []
        for block in blocks {
            switch block {
            case .paragraph, .list, .image:
                let md = block.markdown
                guard md.count <= 300 else { output.append(block); continue }
                let key = md.hashValue
                let seen = counts[key, default: 0]
                counts[key] = seen + 1
                if seen < 3 { output.append(block) }
            default:
                output.append(block)
            }
        }
        repeatedBlocks[websiteID] = counts
        return output
    }

    private static func sha256(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    private func process(_ original: WebsitePage, _ c: Context, generation: Int) async -> (Outcome, Int) {
        var page = original
        page.seenGeneration = generation
        page.lastCrawledAt = Date()
        page.attempts += 1
        page.errorMessage = nil
        await emit(c.site.id) { $0.currentURL = original.url }
        var discovered = 0

        func finish(_ status: WebsitePage.Status, _ outcome: Outcome, error: String? = nil) async -> (Outcome, Int) {
            page.status = status
            page.errorMessage = error
            try? await store.update(page)
            await store.log(websiteID: c.site.id, page: page, action: "process", status: status.rawValue, details: error)
            return (outcome, discovered)
        }

        guard let url = URL(string: page.url) else { return await finish(.failed, .failed, error: "Invalid URL") }
        do {
            try await Task.detached { try c.validator.validate(url) }.value
        } catch {
            return await finish(.failed, .failed, error: error.localizedDescription)
        }
        if !c.robots.allows(url) { return await finish(.skipped, .skipped(restricted: true), error: "Disallowed by robots.txt") }

        await waitTurn(c.site.id, delay: c.delay)
        let isDocument = page.kind == .document
        let maxBytes = isDocument ? c.site.configuration.maxDownloadMB * 1_048_576 : 8 * 1_048_576
        let conditional = !c.force && page.documentID != nil
        let result: FetchResult
        do {
            result = try await c.fetcher.fetch(url, etag: conditional ? page.etag : nil, lastModified: conditional ? page.lastModified : nil, maxBytes: maxBytes,
                                               accept: isDocument ? "*/*" : "text/html,application/xhtml+xml;q=0.9,*/*;q=0.5")
        } catch let error as FetchError {
            if case .tooLarge = error { return await finish(.skipped, .skipped(restricted: true), error: error.localizedDescription) }
            return await finish(.failed, .failed, error: error.localizedDescription)
        } catch {
            return await finish(.failed, .failed, error: error.localizedDescription)
        }
        page.httpStatus = result.status
        if result.notModified { return await finish(.unchanged, .unchanged) }
        if result.status == 404 || result.status == 410 {
            if page.documentID != nil || original.status.isIndexed {
                // Indexed before, gone now: removed from the website.
                if c.site.configuration.deleteRemovedPages { try? await removeIndex(of: &page) }
                return await finish(.removed, .removed, error: "No longer on the website (HTTP \(result.status))")
            }
            return await finish(.failed, .failed, error: "HTTP \(result.status) — page not found (broken link)")
        }
        guard result.status == 200 else { return await finish(.failed, .failed, error: "HTTP \(result.status)") }
        page.etag = result.etag
        page.lastModified = result.lastModified
        page.contentBytes = result.data.count

        // A redirect to another page of the site: index it under its final URL only once.
        if let final = URLNormalizer.normalize(result.url), final.absoluteString != page.url {
            page.canonicalURL = final.absoluteString
            if let existing = try? await store.page(websiteID: c.site.id, url: final.absoluteString), existing.status.isIndexed {
                return await finish(.skipped, .skipped(restricted: false), error: "Redirects to \(final.absoluteString) (already indexed)")
            }
        }

        let ext = (url.path as NSString).pathExtension.lowercased()
        let type = result.contentType
        let looksHTML = type.contains("html") || (type.isEmpty && String(decoding: result.data.prefix(200), as: UTF8.self).lowercased().contains("<html"))
        do {
            if looksHTML, !isDocument {
                let step = try await processHTML(&page, result, c, generation: generation, discovered: &discovered)
                return await finish(step.status, step.outcome, error: step.error)
            }
            let docExt = Self.documentExtension(contentType: type) ?? (CrawlScope.documentExtensions.contains(ext) ? ext : nil)
            guard let docExt else { return await finish(.skipped, .skipped(restricted: false), error: "Unsupported content type \(type.isEmpty ? "(none)" : type)") }
            guard c.site.configuration.includeDocuments, c.scope.allowedExtensions.contains(docExt) else {
                return await finish(.skipped, .skipped(restricted: true), error: "Linked document (.\(docExt)) — document crawling is off")
            }
            page.kind = .document
            let step = try await processDocument(&page, result, ext: docExt, c)
            return await finish(step.status, step.outcome, error: step.error)
        } catch {
            return await finish(.failed, .failed, error: error.localizedDescription)
        }
    }

    private typealias Step = (status: WebsitePage.Status, outcome: Outcome, error: String?)

    private func processHTML(_ page: inout WebsitePage, _ result: FetchResult, _ c: Context, generation: Int, discovered: inout Int) async throws -> Step {
        let baseURL = URL(string: page.url) ?? result.url
        var extracted = HTMLContentExtractor.extract(html: HTTPPageFetcher.decodeText(result.data, contentType: result.contentType), url: result.url)
        let config = c.site.configuration
        var rendered = false
        if let renderer, config.rendering == .always || (config.rendering == .auto && extracted.looksLikeScriptShell) {
            let (html, finalURL) = try await renderer(baseURL, c.allow, !config.approvedInternalHosts.isEmpty)
            extracted = HTMLContentExtractor.extract(html: html, url: finalURL)
            rendered = true
        }
        if !extracted.noFollow {
            discovered += await enqueueLinks(extracted.links, from: page, c, generation: generation)
        }
        page.title = extracted.title.isEmpty ? page.url : extracted.title
        page.description = extracted.metaDescription
        page.h1 = extracted.h1
        page.language = extracted.language
        page.publishedAt = extracted.publishedAt ?? extracted.modifiedAt
        // Canonical URL pointing to another page of the site: index the canonical page instead.
        if let canonical = extracted.canonicalURL.flatMap(URLNormalizer.normalize), canonical.absoluteString != page.url,
           let host = canonical.host, c.scope.hostAllowed(host) {
            page.canonicalURL = canonical.absoluteString
            if (try? await store.enqueue(websiteID: c.site.id, url: canonical.absoluteString, depth: page.depth, via: "canonical", kind: .page, generation: generation)) == true {
                discovered += 1
            }
            try? await removeIndex(of: &page)
            return (.skipped, .skipped(restricted: false), "Duplicate of its canonical page \(canonical.absoluteString)")
        }
        if extracted.noIndex {
            try? await removeIndex(of: &page)
            return (.skipped, .skipped(restricted: true), "The page asks not to be indexed (noindex)")
        }
        if !config.preferredLanguages.isEmpty, let lang = extracted.language, !config.preferredLanguages.contains(where: { lang.hasPrefix($0.lowercased()) }) {
            return (.skipped, .skipped(restricted: false), "Language \(lang) is not in the preferred languages")
        }
        let blocks = removeRepeatedBlocks(extracted.blocks, websiteID: c.site.id)
        let chunks = SemanticChunker.chunks(blocks)
        guard !chunks.isEmpty else {
            let hint = extracted.looksLikeScriptShell && !rendered ? " The page needs JavaScript — enable browser rendering." : ""
            return (.skipped, .skipped(restricted: false), "No readable content." + hint)
        }
        let hash = Self.sha256(Data(extracted.mainText.utf8))
        if !c.force, hash == page.contentHash, page.documentID != nil {
            return (.unchanged, .unchanged, nil)
        }
        if let duplicate = try? await store.indexedPage(websiteID: c.site.id, contentHash: hash, excluding: page.id) {
            try? await removeIndex(of: &page)
            page.contentHash = hash
            return (.skipped, .skipped(restricted: false), "Same content as \(duplicate.url)")
        }
        let indexed = try await knowledgeProvider().indexWebDocument(
            kb: c.kb, replacing: page.documentID, title: page.title ?? page.url, url: page.canonicalURL ?? page.url, contentHash: hash, chunks: chunks,
            metadata: metadata(page, c, type: rendered ? "html-rendered" : "html"))
        page.documentID = indexed.documentID
        page.chunkCount = indexed.chunkCount
        page.contentHash = hash
        return (.indexed, .indexed, nil)
    }

    private func processDocument(_ page: inout WebsitePage, _ result: FetchResult, ext: String, _ c: Context) async throws -> Step {
        let hash = Self.sha256(result.data)
        if !c.force, hash == page.contentHash, page.documentID != nil { return (.unchanged, .unchanged, nil) }
        if ["xls", "ppt"].contains(ext) {
            return (.skipped, .skipped(restricted: false), "Legacy .\(ext) files cannot be read locally — publish them as .\(ext)x")
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("meetmind-crawl-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let name = (URL(string: page.url)?.deletingPathExtension().lastPathComponent).flatMap { $0.isEmpty ? nil : $0 } ?? "document"
        var file = folder.appendingPathComponent("\(name).\(ext)")
        try result.data.write(to: file)
        if ext == "doc" {
            // Word 97–2003: converted locally with macOS textutil (no scripts or macros are run).
            let txt = folder.appendingPathComponent("\(name).txt")
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/textutil")
            p.arguments = ["-convert", "txt", "-output", txt.path, file.path]
            try p.run()
            p.waitUntilExit()
            guard p.terminationStatus == 0 else { return (.failed, .failed, "Could not convert the .doc file") }
            file = txt
        }
        let parsed = try await Task.detached { try DocumentParser.parse(file) }.value
        let chunks = TextChunker.chunks(parsed.sections).map { s in
            WebChunk(text: s.text, sectionHeading: s.heading ?? s.page.map { "Page \($0)" }, parentSection: nil, kind: s.kind == .table ? .table : .text)
        }
        guard !chunks.isEmpty else { return (.skipped, .skipped(restricted: false), "No readable text in the document") }
        page.title = parsed.title.isEmpty ? name : parsed.title
        if let duplicate = try? await store.indexedPage(websiteID: c.site.id, contentHash: hash, excluding: page.id) {
            page.contentHash = hash
            return (.skipped, .skipped(restricted: false), "Same file as \(duplicate.url)")
        }
        let indexed = try await knowledgeProvider().indexWebDocument(
            kb: c.kb, replacing: page.documentID, title: page.title ?? name, url: page.url, contentHash: hash, chunks: chunks,
            metadata: metadata(page, c, type: ext))
        page.documentID = indexed.documentID
        page.chunkCount = indexed.chunkCount
        page.contentHash = hash
        return (.indexed, .indexed, nil)
    }

    private func metadata(_ page: WebsitePage, _ c: Context, type: String) -> [String: String] {
        [
            "source": "website",
            "website_id": c.site.id.uuidString,
            "website_page_id": page.id.uuidString,
            "source_url": page.url,
            "canonical_url": page.canonicalURL ?? page.url,
            "page_title": page.title ?? "",
            "crawl_timestamp": ISO8601DateFormatter().string(from: page.lastCrawledAt ?? Date()),
            "language": page.language ?? "",
            "document_type": type,
            "extraction_version": SemanticChunker.extractionVersion,
        ]
    }

    static func documentExtension(contentType: String) -> String? {
        let map: [(String, String)] = [
            ("application/pdf", "pdf"), ("wordprocessingml", "docx"), ("application/msword", "doc"), ("spreadsheetml", "xlsx"),
            ("application/vnd.ms-excel", "xls"), ("presentationml", "pptx"), ("application/vnd.ms-powerpoint", "ppt"),
            ("text/csv", "csv"), ("text/markdown", "md"), ("text/plain", "txt"), ("application/json", "json"),
            ("application/xml", "xml"), ("text/xml", "xml"),
        ]
        return map.first { contentType.contains($0.0) }?.1
    }
}

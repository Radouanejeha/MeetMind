import Foundation
import WebKit

public struct FetchResult: Sendable {
    public var url: URL                 // final URL after (validated) redirects
    public var status: Int
    public var contentType: String
    public var etag: String?
    public var lastModified: String?
    public var data: Data
    public var notModified: Bool { status == 304 }
}

public enum FetchError: Error, LocalizedError, Equatable {
    case tooLarge(Int)
    case redirectBlocked(String)
    case http(Int)
    case network(String)

    public var errorDescription: String? {
        switch self {
        case .tooLarge(let mb): "File is larger than the \(mb) MB limit"
        case .redirectBlocked(let target): "Redirect to a destination outside the approved website was blocked (\(target))"
        case .http(let s): "HTTP \(s)"
        case .network(let m): m
        }
    }
}

/// Validates every redirect: same approved website and a public address (SSRF protection).
final class RedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let allow: @Sendable (URL) -> Bool
    private let lock = NSLock()
    private var blocked: [Int: URL] = [:]

    init(allow: @escaping @Sendable (URL) -> Bool) { self.allow = allow }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard let url = request.url, allow(url) else {
            lock.withLock { blocked[task.taskIdentifier] = request.url }
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func blockedRedirect(for task: Int) -> URL? { lock.withLock { blocked.removeValue(forKey: task) } }
}

/// HTTP client for crawling: certificate validation (system default, never disabled), no cookies,
/// conditional requests, size limits, validated redirects, retries with exponential backoff.
public final class HTTPPageFetcher: Sendable {
    public static let userAgent = "Mozilla/5.0 (Macintosh; Apple Silicon Mac OS X) MeetMindBot/1.0 (+local knowledge indexer)"
    private let session: URLSession
    private let guardDelegate: RedirectGuard

    public init(allowRedirect: @escaping @Sendable (URL) -> Bool, timeout: TimeInterval = 20) {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout * 6
        config.httpMaximumConnectionsPerHost = 4
        config.httpAdditionalHeaders = ["User-Agent": Self.userAgent, "Accept-Language": "en;q=0.9, *;q=0.5"]
        guardDelegate = RedirectGuard(allow: allowRedirect)
        session = URLSession(configuration: config, delegate: guardDelegate, delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    public func fetch(_ url: URL, etag: String? = nil, lastModified: String? = nil, maxBytes: Int,
                      accept: String = "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", retries: Int = 3) async throws -> FetchResult {
        var attempt = 0
        while true {
            do {
                let result = try await fetchOnce(url, etag: etag, lastModified: lastModified, maxBytes: maxBytes, accept: accept)
                if [429, 500, 502, 503, 504].contains(result.status), attempt < retries - 1 {
                    attempt += 1
                    try await Task.sleep(for: .seconds(pow(2, Double(attempt - 1))))
                    continue
                }
                return result
            } catch let error as URLError where [.timedOut, .networkConnectionLost, .cannotConnectToHost, .dnsLookupFailed, .notConnectedToInternet].contains(error.code) {
                guard attempt < retries - 1 else { throw FetchError.network(error.localizedDescription) }
                attempt += 1
                try await Task.sleep(for: .seconds(pow(2, Double(attempt - 1))))
            }
        }
    }

    private func fetchOnce(_ url: URL, etag: String?, lastModified: String?, maxBytes: Int, accept: String) async throws -> FetchResult {
        var request = URLRequest(url: url)
        request.setValue(accept, forHTTPHeaderField: "Accept")
        if let etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        if let lastModified { request.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since") }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw FetchError.network("not an HTTP response") }
        if (300..<400).contains(http.statusCode), http.statusCode != 304 {
            let target = guardDelegate.blockedRedirect(for: bytes.task.taskIdentifier) ?? http.value(forHTTPHeaderField: "Location").flatMap { URL(string: $0, relativeTo: url) }
            bytes.task.cancel()
            throw FetchError.redirectBlocked(target?.absoluteString ?? "unknown")
        }
        if http.expectedContentLength > Int64(maxBytes) {
            bytes.task.cancel()
            throw FetchError.tooLarge(maxBytes / 1_048_576)
        }
        var data = Data()
        if http.statusCode == 200 {
            data.reserveCapacity(Int(min(max(http.expectedContentLength, 0), Int64(maxBytes))))
            for try await byte in bytes {
                data.append(byte)
                if data.count > maxBytes { bytes.task.cancel(); throw FetchError.tooLarge(maxBytes / 1_048_576) }
            }
        } else {
            bytes.task.cancel()
        }
        return FetchResult(url: http.url ?? url, status: http.statusCode,
                           contentType: (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased(),
                           etag: http.value(forHTTPHeaderField: "ETag"), lastModified: http.value(forHTTPHeaderField: "Last-Modified"), data: data)
    }

    /// Decodes an HTML/text body using the declared charset (falls back to UTF-8, then Latin-1).
    public static func decodeText(_ data: Data, contentType: String) -> String {
        if contentType.contains("charset=iso-8859-1") || contentType.contains("charset=windows-1252"),
           let s = String(data: data, encoding: .windowsCP1252) { return s }
        if let s = String(data: data, encoding: .utf8) { return s }
        return String(decoding: data, as: UTF8.self)
    }
}

// MARK: - Browser rendering (JavaScript pages)

/// Loads a page in an off-screen WebKit view and returns the rendered DOM. No cookies or storage
/// persist, images/media/fonts are not loaded, requests to private addresses are blocked, only
/// approved navigations are allowed, and every render has a hard timeout. No forms are submitted.
@MainActor
public final class BrowserRenderer: NSObject, WKNavigationDelegate {
    public static let shared = BrowserRenderer()

    private var ruleList: WKContentRuleList?
    private var mediaOnlyRuleList: WKContentRuleList?
    private var continuation: CheckedContinuation<Void, Error>?
    private var allow: (@Sendable (URL) -> Bool)?
    private var busy = false
    private var renderToken = 0

    static let mediaRules = """
    [{"trigger": {"url-filter": ".*", "resource-type": ["image", "media", "font", "svg-document", "popup"]}, "action": {"type": "block"}}]
    """

    static let blockingRules = """
    [
      {"trigger": {"url-filter": ".*", "resource-type": ["image", "media", "font", "svg-document", "popup"]}, "action": {"type": "block"}},
      {"trigger": {"url-filter": "^[a-z]+://(localhost|127\\\\.|10\\\\.|192\\\\.168\\\\.|169\\\\.254\\\\.|0\\\\.|\\\\[)"}, "action": {"type": "block"}},
      {"trigger": {"url-filter": "^[a-z]+://172\\\\.(1[6-9]|2[0-9]|3[01])\\\\."}, "action": {"type": "block"}}
    ]
    """

    /// - Parameter allow: approves the main-frame navigations (same website, public address).
    /// - Parameter allowPrivateNetwork: internal-network mode (administrator-approved internal hosts).
    public func render(_ url: URL, allow: @escaping @Sendable (URL) -> Bool, allowPrivateNetwork: Bool = false,
                       timeout: Duration = .seconds(20)) async throws -> (html: String, url: URL) {
        while busy { try await Task.sleep(for: .milliseconds(100)) }
        busy = true
        defer { busy = false }
        if ruleList == nil {
            ruleList = try? await WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "meetmind-crawler", encodedContentRuleList: Self.blockingRules)
            mediaOnlyRuleList = try? await WKContentRuleListStore.default().compileContentRuleList(
                forIdentifier: "meetmind-crawler-media", encodedContentRuleList: Self.mediaRules)
        }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.mediaTypesRequiringUserActionForPlayback = .all
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        if let rules = allowPrivateNetwork ? mediaOnlyRuleList : ruleList { config.userContentController.add(rules) }
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 1280, height: 1000), configuration: config)
        webView.customUserAgent = HTTPPageFetcher.userAgent
        webView.navigationDelegate = self
        self.allow = allow
        defer { webView.stopLoading(); webView.navigationDelegate = nil; self.allow = nil }

        let deadline = ContinuousClock.now.advanced(by: timeout)
        renderToken += 1
        let token = renderToken
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            self.continuation = c
            webView.load(URLRequest(url: url, timeoutInterval: 20))
            Task { @MainActor [weak self] in
                try? await Task.sleep(until: deadline)
                guard let self, self.renderToken == token, let pending = self.continuation else { return }
                self.continuation = nil
                pending.resume(throwing: FetchError.network("Rendering timed out"))
            }
        }
        // Wait until the rendered text stops growing (client-side content loading).
        var lastLength = -1
        var stable = 0
        while ContinuousClock.now < deadline, stable < 2 {
            try await Task.sleep(for: .milliseconds(400))
            let length = (try? await webView.evaluateJavaScript("document.body ? document.body.innerText.length : 0")) as? Int ?? 0
            stable = length == lastLength && length > 0 ? stable + 1 : 0
            lastLength = length
        }
        let html = (try? await webView.evaluateJavaScript("document.documentElement.outerHTML")) as? String ?? ""
        return (html, webView.url ?? url)
    }

    public func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard navigationAction.targetFrame?.isMainFrame != false else { return .allow }   // subframes are blocked by rules/no-op
        guard let url = navigationAction.request.url else { return .cancel }
        if url.scheme == "about" { return .allow }
        if navigationAction.navigationType == .formSubmitted || navigationAction.navigationType == .formResubmitted { return .cancel }
        return (allow?(url) ?? false) ? .allow : .cancel
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        continuation?.resume(); continuation = nil
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        continuation?.resume(throwing: FetchError.network(error.localizedDescription)); continuation = nil
    }

    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        continuation?.resume(throwing: FetchError.network(error.localizedDescription)); continuation = nil
    }
}

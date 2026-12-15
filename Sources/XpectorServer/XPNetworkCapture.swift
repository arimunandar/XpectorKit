import Foundation
import XpectorKit

public final class XPNetworkCapture: @unchecked Sendable {
    public static let shared = XPNetworkCapture()

    var onEntry: ((XPNetworkEntry) -> Void)?

    private let lock = NSLock()
    private var _buffer: [XPNetworkEntry] = []
    private var _isCapturing = false
    private static let maxBufferSize = 200

    private init() {}

    func start() {
        lock.lock()
        guard !_isCapturing else { lock.unlock(); return }
        _isCapturing = true
        lock.unlock()
    }

    func stop() {
        lock.lock()
        _isCapturing = false
        lock.unlock()
    }

    public func monitoredSession(
        configuration: URLSessionConfiguration = .default,
        delegate: URLSessionDelegate? = nil,
        delegateQueue: OperationQueue? = nil
    ) -> XPMonitoredSession {
        return XPMonitoredSession(configuration: configuration, capture: self)
    }

    /// Header names whose values are credentials/secrets and must never leave the
    /// device in captured traffic.
    private static let sensitiveHeaderKeys: Set<String> = [
        "authorization", "proxy-authorization", "authentication",
        "cookie", "set-cookie",
        "x-api-key", "api-key", "apikey",
        "x-auth-token", "x-access-token", "x-csrf-token", "x-xsrf-token",
    ]

    /// Replaces the value of any sensitive header with `<redacted>` so bearer
    /// tokens, cookies, and API keys are not exposed to a connected inspector.
    static func redactHeaders(_ headers: [String: String]) -> [String: String] {
        var out = headers
        for key in out.keys where sensitiveHeaderKeys.contains(key.lowercased()) {
            out[key] = "<redacted>"
        }
        return out
    }

    /// Substrings (matched against a normalised, alphanumeric-only key) that mark
    /// a field as a credential/secret to mask in body previews, form fields, and
    /// URL query parameters. "Contains" matching is deliberately broad — a debug
    /// redactor should over-mask rather than leak (e.g. `userPassword`,
    /// `X-Auth-Token`, `refresh_token` all match).
    private static let sensitiveKeyNeedles = [
        "password", "passwd", "pwd", "passphrase",
        "secret", "token", "apikey", "authorization",
        "credential", "privatekey", "clientsecret",
        "otp", "pin", "cvv", "ssn",
        "sessionid", "sessiontoken", "accesstoken", "refreshtoken", "idtoken",
        "authtoken", "csrf", "xsrf",
    ]

    /// True if `key` names a credential/secret. Normalises by lowercasing and
    /// stripping non-alphanumerics so `access_token`, `accessToken`, and
    /// `Access-Token` all collapse to the same needle.
    static func isSensitiveFieldName(_ key: String) -> Bool {
        let norm = key.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
        let normalized = String(String.UnicodeScalarView(norm))
        return sensitiveKeyNeedles.contains { normalized.contains($0) }
    }

    /// Recursively masks the values of sensitive keys in a parsed JSON object,
    /// regardless of value type (string, number, bool, object, array) — closing
    /// the gap where a regex only caught quoted string values.
    private static func redactJSONValue(_ value: Any) -> Any {
        if let dict = value as? [String: Any] {
            var out: [String: Any] = [:]
            for (k, v) in dict {
                out[k] = isSensitiveFieldName(k) ? "<redacted>" : redactJSONValue(v)
            }
            return out
        }
        if let arr = value as? [Any] {
            return arr.map { redactJSONValue($0) }
        }
        return value
    }

    private static let formFieldRedactionRules: [(regex: NSRegularExpression, template: String)] = {
        var rules: [(NSRegularExpression, String)] = []
        // Fallback for non-JSON / truncated bodies: mask form & query style
        // `key=value`, plus JSON string AND scalar values (number/bool/null).
        // All needles share one alternation per pattern: bodies run to 256 KB, and
        // one regex pass per needle (48 passes) took ~0.4 s on such a body.
        let needles = sensitiveKeyNeedles.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
        if let r = try? NSRegularExpression(
            pattern: "(\"[^\"]*(?:\(needles))[^\"]*\"\\s*:\\s*)(\"[^\"]*\"|-?\\d+(?:\\.\\d+)?|true|false|null)",
            options: [.caseInsensitive]) {
            rules.append((r, "$1\"<redacted>\""))
        }
        if let r = try? NSRegularExpression(
            pattern: "([?&;]?\\b[\\w-]*(?:\(needles))[\\w-]*=)[^&\\s\"]*",
            options: [.caseInsensitive]) {
            rules.append((r, "$1<redacted>"))
        }
        return rules
    }()

    /// Masks the values of sensitive fields inside a captured body preview so
    /// passwords/tokens/secrets in JSON or form payloads aren't exposed to an
    /// inspector (LAN or cloud). Prefers a structural JSON walk (covers nested /
    /// non-string values); falls back to regex for non-JSON or truncated bodies.
    static func redactBody(_ body: String?) -> String? {
        guard let body, !body.isEmpty else { return body }
        if let data = body.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]),
           let redactedData = try? JSONSerialization.data(
               withJSONObject: redactJSONValue(parsed),
               options: [.fragmentsAllowed, .sortedKeys]),
           let out = String(data: redactedData, encoding: .utf8) {
            return out
        }
        var out = body
        for rule in formFieldRedactionRules {
            let range = NSRange(out.startIndex..<out.endIndex, in: out)
            out = rule.regex.stringByReplacingMatches(
                in: out, options: [], range: range, withTemplate: rule.template)
        }
        return out
    }

    /// Masks sensitive query-parameter values in a URL (e.g. signed-URL tokens,
    /// `?access_token=…`) so they don't leak to an inspector. Leaves the path and
    /// non-sensitive params intact. Returns the input unchanged if it can't be
    /// parsed as a URL with a query.
    static func redactURL(_ urlString: String) -> String {
        guard var components = URLComponents(string: urlString),
              let items = components.queryItems, !items.isEmpty else { return urlString }
        components.queryItems = items.map { item in
            isSensitiveFieldName(item.name)
                ? URLQueryItem(name: item.name, value: "<redacted>")
                : item
        }
        return components.string ?? urlString
    }

    /// Returns a copy of `entry` with credentials/secrets masked. Applied where
    /// data leaves the device or the LAN: the cloud relay and the agent API.
    /// The buffer, the LAN viewer and the on-device inspector stay raw, so a
    /// cURL command copied from them replays with the real token.
    public static func redactedEntry(_ entry: XPNetworkEntry) -> XPNetworkEntry {
        XPNetworkEntry(
            id: entry.id,
            url: redactURL(entry.url),
            method: entry.method,
            statusCode: entry.statusCode,
            requestHeaders: redactHeaders(entry.requestHeaders),
            responseHeaders: redactHeaders(entry.responseHeaders),
            requestBodyPreview: redactBody(entry.requestBodyPreview),
            responseBodyPreview: redactBody(entry.responseBodyPreview),
            durationMs: entry.durationMs,
            bytesReceived: entry.bytesReceived,
            error: entry.error,
            timestamp: entry.timestamp
        )
    }

    public func record(_ entry: XPNetworkEntry) {
        lock.lock()
        guard _isCapturing else { lock.unlock(); return }
        // Store raw — egress paths (`onEntry`, `recentEntries`) redact instead.
        _buffer.append(entry)
        if _buffer.count > Self.maxBufferSize {
            _buffer.removeFirst(_buffer.count - Self.maxBufferSize)
        }
        let callback = onEntry
        let observers = Array(_observers.values)
        lock.unlock()

        callback?(entry)
        for observe in observers { observe(entry) }
    }

    func recentEntries(limit: Int = 50, domainFilter: String? = nil) -> [XPNetworkEntry] {
        lock.lock()
        var entries = _buffer
        lock.unlock()

        if let filter = domainFilter, !filter.isEmpty {
            entries = entries.filter { entry in
                guard let host = URL(string: entry.url)?.host else { return false }
                return host.contains(filter)
            }
        }

        if entries.count > limit {
            entries = Array(entries.suffix(limit))
        }

        return entries
    }

    // MARK: - In-app inspector access (raw, on-device only)

    private var _observers: [UUID: (XPNetworkEntry) -> Void] = [:]

    /// Snapshot of all buffered requests, oldest first. Unredacted — for the
    /// on-device inspector UI only.
    public func liveEntries() -> [XPNetworkEntry] {
        lock.lock()
        defer { lock.unlock() }
        return _buffer
    }

    /// Register a callback fired (on the recording thread) for each new request.
    /// Returns a token to pass to `removeObserver`.
    @discardableResult
    public func addObserver(_ callback: @escaping (XPNetworkEntry) -> Void) -> UUID {
        let id = UUID()
        lock.lock()
        _observers[id] = callback
        lock.unlock()
        return id
    }

    public func removeObserver(_ id: UUID) {
        lock.lock()
        _observers.removeValue(forKey: id)
        lock.unlock()
    }

    /// Ensure capture is on (no-op if already running). Lets the in-app
    /// inspector work even if the host never started the full server.
    public func ensureCapturing() {
        start()
    }

    public func clearBuffer() {
        lock.lock()
        _buffer.removeAll()
        lock.unlock()
    }
}

// MARK: - Monitored Session

public final class XPMonitoredSession: @unchecked Sendable {
    private let session: URLSession
    private let collector: XPDataCollector
    private let capture: XPNetworkCapture

    init(configuration: URLSessionConfiguration, capture: XPNetworkCapture) {
        self.capture = capture
        // When auto-interception is active it injects XPURLProtocolInterceptor
        // into the `.default`/`.ephemeral` configs a monitored session is built
        // from — so the interceptor already captures every request here. Letting
        // the delegate record too would log each request twice. Defer to the
        // interceptor (it captures richer data: larger body limits + stream
        // bodies) and only record from the delegate when no interceptor is in
        // the config, so a monitored session is always captured exactly once.
        let intercepted = (configuration.protocolClasses ?? []).contains { $0 == XPURLProtocolInterceptor.self }
        self.collector = XPDataCollector(capture: capture, records: !intercepted)
        self.session = URLSession(configuration: configuration, delegate: collector, delegateQueue: nil)
    }

    @discardableResult
    public func dataTask(with url: URL, completionHandler: @escaping @Sendable (Data?, URLResponse?, (any Error)?) -> Void) -> URLSessionDataTask {
        let params = XPNetworkThrottleManager.shared.currentParams()
        if params.lossRate >= 1.0 || (params.lossRate > 0 && Double.random(in: 0..<1) < params.lossRate) {
            let error = URLError(.notConnectedToInternet)
            recordThrottledEntry(url: url.absoluteString, method: "GET", error: error)
            DispatchQueue.global().async { completionHandler(nil, nil, error) }
            return session.dataTask(with: url)
        }
        let task = session.dataTask(with: url)
        collector.noteStart(for: task.taskIdentifier)
        collector.registerCompletion(for: task.taskIdentifier, handler: completionHandler)
        if params.delayMs > 0 {
            collector.setDelay(for: task.taskIdentifier, delayMs: params.delayMs)
        }
        return task
    }

    @discardableResult
    public func dataTask(with request: URLRequest, completionHandler: @escaping @Sendable (Data?, URLResponse?, (any Error)?) -> Void) -> URLSessionDataTask {
        let params = XPNetworkThrottleManager.shared.currentParams()
        if params.lossRate >= 1.0 || (params.lossRate > 0 && Double.random(in: 0..<1) < params.lossRate) {
            let error = URLError(.notConnectedToInternet)
            recordThrottledEntry(url: request.url?.absoluteString ?? "unknown", method: request.httpMethod ?? "GET", error: error)
            DispatchQueue.global().async { completionHandler(nil, nil, error) }
            return session.dataTask(with: request)
        }
        let task = session.dataTask(with: request)
        collector.noteStart(for: task.taskIdentifier)
        collector.registerCompletion(for: task.taskIdentifier, handler: completionHandler)
        if params.delayMs > 0 {
            collector.setDelay(for: task.taskIdentifier, delayMs: params.delayMs)
        }
        return task
    }

    public func dataTask(with url: URL) -> URLSessionDataTask {
        let task = session.dataTask(with: url)
        collector.noteStart(for: task.taskIdentifier)
        return task
    }

    public func dataTask(with request: URLRequest) -> URLSessionDataTask {
        let task = session.dataTask(with: request)
        collector.noteStart(for: task.taskIdentifier)
        return task
    }

    public var configuration: URLSessionConfiguration { session.configuration }

    public func invalidateAndCancel() { session.invalidateAndCancel() }
    public func finishTasksAndInvalidate() { session.finishTasksAndInvalidate() }

    private func recordThrottledEntry(url: String, method: String, error: URLError) {
        let entry = XPNetworkEntry(
            url: url,
            method: method,
            statusCode: 0,
            requestHeaders: [:],
            responseHeaders: [:],
            requestBodyPreview: nil,
            responseBodyPreview: nil,
            durationMs: 0,
            bytesReceived: 0,
            error: error.localizedDescription,
            timestamp: Date()
        )
        capture.record(entry)
    }
}

// MARK: - Data Collector Delegate

private final class XPDataCollector: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private weak var capture: XPNetworkCapture?
    /// False when an injected URLProtocol interceptor already records this
    /// session's traffic — the delegate then only handles body/completion
    /// plumbing and skips recording to avoid a duplicate entry.
    private let records: Bool

    private let lock = NSLock()
    private var bodies: [Int: Data] = [:]
    private var completions: [Int: (Data?, URLResponse?, (any Error)?) -> Void] = [:]
    private var delays: [Int: Double] = [:]
    /// Task durations from `didFinishCollecting`, consumed when the task
    /// completes. URLSession skips metrics for some early failures, so this is
    /// an enrichment — never the trigger for recording an entry.
    private var metricDurations: [Int: Double] = [:]
    private var starts: [Int: CFAbsoluteTime] = [:]

    init(capture: XPNetworkCapture, records: Bool = true) {
        self.capture = capture
        self.records = records
        super.init()
    }

    /// Stamp a task's start so its duration survives a failure URLSession
    /// never collected metrics for.
    func noteStart(for taskId: Int) {
        lock.lock()
        starts[taskId] = CFAbsoluteTimeGetCurrent()
        lock.unlock()
    }

    func registerCompletion(for taskId: Int, handler: @escaping (Data?, URLResponse?, (any Error)?) -> Void) {
        lock.lock()
        completions[taskId] = handler
        lock.unlock()
    }

    func setDelay(for taskId: Int, delayMs: Double) {
        lock.lock()
        delays[taskId] = delayMs
        lock.unlock()
    }

    // MARK: - URLSessionDataDelegate

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        var existing = bodies[dataTask.taskIdentifier] ?? Data()
        if existing.count < 8192 {
            existing.append(data.prefix(8192 - existing.count))
        }
        bodies[dataTask.taskIdentifier] = existing
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        lock.lock()
        let body = bodies.removeValue(forKey: task.taskIdentifier)
        let completion = completions.removeValue(forKey: task.taskIdentifier)
        let delayMs = delays.removeValue(forKey: task.taskIdentifier)
        let metricMs = metricDurations.removeValue(forKey: task.taskIdentifier)
        let start = starts.removeValue(forKey: task.taskIdentifier)
        lock.unlock()

        // Record here rather than in `didFinishCollecting`: this callback fires
        // for every outcome, so a request that failed, timed out, or was
        // cancelled is captured even when URLSession collected no metrics for
        // it. Ahead of the completion handler, which may tear the caller down.
        let durationMs = metricMs ?? start.map { (CFAbsoluteTimeGetCurrent() - $0) * 1000.0 } ?? 0
        record(task: task, body: body, error: error, durationMs: durationMs)

        if let delayMs, delayMs > 0 {
            DispatchQueue.global().asyncAfter(deadline: .now() + delayMs / 1000.0) {
                completion?(body, task.response, error)
            }
        } else {
            completion?(body, task.response, error)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        lock.lock()
        metricDurations[task.taskIdentifier] = metrics.taskInterval.duration * 1000.0
        lock.unlock()
    }

    private func record(task: URLSessionTask, body: Data?, error: (any Error)?, durationMs: Double) {
        // An injected interceptor already recorded this request — don't duplicate.
        guard records else { return }

        guard let capture, let request = task.currentRequest ?? task.originalRequest,
              let url = request.url else { return }

        let response = task.response as? HTTPURLResponse
        let requestHeaders = request.allHTTPHeaderFields ?? [:]
        let responseHeaders: [String: String]
        if let fields = response?.allHeaderFields as? [String: String] {
            responseHeaders = fields
        } else {
            responseHeaders = [:]
        }

        var requestBodyPreview: String?
        if let httpBody = request.httpBody, httpBody.count > 0 {
            requestBodyPreview = String(data: httpBody.prefix(4096), encoding: .utf8)
        }

        let entry = XPNetworkEntry(
            url: url.absoluteString,
            method: request.httpMethod ?? "GET",
            statusCode: response?.statusCode ?? 0,
            requestHeaders: requestHeaders,
            responseHeaders: responseHeaders,
            requestBodyPreview: requestBodyPreview,
            responseBodyPreview: Self.bodyPreview(body, responseHeaders: responseHeaders),
            durationMs: durationMs,
            bytesReceived: task.countOfBytesReceived,
            // The delegate's error is authoritative; `task.error` is a fallback
            // for the paths that reach here without one.
            error: (error ?? task.error)?.localizedDescription,
            timestamp: Date()
        )

        capture.record(entry)
    }

    /// Text response bodies are previewed inline; anything else is summarised by
    /// size and type so a binary payload never lands in the log.
    private static func bodyPreview(_ body: Data?, responseHeaders: [String: String]) -> String? {
        guard let data = body, data.count > 0 else { return nil }
        let contentType = responseHeaders.first { $0.key.lowercased() == "content-type" }?.value.lowercased() ?? ""
        let isText = contentType.contains("json") || contentType.contains("text")
            || contentType.contains("xml") || contentType.contains("html")
        guard isText else { return "<binary \(data.count) bytes, \(contentType)>" }
        return String(data: data.prefix(8192), encoding: .utf8)
    }
}

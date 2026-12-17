import Foundation
import XpectorKit

/// One fake response: a request whose method and path match gets `body` back
/// instead of reaching the network, or the behaviour its `preset` names.
struct XPMockRule: Sendable, Equatable {
    /// Answers a rule gives besides a fixed body.
    enum Preset: String, Sendable {
        /// No response: the load fails with a timeout after `delayMs`.
        case timeout
        /// `status` with a body that is not valid JSON, for the parse-error state.
        case malformed
        /// The real server answers, `delayMs` later, for the loading state.
        case passthrough
    }

    /// Cut off mid-object, so every JSON decoder rejects it.
    static let malformedBody = Data(#"{"xpector":"malformed","#.utf8)

    let id: String
    /// Upper-cased HTTP method; nil matches any method.
    let method: String?
    /// URL path, without host or query. A trailing `*` matches every path
    /// that starts with what comes before it.
    let path: String
    let status: Int
    let body: Data
    let delayMs: Int
    var preset: Preset?
    var contentType = "application/json"
    var hits = 0

    func matches(method requestMethod: String, path requestPath: String) -> Bool {
        if let method, method != requestMethod.uppercased() { return false }
        if path.hasSuffix("*") {
            return requestPath.hasPrefix(String(path.dropLast()))
        }
        return requestPath == path
    }
}

/// The mock rules the interceptor serves.
///
/// In memory only, so a relaunch clears every rule: fixture data that stays on
/// by itself ends up in builds testers sign off on, masking the real backend.
final class XPMockStore: @unchecked Sendable {
    static let shared = XPMockStore()

    /// Response header that marks a served mock, carrying the rule id. The
    /// network log and the agent API read it to label the request MOCK.
    static let headerName = "X-Xpector-Mock"

    private let lock = NSLock()
    private var rules: [XPMockRule] = []
    private var changeHandler: (() -> Void)?

    /// Called after each change, on the changing thread. It carries no count:
    /// two changes can report out of order, so a listener reads `all()` itself.
    var onChange: (() -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return changeHandler }
        set { lock.lock(); changeHandler = newValue; lock.unlock() }
    }

    /// Adds `rule`, replacing any rule with the same id or the same method and path.
    func set(_ rule: XPMockRule) {
        lock.lock()
        rules.removeAll { $0.id == rule.id || ($0.method == rule.method && $0.path == rule.path) }
        rules.append(rule)
        lock.unlock()
        onChange?()
    }

    @discardableResult
    func remove(id: String) -> Bool {
        lock.lock()
        let before = rules.count
        rules.removeAll { $0.id == id }
        let removed = rules.count != before
        lock.unlock()
        onChange?()
        return removed
    }

    func removeAll() {
        lock.lock()
        rules.removeAll()
        lock.unlock()
        onChange?()
    }

    func all() -> [XPMockRule] {
        lock.lock()
        defer { lock.unlock() }
        return rules
    }

    /// The newest rule that matches, with its hit counted. Matches the path as
    /// the network log prints it: `URL.path` drops a trailing slash.
    func match(method: String, url: URL) -> XPMockRule? {
        let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.path ?? url.path
        lock.lock()
        defer { lock.unlock() }
        guard let index = rules.lastIndex(where: { $0.matches(method: method, path: path) }) else {
            return nil
        }
        rules[index].hits += 1
        return rules[index]
    }
}

/// The answers the on-device inspector offers for a request it captured, so a
/// tester can pick a screen state on the device without the agent API.
enum XPMockCase: CaseIterable {
    case sameResponse, empty, businessError, slow, timeout, malformed, serverError

    /// How long the slow and timeout cases wait.
    static let delayMs = 3000

    /// HTTP 200 with `status` 0 and no rows, for the empty state. `data` holds a
    /// `list` key because nearly every list endpoint nests its rows there.
    /// Same bytes as the Android inspector's and the CLI's `empty` preset.
    static let emptyBody = Data(#"{"status":0,"errorCode":null,"message":"success","data":{"list":[]}}"#.utf8)

    /// HTTP 200 with `status` 1: the app's envelope reads a non-zero status as a
    /// business error. Same bytes as the Android inspector's `bizerror` preset.
    static let businessErrorBody = Data(
        #"{"status":1,"errorCode":"500","message":"Mocked business error (code 500)","data":null}"#.utf8
    )

    var title: String {
        switch self {
        case .sameResponse: return "This response (freeze it)"
        case .empty: return "Empty list"
        case .businessError: return "Business error (status 1)"
        case .slow: return "Slow: real server after 3 s"
        case .timeout: return "Timeout after 3 s"
        case .malformed: return "Broken JSON"
        case .serverError: return "Server error 500"
        }
    }

    /// The method and path a rule for `entry` matches, as `XPMockStore.match` reads them.
    static func key(for entry: XPNetworkEntry) -> (method: String, path: String)? {
        guard let path = URLComponents(string: entry.url)?.path, !path.isEmpty else { return nil }
        return (entry.method.uppercased(), path)
    }

    /// Nil when `entry` has no path, or for `sameResponse` when the log holds
    /// only part of the body or none: replaying a cut body would fake a parse error.
    func rule(for entry: XPNetworkEntry) -> XPMockRule? {
        guard let key = Self.key(for: entry) else { return nil }
        let id = "device \(key.method) \(key.path)"
        switch self {
        case .sameResponse:
            guard entry.statusCode > 0, let text = entry.responseBodyPreview,
                  Int64(text.utf8.count) == entry.bytesReceived else { return nil }
            let contentType = entry.responseHeaders.first { $0.key.lowercased() == "content-type" }?.value
            return XPMockRule(id: id, method: key.method, path: key.path, status: entry.statusCode,
                              body: Data(text.utf8), delayMs: 0, contentType: contentType ?? "application/json")
        case .empty:
            return XPMockRule(id: id, method: key.method, path: key.path, status: 200, body: Self.emptyBody, delayMs: 0)
        case .businessError:
            return XPMockRule(id: id, method: key.method, path: key.path, status: 200,
                              body: Self.businessErrorBody, delayMs: 0)
        case .slow:
            return XPMockRule(id: id, method: key.method, path: key.path, status: 200, body: Data(),
                              delayMs: Self.delayMs, preset: .passthrough)
        case .timeout:
            return XPMockRule(id: id, method: key.method, path: key.path, status: 200, body: Data(),
                              delayMs: Self.delayMs, preset: .timeout)
        case .malformed:
            return XPMockRule(id: id, method: key.method, path: key.path, status: 200,
                              body: XPMockRule.malformedBody, delayMs: 0, preset: .malformed)
        case .serverError:
            return XPMockRule(id: id, method: key.method, path: key.path, status: 500, body: Data(), delayMs: 0)
        }
    }
}

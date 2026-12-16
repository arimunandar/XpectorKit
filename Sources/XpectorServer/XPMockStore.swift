import Foundation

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

    /// Adds `rule`, replacing any rule for the same method and path.
    func set(_ rule: XPMockRule) {
        lock.lock()
        rules.removeAll { $0.method == rule.method && $0.path == rule.path }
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

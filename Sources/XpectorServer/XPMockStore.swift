import Foundation

/// One fake response: a request whose method and path match gets `body` back
/// instead of reaching the network.
struct XPMockRule: Sendable, Equatable {
    let id: String
    /// Upper-cased HTTP method; nil matches any method.
    let method: String?
    /// URL path, without host or query. A trailing `*` matches every path
    /// that starts with what comes before it.
    let path: String
    let status: Int
    let body: Data
    let delayMs: Int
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

    /// Rule count after each change; the on-screen badge listens here.
    var onCountChange: ((Int) -> Void)?

    /// Adds `rule`, replacing any rule for the same method and path.
    func set(_ rule: XPMockRule) {
        lock.lock()
        rules.removeAll { $0.method == rule.method && $0.path == rule.path }
        rules.append(rule)
        let count = rules.count
        lock.unlock()
        onCountChange?(count)
    }

    @discardableResult
    func remove(id: String) -> Bool {
        lock.lock()
        let before = rules.count
        rules.removeAll { $0.id == id }
        let count = rules.count
        lock.unlock()
        onCountChange?(count)
        return count != before
    }

    func removeAll() {
        lock.lock()
        rules.removeAll()
        lock.unlock()
        onCountChange?(0)
    }

    func all() -> [XPMockRule] {
        lock.lock()
        defer { lock.unlock() }
        return rules
    }

    /// The newest rule that matches, with its hit counted.
    func match(method: String, url: URL) -> XPMockRule? {
        lock.lock()
        defer { lock.unlock() }
        guard let index = rules.lastIndex(where: { $0.matches(method: method, path: url.path) }) else {
            return nil
        }
        rules[index].hits += 1
        return rules[index]
    }
}

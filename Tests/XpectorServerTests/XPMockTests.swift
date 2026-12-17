import XCTest
import XpectorKit
@testable import XpectorServer

/// Mock rules answer a request with a fixture instead of the network, so a
/// screen can be built before its backend exists.
final class XPMockTests: XCTestCase {

    /// Clear of `XPConstants.simulatorPortRange` and of the other server tests' ports.
    private static let testPort: UInt16 = 51_963
    private static let clientTimeout: TimeInterval = 10

    override func tearDown() {
        XPMockStore.shared.removeAll()
        XPURLProtocolInterceptor.isActive = false
        super.tearDown()
    }

    // MARK: - Matching

    func testRuleMatchesMethodAndPath() {
        let exact = rule(method: "GET", path: "/fund/gold/list")
        XCTAssertTrue(exact.matches(method: "get", path: "/fund/gold/list"))
        XCTAssertFalse(exact.matches(method: "POST", path: "/fund/gold/list"))
        XCTAssertFalse(exact.matches(method: "GET", path: "/fund/gold/list/2"))

        let anyMethodPrefix = rule(method: nil, path: "/fund/*")
        XCTAssertTrue(anyMethodPrefix.matches(method: "POST", path: "/fund/gold/detail"))
        XCTAssertFalse(anyMethodPrefix.matches(method: "GET", path: "/stock/list"))
    }

    func testNewestRuleWinsAndSamePathReplaces() throws {
        let url = try XCTUnwrap(URL(string: "https://api.example.com/fund/gold/list?page=1"))
        XPMockStore.shared.set(rule(id: "wide", method: nil, path: "/fund/*"))
        XPMockStore.shared.set(rule(id: "first", method: "GET", path: "/fund/gold/list"))
        XPMockStore.shared.set(rule(id: "second", method: "GET", path: "/fund/gold/list"))

        XCTAssertEqual(XPMockStore.shared.all().map(\.id), ["wide", "second"])
        XCTAssertEqual(XPMockStore.shared.match(method: "GET", url: url)?.id, "second")
        XCTAssertEqual(XPMockStore.shared.all().last?.hits, 1)
    }

    func testRuleWithTheSameIdReplacesTheOldOne() {
        XPMockStore.shared.set(rule(id: "x", method: "GET", path: "/one"))
        XPMockStore.shared.set(rule(id: "x", method: "GET", path: "/two"))
        XCTAssertEqual(XPMockStore.shared.all().map(\.path), ["/two"])

        XPMockStore.shared.set(rule(id: "y", method: "GET", path: "/three"))
        XPMockStore.shared.remove(id: "x")
        XCTAssertEqual(XPMockStore.shared.all().map(\.id), ["y"])
    }

    // MARK: - Interceptor

    func testInterceptorAnswersFromTheRuleWithoutTheNetwork() throws {
        XPURLProtocolInterceptor.isActive = true
        XPMockStore.shared.set(rule(id: "gold", method: "GET", path: "/fund/gold/list",
                                    status: 201, body: #"{"items":[{"name":"Gold ETF"}]}"#))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [XPURLProtocolInterceptor.self]
        let session = URLSession(configuration: config)
        // `.invalid` never resolves, so an answer can only come from the rule.
        let url = try XCTUnwrap(URL(string: "https://api.invalid/fund/gold/list"))

        let done = expectation(description: "response")
        var result: (Data?, HTTPURLResponse?, Error?)
        session.dataTask(with: url) { data, response, error in
            result = (data, response as? HTTPURLResponse, error)
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 5)

        XCTAssertNil(result.2)
        XCTAssertEqual(result.1?.statusCode, 201)
        XCTAssertEqual(result.1?.value(forHTTPHeaderField: XPMockStore.headerName), "gold")
        XCTAssertEqual(result.0.flatMap { String(data: $0, encoding: .utf8) }, #"{"items":[{"name":"Gold ETF"}]}"#)
    }

    // MARK: - Agent API

    func testParseAcceptsJSONBodiesStringBodiesAndArrays() throws {
        let data = Data(#"[{"path":"/a","body":{"x":1}},{"method":"post","path":"/b","status":500,"delayMs":20,"body":"oops"}]"#.utf8)
        let rules = try XPHttpLogServer.parseMockRules(data)

        XCTAssertEqual(rules.count, 2)
        XCTAssertNil(rules[0].method)
        XCTAssertEqual(rules[0].status, 200)
        XCTAssertEqual(String(data: rules[0].body, encoding: .utf8), #"{"x":1}"#)
        XCTAssertEqual(rules[1].method, "POST")
        XCTAssertEqual(rules[1].status, 500)
        XCTAssertEqual(rules[1].delayMs, 20)
        XCTAssertEqual(String(data: rules[1].body, encoding: .utf8), "oops")

        XCTAssertThrowsError(try XPHttpLogServer.parseMockRules(Data(#"{"path":"no-slash","body":1}"#.utf8)))
        XCTAssertThrowsError(try XPHttpLogServer.parseMockRules(Data(#"{"path":"/a"}"#.utf8)))
    }

    func testWritesFromThisMachineWithTheHeaderChangeRules() throws {
        let server = XPHttpLogServer(port: Self.testPort, recentLogs: { [] })
        server.start()
        defer { server.stop() }

        let rule = #"{"id":"r1","path":"/fund/gold/list","body":{"items":[]}}"#
        let noHeader = try send("POST /api/mocks", body: rule)
        XCTAssertTrue(noHeader.hasPrefix("HTTP/1.1 403"), noHeader)
        XCTAssertTrue(XPMockStore.shared.all().isEmpty)

        let added = try send("POST /api/mocks", headers: ["X-Xpector-Agent: 1"], body: rule)
        XCTAssertTrue(added.hasPrefix("HTTP/1.1 200"), added)
        XCTAssertEqual(XPMockStore.shared.all().map(\.id), ["r1"])

        let listed = try send("GET /api/mocks?format=text")
        XCTAssertTrue(listed.contains("r1 * /fund/gold/list -> 200"), listed)

        let removed = try send("DELETE /api/mocks/r1", headers: ["X-Xpector-Agent: 1"])
        XCTAssertTrue(removed.hasPrefix("HTTP/1.1 200"), removed)
        XCTAssertTrue(XPMockStore.shared.all().isEmpty)
    }

    func testMockMenuRuleIsDeletedByItsPercentEncodedId() throws {
        let server = XPHttpLogServer(port: Self.testPort, recentLogs: { [] })
        server.start()
        defer { server.stop() }
        let entry = XPNetworkEntry(url: "https://api.example.com/fund/gold/list", method: "GET", statusCode: 200,
                                   requestHeaders: [:], responseHeaders: [:], requestBodyPreview: nil,
                                   responseBodyPreview: nil, durationMs: 1, bytesReceived: 0, error: nil)
        XPMockStore.shared.set(try XCTUnwrap(XPMockCase.empty.rule(for: entry)))

        let removed = try send("DELETE /api/mocks/device%20GET%20%2Ffund%2Fgold%2Flist", headers: ["X-Xpector-Agent: 1"])
        XCTAssertTrue(removed.hasPrefix("HTTP/1.1 200"), removed)
        XCTAssertTrue(XPMockStore.shared.all().isEmpty)
    }

    func testAPeerThatStallsMidRequestIsDisconnected() throws {
        let server = XPHttpLogServer(port: Self.testPort, recentLogs: { [] })
        server.start()
        defer { server.stop() }

        // Promises 10 body bytes and sends 3.
        let start = Date()
        let response = try send("POST /api/mocks", headers: ["X-Xpector-Agent: 1"], body: "abc", contentLength: 10)
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(response, "")
        XCTAssertGreaterThanOrEqual(elapsed, Double(XPHttpLogServer.requestReceiveTimeout.tv_sec) - 0.5)
        XCTAssertLessThan(elapsed, Self.clientTimeout - 1, "The server kept the stalled connection open.")
        XCTAssertTrue(XPMockStore.shared.all().isEmpty)
    }

    func testWritesFromAnotherMachineAreRefused() throws {
        let server = XPHttpLogServer(port: Self.testPort, recentLogs: { [] })
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        defer { close(fds[1]) }

        let request = XPHttpRequest(path: "/api/mocks", query: [:], method: "POST",
                                    headers: ["x-xpector-agent": "1"],
                                    body: Data(#"{"path":"/a","body":{}}"#.utf8), fromLoopback: false)
        server.serveMocks(fds[0], request)

        let response = readAll(fds[1])
        XCTAssertTrue(response.hasPrefix("HTTP/1.1 403"), response)
        XCTAssertTrue(XPMockStore.shared.all().isEmpty)
    }

    func testWritesFromAWebPageAreRefused() throws {
        let server = XPHttpLogServer(port: Self.testPort, recentLogs: { [] })
        server.start()
        defer { server.stop() }
        let rule = #"{"path":"/a","body":{}}"#

        // A page that rebinds its name to 127.0.0.1 is same-origin: it sends the
        // header without a preflight, but always with Origin and its own Host.
        let withOrigin = try send("POST /api/mocks", headers: ["X-Xpector-Agent: 1", "Origin: http://evil.example"], body: rule)
        XCTAssertTrue(withOrigin.hasPrefix("HTTP/1.1 403"), withOrigin)
        let foreignHost = try send("POST /api/mocks", host: "evil.example:\(Self.testPort)", headers: ["X-Xpector-Agent: 1"], body: rule)
        XCTAssertTrue(foreignHost.hasPrefix("HTTP/1.1 403"), foreignHost)
        XCTAssertTrue(XPMockStore.shared.all().isEmpty)

        let local = try send("POST /api/mocks", host: "127.0.0.1:\(Self.testPort)", headers: ["X-Xpector-Agent: 1"], body: rule)
        XCTAssertTrue(local.hasPrefix("HTTP/1.1 200"), local)
    }

    func testOversizeBodyIsAnswered413() throws {
        let server = XPHttpLogServer(port: Self.testPort, recentLogs: { [] })
        server.start()
        defer { server.stop() }

        let response = try send("POST /api/mocks", headers: ["X-Xpector-Agent: 1"],
                                contentLength: XPHttpLogServer.maxMockBodyBytes + 1)
        XCTAssertTrue(response.hasPrefix("HTTP/1.1 413"), response)
    }

    func testOtherRoutesStayGetOnly() throws {
        let server = XPHttpLogServer(port: Self.testPort, recentLogs: { [] })
        server.start()
        defer { server.stop() }

        XCTAssertEqual(try send("POST /api/network", headers: ["X-Xpector-Agent: 1"], body: "{}"), "")
        XCTAssertTrue(try send("GET /api/network").hasPrefix("HTTP/1.1 200"))
    }

    func testNetworkListMarksAnsweredMocks() throws {
        let mocked = XPNetworkEntry(url: "https://api.example.com/fund/list", method: "POST", statusCode: 200,
                                    requestHeaders: [:], responseHeaders: [XPMockStore.headerName: "gold"],
                                    requestBodyPreview: nil, responseBodyPreview: "{}", durationMs: 0,
                                    bytesReceived: 2, error: nil)
        let real = XPNetworkEntry(url: "https://api.example.com/stock/list", method: "POST", statusCode: 200,
                                  requestHeaders: [:], responseHeaders: [:], requestBodyPreview: nil,
                                  responseBodyPreview: "{}", durationMs: 5, bytesReceived: 2, error: nil)
        let server = XPHttpLogServer(port: Self.testPort, recentLogs: { [] }, recentNetwork: { _ in [mocked, real] })
        server.start()
        defer { server.stop() }

        let text = try send("GET /api/network?format=text")
        XCTAssertTrue(text.contains("MOCK POST 200"), text)
        XCTAssertFalse(text.contains("MOCK POST 200 5ms"), text)
    }

    func testRuleWithTrailingSlashMatchesTheLoggedPath() throws {
        XPURLProtocolInterceptor.isActive = true
        XPMockStore.shared.set(rule(id: "slash", method: "GET", path: "/api/list/"))
        let url = try XCTUnwrap(URL(string: "https://api.invalid/api/list/"))
        XCTAssertEqual(XPMockStore.shared.match(method: "GET", url: url)?.id, "slash")

        let (_, response, error) = try load(url)
        XCTAssertNil(error)
        XCTAssertEqual(response?.value(forHTTPHeaderField: XPMockStore.headerName), "slash")
    }

    func testCancellingADelayedAnswerGivesAnErrorAndNoData() throws {
        XPURLProtocolInterceptor.isActive = true
        XPMockStore.shared.set(XPMockRule(id: "slow", method: nil, path: "/slow", status: 200,
                                          body: Data("{}".utf8), delayMs: 500))
        let url = try XCTUnwrap(URL(string: "https://api.invalid/slow"))

        let (data, _, error) = try load(url, cancelAfter: 0.05)
        XCTAssertEqual((error as? URLError)?.code, .cancelled)
        XCTAssertNil(data)
    }

    func testJSONBodyIsServedByteForByte() throws {
        let first = #"{"price":3810.1,"text":"a\"}b","rows":[1.10,{"x":2e3}]}"#
        let data = Data(#"[{"path":"/a","body":\#(first)},{"body": 0.3 ,"path":"/b"}]"#.utf8)
        let rules = try XPHttpLogServer.parseMockRules(data)

        XCTAssertEqual(String(data: rules[0].body, encoding: .utf8), first)
        XCTAssertEqual(String(data: rules[1].body, encoding: .utf8), "0.3")
    }

    func testStatusOutsideTheHTTPRangeIsRejected() throws {
        for status in [0, -5, 99, 600, 99_999] {
            let rule = #"{"path":"/a","body":{},"status":\#(status)}"#
            XCTAssertThrowsError(try XPHttpLogServer.parseMockRules(Data(rule.utf8)), rule)
        }
        XCTAssertEqual(try XPHttpLogServer.parseMockRules(Data(#"{"path":"/a","body":{},"status":599}"#.utf8))[0].status, 599)
    }

    func testPathWithAQueryIsRejected() {
        let rule = #"{"path":"/api/orders?page=1","body":{}}"#
        XCTAssertThrowsError(try XPHttpLogServer.parseMockRules(Data(rule.utf8)), rule)
    }

    func testWronglyTypedFieldsAreRejected() {
        for rule in [#"{"path":"/a","body":{},"status":"500"}"#,
                     #"{"path":"/a","body":{},"delayMs":"300"}"#,
                     #"{"path":"/a","body":{},"method":5}"#] {
            XCTAssertThrowsError(try XPHttpLogServer.parseMockRules(Data(rule.utf8)), rule)
        }
    }

    // MARK: - Presets

    func testParseReadsPresetsAndRefusesFieldsTheyDoNotUse() throws {
        let data = Data(#"[{"path":"/a","preset":"timeout","delayMs":300},{"path":"/b","preset":"malformed","status":500},{"path":"/c","preset":"passthrough","delayMs":2000}]"#.utf8)
        let rules = try XPHttpLogServer.parseMockRules(data)

        XCTAssertEqual(rules.map(\.preset), [.timeout, .malformed, .passthrough])
        XCTAssertEqual(rules[0].delayMs, 300)
        XCTAssertEqual(rules[1].status, 500)
        XCTAssertEqual(rules[1].body, XPMockRule.malformedBody)
        XCTAssertEqual(rules[2].delayMs, 2000)

        for rule in [#"{"path":"/a","preset":"slow"}"#,
                     #"{"path":"/a","preset":"timeout","body":{}}"#,
                     #"{"path":"/a","preset":"passthrough","status":500}"#,
                     #"{"path":"/a","preset":"malformed","body":"x"}"#] {
            XCTAssertThrowsError(try XPHttpLogServer.parseMockRules(Data(rule.utf8)), rule)
        }
    }

    func testTimeoutPresetFailsAfterTheDelayAndIsLoggedAsMock() throws {
        XPURLProtocolInterceptor.isActive = true
        XPMockStore.shared.set(XPMockRule(id: "late", method: nil, path: "/late", status: 200,
                                          body: Data(), delayMs: 200, preset: .timeout))
        let entries = captureEntries()
        defer { entries.stop() }
        let url = try XCTUnwrap(URL(string: "https://api.invalid/late"))

        let start = Date()
        let (data, response, error) = try load(url)
        XCTAssertEqual((error as? URLError)?.code, .timedOut)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), 0.2)
        XCTAssertNil(response)
        XCTAssertNil(data)
        XCTAssertEqual(entries.mockIds(), ["late"])
    }

    func testDeviceMockCasesBuildOneRuleForTheRequestsMethodAndPath() {
        let body = #"{"data":[1,2]}"#
        let entry = XPNetworkEntry(url: "https://api.example.com/stocks/list?size=10", method: "post", statusCode: 201,
                                   requestHeaders: [:], responseHeaders: [:], requestBodyPreview: nil,
                                   responseBodyPreview: body, durationMs: 12, bytesReceived: Int64(body.utf8.count), error: nil)

        let same = XPMockCase.sameResponse.rule(for: entry)
        XCTAssertEqual(same?.method, "POST")
        XCTAssertEqual(same?.path, "/stocks/list")
        XCTAssertEqual(same?.status, 201)
        XCTAssertEqual(same?.body, Data(body.utf8))
        XCTAssertNil(same?.preset)
        XCTAssertEqual(XPMockCase.slow.rule(for: entry)?.preset, .passthrough)
        XCTAssertEqual(XPMockCase.slow.rule(for: entry)?.delayMs, 3000)
        XCTAssertEqual(XPMockCase.timeout.rule(for: entry)?.preset, .timeout)
        XCTAssertEqual(XPMockCase.malformed.rule(for: entry)?.body, XPMockRule.malformedBody)
        XCTAssertEqual(XPMockCase.serverError.rule(for: entry)?.status, 500)
        XCTAssertEqual(XPMockCase.empty.rule(for: entry)?.status, 200)
        XCTAssertEqual(XPMockCase.businessError.rule(for: entry)?.status, 200)
        XCTAssertEqual(same?.contentType, "application/json")

        // "This response" replays the content type the server sent.
        let text = XPNetworkEntry(url: entry.url, method: "GET", statusCode: 200, requestHeaders: [:],
                                  responseHeaders: ["content-type": "text/plain; charset=utf-8"], requestBodyPreview: nil,
                                  responseBodyPreview: "ok", durationMs: 1, bytesReceived: 2, error: nil)
        XCTAssertEqual(XPMockCase.sameResponse.rule(for: text)?.contentType, "text/plain; charset=utf-8")

        // The log keeps only the first 256 KB of a body: replaying that would fake a parse error.
        let cut = XPNetworkEntry(url: entry.url, method: "POST", statusCode: 200, requestHeaders: [:], responseHeaders: [:],
                                 requestBodyPreview: nil, responseBodyPreview: body, durationMs: 12,
                                 bytesReceived: 400_000, error: nil)
        XCTAssertNil(XPMockCase.sameResponse.rule(for: cut))
        XCTAssertNotNil(XPMockCase.timeout.rule(for: cut))
    }

    func testEmptyAndBusinessErrorBodiesAreTheAppEnvelope() throws {
        let empty = try XCTUnwrap(JSONSerialization.jsonObject(with: XPMockCase.emptyBody) as? [String: Any])
        XCTAssertEqual(empty["status"] as? Int, 0)
        let list = try XCTUnwrap((empty["data"] as? [String: Any])?["list"] as? [Any])
        XCTAssertTrue(list.isEmpty)

        let error = try XCTUnwrap(JSONSerialization.jsonObject(with: XPMockCase.businessErrorBody) as? [String: Any])
        XCTAssertEqual(error["status"] as? Int, 1)
        XCTAssertEqual(error["errorCode"] as? String, "500")
        XCTAssertTrue(error["data"] is NSNull)
    }

    func testMalformedPresetServesBodyNoJSONDecoderAccepts() throws {
        XPURLProtocolInterceptor.isActive = true
        XPMockStore.shared.set(XPMockRule(id: "bad", method: nil, path: "/bad", status: 500,
                                          body: XPMockRule.malformedBody, delayMs: 0, preset: .malformed))
        let url = try XCTUnwrap(URL(string: "https://api.invalid/bad"))

        let (data, response, error) = try load(url)
        XCTAssertNil(error)
        XCTAssertEqual(response?.statusCode, 500)
        let body = try XCTUnwrap(data)
        XCTAssertThrowsError(try JSONSerialization.jsonObject(with: body))
    }

    func testPassthroughPresetGetsTheRealAnswerAfterTheDelay() throws {
        let server = XPHttpLogServer(port: Self.testPort, recentLogs: { [] })
        server.start()
        defer { server.stop() }
        _ = try send("GET /api")  // waits until the server listens

        XPURLProtocolInterceptor.isActive = true
        XPMockStore.shared.set(XPMockRule(id: "slow", method: "GET", path: "/api", status: 200,
                                          body: Data(), delayMs: 300, preset: .passthrough))
        let entries = captureEntries()
        defer { entries.stop() }
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(Self.testPort)/api?format=text"))

        let start = Date()
        let (data, response, error) = try load(url)
        XCTAssertNil(error)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), 0.3)
        XCTAssertEqual(response?.statusCode, 200)
        XCTAssertTrue(data.flatMap { String(data: $0, encoding: .utf8) }?.contains("xpector agent API") == true)
        XCTAssertEqual(entries.mockIds(), ["slow"])
    }

    func testCancellingAPassthroughDuringItsDelayGivesAnError() throws {
        XPURLProtocolInterceptor.isActive = true
        XPMockStore.shared.set(XPMockRule(id: "slow", method: nil, path: "/slow", status: 200,
                                          body: Data(), delayMs: 500, preset: .passthrough))
        let url = try XCTUnwrap(URL(string: "https://api.invalid/slow"))

        let (data, _, error) = try load(url, cancelAfter: 0.05)
        XCTAssertEqual((error as? URLError)?.code, .cancelled)
        XCTAssertNil(data)
    }

    // MARK: - Helpers

    /// Loads `url` through the interceptor alone, optionally cancelling it.
    private func load(_ url: URL, cancelAfter: TimeInterval? = nil) throws -> (Data?, HTTPURLResponse?, Error?) {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [XPURLProtocolInterceptor.self]
        let done = expectation(description: "response")
        var result: (Data?, HTTPURLResponse?, Error?)
        let task = URLSession(configuration: config).dataTask(with: url) { data, response, error in
            result = (data, response as? HTTPURLResponse, error)
            done.fulfill()
        }
        task.resume()
        if let cancelAfter {
            DispatchQueue.global().asyncAfter(deadline: .now() + cancelAfter) { task.cancel() }
        }
        wait(for: [done], timeout: 5)
        return result
    }

    private func rule(id: String = "r", method: String?, path: String,
                      status: Int = 200, body: String = "{}") -> XPMockRule {
        XPMockRule(id: id, method: method, path: path, status: status, body: Data(body.utf8), delayMs: 0)
    }

    /// Collects the network log's entries until `stop`.
    private final class EntryRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [XPNetworkEntry] = []
        private var observer: UUID?

        init() {
            XPNetworkCapture.shared.start()
            observer = XPNetworkCapture.shared.addObserver { [weak self] entry in
                guard let self else { return }
                self.lock.lock()
                self.entries.append(entry)
                self.lock.unlock()
            }
        }

        func mockIds() -> [String?] {
            lock.lock()
            defer { lock.unlock() }
            return entries.map(XPHttpLogServer.mockRuleId(of:))
        }

        func stop() {
            if let observer { XPNetworkCapture.shared.removeObserver(observer) }
            XPNetworkCapture.shared.stop()
        }
    }

    private func captureEntries() -> EntryRecorder { EntryRecorder() }

    private struct NotListening: Error {}

    /// Sends one request over loopback and returns the whole response.
    private func send(_ requestLine: String, host: String = "localhost", headers: [String] = [],
                      body: String = "", contentLength: Int? = nil) throws -> String {
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(Self.testPort).bigEndian
        addr.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian

        // The accept loop starts on a background thread; retry until it listens.
        for _ in 0..<50 {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            let connected = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if connected == 0 {
                let bodyBytes = Array(body.utf8)
                let length = contentLength ?? bodyBytes.count
                let head = ([requestLine + " HTTP/1.1", "Host: \(host)", "Content-Length: \(length)"] + headers)
                    .joined(separator: "\r\n") + "\r\n\r\n"
                let bytes = Array(head.utf8) + bodyBytes
                _ = bytes.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, bytes.count, 0) }
                defer { close(fd) }
                return readAll(fd)
            }
            close(fd)
            Thread.sleep(forTimeInterval: 0.1)
        }
        throw NotListening()
    }

    /// Gives up after `clientTimeout`, so a server that never answers fails the test instead of hanging it.
    private func readAll(_ fd: Int32) -> String {
        var timeout = timeval(tv_sec: Int(Self.clientTimeout), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = recv(fd, &buffer, buffer.count, 0)
            if n <= 0 { break }
            data.append(contentsOf: buffer[0..<n])
        }
        return String(data: data, encoding: .utf8) ?? ""
    }
}

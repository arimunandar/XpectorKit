import Foundation
import XpectorKit

final class XPURLProtocolInterceptor: URLProtocol, @unchecked Sendable {
    private static let handledKey = "com.xpector.urlprotocol.handled"

    private var dataTask: URLSessionDataTask?
    private var responseData = Data()
    private var capturedRequestBody: Data?
    private var startTime: CFAbsoluteTime = 0
    private var capturedResponse: HTTPURLResponse?
    /// A delayed mock answer or forward, cancelled when the load is torn down first.
    private var delayedWork: DispatchWorkItem?
    /// The mock rule that handled this load. The log marks the entry with it,
    /// also when no mock response exists: a timeout, or a passthrough.
    private var mockRuleId: String?

    /// Guards `recordEntry` so one load yields exactly one captured entry no
    /// matter which terminal path runs first — the forwarding completion, an
    /// early bail-out, or `stopLoading` when the load is torn down.
    private let recordLock = NSLock()
    private var didRecord = false

    private static let forwardingSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        // Belt-and-suspenders: ensure the forwarding session can never re-enter
        // this interceptor (even if the .ephemeral getter swizzle injected us),
        // which would recurse on every forwarded request.
        config.protocolClasses = []
        return URLSession(configuration: config)
    }()

    // MARK: - Swizzle URLSessionConfiguration to inject into ALL sessions

    private static var hasSwizzled = false
    private static var origDefaultIMP: IMP?
    private static var origEphemeralIMP: IMP?

    /// When false, `canInit` refuses every request so the SDK is fully inert
    /// after `stop()` — even for session configs that were injected while it was
    /// running. Guarded by `activeLock` since it's read on arbitrary URL-loading
    /// threads and written from the server lifecycle.
    private static let activeLock = NSLock()
    private static var _isActive = false
    static var isActive: Bool {
        get { activeLock.lock(); defer { activeLock.unlock() }; return _isActive }
        set { activeLock.lock(); defer { activeLock.unlock() }; _isActive = newValue }
    }

    static func installSessionConfigSwizzle() {
        isActive = true
        guard !hasSwizzled else { return }
        hasSwizzled = true

        guard let defaultGetter = class_getClassMethod(
            URLSessionConfiguration.self,
            #selector(getter: URLSessionConfiguration.default)
        ) else { return }

        guard let ephemeralGetter = class_getClassMethod(
            URLSessionConfiguration.self,
            #selector(getter: URLSessionConfiguration.ephemeral)
        ) else { return }

        let origDefault = method_getImplementation(defaultGetter)
        let origEphemeral = method_getImplementation(ephemeralGetter)
        origDefaultIMP = origDefault
        origEphemeralIMP = origEphemeral

        typealias ConfigGetter = @convention(c) (AnyObject, Selector) -> URLSessionConfiguration

        let swizzledDefault: @convention(block) (AnyObject) -> URLSessionConfiguration = { obj in
            let config = unsafeBitCast(origDefault, to: ConfigGetter.self)(
                obj, #selector(getter: URLSessionConfiguration.default)
            )
            XPURLProtocolInterceptor.inject(into: config)
            return config
        }

        let swizzledEphemeral: @convention(block) (AnyObject) -> URLSessionConfiguration = { obj in
            let config = unsafeBitCast(origEphemeral, to: ConfigGetter.self)(
                obj, #selector(getter: URLSessionConfiguration.ephemeral)
            )
            XPURLProtocolInterceptor.inject(into: config)
            return config
        }

        method_setImplementation(defaultGetter, imp_implementationWithBlock(swizzledDefault))
        method_setImplementation(ephemeralGetter, imp_implementationWithBlock(swizzledEphemeral))
    }

    /// Restore the original config getters and mark the interceptor inert so the
    /// host app's traffic is no longer re-routed once the SDK stops.
    static func uninstallSessionConfigSwizzle() {
        isActive = false
        guard hasSwizzled else { return }

        if let defaultGetter = class_getClassMethod(
            URLSessionConfiguration.self,
            #selector(getter: URLSessionConfiguration.default)
        ), let orig = origDefaultIMP {
            method_setImplementation(defaultGetter, orig)
        }
        if let ephemeralGetter = class_getClassMethod(
            URLSessionConfiguration.self,
            #selector(getter: URLSessionConfiguration.ephemeral)
        ), let orig = origEphemeralIMP {
            method_setImplementation(ephemeralGetter, orig)
        }
        hasSwizzled = false
        origDefaultIMP = nil
        origEphemeralIMP = nil
    }

    private static func inject(into config: URLSessionConfiguration) {
        var protocols = config.protocolClasses ?? []
        if !protocols.contains(where: { $0 == XPURLProtocolInterceptor.self }) {
            protocols.insert(XPURLProtocolInterceptor.self, at: 0)
            config.protocolClasses = protocols
        }
    }

    // MARK: - URLProtocol

    override class func canInit(with request: URLRequest) -> Bool {
        // Inert once stopped: don't re-route host traffic even through configs
        // that were injected while capture was active.
        guard isActive else { return false }
        if URLProtocol.property(forKey: handledKey, in: request) != nil { return false }
        guard let scheme = request.url?.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    private static func readStream(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data()
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 4096)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let n = stream.read(buffer, maxLength: 4096)
            if n > 0 { data.append(buffer, count: n) } else { break }
        }
        return data
    }

    override func startLoading() {
        startTime = CFAbsoluteTimeGetCurrent()
        responseData = Data()

        let params = XPNetworkThrottleManager.shared.currentParams()

        if params.lossRate >= 1.0 || (params.lossRate > 0 && Double.random(in: 0..<1) < params.lossRate) {
            let error = URLError(.notConnectedToInternet)
            client?.urlProtocol(self, didFailWithError: error)
            recordEntry(error: error)
            return
        }

        guard let mutable = (request as NSURLRequest).mutableCopy() as? NSMutableURLRequest else {
            let error = URLError(.badURL)
            recordEntry(error: error)
            client?.urlProtocol(self, didFailWithError: error)
            return
        }
        URLProtocol.setProperty(true, forKey: Self.handledKey, in: mutable)

        // Capture body from httpBody or httpBodyStream (Alamofire uses the stream)
        if let body = mutable.httpBody {
            capturedRequestBody = body
        } else if let stream = mutable.httpBodyStream {
            let body = Self.readStream(stream)
            capturedRequestBody = body
            mutable.httpBodyStream = nil
            mutable.httpBody = body
        }

        var mockDelayMs = 0
        if let url = mutable.url, let rule = XPMockStore.shared.match(method: mutable.httpMethod ?? "GET", url: url) {
            mockRuleId = rule.id
            guard rule.preset == .passthrough else {
                serveMock(rule, url: url)
                return
            }
            mockDelayMs = rule.delayMs
        }

        let dispatchBlock = { [weak self] in
            guard let self else { return }
            self.dataTask = Self.forwardingSession.dataTask(with: mutable as URLRequest) { [weak self] data, response, error in
                guard let self else { return }
                if let data {
                    self.responseData.append(data)
                }
                if let http = response as? HTTPURLResponse {
                    self.capturedResponse = http
                }

                let finishBlock = { [weak self] in
                    guard let self else { return }
                    // Capture before handing control back to the URL loading
                    // system: `didFailWithError` / `urlProtocolDidFinishLoading`
                    // can tear this instance down synchronously (through
                    // `stopLoading`), which would otherwise beat the capture.
                    self.recordEntry(error: error)
                    if let data {
                        self.client?.urlProtocol(self, didLoad: data)
                    }
                    if let http = self.capturedResponse {
                        self.client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
                    }
                    if let error {
                        self.client?.urlProtocol(self, didFailWithError: error)
                    } else {
                        self.client?.urlProtocolDidFinishLoading(self)
                    }
                }

                let bwParams = XPNetworkThrottleManager.shared.currentParams()
                if bwParams.bandwidthBps > 0 && self.responseData.count > 0 {
                    let delaySecs = Double(self.responseData.count) / bwParams.bandwidthBps
                    DispatchQueue.global().asyncAfter(deadline: .now() + delaySecs, execute: finishBlock)
                } else {
                    finishBlock()
                }
            }
            self.dataTask?.resume()
        }

        let delayMs = params.delayMs + Double(mockDelayMs)
        if delayMs > 0 {
            let work = DispatchWorkItem(block: dispatchBlock)
            delayedWork = work
            DispatchQueue.global().asyncAfter(deadline: .now() + delayMs / 1000.0, execute: work)
        } else {
            dispatchBlock()
        }
    }

    /// Answers from a mock rule instead of the network. The response carries
    /// `XPMockStore.headerName`, so the log shows it as a mock.
    private func serveMock(_ rule: XPMockRule, url: URL) {
        let response = HTTPURLResponse(
            url: url,
            statusCode: rule.status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json", XPMockStore.headerName: rule.id]
        )
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if rule.preset == .timeout {
                let error = URLError(.timedOut)
                self.recordEntry(error: error)
                self.client?.urlProtocol(self, didFailWithError: error)
                return
            }
            self.capturedResponse = response
            self.responseData = rule.body
            self.recordEntry(error: nil)
            if let response {
                self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            }
            self.client?.urlProtocol(self, didLoad: rule.body)
            self.client?.urlProtocolDidFinishLoading(self)
        }
        if rule.delayMs > 0 {
            delayedWork = work
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(rule.delayMs), execute: work)
        } else {
            work.perform()
        }
    }

    override func stopLoading() {
        delayedWork?.cancel()
        delayedWork = nil
        dataTask?.cancel()
        dataTask = nil
        // The URL loading system also calls this when it tears a load down
        // early — a host-session timeout, `task.cancel()`, an Alamofire retry,
        // the user leaving the screen. The forwarding completion then runs with
        // this instance already released, so its `[weak self]` capture bails and
        // nothing would be captured at all. Record here so a cancelled request
        // still reaches the inspector; `didRecord` makes it a no-op after a
        // normal finish, which routes through `stopLoading` too.
        recordEntry(error: URLError(.cancelled))
    }

    private func recordEntry(error: Error?) {
        recordLock.lock()
        guard !didRecord else { recordLock.unlock(); return }
        didRecord = true
        recordLock.unlock()

        // A load torn down before `startLoading` has no start stamp — report 0
        // rather than the epoch-sized interval a bare subtraction would give.
        let elapsed = startTime > 0 ? (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0 : 0
        let url = request.url?.absoluteString ?? "unknown"
        let method = request.httpMethod ?? "GET"
        let requestHeaders = request.allHTTPHeaderFields ?? [:]

        var requestBodyPreview: String?
        if let body = capturedRequestBody ?? request.httpBody, body.count > 0 {
            requestBodyPreview = String(data: body.prefix(65536), encoding: .utf8)
        }

        var responseHeaders: [String: String]
        if let fields = capturedResponse?.allHeaderFields as? [String: String] {
            responseHeaders = fields
        } else {
            responseHeaders = [:]
        }
        if let mockRuleId {
            responseHeaders[XPMockStore.headerName] = mockRuleId
        }

        var responseBodyPreview: String?
        if responseData.count > 0 {
            let contentType = responseHeaders.first { $0.key.lowercased() == "content-type" }?.value.lowercased() ?? ""
            let isText = contentType.contains("json") || contentType.contains("text") || contentType.contains("xml") || contentType.contains("html")
            if isText {
                responseBodyPreview = String(data: responseData.prefix(262144), encoding: .utf8)
            } else {
                responseBodyPreview = "<binary \(responseData.count) bytes, \(contentType)>"
            }
        }

        let entry = XPNetworkEntry(
            url: url,
            method: method,
            statusCode: capturedResponse?.statusCode ?? 0,
            requestHeaders: requestHeaders,
            responseHeaders: responseHeaders,
            requestBodyPreview: requestBodyPreview,
            responseBodyPreview: responseBodyPreview,
            durationMs: elapsed,
            bytesReceived: Int64(responseData.count),
            error: error?.localizedDescription,
            timestamp: Date()
        )
        XPNetworkCapture.shared.record(entry)
    }
}

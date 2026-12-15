import XCTest
import XpectorKit
@testable import XpectorServer

/// What the agent API returns ends up in an AI agent's transcript, off the
/// device, so it masks credentials. The LAN viewer keeps them raw, so a cURL
/// command copied from it still replays.
final class XPAgentRedactionTests: XCTestCase {

    /// Clear of `XPConstants.simulatorPortRange` and of the other server tests' ports.
    private static let testPort: UInt16 = 51_962
    private static let secret = "s3cr3t-value"

    func testAgentNetworkReadsMaskCredentials() throws {
        let entry = XPNetworkEntry(
            url: "https://api.example.com/v1/me?access_token=\(Self.secret)",
            method: "POST",
            statusCode: 500,
            requestHeaders: ["Authorization": "Bearer \(Self.secret)"],
            responseHeaders: ["Set-Cookie": "session=\(Self.secret)"],
            requestBodyPreview: #"{"password":"\#(Self.secret)"}"#,
            responseBodyPreview: #"{"accessToken":"\#(Self.secret)"}"#,
            durationMs: 12,
            bytesReceived: 40,
            error: nil
        )
        let server = XPHttpLogServer(port: Self.testPort, recentLogs: { [] }, recentNetwork: { _ in [entry] })
        server.start()
        defer { server.stop() }

        for path in ["/api/network", "/api/network/\(entry.id.uuidString)", "/api/summary"] {
            let response = try get(path)
            XCTAssertTrue(response.hasPrefix("HTTP/1.1 200"), "\(path): \(response.prefix(80))")
            XCTAssertFalse(response.contains(Self.secret), "\(path) leaked a credential:\n\(response)")
        }
    }

    func testAgentWebSocketReadsMaskCredentials() throws {
        let connect = XPWSEvent(
            connectionId: "conn-1",
            kind: .connect,
            url: "wss://ws.example.com/feed?token=\(Self.secret)",
            requestHeaders: ["Authorization": "Bearer \(Self.secret)"]
        )
        let message = XPWSEvent(
            connectionId: "conn-1",
            kind: .message,
            direction: .in,
            opcode: .text,
            textPayload: #"{"accessToken":"\#(Self.secret)"}"#
        )
        let server = XPHttpLogServer(port: Self.testPort, recentLogs: { [] }, recentWS: { _ in [connect, message] })
        server.start()
        defer { server.stop() }

        for path in ["/api/ws", "/api/ws/conn-1"] {
            let response = try get(path)
            XCTAssertTrue(response.hasPrefix("HTTP/1.1 200"), "\(path): \(response.prefix(80))")
            XCTAssertFalse(response.contains(Self.secret), "\(path) leaked a credential:\n\(response)")
        }
    }

    /// Bodies that are not valid JSON (cut at the capture limit, or form-encoded)
    /// take the regex fallback instead of the JSON walk.
    func testRedactBodyMasksCutJSONAndFormFields() throws {
        let cutJSON = #"{"accessToken":"abc123","items":[{"id":1,"pin":4321,"name":"x"},{"id":2,"#
        let maskedJSON = try XCTUnwrap(XPNetworkCapture.redactBody(cutJSON))
        XCTAssertFalse(maskedJSON.contains("abc123"), maskedJSON)
        XCTAssertFalse(maskedJSON.contains("4321"), maskedJSON)
        XCTAssertTrue(maskedJSON.contains(#""name":"x""#), maskedJSON)

        let form = "user=ari&password=hunter2&refresh_token=rt-9"
        let maskedForm = try XCTUnwrap(XPNetworkCapture.redactBody(form))
        XCTAssertEqual(maskedForm, "user=ari&password=<redacted>&refresh_token=<redacted>")
    }

    /// `recentEntries` and `recentEvents` feed the LAN viewer's history.
    func testLANViewerHistoryKeepsCredentials() {
        let entry = XPNetworkEntry(
            url: "https://api.example.com/v1/me",
            method: "GET",
            statusCode: 200,
            requestHeaders: ["Authorization": "Bearer \(Self.secret)"],
            responseHeaders: [:],
            requestBodyPreview: nil,
            responseBodyPreview: nil,
            durationMs: 5,
            bytesReceived: 0,
            error: nil
        )
        XPNetworkCapture.shared.start()
        XPNetworkCapture.shared.record(entry)
        let replayed = XPNetworkCapture.shared.recentEntries(limit: 200).first { $0.id == entry.id }
        XCTAssertEqual(replayed?.requestHeaders["Authorization"], "Bearer \(Self.secret)")

        let event = XPWSEvent(connectionId: "conn-2", kind: .message, direction: .out, opcode: .text,
                              textPayload: #"{"accessToken":"\#(Self.secret)"}"#)
        XPWebSocketCapture.shared.start()
        XPWebSocketCapture.shared.record(event)
        let replayedEvent = XPWebSocketCapture.shared.recentEvents(limit: 200).first { $0.id == event.id }
        XCTAssertEqual(replayedEvent?.textPayload, #"{"accessToken":"\#(Self.secret)"}"#)
    }

    private struct NoResponse: Error {
        let path: String
    }

    /// Sends `GET path` and reads until the server closes. Runs off the main
    /// thread: `/api/summary` reads the screen on the main thread, which
    /// `wait(for:)` keeps free.
    private func get(_ path: String) throws -> String {
        var response: String?
        let done = expectation(description: "GET \(path)")
        Thread.detachNewThread {
            response = Self.rawGet(path, port: Self.testPort)
            done.fulfill()
        }
        wait(for: [done], timeout: 15)
        guard let response else { throw NoResponse(path: path) }
        return response
    }

    private static func rawGet(_ path: String, port: UInt16) -> String? {
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(port).bigEndian
        addr.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian

        // The accept loop starts on a background thread; retry until it listens.
        for _ in 0..<50 {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            let connected = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard connected == 0 else {
                close(fd)
                Thread.sleep(forTimeInterval: 0.1)
                continue
            }
            defer { close(fd) }

            var timeout = timeval(tv_sec: 10, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            let request = Array("GET \(path) HTTP/1.1\r\nHost: localhost\r\n\r\n".utf8)
            _ = request.withUnsafeBytes { send(fd, $0.baseAddress, request.count, 0) }

            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 16 * 1024)
            while true {
                let n = recv(fd, &buffer, buffer.count, 0)
                if n <= 0 { break }
                data.append(buffer, count: n)
            }
            return String(decoding: data, as: UTF8.self)
        }
        return nil
    }
}

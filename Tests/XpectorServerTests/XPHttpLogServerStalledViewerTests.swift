import XCTest
import XpectorKit
@testable import XpectorServer

/// A browser tab that stops reading the SSE stream (backgrounded, throttled,
/// paused in a debugger) must never block the thread that pushes an event:
/// navigation events are pushed from the main thread, so a blocked push froze
/// the inspected app mid-animation.
final class XPHttpLogServerStalledViewerTests: XCTestCase {

    /// Clear of `XPConstants.simulatorPortRange`, so a real Xpector session on
    /// this machine is not disturbed.
    private static let testPort: UInt16 = 51_960

    func testPushNavReturnsWhileAViewerStopsReading() throws {
        let server = XPHttpLogServer(port: Self.testPort, recentLogs: { [] })
        server.start()
        defer { server.stop() }

        let viewer = try connectStalledViewer(port: Self.testPort)
        defer { close(viewer) }

        // Far more than the loopback socket buffers hold, so a synchronous
        // write blocks once the unread bytes fill them.
        let screenshot = Data(repeating: 0xAB, count: 256 * 1024)
        let pushed = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            for _ in 0..<40 {
                server.pushNav(XPNavEvent(type: .push, fromVC: "A", toVC: "B", screenshot: screenshot))
            }
            pushed.signal()
        }

        XCTAssertEqual(pushed.wait(timeout: .now() + 3), .success, "pushNav blocked on a viewer that stopped reading")
    }

    private struct NotListening: Error {
        let port: UInt16
    }

    /// Opens `GET /stream` and never reads the response.
    private func connectStalledViewer(port: UInt16) throws -> Int32 {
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
            if connected == 0 {
                let request = Array("GET /stream HTTP/1.1\r\nHost: localhost\r\n\r\n".utf8)
                _ = request.withUnsafeBytes { send(fd, $0.baseAddress, request.count, 0) }
                // Give the server time to register the stream before the pushes start.
                Thread.sleep(forTimeInterval: 0.3)
                return fd
            }
            close(fd)
            Thread.sleep(forTimeInterval: 0.1)
        }
        throw NotListening(port: port)
    }
}

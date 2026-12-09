import XCTest
import XpectorKit
@testable import XpectorServer

/// A Mac or PC connected to the Wi-Fi port that stops reading (app busy, Mac
/// asleep, Wi-Fi dropped without a reset) must never block the thread that
/// broadcasts an event: navigation events broadcast from the main thread.
final class XPWiFiServerStalledClientTests: XCTestCase {

    /// Clear of `XPConstants.simulatorPortRange` and of the HTTP test port.
    private static let testPort: UInt16 = 51_961

    func testBroadcastReturnsWhileAClientStopsReading() throws {
        let server = XPWiFiServer(port: Self.testPort)
        server.start()
        defer { server.stop() }

        let client = try connectStalledClient(port: Self.testPort)
        defer { close(client) }

        // Far more than the loopback socket buffers hold, so a synchronous
        // send blocks once the unread bytes fill them.
        let event = XPNavEvent(type: .push, fromVC: "A", toVC: "B", screenshot: Data(repeating: 0xAB, count: 256 * 1024))
        let message = try XPMessage(type: .navEvent, content: event)
        let sent = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            for _ in 0..<40 { server.broadcast(message: message) }
            sent.signal()
        }

        XCTAssertEqual(sent.wait(timeout: .now() + 3), .success, "broadcast blocked on a client that stopped reading")

        // The send time limit drops the stalled client, so queued frames stop piling up.
        let deadline = Date().addingTimeInterval(6)
        while server.hasClient && Date() < deadline { Thread.sleep(forTimeInterval: 0.1) }
        XCTAssertFalse(server.hasClient, "stalled client was not dropped")
    }

    private struct NotListening: Error {
        let port: UInt16
    }

    /// Connects and never reads.
    private func connectStalledClient(port: UInt16) throws -> Int32 {
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(port).bigEndian
        addr.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian

        for _ in 0..<50 {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            let connected = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if connected == 0 {
                // Give the accept loop time to register the client.
                Thread.sleep(forTimeInterval: 0.3)
                return fd
            }
            close(fd)
            Thread.sleep(forTimeInterval: 0.1)
        }
        throw NotListening(port: port)
    }
}

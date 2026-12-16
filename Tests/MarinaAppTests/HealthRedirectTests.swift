import Foundation
@testable import MarinaApp
import Network
import XCTest

/// A health check requests the configured URL and nothing else.
final class HealthRedirectTests: XCTestCase {
    func testARedirectIsTheAnswerAndIsNotFollowed() throws {
        let other = try LoopbackResponder(reply: "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        let configured = try LoopbackResponder(
            reply: "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:\(other.port)/elsewhere\r\n"
                + "Content-Length: 0\r\nConnection: close\r\n\r\n"
        )
        defer { other.stop(); configured.stop() }

        XCTAssertTrue(check(configured, expected: nil))
        XCTAssertTrue(check(configured, expected: 302))
        XCTAssertFalse(check(configured, expected: 200))
        XCTAssertEqual(configured.requestCount, 3)
        XCTAssertEqual(other.requestCount, 0)

        XCTAssertTrue(check(other, expected: 200))
    }

    private func check(_ server: LoopbackResponder, expected: Int?) -> Bool {
        let answered = expectation(description: "answered")
        var healthy = false
        let url = URL(string: "http://127.0.0.1:\(server.port)/health")!
        HealthChecker.httpHealthy(url: url, expected: expected) {
            healthy = $0
            answered.fulfill()
        }
        wait(for: [answered], timeout: 10)
        return healthy
    }
}

/// Answers every connection on a free loopback port with the same bytes.
private final class LoopbackResponder {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "dev.marina.tests.responder")
    private var count = 0

    var port: UInt16 { listener.port?.rawValue ?? 0 }
    var requestCount: Int { queue.sync { count } }

    init(reply: String) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, _ in
                guard data?.isEmpty == false else { return connection.cancel() }
                self.count += 1
                connection.send(content: Data(reply.utf8), completion: .contentProcessed { _ in
                    connection.cancel()
                })
            }
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success else { throw URLError(.cannotConnectToHost) }
    }

    func stop() { listener.cancel() }
}

import Foundation
@testable import MarinaApp
import MarinaCore
import Network
import XCTest

/// A process that can reach the port but not `~/.config/marina` must neither
/// obtain the token nor pass the token check.
final class ControlProofTests: XCTestCase {
    private let token = "m2_" + String(repeating: "ab", count: 32)
    private let secret = "BODY_SECRET"

    // MARK: - Another process on the port

    func testNothingIsSentToAListenerThatCannotProveItHoldsTheToken() throws {
        let replies = [
            #"{"ok":true,"data":{"pong":"1.0"}}"#,
            #"{"ok":true,"data":{"pong":"1.0","challenge":"c","proof":""}}"#,
            #"{"ok":true,"data":{"pong":"1.0","challenge":"c","proof":"\#(String(repeating: "0", count: 64))"}}"#,
            "hello",
        ]
        for reply in replies {
            let squatter = try RecordingListener { _ in reply }
            defer { squatter.stop() }

            XCTAssertThrowsError(try addServer(port: squatter.port), reply) { error in
                guard case MarinaClientError.unverifiedServer(let port) = error else {
                    return XCTFail("\(error)")
                }
                XCTAssertEqual(port, squatter.port)
            }
            XCTAssertEqual(squatter.requests.count, 1)
            for request in squatter.requests {
                XCTAssertTrue(request.hasPrefix("GET /ping "), request)
                XCTAssertFalse(request.contains(token))
                XCTAssertFalse(request.contains(secret))
            }
        }
    }

    func testAListenerThatTakesThePortAfterTheCheckGetsNothingReusable() throws {
        let token = token
        var port = 0
        let listener = try RecordingListener { request in
            let nonce = HTTPRequest(Data(request.utf8))?.headers[ControlProof.nonceHeader] ?? ""
            let proof = ControlProof.server(token: token, port: port, nonce: nonce, challenge: "taken")
            return #"{"ok":true,"data":{"challenge":"taken","proof":"\#(proof)","message":"x"}}"#
        }
        defer { listener.stop() }
        port = listener.port

        _ = try? addServer(port: port)

        let captured = try XCTUnwrap(listener.requests.last)
        XCTAssertTrue(captured.hasPrefix("POST /servers/add "), captured)
        XCTAssertFalse(listener.requests.joined().contains(token))

        let sut = ControlRequestGuard(port: port, token: token)
        XCTAssertEqual(try verdict(of: captured, by: sut), 401)
    }

    func testAProofIsTiedToItsPortAndNonce() {
        let proof = ControlProof.server(token: token, port: 7737, nonce: "n", challenge: "c")
        XCTAssertNotEqual(proof, ControlProof.server(token: token, port: 7738, nonce: "n", challenge: "c"))
        XCTAssertNotEqual(proof, ControlProof.server(token: token, port: 7737, nonce: "o", challenge: "c"))
        XCTAssertNotEqual(proof, ControlProof.server(token: "other", port: 7737, nonce: "n", challenge: "c"))
    }

    // MARK: - Signed requests

    func testASignatureAuthorizesOneRequestOnce() throws {
        let sut = ControlRequestGuard(port: 7737, token: token)
        let request = signed(challenge: sut.proof(forNonce: "n").challenge)

        XCTAssertNil(try verdict(of: request, by: sut))
        XCTAssertEqual(try verdict(of: request, by: sut), 401, "a replay must be refused")
    }

    func testASignatureCoversMethodTargetAndBody() throws {
        let sut = ControlRequestGuard(port: 7737, token: token)
        let original = signed(challenge: sut.proof(forNonce: "n").challenge)

        for (from, to) in [("POST", "PUT"), ("?a=1", "?a=2"), ("/logs", "/quit"), ("{\"x\":1}", "{\"x\":2}")] {
            let altered = original.replacingOccurrences(of: from, with: to)
            XCTAssertNotEqual(altered, original)
            XCTAssertEqual(try verdict(of: altered, by: sut), 401, to)
        }
        // None of those attempts spent the challenge.
        XCTAssertNil(try verdict(of: original, by: sut))
    }

    func testABadSignatureIsRefusedEvenWhereNoTokenIsNeeded() throws {
        let sut = ControlRequestGuard(port: 7737, token: token)
        for value in ["Marina x:y", "Marina x", "Marina :"] {
            let text = "GET /status HTTP/1.1\r\nHost: 127.0.0.1:7737\r\nAuthorization: \(value)\r\n\r\n"
            XCTAssertEqual(try verdict(of: text, by: sut), 401, value)
        }
    }

    func testChallengesExpireAndCannotBeForged() {
        var clock: TimeInterval = 1_000
        let sut = ControlChallenges(lifetime: 30, now: { clock })
        let late = sut.issue()
        let fresh = sut.issue()
        XCTAssertNotEqual(late, fresh)

        XCTAssertTrue(sut.redeem(fresh))
        XCTAssertFalse(sut.redeem(fresh))
        XCTAssertFalse(ControlChallenges(now: { clock }).redeem(late), "another launch issued it")
        for forged in ["", "..", "9999999999.aa.bb", "9" + late] {
            XCTAssertFalse(sut.redeem(forged), forged)
        }
        clock += 30
        XCTAssertFalse(sut.redeem(late))
    }

    // MARK: - The real server

    func testTheClientAndTheAppWorkTogether() throws {
        let (api, port) = try startedServer()
        defer { api.stop() }

        let config = try inBackground { [token] in
            try MarinaClient(port: port, token: { token }).get("config", as: MarinaConfig.self)
        }
        XCTAssertEqual(config.projects.map(\.name), ["demo"])

        // Queries are signed as sent; the error comes from the route itself.
        XCTAssertThrowsError(try inBackground { [token] in
            try MarinaClient(port: port, token: { token })
                .get("logs?server=no%20such&tail=5", as: MarinaAPI.LogsResponse.self)
        }) { error in
            guard case MarinaClientError.api(let message) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(message.contains("no such"), message)
        }

        for other in ["wrong", nil] {
            XCTAssertThrowsError(try inBackground {
                try MarinaClient(port: port, token: { other }).get("config", as: MarinaConfig.self)
            }) { error in
                guard case MarinaClientError.unverifiedServer = error else { return XCTFail("\(error)") }
            }
        }
    }

    func testTheAppSaysWhenAnotherProcessHoldsThePort() throws {
        let squatter = try RecordingListener { _ in "" }
        defer { squatter.stop() }
        let supervisor = try makeSupervisor()
        let api = ControlServer(
            supervisor: supervisor,
            port: squatter.port,
            requestGuard: ControlRequestGuard(port: squatter.port, token: token)
        )
        defer { api.stop() }
        XCTAssertFalse(supervisor.hasProblem)

        api.start()

        XCTAssertTrue(spin(upTo: 10) { supervisor.controlAPIProblem != nil })
        XCTAssertTrue(supervisor.hasProblem)
        XCTAssertTrue(supervisor.controlAPIProblem?.contains("\(squatter.port)") == true)
    }

    // MARK: - Helpers

    private func addServer(port: Int) throws -> MarinaAPI.ActionResponse {
        try MarinaClient(port: port, token: { [token] in token })
            .post("servers/add", ["env": secret], as: MarinaAPI.ActionResponse.self)
    }

    private func signed(challenge: String) -> String {
        let body = #"{"x":1}"#
        let signature = ControlProof.client(
            token: token, method: "POST", target: "/logs?a=1", challenge: challenge, body: Data(body.utf8)
        )
        return "POST /logs?a=1 HTTP/1.1\r\nHost: 127.0.0.1:7737\r\nContent-Type: application/json\r\n"
            + "Authorization: \(ControlProof.authorization(challenge: challenge, signature: signature))\r\n"
            + "Content-Length: \(body.utf8.count)\r\n\r\n\(body)"
    }

    /// The status the guard answers with, or nil when the request may run.
    private func verdict(of text: String, by sut: ControlRequestGuard) throws -> Int? {
        var request = try XCTUnwrap(HTTPRequest(Data(text.utf8)))
        request.signature = sut.checkSignature(of: request)
        return sut.rejection(for: request)?.status
    }

    private func makeSupervisor() throws -> Supervisor {
        // Never the user's configuration.
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        var config = MarinaConfig()
        config.projects = [Project(name: "demo", root: root.path, servers: [])]
        let file = root.appendingPathComponent("config.json")
        try MarinaAPI.encoder().encode(config).write(to: file)
        return Supervisor(store: ConfigStore(url: file))
    }

    private func startedServer() throws -> (ControlServer, Int) {
        let free = try RecordingListener { _ in "" }
        let port = free.port
        free.stop()
        let supervisor = try makeSupervisor()
        let api = ControlServer(
            supervisor: supervisor, port: port, requestGuard: ControlRequestGuard(port: port, token: token)
        )
        api.start()
        let ready = try inBackground { [token] () -> Bool in
            let client = MarinaClient(port: port, token: { token })
            for _ in 0..<50 {
                if try client.isReachable() { return true }
                Thread.sleep(forTimeInterval: 0.1)
            }
            return false
        }
        XCTAssertTrue(ready)
        return (api, port)
    }

    /// Routes run on the main queue, so the blocking client must not.
    private func inBackground<T>(_ work: @escaping () throws -> T) throws -> T {
        var result: Result<T, Error>?
        let done = expectation(description: "client call")
        DispatchQueue.global().async {
            let value = Result { try work() }
            DispatchQueue.main.async {
                result = value
                done.fulfill()
            }
        }
        wait(for: [done], timeout: 40)
        return try XCTUnwrap(result).get()
    }

    private func spin(upTo seconds: TimeInterval, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        return condition()
    }
}

/// Stands in for another process on the port: records what it receives and
/// answers 200 with the given body.
private final class RecordingListener {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "dev.marina.tests.squatter")
    private var received: [String] = []

    var port: Int { Int(listener.port?.rawValue ?? 0) }
    var requests: [String] { queue.sync { received } }

    init(reply: @escaping (String) -> String) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue)
            self.receive(connection, Data(), reply)
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success else { throw URLError(.cannotConnectToHost) }
    }

    private func receive(_ connection: NWConnection, _ buffer: Data, _ reply: @escaping (String) -> String) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            let buffer = buffer + (data ?? Data())
            guard HTTPRequest(buffer) != nil else {
                if isComplete || error != nil { return connection.cancel() }
                return self.receive(connection, buffer, reply)
            }
            let text = String(decoding: buffer, as: UTF8.self)
            self.received.append(text)
            let body = reply(text)
            let head = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"
                + "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n"
            connection.send(content: Data((head + body).utf8), completion: .contentProcessed { _ in
                connection.cancel()
            })
        }
    }

    func stop() { listener.cancel() }
}

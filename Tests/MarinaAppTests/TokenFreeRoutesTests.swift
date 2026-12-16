@testable import MarinaApp
import MarinaCore
import XCTest

/// What `/status`, `/start`, `/stop` and `/restart` give a caller that can reach
/// the port but not the token.
@MainActor
final class TokenFreeRoutesTests: XCTestCase {
    private let token = String(repeating: "ab", count: 32)
    private var root: URL!
    private var supervisor: Supervisor!
    private var api: ControlServer!
    private var server: ServerConfig!
    private var runs: URL { root.appendingPathComponent("runs") }

    override func setUp() async throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // Never the user's configuration: these tests start and stop servers.
        server = ServerConfig(name: "web", command: "API_KEY=SERVER_SECRET sleep 15")
        var config = MarinaConfig()
        config.projects = [Project(name: "demo", root: root.path, servers: [server])]
        let file = root.appendingPathComponent("config.json")
        try MarinaAPI.encoder().encode(config).write(to: file)
        supervisor = Supervisor(store: ConfigStore(url: file))
        XCTAssertEqual(supervisor.runtimes.count, 1)
        api = ControlServer(
            supervisor: supervisor,
            port: 7737,
            requestGuard: ControlRequestGuard(port: 7737, token: token)
        )
    }

    override func tearDown() async throws {
        let runtimes = Array(supervisor.runtimes.values)
        runtimes.forEach { $0.stop() }
        _ = spin(upTo: 8) { runtimes.allSatisfy { !$0.isRunning } }
        // LogStore writes to the real log folder: remove the files made here.
        runtimes.forEach { try? FileManager.default.removeItem(at: MarinaPaths.logFile(forServer: $0.id)) }
        try? FileManager.default.removeItem(at: root)
    }

    func testStatusHidesCommandsAndPathsWithoutTheToken() throws {
        let job = finishedJob()

        let anonymous = try send("GET", "/status", withToken: false)
        XCTAssertEqual(anonymous.status, 200)
        for secret in ["SERVER_SECRET", "JOB_SECRET", root.lastPathComponent, job.id] {
            XCTAssertFalse(anonymous.text.contains(secret), secret)
        }
        // The companion still gets what it shows.
        let status = try XCTUnwrap(
            MarinaAPI.decoder().decode(MarinaAPI.Envelope<MarinaStatus>.self, from: anonymous.body).data
        )
        XCTAssertEqual(status.projects.first?.name, "demo")
        XCTAssertEqual(status.projects.first?.servers.first?.id, server.id)

        let authorized = try send("GET", "/status", withToken: true)
        for value in ["SERVER_SECRET", "JOB_SECRET", root.lastPathComponent, job.id] {
            XCTAssertTrue(authorized.text.contains(value), value)
        }
    }

    func testAFinishedJobRunsAgainOnlyWithTheToken() throws {
        let job = finishedJob()

        for verb in ["/start", "/restart"] {
            for target in [job.id, job.config.name] {
                let reply = try send("POST", verb, body: ["server": target], withToken: false)
                XCTAssertEqual(reply.status, 401, "\(verb) \(target)")
            }
            XCTAssertEqual(try send("POST", verb, body: [:], withToken: false).status, 400, verb)
        }
        XCTAssertFalse(spin(upTo: 2) { self.runCount() > 1 || job.isRunning })

        XCTAssertEqual(try send("POST", "/start", body: ["server": job.id], withToken: true).status, 200)
        XCTAssertTrue(spin(upTo: 20) { self.runCount() == 2 && !job.isRunning })
    }

    func testStoppingAJobDoesNotRepeatItsNameWithoutTheToken() throws {
        let job = finishedJob()

        let anonymous = try send("POST", "/stop", body: ["server": job.id], withToken: false)
        XCTAssertEqual(anonymous.status, 200)
        XCTAssertFalse(anonymous.text.contains("JOB_SECRET"))

        let authorized = try send("POST", "/stop", body: ["server": job.id], withToken: true)
        XCTAssertTrue(authorized.text.contains("JOB_SECRET"))
    }

    func testConfiguredServersStillStartAndStopWithoutTheToken() throws {
        let runtime = try XCTUnwrap(supervisor.runtimes[server.id])

        XCTAssertEqual(try send("POST", "/start", body: ["server": server.id], withToken: false).status, 200)
        XCTAssertTrue(spin(upTo: 20) { runtime.pid != nil })
        XCTAssertEqual(try send("POST", "/stop", body: ["project": "demo"], withToken: false).status, 200)
        XCTAssertTrue(spin(upTo: 20) { !runtime.isRunning })
    }

    // MARK: - Helpers

    /// Named after its command, as the CLI does by default.
    private func finishedJob() -> ServerRuntime {
        let command = "T=JOB_SECRET; echo run >> runs"
        let job = supervisor.runTemporary(name: command, command: command, directory: root.path, port: nil)
        XCTAssertTrue(spin(upTo: 20) { self.runCount() == 1 && !job.isRunning })
        return job
    }

    private func runCount() -> Int {
        ((try? String(contentsOf: runs, encoding: .utf8)) ?? "").split(separator: "\n").count
    }

    private func send(
        _ method: String, _ path: String, body: [String: String]? = nil, withToken: Bool
    ) throws -> (status: Int, body: Data, text: String) {
        let payload = try body.map { try JSONEncoder().encode($0) } ?? Data()
        var head = "\(method) \(path) HTTP/1.1\r\nHost: 127.0.0.1:7737\r\n"
        if withToken { head += "Authorization: Bearer \(token)\r\n" }
        head += "Content-Type: application/json\r\nContent-Length: \(payload.count)\r\n\r\n"
        let request = try XCTUnwrap(HTTPRequest(Data(head.utf8) + payload))
        let (status, reply) = api.route(request)
        return (status, reply, String(decoding: reply, as: UTF8.self))
    }

    /// Runs the main loop until `condition` holds; false when it never did.
    private func spin(upTo seconds: TimeInterval, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        return condition()
    }
}

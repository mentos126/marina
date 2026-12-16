@testable import MarinaApp
import MarinaCore
import XCTest

/// The launch is queued on the main queue after `start()` returns. A stop or a
/// restart that runs in between must win over it.
@MainActor
final class ServerLaunchTests: XCTestCase {
    private var root: URL!
    private var runtime: ServerRuntime!
    private var launches: URL { root.appendingPathComponent("launches") }

    override func setUp() async throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // The sleep bounds the process even when a failing test loses track of it.
        let server = ServerConfig(name: "launch-test", command: "echo $$ >> launches; exec sleep 15")
        runtime = ServerRuntime(
            config: server,
            project: Project(name: "launch-test", root: root.path, servers: [server]),
            settings: MarinaConfig()
        )
    }

    override func tearDown() async throws {
        runtime.stop()
        _ = spin(upTo: 8) { !self.runtime.isRunning }
        // LogStore writes to the real log folder: remove the file made here.
        try? FileManager.default.removeItem(at: MarinaPaths.logFile(forServer: runtime.id))
        try? FileManager.default.removeItem(at: root)
    }

    func testStopBeforeTheQueuedLaunchCancelsIt() {
        runtime.start()
        runtime.stop()

        XCTAssertFalse(spin(upTo: 3) { self.runtime.pid != nil || !self.launchedPIDs().isEmpty })
        XCTAssertEqual(runtime.state, .stopped)
    }

    func testRestartsBeforeTheQueuedLaunchStartASingleProcess() {
        runtime.start()
        runtime.restart()
        runtime.restart()

        XCTAssertTrue(spin(upTo: 20) { !self.launchedPIDs().isEmpty })
        _ = spin(upTo: 3) { self.launchedPIDs().count > 1 }
        XCTAssertEqual(launchedPIDs(), [runtime.pid].compactMap { $0 })
    }

    func testStartAfterACancelledLaunchStillRuns() {
        runtime.start()
        runtime.stop()
        runtime.start()

        XCTAssertTrue(spin(upTo: 20) { !self.launchedPIDs().isEmpty })
        XCTAssertEqual(launchedPIDs(), [runtime.pid].compactMap { $0 })
        XCTAssertTrue(runtime.isRunning)
    }

    func testALateHealthAnswerDoesNotCancelTheQueuedLaunch() {
        runtime.start()
        // A probe of the previous process can answer here and change the state.
        runtime.handleHealthResult(true)
        XCTAssertEqual(runtime.state, .running)

        XCTAssertTrue(spin(upTo: 20) { !self.launchedPIDs().isEmpty })
    }

    private func launchedPIDs() -> [Int32] {
        let text = (try? String(contentsOf: launches, encoding: .utf8)) ?? ""
        return text.split(separator: "\n").compactMap { Int32($0) }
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

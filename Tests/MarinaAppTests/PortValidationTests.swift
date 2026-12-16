@testable import MarinaApp
import MarinaCore
import XCTest

/// An out-of-range port used to abort the app, and with it every supervised
/// server. A failure here is a crash of the test process, not an assertion.
final class PortValidationTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    func testParseAcceptsOnlyUsablePorts() {
        XCTAssertEqual(PortNumber.parse("1"), 1)
        XCTAssertEqual(PortNumber.parse("65535"), 65_535)
        for text in ["0", "-5", "65536", "70000", "99999999999999999999", "", "abc"] {
            XCTAssertNil(PortNumber.parse(text), "'\(text)' must be refused")
        }
    }

    func testAnOutOfRangeEnvPortIsIgnored() throws {
        for value in ["70000", "-5", "0"] {
            try write("package.json", #"{"scripts":{"dev":"node server.js"}}"#)
            try write(".env", "PORT=\(value)\n")
            let found = CommandDetector.suggestions(inProjectRoot: root.path)
            XCTAssertEqual(found.map(\.command), ["npm run dev"], value)
            XCTAssertEqual(found.map(\.port), [nil], value)
        }
    }

    func testAnOutOfRangeScriptPortIsIgnored() throws {
        try write("package.json", #"{"scripts":{"dev":"node server.js --port 99999"}}"#)
        try write("Procfile", "web: node server.js --port 70000\n")

        let found = CommandDetector.suggestions(inProjectRoot: root.path)

        XCTAssertEqual(found.count, 2)
        XCTAssertTrue(found.allSatisfy { $0.port == nil })
    }

    func testAValidPortIsStillDetected() throws {
        try write("package.json", #"{"scripts":{"dev":"node server.js"}}"#)
        try write(".env", "PORT=65535\n")

        XCTAssertEqual(CommandDetector.suggestions(inProjectRoot: root.path).map(\.port), [65_535])
    }

    func testHealthCheckOnAnOutOfRangePortIsJustUnreachable() {
        for port in [-5, 70_000] {
            XCTAssertFalse(HealthChecker.tcpReachable(port: port, timeout: 0.1), "\(port)")
        }
    }

    private func write(_ name: String, _ text: String) throws {
        try text.write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }
}

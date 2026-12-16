import AppKit
@testable import MarinaApp
import MarinaCore
import XCTest

/// Server output can hold text from anywhere. It must not reach the clipboard or
/// the terminal's image decoders.
final class TerminalOutputFilterTests: XCTestCase {
    private let images: [String: [UInt8]] = [
        "sixel": bytes("\u{1B}Pq#0!100000000?$-\u{1B}\\"),
        "sixel with parameters": bytes("\u{1B}P0;1;0q#0!100000000?\u{1B}\\"),
        "kitty": bytes("\u{1B}_Ga=T,f=32,s=1,v=1,c=1000000,r=1;/////w==\u{1B}\\"),
        "8-bit sixel inside a CSI": bytes("\u{1B}[1") + [0x90] + bytes("q#0!100000000?\u{1B}\\"),
        "8-bit kitty after an escape": [0x1B, 0x9F] + bytes("Ga=T,c=1000000;/////w==\u{1B}\\"),
        "8-bit sixel inside an SOS string": bytes("\u{1B}X") + [0x90] + bytes("q#0!100000000?\u{1B}\\"),
    ]

    func testImageSequencesAreRemovedHoweverTheyAreSplit() {
        for (name, image) in images {
            let input = Self.bytes("before") + image + Self.bytes("after")
            for size in 1...input.count {
                let output = run(input, sliceSize: size)
                let text = String(decoding: output, as: UTF8.self)
                XCTAssertFalse(text.contains("#0!"), "\(name), slices of \(size)")
                XCTAssertFalse(text.contains("a=T"), "\(name), slices of \(size)")
                XCTAssertTrue(text.hasPrefix("before"), "\(name), slices of \(size)")
                XCTAssertTrue(text.hasSuffix("after"), "\(name), slices of \(size)")
            }
        }
    }

    func testOrdinaryOutputIsUntouched() {
        // Accents and emoji hold the bytes that open a string in 8-bit form.
        let input = Self.bytes(
            "\u{1B}[1;32m✓ prêt\u{1B}[0m ß 🐟 ПРИВЕТ\r\n"
                + "\u{1B}]0;title\u{07}\u{1B}]8;;http://localhost:3000\u{1B}\\link\u{1B}]8;;\u{1B}\\"
                + "\u{1B}(B\u{1B}[2K\u{1B}[?25l\u{1B}[38;2;1;2;3mx\u{1B}[m\r\n"
                + "\u{1B}[?1;1049;2004hy\u{1B}[40;69H\u{1B}[69hy\u{1B}[?69$p\u{1B}[?25;7lyes\r\n"
        )
        for size in 1...input.count {
            XCTAssertEqual(run(input, sliceSize: size), input, "slices of \(size)")
        }
    }

    func testScreenChecksumRequestsAreCancelled() {
        let requests: [[UInt8]] = [
            Self.bytes("\u{1B}[1;1;1;1;9;9*y"),
            Self.bytes("\u{1B}[1;1;1;1;9;9y"),
            Self.bytes("\u{1B}[1;1\n;1;1;9;9*\u{18}y"),
            [0x1B, 0x9B] + Self.bytes("1;1;1;1;9;9*y"),
        ]
        for request in requests {
            let input = request + Self.bytes("yes")
            let expected = Array(request.dropLast()) + [0x1A] + Self.bytes("yes")
            for size in 1...input.count {
                XCTAssertEqual(run(input, sliceSize: size), expected, "slices of \(size)")
            }
        }
    }

    func testBlockedModesAreRenamedAndOthersKept() {
        let cases = [
            "\u{1B}[?69h": "\u{1B}[?690h",
            "\u{1B}[?40h": "\u{1B}[?400h",
            "\u{1B}[?0069h": "\u{1B}[?00690h",
            "\u{1B}[?1;69;25h": "\u{1B}[?1;690;25h",
            "\u{1B}[?40:69h": "\u{1B}[?400:690h",
            "\u{1B}[?6\n9h": "\u{1B}[?6\n90h",
            "\u{1B}[?6\u{18}9h": "\u{1B}[?6\u{18}90h",
            "\u{1B}[?25h\u{1B}[69h": "\u{1B}[?25h\u{1B}[69h",
        ]
        for (input, expected) in cases {
            for size in 1...input.utf8.count {
                let output = run(Self.bytes(input), sliceSize: size)
                XCTAssertEqual(output, Self.bytes(expected), "\(input.dropFirst()), slices of \(size)")
            }
        }
    }

    private func run(_ input: [UInt8], sliceSize: Int) -> [UInt8] {
        var filter = TerminalOutputFilter()
        return stride(from: 0, to: input.count, by: sliceSize).flatMap {
            Array(filter.filter(input[$0..<min($0 + sliceSize, input.count)]))
        }
    }

    private static func bytes(_ text: String) -> [UInt8] { Array(text.utf8) }
}

@MainActor
final class TerminalOutputTests: XCTestCase {
    private var runtime: ServerRuntime!

    override func setUp() async throws {
        let server = ServerConfig(name: "output-test", command: "true")
        runtime = ServerRuntime(
            config: server,
            project: Project(name: "output-test", root: NSTemporaryDirectory(), servers: [server]),
            settings: MarinaConfig()
        )
    }

    override func tearDown() async throws {
        // LogStore writes to the real log folder: remove the file made here.
        try? FileManager.default.removeItem(at: MarinaPaths.logFile(forServer: runtime.id))
    }

    func testOutputCannotReplaceTheClipboard() {
        let marker = "marina-test-\(UUID().uuidString)"
        feed("\u{1B}]52;c;\(Data(marker.utf8).base64EncodedString())\u{07}done")

        XCTAssertEqual(firstLine(), "done")
        XCTAssertNotEqual(NSPasteboard.general.string(forType: .string), marker)
    }

    func testImagesTakeNoRoomInTheTerminal() {
        // Small on purpose: each one moves the cursor down when it is drawn.
        let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="
        for image in [
            "\u{1B}Pq#0;2;100;0;0#0!40~-!40~-!40~-!40~-!40~-!40~-!40~-!40~-\u{1B}\\",
            "\u{1B}_Ga=T,f=32,s=1,v=1,c=4,r=4;/////w==\u{1B}\\",
            "\u{1B}]1337;File=inline=1;width=80px;height=80px;preserveAspectRatio=0:\(png)\u{07}",
        ] {
            feed("\u{1B}[2J\u{1B}[H\(image)done")
            XCTAssertEqual(firstLine(), "done", String(image.dropFirst().prefix(12)))
        }
    }

    func testOutputCannotTurnOnTheMargins() {
        // With margins, column 1 would be the fifth one.
        feed("\u{1B}[?69h\u{1B}[?6h\u{1B}[5;10s\u{1B}[1Gdone")
        XCTAssertEqual(firstLine(), "done")
    }

    func testOutputCannotChangeTheColumns() {
        let columns = runtime.terminalView().getTerminal().cols
        feed("\u{1B}[?40h\u{1B}[?3h\u{1B}[?3l\u{1B}[?40;3hdone")
        XCTAssertEqual(runtime.terminalView().getTerminal().cols, columns)
    }

    func testAnotherModeInTheSameSequenceStillApplies() {
        feed("\u{1B}[?69;1h")
        XCTAssertTrue(runtime.terminalView().getTerminal().applicationCursor)
    }

    func testCancelledChecksumRequestLeavesTheNextTextAlone() {
        feed("\u{1B}[1;1;1;1;1;1*ydone")
        XCTAssertEqual(firstLine(), "done")
    }

    func testColumnsArePredictedForEveryWidth() throws {
        let view = try XCTUnwrap(runtime.terminalView() as? ServerTerminalView)
        for step in 0...400 {
            let width = 700 + CGFloat(step) / 2
            let predicted = view.columns(forWidth: width)
            view.setFrameSize(NSSize(width: width, height: 480))
            XCTAssertTrue([0, 1].contains(predicted - view.getTerminal().cols), "width \(width)")
        }
    }

    func testGrowingColumnByColumnRewrapsTheText() throws {
        let view = try XCTUnwrap(runtime.terminalView() as? ServerTerminalView)
        let terminal = view.getTerminal()
        let start = terminal.cols
        let cell = (view.frame.width / CGFloat(start)).rounded(.down)
        let text = String((0..<(start + 5)).map { Character(UnicodeScalar(UInt8(97 + $0 % 26))) })
        feed(text + "\r\nnext\r\n")
        XCTAssertEqual(firstLine(), String(text.prefix(start)))

        var width = view.frame.width
        while terminal.cols < start + 5 {
            let before = terminal.cols
            width += cell / 2
            view.setFrameSize(NSSize(width: width, height: 480))
            XCTAssertLessThanOrEqual(terminal.cols, before + 1)
            XCTAssertEqual(firstLine(), String(text.prefix(terminal.cols)))
        }
        XCTAssertEqual(terminal.getLine(row: 1)?.translateToString(trimRight: true), "next")
    }

    private func feed(_ text: String) {
        _ = runtime.terminalView()
        runtime.dataReceived(slice: Array(text.utf8)[...])
        // dataReceived queues the work on the main queue.
        let fed = expectation(description: "fed")
        DispatchQueue.main.async { fed.fulfill() }
        wait(for: [fed], timeout: 5)
    }

    private func firstLine() -> String? {
        runtime.terminalView().getTerminal().getLine(row: 0)?.translateToString(trimRight: true)
    }
}

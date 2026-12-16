@testable import MarinaApp
import XCTest

/// `marina logs` prints these lines in the user's own terminal, so a server must
/// not be able to slip a control sequence through.
final class LogSanitizerTests: XCTestCase {
    func testDropsEveryControlCharacterExceptTab() {
        // ESC and CR have their own handling, covered below.
        let handledApart: Set<UInt32> = [0x09, 0x0D, 0x1B]
        for value in Array(0x00...0x1F) + Array(0x7F...0x9F) where !handledApart.contains(UInt32(value)) {
            let scalar = Unicode.Scalar(UInt32(value))!
            XCTAssertEqual(LogStore.sanitize("a\(scalar)b"), "ab", String(format: "U+%04X", value))
        }
    }

    func testEightBitSequencesCannotReachTheTerminal() {
        XCTAssertEqual(LogStore.sanitize("a\u{9B}31mb"), "a31mb")
        XCTAssertEqual(LogStore.sanitize("before\u{9B}2J\u{9B}HFAKE"), "before2JHFAKE")
        XCTAssertEqual(LogStore.sanitize("a\u{9B}52;c;ZHVtbXk=\u{9C}b"), "a52;c;ZHVtbXk=b")
    }

    func testKeepsExistingEscapeAndCarriageReturnHandling() {
        XCTAssertEqual(LogStore.sanitize("\u{1B}[32mok\u{1B}[0m"), "ok")
        XCTAssertEqual(LogStore.sanitize("\u{1B}]0;title\u{07}ok"), "ok")
        XCTAssertEqual(LogStore.sanitize("10%\r50%\r100%"), "100%")
    }

    func testKeepsTabsAndPrintableUnicode() {
        XCTAssertEqual(LogStore.sanitize("a\tb é ✓ 🚀 \u{A0}"), "a\tb é ✓ 🚀 \u{A0}")
    }
}

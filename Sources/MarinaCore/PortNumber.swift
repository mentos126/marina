import Foundation

/// TCP port validation. `UInt16(port)` and `port...65_535` both trap on an
/// out-of-range value, so any port that comes from a file, a form or a request
/// has to go through here first.
public enum PortNumber {
    public static let range = 1...65_535

    public static func isValid(_ port: Int) -> Bool { range.contains(port) }

    /// The port written in `text`, or nil when it is not a usable port number.
    public static func parse(_ text: some StringProtocol) -> Int? {
        guard let port = Int(text), isValid(port) else { return nil }
        return port
    }
}

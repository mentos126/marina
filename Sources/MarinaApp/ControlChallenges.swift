import CryptoKit
import Foundation
import MarinaCore

/// Single-use challenges for signed control requests.
///
/// A challenge carries its own expiry and authenticator, so issuing one stores
/// nothing: `/ping` needs no token and must not let a caller grow this process.
/// Only redeemed challenges are remembered, until they expire. The key lives as
/// long as the app, so a request signed for an earlier launch is worthless.
final class ControlChallenges {
    private let key = SymmetricKey(size: .bits256)
    private let lifetime: TimeInterval
    private let now: () -> TimeInterval
    private let lock = NSLock()
    private var redeemed: [String: TimeInterval] = [:]

    init(
        lifetime: TimeInterval = 30,
        now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.lifetime = lifetime
        self.now = now
    }

    func issue() -> String {
        let stem = "\(Int((now() + lifetime) * 1000)).\(ControlToken.randomHex())"
        return "\(stem).\(authenticator(for: stem))"
    }

    /// True once for each challenge issued here that has not expired.
    func redeem(_ challenge: String) -> Bool {
        let parts = challenge.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, let milliseconds = Int(parts[0]),
              ControlToken.matches(String(parts[2]), authenticator(for: "\(parts[0]).\(parts[1])"))
        else { return false }

        let current = now()
        let expiry = TimeInterval(milliseconds) / 1000
        guard expiry > current else { return false }

        lock.lock()
        defer { lock.unlock() }
        redeemed = redeemed.filter { $0.value > current }
        return redeemed.updateValue(expiry, forKey: challenge) == nil
    }

    private func authenticator(for stem: String) -> String {
        HMAC<SHA256>.authenticationCode(for: Data(stem.utf8), using: key)
            .map { String(format: "%02x", $0) }.joined()
    }
}

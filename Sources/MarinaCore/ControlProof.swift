import CryptoKit
import Foundation

/// How the CLI and the app prove to each other that they hold the control token
/// without ever sending it.
///
/// The client sends a nonce with `/ping`. The app answers with a single-use
/// challenge and a proof computed over both, which only a token holder can
/// produce. The client then signs its request over that challenge. Whoever else
/// listens on the port learns nothing it can reuse.
public enum ControlProof {
    /// Lowercased, as `HTTPRequest` stores header names.
    public static let nonceHeader = "x-marina-nonce"
    private static let scheme = "Marina"

    public static func makeNonce() -> String { ControlToken.randomHex() }

    /// The nonce is signed, so only the exact shape `makeNonce` produces is accepted.
    public static func isNonce(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { byte in
            (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
                || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(byte)
        }
    }

    /// Proof that the listener on `port` holds the token.
    public static func server(token: String, port: Int, nonce: String, challenge: String) -> String {
        sign(["marina-server-v1", String(port), nonce, challenge], token: token)
    }

    /// Signature of one request. The label keeps it distinct from a server proof.
    public static func client(
        token: String, method: String, target: String, challenge: String, body: Data
    ) -> String {
        let bodyHash = hex(SHA256.hash(data: body))
        return sign(["marina-client-v1", method, target, challenge, bodyHash], token: token)
    }

    public static func authorization(challenge: String, signature: String) -> String {
        "\(scheme) \(challenge):\(signature)"
    }

    /// Nil when the header does not use this scheme.
    public static func parse(authorization: String?) -> (challenge: String, signature: String)? {
        guard let parts = authorization?.split(separator: " ", maxSplits: 1),
              parts.count == 2, parts[0].lowercased() == scheme.lowercased() else { return nil }
        let values = parts[1].split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        return (String(values[0]), values.count == 2 ? String(values[1]) : "")
    }

    private static func sign(_ fields: [String], token: String) -> String {
        let message = Data(fields.joined(separator: "\n").utf8)
        return hex(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: Data(token.utf8))))
    }

    private static func hex<Bytes: Sequence>(_ bytes: Bytes) -> String where Bytes.Element == UInt8 {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
}

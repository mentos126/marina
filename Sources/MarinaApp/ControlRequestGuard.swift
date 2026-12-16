import Foundation
import MarinaCore

/// Decides whether a request reaching the control API is allowed to run.
///
/// Binding to 127.0.0.1 keeps the API off the network, but it does not make the
/// loopback interface a trust boundary: the browser the user is running lives
/// there too, and a page it loads can post to a fixed local port. This guard
/// closes that path first, then requires the shared token for anything that
/// exposes secrets or starts a command.
struct ControlRequestGuard {
    struct Rejection: Equatable {
        let status: Int
        let message: String
    }

    /// Routes the sandboxed App Store companion needs. They cannot read an
    /// environment, a log, or run a new command: at worst they start or stop a
    /// server this user already configured. Without the token they also hide
    /// commands and paths, and cannot run a temporary job again. Everything else
    /// needs the token.
    static let tokenFreePaths: Set<String> = ["/ping", "/status", "/start", "/stop", "/restart"]

    let port: Int
    let token: String
    private let challenges = ControlChallenges()

    init(port: Int, token: String) {
        self.port = port
        self.token = token
    }

    private var allowedHosts: Set<String> {
        var hosts: Set<String> = ["127.0.0.1:\(port)", "localhost:\(port)", "[::1]:\(port)"]
        // A client omits the port only when it is the scheme default.
        if port == 80 { hosts.formUnion(["127.0.0.1", "localhost", "[::1]"]) }
        return hosts
    }

    func rejection(for request: HTTPRequest) -> Rejection? {
        // No first-party client sends any of these. A browser sends at least one
        // on every request it originates, whichever tag the page uses.
        for header in ["origin", "cookie", "sec-fetch-site", "sec-fetch-mode", "sec-fetch-dest"] {
            if request.headers[header] != nil {
                return Rejection(
                    status: 403,
                    message: "Browser-originated requests are refused. Use the marina CLI."
                )
            }
        }

        // Defeats DNS rebinding: a page served from an attacker domain that
        // re-resolves to 127.0.0.1 still names that domain here.
        guard let host = request.headers["host"]?.lowercased(), allowedHosts.contains(host) else {
            return Rejection(status: 403, message: "Unexpected Host header for a loopback API")
        }

        // A cross-origin JSON body needs a CORS preflight, and this server
        // answers no preflight, so requiring JSON removes the no-preflight path
        // that a text/plain body would otherwise take.
        if !request.body.isEmpty {
            let contentType = request.headers["content-type"]?.lowercased() ?? ""
            guard contentType.hasPrefix("application/json") else {
                return Rejection(status: 415, message: "Request bodies must be application/json")
            }
        }

        // Refused even where no token is needed: a signed caller expects the
        // full answer, not the reduced one an anonymous caller gets.
        if request.signature == .refused {
            return Rejection(status: 401, message: "The request signature is invalid or expired")
        }

        if !Self.tokenFreePaths.contains(request.path) {
            guard hasValidToken(request) else {
                return Rejection(
                    status: 401,
                    message: "\(request.path) needs the API token from ~/.config/marina/token"
                )
            }
        }

        return nil
    }

    /// What `/ping` answers to a client that asks for proof before it says more.
    func proof(forNonce nonce: String) -> (challenge: String, proof: String) {
        let challenge = challenges.issue()
        return (challenge, ControlProof.server(token: token, port: port, nonce: nonce, challenge: challenge))
    }

    /// Spends the challenge, so call it once per request. The signature comes
    /// first: only a token holder can make the app remember a challenge.
    func checkSignature(of request: HTTPRequest) -> HTTPRequest.Signature {
        guard let sent = ControlProof.parse(authorization: request.headers["authorization"]) else { return .absent }
        let expected = ControlProof.client(
            token: token,
            method: request.method,
            target: request.target,
            challenge: sent.challenge,
            body: request.body
        )
        guard ControlToken.matches(sent.signature, expected), challenges.redeem(sent.challenge) else {
            return .refused
        }
        return .valid
    }

    func hasValidToken(_ request: HTTPRequest) -> Bool {
        if request.signature == .valid { return true }
        guard let presented = request.bearerToken else { return false }
        return ControlToken.matches(presented, token)
    }
}

extension MarinaStatus {
    /// What a caller without the token may read: names, states and metrics, but
    /// no command line or path, since a command can hold a secret.
    var withoutCommands: MarinaStatus {
        var status = self
        for p in status.projects.indices {
            status.projects[p].root = ""
            for s in status.projects[p].servers.indices {
                status.projects[p].servers[s].command = ""
                status.projects[p].servers[s].directory = ""
                status.projects[p].servers[s].lastError = nil
            }
        }
        // A temporary job is named after its command by default.
        status.temporaryServers = []
        return status
    }
}

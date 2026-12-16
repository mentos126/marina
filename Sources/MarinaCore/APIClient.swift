import Foundation

public enum MarinaClientError: LocalizedError {
    case appNotRunning
    /// Something answers on the port without proving that it holds the token.
    case unverifiedServer(port: Int)
    case transport(String)
    case api(String)
    case badResponse

    public var errorDescription: String? {
        switch self {
        case .appNotRunning:
            return "Marina is not running and could not be launched. Open Marina.app, then retry."
        case .unverifiedServer(let port):
            let override = ProcessInfo.processInfo.environment[ControlToken.environmentKey]?.isEmpty == false
                ? " \(ControlToken.environmentKey) is set: check that it matches the app's token."
                : ""
            return "Port \(port) answers but did not prove that it is Marina, so nothing was sent to it."
                + " If Marina was just updated, quit it and open it again."
                + override
                + " Otherwise another process holds the port: lsof -nP -iTCP:\(port) -sTCP:LISTEN"
        case .transport(let m): return "Cannot reach Marina: \(m)"
        case .api(let m): return m
        case .badResponse: return "Marina returned a response that could not be parsed."
        }
    }
}

/// Synchronous client for the app's local control API. Used by the CLI, which is
/// short-lived and has no run loop of its own.
public final class MarinaClient {
    private let port: Int
    private let session: URLSession
    private let token: () -> String?

    public init(port: Int? = nil, token: @escaping () -> String? = { ControlToken.current() }) {
        self.token = token
        if let port {
            self.port = port
        } else {
            // The API port lives in the config, so a hand-edited port still works.
            self.port = ConfigStore.read(from: MarinaPaths.configFile)?.apiPort ?? MarinaConfig.defaultAPIPort
        }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        cfg.waitsForConnectivity = false
        self.session = URLSession(configuration: cfg)
    }

    public var baseURL: URL { URL(string: "http://127.0.0.1:\(port)")! }

    private enum Probe {
        case silent
        case unverified
        /// Proven to hold `token`, with a challenge good for one request.
        case marina(token: String, challenge: String)
    }

    /// False when nothing answers. Throws when something that is not provably
    /// Marina does: launching the app would not free the port.
    public func isReachable(timeout: TimeInterval = 1.0) throws -> Bool {
        switch probe(timeout: timeout) {
        case .silent: return false
        case .unverified: throw MarinaClientError.unverifiedServer(port: port)
        case .marina: return true
        }
    }

    private func probe(timeout: TimeInterval) -> Probe {
        let nonce = ControlProof.makeNonce()
        var request = URLRequest(url: baseURL.appendingPathComponent("ping"))
        request.timeoutInterval = timeout
        request.setValue(nonce, forHTTPHeaderField: ControlProof.nonceHeader)

        let reply = send(request, wait: timeout + 0.5)
        guard reply.answered else { return .silent }
        // Read after the answer: the app writes the token on its first start.
        guard let data = reply.data, let token = token(),
              let envelope = try? MarinaAPI.decoder().decode(MarinaAPI.Envelope<[String: String]>.self, from: data),
              let challenge = envelope.data?["challenge"], let proof = envelope.data?["proof"],
              ControlToken.matches(
                  proof,
                  ControlProof.server(token: token, port: port, nonce: nonce, challenge: challenge)
              )
        else { return .unverified }
        return .marina(token: token, challenge: challenge)
    }

    private func send(
        _ request: URLRequest, wait: TimeInterval
    ) -> (answered: Bool, data: Data?, error: Error?) {
        var reply: (answered: Bool, data: Data?, error: Error?) = (false, nil, nil)
        let sem = DispatchSemaphore(value: 0)
        let task = session.dataTask(with: request) { data, response, error in
            reply = (response is HTTPURLResponse, data, error)
            sem.signal()
        }
        task.resume()
        guard sem.wait(timeout: .now() + wait) == .success else {
            task.cancel()
            return (false, nil, nil)
        }
        return reply
    }

    /// Launches Marina.app and waits for its API to answer.
    @discardableResult
    public func launchAppIfNeeded(timeout: TimeInterval = 20) throws -> Bool {
        if try isReachable() { return true }
        let candidates = [
            "/Applications/Marina.app",
            NSString(string: "~/Applications/Marina.app").expandingTildeInPath,
        ]
        guard let appPath = candidates.first(where: { FileManager.default.fileExists(atPath: $0) }) else {
            return false
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = ["-g", appPath]
        try? proc.run()
        proc.waitUntilExit()

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try isReachable(timeout: 0.6) { return true }
            Thread.sleep(forTimeInterval: 0.4)
        }
        return false
    }

    public func request<Body: Codable, Response: Codable>(
        _ method: String,
        _ path: String,
        body: Body?,
        as: Response.Type,
        autoLaunch: Bool = true
    ) throws -> Response {
        // Built by hand: appendingPathComponent would escape the "?" of a query.
        guard let url = URL(string: baseURL.absoluteString + "/" + path) else {
            throw MarinaClientError.transport("bad path '\(path)'")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        if let body {
            request.httpBody = try MarinaAPI.encoder().encode(body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        try authorize(&request, url: url, autoLaunch: autoLaunch)

        let reply = send(request, wait: 20)
        if let error = reply.error { throw MarinaClientError.transport(error.localizedDescription) }
        guard let result = reply.data else { throw MarinaClientError.transport("no response") }

        guard let envelope = try? MarinaAPI.decoder().decode(MarinaAPI.Envelope<Response>.self, from: result) else {
            throw MarinaClientError.badResponse
        }
        guard envelope.ok, let data = envelope.data else {
            throw MarinaClientError.api(envelope.error ?? "unknown error")
        }
        return data
    }

    /// Signs the request instead of attaching the token: another process could
    /// take the port between the check and the request.
    private func authorize(_ request: inout URLRequest, url: URL, autoLaunch: Bool) throws {
        var probed = probe(timeout: autoLaunch ? 1 : 5)
        if case .silent = probed, autoLaunch {
            guard try launchAppIfNeeded() else { throw MarinaClientError.appNotRunning }
            probed = probe(timeout: 5)
        }
        switch probed {
        case .silent: throw MarinaClientError.appNotRunning
        case .unverified: throw MarinaClientError.unverifiedServer(port: port)
        case .marina(let token, let challenge):
            let parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let target = (parts?.percentEncodedPath ?? "") + (parts?.percentEncodedQuery.map { "?\($0)" } ?? "")
            let signature = ControlProof.client(
                token: token,
                method: request.httpMethod ?? "GET",
                target: target,
                challenge: challenge,
                body: request.httpBody ?? Data()
            )
            request.setValue(
                ControlProof.authorization(challenge: challenge, signature: signature),
                forHTTPHeaderField: "Authorization"
            )
        }
    }

    public func get<Response: Codable>(_ path: String, as type: Response.Type) throws -> Response {
        try request("GET", path, body: Optional<MarinaAPI.Empty>.none, as: type)
    }

    public func post<Body: Codable, Response: Codable>(_ path: String, _ body: Body, as type: Response.Type) throws -> Response {
        try request("POST", path, body: body, as: type)
    }
}

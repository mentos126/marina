import AppKit
import Foundation
import Network
import MarinaCore

/// Tiny HTTP/1.1 server bound to 127.0.0.1 only. This is the surface an agent
/// drives through the `marina` CLI.
///
/// Loopback keeps the API off the network but does not authorize a caller: the
/// user's browser is on loopback too. Every request goes through
/// `ControlRequestGuard` before it is routed.
final class ControlServer {
    /// Largest request Marina will buffer. The bodies here are small JSON
    /// objects; anything larger is a caller trying to grow this process.
    private static let maxRequestBytes = 1 << 20
    /// A request that never completes its body must not hold a connection open.
    private static let requestTimeout: TimeInterval = 15

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "dev.marina.api")
    private let supervisor: Supervisor
    private(set) var port: Int
    private var requestGuard: ControlRequestGuard?

    /// `start()` sets the guard; a test passes one to leave the user's token alone.
    init(supervisor: Supervisor, port: Int, requestGuard: ControlRequestGuard? = nil) {
        self.supervisor = supervisor
        self.port = port
        self.requestGuard = requestGuard
    }

    func start() {
        stop()
        guard let rawPort = UInt16(exactly: port), let nwPort = NWEndpoint.Port(rawValue: rawPort) else {
            report("\(port) is not a valid port.")
            return
        }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        // Loopback only: this API can start processes, it must never be remote.
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: nwPort)

        do {
            let listener = try NWListener(using: params)
            listener.newConnectionHandler = { [weak self] connection in
                self?.handle(connection)
            }
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    // Only once the port is ours: a second copy of the app must
                    // not replace the token the first one is using.
                    if self.requestGuard == nil {
                        self.requestGuard = ControlRequestGuard(port: self.port, token: ControlToken.loadOrCreate())
                    }
                    self.report(nil)
                case .waiting(let error), .failed(let error):
                    self.report(
                        error == .posix(.EADDRINUSE)
                            ? "Another process holds port \(self.port). Stop it, then reopen Marina."
                            : "Port \(self.port) is unavailable: \(error.localizedDescription)"
                    )
                default:
                    break
                }
            }
            listener.start(queue: queue)
            self.listener = listener
        } catch {
            report("Port \(port) is unavailable: \(error.localizedDescription)")
        }
    }

    /// Shown in the app: without its API, the CLI and the agents cannot reach it.
    private func report(_ problem: String?) {
        if let problem { NSLog("[marina] control API unavailable: \(problem)") }
        DispatchQueue.main.async { self.supervisor.controlAPIProblem = problem }
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    // MARK: - Connection handling

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + Self.requestTimeout) { connection.cancel() }
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }

            let declared = HTTPRequest.declaredContentLength(in: buffer) ?? 0
            if buffer.count > Self.maxRequestBytes || declared > Self.maxRequestBytes {
                self.send(status: 413, message: "Request larger than 1 MB", on: connection)
                return
            }

            if let request = HTTPRequest(buffer) {
                self.respond(to: request, on: connection)
                return
            }
            if error != nil || isComplete {
                connection.cancel()
                return
            }
            self.receive(connection, buffer: buffer)
        }
    }

    private func respond(to request: HTTPRequest, on connection: NWConnection) {
        guard let requestGuard else {
            send(status: 503, message: "Marina is still starting", on: connection)
            return
        }
        var request = request
        request.signature = requestGuard.checkSignature(of: request)
        if let rejection = requestGuard.rejection(for: request) {
            send(status: rejection.status, message: rejection.message, on: connection)
            return
        }
        DispatchQueue.main.async { [request] in
            let (status, body) = self.route(request)
            self.send(status: status, body: body, on: connection)
        }
    }

    private func send(status: Int, message: String, on connection: NWConnection) {
        send(status: status, body: (try? fail(message)) ?? Data(), on: connection)
    }

    private func send(status: Int, body: Data, on connection: NWConnection) {
        var head = "HTTP/1.1 \(status) \(status == 200 ? "OK" : "Error")\r\n"
        head += "Content-Type: application/json\r\n"
        head += "Content-Length: \(body.count)\r\n"
        // No Access-Control-Allow-Origin, ever: a browser must not read this.
        head += "Connection: close\r\n\r\n"
        var payload = Data(head.utf8)
        payload.append(body)
        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    // MARK: - Routing

    func route(_ request: HTTPRequest) -> (Int, Data) {
        let hasToken = requestGuard?.hasValidToken(request) == true
        do {
            switch (request.method, request.path) {
            case ("GET", "/ping"):
                var reply = ["pong": marinaVersion]
                if let nonce = request.headers[ControlProof.nonceHeader], ControlProof.isNonce(nonce),
                   let answer = requestGuard?.proof(forNonce: nonce) {
                    reply["challenge"] = answer.challenge
                    reply["proof"] = answer.proof
                }
                return (200, try ok(reply))

            case ("GET", "/status"):
                // A CLI reading metrics counts as an observer: it keeps the
                // sampler warm and refreshes a sample the idle cadence let age.
                supervisor.noteControlAPIActivity()
                return (200, try ok(hasToken ? supervisor.status : supervisor.status.withoutCommands))

            case ("GET", "/config"):
                return (200, try ok(supervisor.settings))

            case ("POST", "/start"), ("POST", "/stop"), ("POST", "/restart"):
                let body: MarinaAPI.TargetRequest = try request.decode()
                return (200, try ok(try act(request.path, body, hasToken: hasToken)))

            case ("GET", "/logs"):
                let query = request.query["server"] ?? ""
                let tail = Int(request.query["tail"] ?? "200") ?? 200
                guard let runtime = supervisor.resolveServer(query) else {
                    return (404, try fail("No server matching '\(query)'"))
                }
                return (200, try ok(MarinaAPI.LogsResponse(server: runtime.config.name, lines: runtime.logTail(tail))))

            case ("GET", "/temporary/status"):
                let id = request.query["id"] ?? ""
                guard supervisor.temporaryRuntimeIDs.contains(id),
                      let job = supervisor.runtime(for: id)?.temporaryJobStatus else {
                    return (404, try fail("No temporary job matching '\(id)'"))
                }
                return (200, try ok(job))

            case ("POST", "/projects/add"):
                let body: MarinaAPI.AddProjectRequest = try request.decode()
                let root = NSString(string: body.root).expandingTildeInPath
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: root, isDirectory: &isDir), isDir.boolValue else {
                    return (400, try fail("Directory does not exist: \(root)"))
                }
                if supervisor.resolveProject(body.name) != nil {
                    return (400, try fail("A project named '\(body.name)' already exists"))
                }
                let memoryLimitMode = body.memoryLimitMode ?? .inherit
                if memoryLimitMode == .custom, !validMemoryLimit(body.memoryLimitBytes) {
                    return (400, try fail("Custom memory limit must be between 128 MB and 1 TB"))
                }
                let project = supervisor.addProject(
                    name: body.name,
                    root: root,
                    icon: body.icon,
                    color: body.color,
                    memoryLimitMode: memoryLimitMode,
                    memoryLimitBytes: body.memoryLimitBytes
                )
                return (200, try ok(project))

            case ("POST", "/projects/remove"):
                let body: MarinaAPI.RemoveRequest = try request.decode()
                guard let query = body.project, let project = supervisor.resolveProject(query) else {
                    return (404, try fail("No project matching '\(body.project ?? "")'"))
                }
                supervisor.removeProject(id: project.id)
                return (200, try ok(MarinaAPI.ActionResponse(affected: [project.id], message: "Removed project \(project.name)")))

            case ("POST", "/servers/add"):
                let body: MarinaAPI.AddServerRequest = try request.decode()
                guard let project = supervisor.resolveProject(body.project) else {
                    return (404, try fail("No project matching '\(body.project)'"))
                }
                if project.servers.contains(where: { $0.name.caseInsensitiveCompare(body.name) == .orderedSame }) {
                    return (400, try fail("\(project.name) already has a server named '\(body.name)'"))
                }
                guard validPort(body.port) else { return (400, try fail(Self.invalidPortMessage)) }
                if let port = body.port, let conflict = supervisor.server(configuredOn: port) {
                    let next = supervisor.nextAvailablePort(startingAt: 3000)
                    return (400, try fail(
                        "Port \(port) is already configured for \(conflict.project.name)/\(conflict.server.name). Try \(next)."
                    ))
                }
                guard validActions(body.actions ?? []) else {
                    return (400, try fail("Actions need unique non-empty names and non-empty commands"))
                }
                let server = ServerConfig(
                    name: body.name,
                    command: body.command,
                    port: body.port,
                    directory: body.directory,
                    env: body.env ?? [:],
                    healthURL: body.healthURL,
                    healthStatus: body.healthStatus,
                    autoRestart: body.autoRestart ?? true,
                    actions: body.actions ?? []
                )
                supervisor.addServer(projectID: project.id, server: server)
                if body.start == true { supervisor.start(serverID: server.id) }
                return (200, try ok(server))

            case ("POST", "/temporary/run"):
                let body: MarinaAPI.RunTemporaryRequest = try request.decode()
                let name = body.name.trimmingCharacters(in: .whitespacesAndNewlines)
                let command = body.command.trimmingCharacters(in: .whitespacesAndNewlines)
                let directory = NSString(string: body.directory).expandingTildeInPath
                let timeoutSeconds = body.timeoutSeconds ?? TemporaryTimeout.defaultSeconds
                guard !name.isEmpty else { return (400, try fail("Temporary process name cannot be empty")) }
                guard !command.isEmpty else { return (400, try fail("Temporary command cannot be empty")) }
                guard (1...TemporaryTimeout.maximumSeconds).contains(timeoutSeconds) else {
                    return (400, try fail("Timeout must be between 1 second and 7 days"))
                }
                guard validPort(body.port) else { return (400, try fail(Self.invalidPortMessage)) }
                var isDirectory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory), isDirectory.boolValue else {
                    return (400, try fail("Directory does not exist: \(directory)"))
                }
                if let port = body.port {
                    if let conflict = supervisor.server(configuredOn: port) {
                        let next = supervisor.nextAvailablePort(startingAt: port + 1)
                        return (400, try fail(
                            "Port \(port) is configured for \(conflict.project.name)/\(conflict.server.name). Try \(next)."
                        ))
                    }
                    if let occupant = supervisor.occupant(of: port) {
                        return (400, try fail(
                            "Port \(port) is already used by \(occupant.command) (pid \(occupant.pid))"
                        ))
                    }
                }
                let runtime = supervisor.runTemporary(
                    name: name,
                    command: command,
                    directory: directory,
                    port: body.port,
                    env: body.env ?? [:],
                    healthURL: body.healthURL,
                    healthStatus: body.healthStatus,
                    timeoutSeconds: timeoutSeconds
                )
                guard let job = runtime.temporaryJobStatus else {
                    return (500, try fail("Temporary job metadata was not created"))
                }
                return (200, try ok(job))

            case ("POST", "/actions/run"):
                let body: MarinaAPI.RunServerActionRequest = try request.decode()
                guard let runtime = supervisor.resolveServer(body.server),
                      !supervisor.temporaryRuntimeIDs.contains(runtime.id) else {
                    return (404, try fail("No configured server matching '\(body.server)'"))
                }
                guard let action = runtime.config.actions.first(where: {
                    $0.name.caseInsensitiveCompare(body.action) == .orderedSame
                }) else {
                    return (404, try fail("No action named '\(body.action)' on \(runtime.projectName)/\(runtime.config.name)"))
                }
                let timeoutSeconds = body.timeoutSeconds ?? TemporaryTimeout.defaultSeconds
                guard (1...TemporaryTimeout.maximumSeconds).contains(timeoutSeconds) else {
                    return (400, try fail("Timeout must be between 1 second and 7 days"))
                }
                let actionRuntime = supervisor.runAction(action, for: runtime, timeoutSeconds: timeoutSeconds)
                guard let job = actionRuntime.temporaryJobStatus else {
                    return (500, try fail("Action job metadata was not created"))
                }
                return (200, try ok(job))

            case ("POST", "/memory-limit"):
                let body: MarinaAPI.UpdateMemoryLimitRequest = try request.decode()
                if let query = body.project {
                    guard let project = supervisor.resolveProject(query) else {
                        return (404, try fail("No project matching '\(query)'"))
                    }
                    if body.mode == .custom, !validMemoryLimit(body.bytes) {
                        return (400, try fail("Custom memory limit must be between 128 MB and 1 TB"))
                    }
                    supervisor.updateProjectMemoryLimit(
                        projectID: project.id,
                        mode: body.mode,
                        bytes: body.bytes
                    )
                    let value = body.mode == .custom
                        ? MemorySize.display(body.bytes!)
                        : body.mode.rawValue
                    return (200, try ok(MarinaAPI.ActionResponse(
                        affected: [project.id],
                        message: "Memory limit for \(project.name): \(value)"
                    )))
                }

                guard body.mode != .inherit else {
                    return (400, try fail("The global memory limit can be a size or off, not inherit"))
                }
                if body.mode == .custom, !validMemoryLimit(body.bytes) {
                    return (400, try fail("Global memory limit must be between 128 MB and 1 TB"))
                }
                supervisor.updateGlobalMemoryLimit(body.mode == .custom ? body.bytes : nil)
                let value = body.mode == .custom ? MemorySize.display(body.bytes!) : "off"
                return (200, try ok(MarinaAPI.ActionResponse(
                    affected: [],
                    message: "Global project memory limit: \(value)"
                )))

            case ("POST", "/servers/update"):
                let body: MarinaAPI.UpdateServerRequest = try request.decode()
                guard let runtime = supervisor.resolveServer(body.server) else {
                    return (404, try fail("No server matching '\(body.server)'"))
                }
                guard validPort(body.port) else { return (400, try fail(Self.invalidPortMessage)) }
                var config = runtime.config
                if let v = body.name { config.name = v }
                if let v = body.command { config.command = v }
                if let v = body.port { config.port = v }
                if let v = body.directory { config.directory = v }
                if let v = body.env { config.env = v }
                if let v = body.healthURL { config.healthURL = v }
                if let v = body.healthStatus { config.healthStatus = v }
                if let v = body.autoRestart { config.autoRestart = v }
                if let v = body.actions { config.actions = v }
                guard validActions(config.actions) else {
                    return (400, try fail("Actions need unique non-empty names and non-empty commands"))
                }
                if let port = config.port, let conflict = supervisor.server(configuredOn: port, excluding: config.id) {
                    let next = supervisor.nextAvailablePort(startingAt: 3000, excluding: config.id)
                    return (400, try fail(
                        "Port \(port) is already configured for \(conflict.project.name)/\(conflict.server.name). Try \(next)."
                    ))
                }
                supervisor.updateServer(config)
                return (200, try ok(config))

            case ("POST", "/servers/remove"):
                let body: MarinaAPI.RemoveRequest = try request.decode()
                guard let query = body.server, let runtime = supervisor.resolveServer(query) else {
                    return (404, try fail("No server matching '\(body.server ?? "")'"))
                }
                let name = runtime.config.name
                supervisor.removeServer(id: runtime.id)
                return (200, try ok(MarinaAPI.ActionResponse(affected: [runtime.id], message: "Removed server \(name)")))

            case ("POST", "/servers/take-over"):
                let body: MarinaAPI.TakeOverRequest = try request.decode()
                guard let runtime = supervisor.resolveServer(body.server) else {
                    return (404, try fail("No server matching '\(body.server)'"))
                }
                guard runtime.takeOverPort() else {
                    return (400, try fail("The configured port is free, already managed, or could not be stopped"))
                }
                return (200, try ok(MarinaAPI.ActionResponse(
                    affected: [runtime.id],
                    message: "Moving port \(runtime.config.port.map(String.init) ?? "") to Marina"
                )))

            case ("GET", "/ports"):
                guard let raw = request.query["port"], let port = Int(raw) else {
                    return (400, try fail("Missing ?port="))
                }
                return (200, try ok(MarinaAPI.PortQueryResponse(port: port, occupant: supervisor.occupant(of: port))))

            case ("POST", "/ports/kill"):
                let body: MarinaAPI.KillPortRequest = try request.decode()
                guard let occupant = supervisor.occupant(of: body.port) else {
                    return (404, try fail("Nothing is listening on port \(body.port)"))
                }
                switch PortInspector.stopOccupant(of: body.port, expectedPID: occupant.pid) {
                case .success(let outcome):
                    return (200, try ok(MarinaAPI.ActionResponse(
                        affected: outcome.dockerContainer.map { [$0.id] } ?? [String(occupant.pid)],
                        message: "Stopped \(outcome.description) on port \(body.port)"
                    )))
                case .failure(let error):
                    return (400, try fail(error.localizedDescription))
                }

            case ("POST", "/open"):
                let body: MarinaAPI.OpenRequest = try request.decode()
                if body.destination == "resources" {
                    AppSelection.shared.pending = .resources
                } else if body.destination == "ports" {
                    AppSelection.shared.pending = .ports
                }
                WindowOpener.openMainWindow()
                let destination = body.destination.map { " on \($0)" } ?? ""
                return (200, try ok(MarinaAPI.ActionResponse(affected: [], message: "Opened Marina\(destination)")))

            case ("POST", "/quit"):
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                    NSApplication.shared.terminate(nil)
                }
                return (200, try ok(MarinaAPI.ActionResponse(affected: [], message: "Quitting Marina")))

            default:
                return (404, try fail("Unknown endpoint \(request.method) \(request.path)"))
            }
        } catch let error as TokenRequired {
            return (401, (try? fail(error.message)) ?? Data())
        } catch let error as HTTPRequest.DecodeError {
            return (400, (try? fail(error.message)) ?? Data())
        } catch {
            return (500, (try? fail(error.localizedDescription)) ?? Data())
        }
    }

    private struct TokenRequired: Error {
        let message: String
    }

    /// These verbs are reachable without the token, but only on configured
    /// servers: running a one-shot job needs it, so running one again does too.
    private func act(
        _ path: String,
        _ target: MarinaAPI.TargetRequest,
        hasToken: Bool
    ) throws -> MarinaAPI.ActionResponse {
        let verb = String(path.dropFirst())

        if let query = target.server {
            guard let runtime = supervisor.resolveServer(query) else {
                throw HTTPRequest.DecodeError(message: "No server matching '\(query)'")
            }
            guard hasToken || verb == "stop" || !runtime.isTemporaryJob else {
                throw TokenRequired(
                    message: "Running a temporary job again needs the API token from ~/.config/marina/token"
                )
            }
            apply(verb, to: runtime)
            // A temporary job is named after its command by default.
            let label = hasToken || !runtime.isTemporaryJob ? runtime.config.name : runtime.id
            return MarinaAPI.ActionResponse(affected: [runtime.id], message: "\(verb) \(label)")
        }

        if let query = target.project {
            guard let project = supervisor.resolveProject(query) else {
                throw HTTPRequest.DecodeError(message: "No project matching '\(query)'")
            }
            let runtimes = supervisor.runtimes(inProject: project.id)
            runtimes.forEach { apply(verb, to: $0) }
            return MarinaAPI.ActionResponse(
                affected: runtimes.map(\.id),
                message: "\(verb) \(runtimes.count) server(s) in \(project.name)"
            )
        }

        // No target: act on everything. Only meaningful for stop.
        guard verb == "stop" else {
            throw HTTPRequest.DecodeError(message: "\(verb) needs a server or a project")
        }
        let all = Array(supervisor.runtimes.values)
        all.forEach { apply(verb, to: $0) }
        return MarinaAPI.ActionResponse(affected: all.map(\.id), message: "\(verb) all servers")
    }

    private func apply(_ verb: String, to runtime: ServerRuntime) {
        switch verb {
        case "start": runtime.start()
        case "stop": runtime.stop()
        case "restart": runtime.restart()
        default: break
        }
    }

    private func validMemoryLimit(_ bytes: UInt64?) -> Bool {
        guard let bytes else { return false }
        return (MemorySize.minimumLimitBytes...MemorySize.maximumLimitBytes).contains(bytes)
    }

    private static let invalidPortMessage =
        "Port must be between \(PortNumber.range.lowerBound) and \(PortNumber.range.upperBound)"

    private func validPort(_ port: Int?) -> Bool {
        port.map(PortNumber.isValid) ?? true
    }

    private func validActions(_ actions: [ServerAction]) -> Bool {
        var seen = Set<String>()
        return actions.allSatisfy { action in
            let name = action.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let command = action.command.trimmingCharacters(in: .whitespacesAndNewlines)
            return !name.isEmpty && !command.isEmpty && seen.insert(name.lowercased()).inserted
        }
    }

    // MARK: - Encoding

    private func ok<T: Codable>(_ value: T) throws -> Data {
        try MarinaAPI.encoder().encode(MarinaAPI.Envelope(ok: true, data: value))
    }

    private func fail(_ message: String) throws -> Data {
        try MarinaAPI.encoder().encode(MarinaAPI.Envelope<MarinaAPI.Empty>(ok: false, data: nil, error: message))
    }
}

// MARK: - Minimal HTTP request parser

struct HTTPRequest {
    struct DecodeError: Error {
        let message: String
    }

    enum Signature { case absent, valid, refused }

    let method: String
    /// Path and query exactly as received, which is what a client signs.
    let target: String
    let path: String
    let query: [String: String]
    /// Header names lowercased. A repeated header keeps its first value, so a
    /// smuggled second copy cannot override the one that was validated.
    let headers: [String: String]
    let body: Data
    /// Set by the server once it has checked the request.
    var signature = Signature.absent

    var bearerToken: String? {
        guard let value = headers["authorization"] else { return nil }
        let parts = value.split(separator: " ", maxSplits: 1)
        guard parts.count == 2, parts[0].lowercased() == "bearer" else { return nil }
        let token = parts[1].trimmingCharacters(in: .whitespaces)
        return token.isEmpty ? nil : token
    }

    init?(_ raw: Data) {
        guard let headerEnd = HTTPRequest.range(of: Data("\r\n\r\n".utf8), in: raw) else { return nil }
        let headerData = raw.subdata(in: 0..<headerEnd.lowerBound)
        guard let headerText = String(data: headerData, encoding: .utf8) else { return nil }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return nil }

        method = String(parts[0])
        target = String(parts[1])
        // Keep empty parts: a target of "?" would otherwise split into nothing.
        let split = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        path = String(split[0])
        if split.count > 1 {
            var parsed: [String: String] = [:]
            for pair in split[1].split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1)
                guard let key = kv.first else { continue }
                let value = kv.count > 1 ? String(kv[1]) : ""
                parsed[String(key)] = value.removingPercentEncoding ?? value
            }
            query = parsed
        } else {
            query = [:]
        }

        var parsedHeaders: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let separator = line.firstIndex(of: ":") else { continue }
            let name = line[line.startIndex..<separator].lowercased()
            let value = line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces)
            if parsedHeaders[name] == nil { parsedHeaders[name] = value }
        }
        headers = parsedHeaders

        let contentLength = max(0, Int(parsedHeaders["content-length"] ?? "") ?? 0)

        let bodyStart = headerEnd.upperBound
        let available = raw.count - bodyStart
        // Wait for the full body before handling the request.
        guard available >= contentLength else { return nil }
        body = contentLength > 0 ? raw.subdata(in: bodyStart..<(bodyStart + contentLength)) : Data()
    }

    func decode<T: Codable>() throws -> T {
        guard !body.isEmpty else {
            throw DecodeError(message: "Missing JSON body")
        }
        do {
            return try MarinaAPI.decoder().decode(T.self, from: body)
        } catch {
            throw DecodeError(message: "Invalid JSON body: \(error.localizedDescription)")
        }
    }

    /// Content-Length as announced, readable as soon as the headers are in, so an
    /// oversized body is refused before it is buffered.
    static func declaredContentLength(in raw: Data) -> Int? {
        guard let headerEnd = HTTPRequest.range(of: Data("\r\n\r\n".utf8), in: raw) else { return nil }
        guard let text = String(data: raw.subdata(in: 0..<headerEnd.lowerBound), encoding: .utf8) else { return nil }
        for line in text.components(separatedBy: "\r\n") where line.lowercased().hasPrefix("content-length:") {
            return Int(line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces))
        }
        return nil
    }

    private static func range(of needle: Data, in haystack: Data) -> Range<Int>? {
        guard haystack.count >= needle.count else { return nil }
        let bytes = [UInt8](haystack)
        let pattern = [UInt8](needle)
        var i = 0
        while i <= bytes.count - pattern.count {
            if Array(bytes[i..<(i + pattern.count)]) == pattern {
                return i..<(i + pattern.count)
            }
            i += 1
        }
        return nil
    }
}

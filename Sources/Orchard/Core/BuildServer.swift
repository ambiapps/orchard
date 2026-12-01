import Foundation
import Network

struct HTTPRequest: Equatable, Sendable {
    var method: String
    /// Without the query.
    var path: String
    /// Names in lower case.
    var headers: [String: String] = [:]
    /// The client's IP address, set by the server.
    var remoteAddress: String?
    var body = Data()

    /// The largest body the server reads; only a `DeviceRegistrationRequest` or a
    /// `BranchRequest` has one.
    static let maxBodyLength = 16_384

    var contentLength: Int { headers["content-length"].flatMap { Int($0) } ?? 0 }

    /// Parses a request head (the lines before the blank one); nil if it isn't one.
    static func parse(_ head: Data) -> HTTPRequest? {
        let lines = String(decoding: head, as: UTF8.self).components(separatedBy: "\r\n")
        let parts = lines.first?.split(separator: " ") ?? []
        guard parts.count == 3, parts[2].hasPrefix("HTTP/1.") else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] =
                line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let path = parts[1].split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        return HTTPRequest(method: String(parts[0]), path: String(path), headers: headers)
    }
}

struct HTTPResponse: Equatable, Sendable {
    enum Body: Equatable, Sendable {
        case data(Data)
        case file(URL)
    }
    var status: Int
    var contentType = "text/plain; charset=utf-8"
    var headers: [String: String] = [:]
    var body: Body

    static func text(_ status: Int, _ text: String) -> HTTPResponse {
        HTTPResponse(status: status, body: .data(Data((text + "\n").utf8)))
    }

    static func json(_ value: some Encodable) -> HTTPResponse {
        guard let data = try? JSONEncoder().encode(value) else { return .text(500, "Error") }
        return HTTPResponse(status: 200, contentType: "application/json", body: .data(data))
    }

    var reason: String {
        switch status {
        case 200: "OK"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 413: "Content Too Large"
        default: "Error"
        }
    }
}

/// What a builder serves, decided from the files `SharedBuilds` keeps. Every request needs the
/// token of a client the builder's user approved; any other token becomes a pairing request (403).
struct BuildService: Sendable {
    var name: String
    var access: ClientAccess
    var root: URL = Paths.pipelines
    /// The package with `devicectl` from this Mac's Xcode, for clients that have no Xcode.
    var deviceSupport: URL?
    /// Registers a client's device with the team; nil answers that this builder can't. Gets the
    /// client's name too.
    var registerDevice: (@Sendable (DeviceRegistrationRequest, String) async -> DeviceRegistrationResult)?
    /// Starts building a branch a client asked for; nil answers that this builder doesn't.
    /// Gets the client's name too.
    var requestBranch: (@Sendable (BranchRequest, String) async -> BranchRequestResult)?

    /// Every request, including the POSTs: `/v1/devices`, which waits for App Store Connect,
    /// and `/v1/branches`.
    func respond(to request: HTTPRequest) async -> HTTPResponse {
        if let refusal = refusal(of: request) { return refusal }
        guard request.method == "POST" else { return route(request) }
        let client = request.headers[ClientHeader.name.lowercased()]?.removingPercentEncoding ?? "A client"
        switch request.path {
        case "/v1/devices":
            guard let registration = try? JSONDecoder().decode(DeviceRegistrationRequest.self, from: request.body)
            else { return .text(400, "Bad request") }
            return .json(await registerDevice?(registration, client) ?? .unavailable)
        case "/v1/branches":
            guard let branch = try? JSONDecoder().decode(BranchRequest.self, from: request.body)
            else { return .text(400, "Bad request") }
            return .json(await requestBranch?(branch, client) ?? .unavailable)
        default:
            return route(request)
        }
    }

    /// A GET request.
    func response(to request: HTTPRequest) -> HTTPResponse {
        refusal(of: request) ?? route(request)
    }

    /// Nil when the request comes from an approved client.
    private func refusal(of request: HTTPRequest) -> HTTPResponse? {
        let authorization = request.headers["authorization"] ?? ""
        let token = authorization.hasPrefix("Bearer ") ? String(authorization.dropFirst(7)) : nil
        switch access.check(token: token, name: request.headers[ClientHeader.name.lowercased()]?.removingPercentEncoding,
                            address: request.remoteAddress) {
        case .allowed: return nil
        case .pending: return .text(403, "Waiting for approval")
        case .declined:
            var response = HTTPResponse.text(401, "Declined")
            response.headers[ClientHeader.access] = "declined"
            return response
        case .refused: return .text(401, "Unauthorized")
        }
    }

    private func route(_ request: HTTPRequest) -> HTTPResponse {
        guard request.method == "GET" else { return .text(405, "Method not allowed") }
        let parts = request.path.split(separator: "/").map(String.init)
        switch parts.count {
        case 2 where parts == ["v1", "builds"]:
            let catalog = BuildCatalog(builder: name, hasDeviceSupport: deviceSupport != nil,
                                       pipelines: SharedBuilds.catalog(root: root))
            guard let data = try? JSONEncoder().encode(catalog) else { return .text(404, "Not found") }
            return HTTPResponse(status: 200, contentType: "application/json", body: .data(data))
        case 2 where parts == ["v1", "device-support.pkg"]:
            guard let deviceSupport else { return .text(404, "Not found") }
            return HTTPResponse(status: 200, contentType: "application/octet-stream", body: .file(deviceSupport))
        case 4 where parts[0] == "v1" && parts[1] == "builds" && parts[3].hasSuffix(".zip"):
            // Both are parsed as UUIDs, so a request can't name any other file.
            guard let pipeline = UUID(uuidString: parts[2]),
                  let build = UUID(uuidString: String(parts[3].dropLast(4))),
                  let archive = SharedBuilds.archive(pipeline: pipeline, build: build, root: root)
            else { return .text(404, "Not found") }
            return HTTPResponse(status: 200, contentType: "application/zip", body: .file(archive))
        default:
            return .text(404, "Not found")
        }
    }
}

/// A small HTTP/1.1 server for `BuildService`: one request per connection, files streamed in chunks.
final class BuildServer: @unchecked Sendable {
    private let service: BuildService
    private let listener: NWListener
    private let queue = DispatchQueue(label: "se.ambi.Orchard.BuildServer")

    /// `port` 0 picks a free one.
    init(service: BuildService, port: Int) throws {
        self.service = service
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        listener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: UInt16(clamping: port)) ?? .any)
    }

    /// Starts listening and returns the port. Throws when the port is taken.
    @discardableResult
    func start() async throws -> Int {
        try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [listener] state in
                // Called on `queue`, one state at a time; only the first outcome is reported.
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume(returning: Int(listener.port?.rawValue ?? 0))
                case .failed(let error), .waiting(let error):
                    listener.stateUpdateHandler = nil
                    listener.cancel()
                    continuation.resume(throwing: error)
                case .cancelled:
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: CancellationError())
                default: break
                }
            }
            listener.newConnectionHandler = { [service, queue] connection in
                Session(connection: connection, service: service).start(on: queue)
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener.cancel()
    }
}

/// One connection. Everything runs on the server's queue.
private final class Session: @unchecked Sendable {
    private let connection: NWConnection
    private let service: BuildService
    private var buffer = Data()
    private var file: FileHandle?
    private var answered = false
    private var lastActivity = Date()
    private var queue: DispatchQueue?
    /// How long a connection may send or accept nothing before it's dropped.
    static let idleLimit: TimeInterval = 120

    init(connection: NWConnection, service: BuildService) {
        self.connection = connection
        self.service = service
    }

    func start(on queue: DispatchQueue) {
        self.queue = queue
        connection.start(queue: queue)
        // A connection that never sends a request doesn't stay around.
        queue.asyncAfter(deadline: .now() + 30) { [self] in
            if !answered { close() } else { watch() }
        }
        receive()
    }

    /// Drops a client that stopped reading in the middle of a file, which would otherwise keep
    /// the connection and the open archive for good.
    private func watch() {
        guard file != nil else { return }
        if Date().timeIntervalSince(lastActivity) > Self.idleLimit { return close() }
        queue?.asyncAfter(deadline: .now() + 30) { [self] in watch() }
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [self] data, _, isComplete, error in
            buffer.append(data ?? Data())
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                guard var request = HTTPRequest.parse(buffer[..<end.lowerBound]) else {
                    answered = true
                    return send(.text(400, "Bad request"))
                }
                let length = request.contentLength
                // A negative length would make the body's range invalid and crash.
                guard length >= 0 else {
                    answered = true
                    return send(.text(400, "Bad request"))
                }
                guard length <= HTTPRequest.maxBodyLength else {
                    answered = true
                    return send(.text(413, "Too large"))
                }
                // The body may come in later packets.
                guard buffer.count - end.upperBound >= length else {
                    return isComplete || error != nil ? connection.cancel() : receive()
                }
                answered = true
                request.body = Data(buffer[end.upperBound..<end.upperBound + length])
                if case .hostPort(let host, _) = connection.endpoint { request.remoteAddress = Self.address(host) }
                let service = service
                let queue = queue
                Task { [self] in
                    let response = await service.respond(to: request)
                    queue?.async { [self] in send(response) }
                }
            } else if isComplete || error != nil || buffer.count > 65_536 {
                connection.cancel()
            } else {
                receive()
            }
        }
    }

    /// "192.168.1.20" rather than "::ffff:192.168.1.20%en0".
    static func address(_ host: NWEndpoint.Host) -> String {
        var text = "\(host)"
        if let percent = text.firstIndex(of: "%") { text = String(text[..<percent]) }
        if text.hasPrefix("::ffff:"), text.contains(".") { text.removeFirst(7) }
        return text
    }

    private func send(_ response: HTTPResponse) {
        var response = response
        var content = Data()
        var length = 0
        switch response.body {
        case .data(let data):
            content = data
            length = data.count
        case .file(let url):
            if let handle = try? FileHandle(forReadingFrom: url),
               let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int {
                file = handle
                length = size
            } else {
                response = .text(404, "Not found")
                if case .data(let data) = response.body { content = data; length = data.count }
            }
        }
        let head = "HTTP/1.1 \(response.status) \(response.reason)\r\n"
            + "Content-Type: \(response.contentType)\r\n"
            + "Content-Length: \(length)\r\n"
            + response.headers.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)\r\n" }.joined()
            + "Connection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + content, completion: .contentProcessed { [self] error in
            error == nil ? sendFile() : close()
        })
    }

    private func sendFile() {
        guard let file, let chunk = try? file.read(upToCount: 1 << 20), !chunk.isEmpty else {
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true,
                            completion: .contentProcessed { [self] _ in close() })
            return
        }
        connection.send(content: chunk, completion: .contentProcessed { [self] error in
            lastActivity = Date()
            error == nil ? sendFile() : close()
        })
    }

    private func close() {
        try? file?.close()
        file = nil
        connection.cancel()
    }
}

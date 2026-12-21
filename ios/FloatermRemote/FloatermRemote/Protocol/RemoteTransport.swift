import Foundation
import Network

/// One HTTP response from the Mac (§1: one request per connection, Content-Length bodies).
struct RemoteHTTPResponse: Equatable {
    var status: Int
    var headers: [String: String]
    var body: Data

    func header(_ name: String) -> String? { headers[name.lowercased()] }

    /// Largest response body: the protocol's maximum message size (§7, §9).
    static let maxBody = 256 * 1024
    /// Largest header block (§9).
    static let maxHead = 8 * 1024

    /// Parses a complete response (the Mac closes the connection after it). Nil while incomplete or malformed.
    static func parse(_ data: Data) -> RemoteHTTPResponse? {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)),
              let head = String(data: data[data.startIndex..<end.lowerBound], encoding: .ascii) else { return nil }
        var lines = head.components(separatedBy: "\r\n")
        let statusLine = lines.removeFirst().split(separator: " ", maxSplits: 2)
        guard statusLine.count >= 2, statusLine[0] == "HTTP/1.1", let status = Int(statusLine[1]) else { return nil }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { return nil }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let body = data[end.upperBound...]
        let length: Int
        if let declared = headers["content-length"] {
            // Digits only (no sign, no spaces), and never more than the protocol's largest message.
            guard !declared.isEmpty, declared.count <= 7, declared.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let value = Int(declared), value <= maxBody else { return nil }
            length = value
        } else {
            guard body.count <= maxBody else { return nil }
            length = body.count
        }
        guard body.count >= length else { return nil }
        return RemoteHTTPResponse(status: status, headers: headers, body: Data(body.prefix(length)))
    }

    /// The request bytes: request line, headers, body.
    /// `sealed` bodies are `application/octet-stream` (§6); pairing and session bodies are plain JSON.
    static func requestBytes(method: String, target: String, host: String, port: UInt16, headers: [(String, String)], body: Data,
                             sealed: Bool) -> Data {
        var head = "\(method) \(target) HTTP/1.1\r\nHost: \(host):\(port)\r\nConnection: close\r\n"
        for (name, value) in headers { head += "\(name): \(value)\r\n" }
        if !body.isEmpty { head += "Content-Type: \(sealed ? "application/octet-stream" : "application/json")\r\n" }
        head += "Content-Length: \(body.count)\r\n\r\n"
        return Data(head.utf8) + body
    }
}

enum RemoteTransportError: Error, Equatable {
    case unreachable
    case malformed
    case closed
}

/// Raw TCP (Network.framework), so the request line and headers are exactly what was signed.
enum RemoteHTTP {
    static let timeout: TimeInterval = 15
    /// A dashboard cold read can use the collector's full 25-second deadline.
    static let dashboardTimeout: TimeInterval = 35

    static func responseTimeout(for request: Data) -> TimeInterval {
        let line = String(decoding: request.prefix(1024), as: UTF8.self).components(separatedBy: "\r\n")[0]
        let parts = line.split(separator: " ")
        if parts.count == 3, parts[0] == "POST" {
            if parts[1] == "/v1/chat/files" { return 130 }
            // The existing remote relay may wait up to 20 seconds before returning an office act error.
            if parts[1] == "/v1/office/act" { return 25 }
        }
        guard parts.count == 3, parts[0] == "GET" else { return timeout }
        let path = parts[1].split(separator: "?", maxSplits: 1).first ?? ""
        return path == "/v1/dashboard" || path.hasPrefix("/v1/dashboard/") ? dashboardTimeout : timeout
    }

    static let maxResponse = RemoteHTTPResponse.maxHead + RemoteHTTPResponse.maxBody

    static func send(host: String, port: UInt16, request: Data) async throws -> RemoteHTTPResponse {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { throw RemoteTransportError.unreachable }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        let queue = DispatchQueue(label: "floaterm-remote.http")
        return try await withCheckedThrowingContinuation { continuation in
            let box = Once(continuation)
            var received = Data()
            func finish(_ result: Result<RemoteHTTPResponse, Error>) {
                connection.cancel()
                box.resume(result)
            }
            func receive() {
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, complete, error in
                    if let data { received.append(data) }
                    if received.count > maxResponse { return finish(.failure(RemoteTransportError.malformed)) }
                    if complete || error != nil {
                        if let response = RemoteHTTPResponse.parse(received) { return finish(.success(response)) }
                        return finish(.failure(received.isEmpty ? RemoteTransportError.unreachable : RemoteTransportError.malformed))
                    }
                    receive()
                }
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    connection.send(content: request, completion: .contentProcessed { error in
                        if error != nil { finish(.failure(RemoteTransportError.unreachable)) } else { receive() }
                    })
                case .failed, .waiting:
                    finish(.failure(RemoteTransportError.unreachable))
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + responseTimeout(for: request)) { finish(.failure(RemoteTransportError.unreachable)) }
        }
    }
}

/// Resumes a continuation once, whichever callback comes first.
final class Once<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    init(_ continuation: CheckedContinuation<T, Error>) { self.continuation = continuation }
    func resume(_ result: Result<T, Error>) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(with: result)
    }
}

/// The session WebSocket (§7): binary messages only, each `uint64_be(seq) ‖ sealed`.
final class RemoteSocket {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "floaterm-remote.ws")
    var onMessage: ((Data) -> Void)?
    var onClose: (() -> Void)?

    /// `headers` are the §6 signature headers of `GET /v1/ws` (empty body).
    init?(host: String, port: UInt16, headers: [(String, String)]) {
        guard let url = URL(string: "ws://\(host):\(port)/v1/ws") else { return nil }
        let options = NWProtocolWebSocket.Options()
        options.autoReplyPing = true
        options.maximumMessageSize = 256 * 1024
        options.setAdditionalHeaders(headers)
        let parameters = NWParameters.tcp
        parameters.defaultProtocolStack.applicationProtocols.insert(options, at: 0)
        connection = NWConnection(to: .url(url), using: parameters)
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready: self?.receive()
            case .failed, .cancelled: self?.onClose?()
            default: break
            }
        }
        connection.start(queue: queue)
    }

    func send(_ payload: Data) {
        let metadata = NWProtocolWebSocket.Metadata(opcode: .binary)
        let context = NWConnection.ContentContext(identifier: "message", metadata: [metadata])
        connection.send(content: payload, contentContext: context, isComplete: true, completion: .contentProcessed { _ in })
    }

    func close() { connection.cancel() }

    private func receive() {
        connection.receiveMessage { [weak self] data, context, _, error in
            guard let self else { return }
            if error != nil { return self.connection.cancel() }
            let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            if metadata?.opcode == .binary, let data { self.onMessage?(data) }
            if metadata?.opcode == .close { return self.connection.cancel() }
            self.receive()
        }
    }
}

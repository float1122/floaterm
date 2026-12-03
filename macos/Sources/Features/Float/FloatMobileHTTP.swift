import CryptoKit
import Foundation

/// A strict, small HTTP/1.1 request parser for the mobile server: one request per connection,
/// Content-Length bodies only (no chunked encoding), bounded header block and body.
struct FloatMobileRequest: Equatable {
    var method: String
    var target: String
    var headers: [String: String]
    var body: Data

    static let methods: Set<String> = ["GET", "POST", "PATCH", "DELETE"]
    static let maxHeaders = 40
    static let maxTarget = 2048

    var path: String { String(target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first ?? "") }

    var query: [String: String] {
        guard let index = target.firstIndex(of: "?") else { return [:] }
        var out: [String: String] = [:]
        for pair in target[target.index(after: index)...].split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = String(parts[0]).removingPercentEncoding ?? ""
            let value = parts.count > 1 ? (String(parts[1]).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? "") : ""
            if !key.isEmpty, out[key] == nil { out[key] = value }
        }
        return out
    }

    func header(_ name: String) -> String? { headers[name.lowercased()] }

    enum Head: Equatable {
        case needMore
        case done(request: FloatMobileRequest, headerLength: Int, contentLength: Int)
        case invalid(FloatMobileError)
    }

    /// Parses the header block at the start of `buffer`. `bodyLimit` bounds Content-Length.
    static func parseHead(_ buffer: Data, bodyLimit: Int = FloatMobileProtocol.maxBodyBytes) -> Head {
        let terminator = Data("\r\n\r\n".utf8)
        guard let end = buffer.range(of: terminator) else {
            return buffer.count > FloatMobileProtocol.maxHeaderBytes ? .invalid(.tooLarge) : .needMore
        }
        let headerLength = end.upperBound - buffer.startIndex
        guard headerLength <= FloatMobileProtocol.maxHeaderBytes else { return .invalid(.tooLarge) }
        let headBytes = buffer[buffer.startIndex..<end.lowerBound]
        // ASCII only (bytes 0x20-0x7E plus CR LF and tab).
        guard headBytes.allSatisfy({ ($0 >= 0x20 && $0 < 0x7F) || $0 == 0x0D || $0 == 0x0A || $0 == 0x09 }),
              let text = String(data: headBytes, encoding: .ascii) else { return .invalid(.badRequest) }
        var lines = text.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: false)
        guard requestLine.count == 3, requestLine[2] == "HTTP/1.1" else { return .invalid(.badRequest) }
        let method = String(requestLine[0])
        let target = String(requestLine[1])
        guard methods.contains(method) else { return .invalid(.methodNotAllowed) }
        guard target.hasPrefix("/"), target.count <= maxTarget, !target.contains("#") else { return .invalid(.badRequest) }
        guard lines.count <= maxHeaders else { return .invalid(.tooLarge) }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { return .invalid(.badRequest) }
            let name = line[..<colon].lowercased()
            guard !name.isEmpty, name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }), line.first != " ", line.first != "\t" else {
                return .invalid(.badRequest)
            }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            // A repeated header is refused: no ambiguity about which value counts.
            guard headers[name] == nil else { return .invalid(.badRequest) }
            headers[name] = value
        }
        guard headers["transfer-encoding"] == nil else { return .invalid(.badRequest) }
        var contentLength = 0
        if let raw = headers["content-length"] {
            guard !raw.isEmpty, raw.count <= 10, raw.allSatisfy(\.isASCIIDigitLike), let value = Int(raw) else { return .invalid(.badRequest) }
            contentLength = value
        }
        let routeLimit = method == "POST" && target == "/v1/chat/files" ? max(bodyLimit, FloatMobileChat.maxFileBody) : bodyLimit
        guard contentLength <= routeLimit else { return .invalid(.tooLarge) }
        return .done(request: FloatMobileRequest(method: method, target: target, headers: headers, body: Data()),
                     headerLength: headerLength, contentLength: contentLength)
    }

    /// Parses a whole request held in memory (tests and the socket reader share this).
    static func parse(_ buffer: Data, bodyLimit: Int = FloatMobileProtocol.maxBodyBytes) -> Result<FloatMobileRequest, FloatMobileError>? {
        switch parseHead(buffer, bodyLimit: bodyLimit) {
        case .needMore: return nil
        case .invalid(let error): return .failure(error)
        case .done(var request, let headerLength, let contentLength):
            let available = buffer.count - headerLength
            guard available >= contentLength else { return nil }
            guard available == contentLength else { return .failure(.badRequest) }
            request.body = Data(buffer.suffix(contentLength))
            return .success(request)
        }
    }
}

private extension Character {
    var isASCIIDigitLike: Bool { ("0"..."9").contains(self) }
}

struct FloatMobileResponse: Equatable {
    var status: Int
    var headers: [(String, String)]
    var body: Data

    static func == (lhs: FloatMobileResponse, rhs: FloatMobileResponse) -> Bool {
        lhs.status == rhs.status && lhs.body == rhs.body && lhs.headers.map { "\($0.0):\($0.1)" } == rhs.headers.map { "\($0.0):\($0.1)" }
    }

    static func json(_ status: Int, _ object: [String: Any], extra: [(String, String)] = []) -> FloatMobileResponse {
        let body = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
        return FloatMobileResponse(status: status, headers: [("Content-Type", "application/json")] + extra, body: body)
    }

    static func error(_ error: FloatMobileError, extra: [String: Any] = [:]) -> FloatMobileResponse {
        var body = error.body
        for (key, value) in extra { body[key] = value }
        return json(error.status, body)
    }

    static func reason(_ status: Int) -> String {
        switch status {
        case 101: "Switching Protocols"
        case 200: "OK"
        case 201: "Created"
        case 202: "Accepted"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 409: "Conflict"
        case 410: "Gone"
        case 413: "Payload Too Large"
        case 423: "Locked"
        case 429: "Too Many Requests"
        case 501: "Not Implemented"
        case 503: "Service Unavailable"
        default: "Error"
        }
    }

    /// The bytes on the wire. 101 keeps the connection; everything else closes it.
    func serialized() -> Data {
        var head = "HTTP/1.1 \(status) \(Self.reason(status))\r\n"
        for (name, value) in headers { head += "\(name): \(value)\r\n" }
        if status != 101 {
            head += "Content-Length: \(body.count)\r\nConnection: close\r\nCache-Control: no-store\r\n"
        }
        head += "\r\n"
        return Data(head.utf8) + (status == 101 ? Data() : body)
    }
}

/// RFC 6455 framing, server side: client frames must be masked, server frames are not.
enum FloatMobileWebSocket {
    static let guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

    enum Opcode: UInt8 {
        case continuation = 0x0, text = 0x1, binary = 0x2, close = 0x8, ping = 0x9, pong = 0xA
    }

    struct Frame: Equatable {
        var fin: Bool
        var opcode: Opcode
        var payload: Data
    }

    enum Decoded: Equatable {
        case needMore
        case frame(Frame, consumed: Int)
        /// Protocol error: close with this code.
        case fail(UInt16)
    }

    static func acceptKey(_ key: String) -> String {
        Data(Insecure.SHA1.hash(data: Data((key + guid).utf8))).base64EncodedString()
    }

    /// True when the request asks for a version 13 upgrade with a 16-byte key.
    static func isUpgrade(_ request: FloatMobileRequest) -> Bool {
        guard request.method == "GET",
              request.header("upgrade")?.lowercased() == "websocket",
              request.header("connection")?.lowercased().split(separator: ",").contains(where: { $0.trimmingCharacters(in: .whitespaces) == "upgrade" }) == true,
              request.header("sec-websocket-version") == "13",
              let key = request.header("sec-websocket-key"), Data(base64Encoded: key)?.count == 16 else { return false }
        return true
    }

    static func upgradeResponse(key: String) -> FloatMobileResponse {
        FloatMobileResponse(status: 101, headers: [("Upgrade", "websocket"), ("Connection", "Upgrade"),
                                                   ("Sec-WebSocket-Accept", acceptKey(key))], body: Data())
    }

    /// Decodes one client frame from the front of `buffer`.
    static func decode(_ buffer: Data, limit: Int = FloatMobileProtocol.maxWSMessage) -> Decoded {
        let bytes = [UInt8](buffer.prefix(14))
        guard bytes.count >= 2 else { return .needMore }
        let fin = bytes[0] & 0x80 != 0
        guard bytes[0] & 0x70 == 0 else { return .fail(1002) }  // no extensions negotiated
        guard let opcode = Opcode(rawValue: bytes[0] & 0x0F) else { return .fail(1002) }
        guard bytes[1] & 0x80 != 0 else { return .fail(1002) }  // client frames must be masked
        var length = UInt64(bytes[1] & 0x7F)
        var offset = 2
        if length == 126 {
            guard bytes.count >= 4 else { return .needMore }
            length = UInt64(bytes[2]) << 8 | UInt64(bytes[3])
            offset = 4
        } else if length == 127 {
            guard bytes.count >= 10 else { return .needMore }
            length = bytes[2..<10].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            guard length >> 63 == 0 else { return .fail(1002) }
            offset = 10
        }
        let isControl = opcode.rawValue & 0x8 != 0
        if isControl, !fin || length > 125 { return .fail(1002) }
        guard length <= UInt64(limit) else { return .fail(1009) }
        guard bytes.count >= offset + 4 else { return .needMore }
        let mask = Array(bytes[offset..<offset + 4])
        offset += 4
        let total = offset + Int(length)
        guard buffer.count >= total else { return .needMore }
        var payload = [UInt8](buffer[buffer.startIndex + offset..<buffer.startIndex + total])
        for index in payload.indices { payload[index] ^= mask[index & 3] }
        return .frame(Frame(fin: fin, opcode: opcode, payload: Data(payload)), consumed: total)
    }

    /// One unmasked server frame.
    static func encode(_ opcode: Opcode, _ payload: Data) -> Data {
        var out = Data([0x80 | opcode.rawValue])
        switch payload.count {
        case 0..<126:
            out.append(UInt8(payload.count))
        case 126...0xFFFF:
            out.append(126)
            out.append(UInt8(payload.count >> 8))
            out.append(UInt8(payload.count & 0xFF))
        default:
            out.append(127)
            for shift in stride(from: 56, through: 0, by: -8) { out.append(UInt8((UInt64(payload.count) >> UInt64(shift)) & 0xFF)) }
        }
        return out + payload
    }

    static func closeFrame(_ code: UInt16) -> Data {
        encode(.close, Data([UInt8(code >> 8), UInt8(code & 0xFF)]))
    }

    /// A client (masked) frame, for tests and Swift clients.
    static func encodeMasked(_ opcode: Opcode, _ payload: Data, fin: Bool = true, mask: [UInt8] = [1, 2, 3, 4]) -> Data {
        let plain = encode(opcode, payload)
        var header = [UInt8](plain.prefix(plain.count - payload.count))
        if !fin { header[0] &= 0x7F }
        header[1] |= 0x80
        var body = [UInt8](payload)
        for index in body.indices { body[index] ^= mask[index & 3] }
        return Data(header + mask + body)
    }
}

import Foundation

public struct HTTPRequest: Sendable {
    public var method: String
    public var path: String
    public var query: [String: String]
    public var headers: [String: String]

    static let maxLength = 64 * 1024

    static func parse(_ data: Data) -> HTTPRequest? {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let lines = String(decoding: data[data.startIndex ..< end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let parts = lines[0].split(separator: " ")
        guard parts.count == 3, let url = URLComponents(string: String(parts[1])) else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        var query: [String: String] = [:]
        for item in url.queryItems ?? [] { query[item.name] = item.value ?? "" }
        return HTTPRequest(method: String(parts[0]), path: url.path, query: query, headers: headers)
    }
}

public struct HTTPResponse: Sendable {
    public var status: Int
    public var type: String
    public var body: Data

    public init(status: Int = 200, type: String = "application/json", body: Data) {
        self.status = status
        self.type = type
        self.body = body
    }

    public static func json<T: Encodable>(_ value: T, status: Int = 200) -> HTTPResponse {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return HTTPResponse(status: status, body: (try? encoder.encode(value)) ?? Data("{}".utf8))
    }

    func encoded() -> Data {
        let reason = [200: "OK", 400: "Bad Request", 403: "Forbidden", 404: "Not Found", 405: "Method Not Allowed"][status] ?? "Error"
        let head = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\n"
            + "Cache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nX-Frame-Options: DENY\r\nConnection: close\r\n\r\n"
        return Data(head.utf8) + body
    }
}

public struct RequestGuard: Sendable {
    public let port: UInt16
    public let token: String

    public init(port: UInt16, token: String) {
        self.port = port
        self.token = token
    }

    public func rejection(for request: HTTPRequest) -> String? {
        let hosts = ["localhost:\(port)", "127.0.0.1:\(port)", "[::1]:\(port)"]
        guard let host = request.headers["host"], hosts.contains(host) else { return "host not allowed" }
        if let origin = request.headers["origin"], origin != "http://\(host)" { return "origin not allowed" }
        if request.method == "GET", request.path == "/" { return nil }
        if request.headers["origin"] == nil, request.headers["x-sim-relay-client"] != nil { return nil }
        if request.headers["x-sim-relay-token"] == token { return nil }
        return "missing client header or token"
    }
}

import Foundation

/// The little of HTTP the dashboard needs: one GET per connection, for this computer only.
public struct WebRequest: Equatable, Sendable {
    public var method: String
    public var path: String
    public var host: String?

    /// Parses a request head (everything before the blank line).
    public init?(head: String) {
        // "\r\n" is a single Character in Swift, so splitting on newlines handles both endings.
        let lines = head.split(whereSeparator: \.isNewline)
        guard let first = lines.first?.split(separator: " "), first.count == 3, first[2].hasPrefix("HTTP/1.") else { return nil }
        method = String(first[0])
        path = String(first[1].prefix { $0 != "?" })
        host = lines.dropFirst().lazy.compactMap { line -> String? in
            guard let colon = line.firstIndex(of: ":"), line[..<colon].lowercased() == "host" else { return nil }
            return line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }.first
    }

    /// Only the address the server prints: a website that points its own name at 127.0.0.1 (DNS
    /// rebinding) still sends its own name as Host, and gets nothing.
    public func isLocal(port: UInt16) -> Bool {
        host == "127.0.0.1:\(port)" || host == "localhost:\(port)"
    }
}

public struct WebResponse: Sendable {
    public var status: String
    public var type: String
    public var body: Data

    public init(status: String = "200 OK", type: String, body: Data) {
        self.status = status
        self.type = type
        self.body = body
    }

    public static func error(_ status: String) -> WebResponse {
        WebResponse(status: status, type: "text/plain; charset=utf-8", body: Data("\(status)\n".utf8))
    }

    public var data: Data {
        let head = [
            "HTTP/1.1 \(status)", "Content-Type: \(type)", "Content-Length: \(body.count)", "Connection: close",
            "Cache-Control: no-store", "X-Content-Type-Options: nosniff", "X-Frame-Options: DENY", "Referrer-Policy: no-referrer",
            "Content-Security-Policy: default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; connect-src 'self'; img-src data:; frame-ancestors 'none'",
        ].joined(separator: "\r\n") + "\r\n\r\n"
        return Data(head.utf8) + body
    }
}

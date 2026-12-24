#if os(Windows)
import Foundation
import WinSDK

/// Serves the dashboard on 127.0.0.1; other computers cannot connect.
public final class WebServer: @unchecked Sendable {
    public typealias Handler = @Sendable (WebRequest) -> WebResponse

    public let port: UInt16
    private let handler: Handler
    private var listener = Winsock.invalid
    private let connections = DispatchQueue(label: "agentscope.web", attributes: .concurrent)
    private static let maxHead = 16 * 1024

    public init(port: UInt16, handler: @escaping Handler) {
        self.port = port
        self.handler = handler
    }

    deinit { stop() }

    public func start() throws {
        guard let fd = Winsock.open(family: AF_INET) else { throw SocketError.system("socket", WSAGetLastError()) }
        // Without this another program could bind the same port and answer in our place.
        var exclusive: Int32 = 1
        withUnsafeBytes(of: &exclusive) {
            _ = setsockopt(fd, SOL_SOCKET, ~SO_REUSEADDR, $0.baseAddress!.assumingMemoryBound(to: CChar.self), 4)
        }
        var address = sockaddr_in()
        address.sin_family = ADDRESS_FAMILY(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.S_un.S_addr = UInt32(0x7F00_0001).bigEndian
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, Int32(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(fd, 32) == 0 else {
            let code = WSAGetLastError()
            Winsock.close(fd)
            throw SocketError.system("bind", code)
        }
        listener = fd
        Winsock.acceptLoop(fd, name: "agentscope.web.accept") { [connections, handler, port] client in
            Winsock.setTimeouts(client, milliseconds: 2000)
            connections.async { Self.serve(client, port: port, handler: handler) }
        }
    }

    public func stop() {
        guard listener != Winsock.invalid else { return }
        Winsock.close(listener)
        listener = Winsock.invalid
    }

    private static func serve(_ fd: SOCKET, port: UInt16, handler: Handler) {
        defer { Winsock.close(fd) }
        var head = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        let end = Data("\r\n\r\n".utf8)
        while head.range(of: end) == nil {
            let count = Winsock.read(fd, into: &buffer)
            guard count > 0, head.count + count <= maxHead else { return }
            head.append(contentsOf: buffer[..<count])
        }
        let response: WebResponse
        if let request = WebRequest(head: String(decoding: head, as: UTF8.self)) {
            response = !request.isLocal(port: port) ? .error("403 Forbidden")
                : request.method != "GET" ? .error("405 Method Not Allowed") : handler(request)
        } else {
            response = .error("400 Bad Request")
        }
        Winsock.write(response.data, to: fd)
        shutdown(fd, 1 /* SD_SEND */)
        // Closing with unread input would reset the connection before the browser has the answer.
        _ = Winsock.read(fd, into: &buffer)
    }
}
#endif

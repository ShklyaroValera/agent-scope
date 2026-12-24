#if os(Windows)
import Foundation
import WinSDK

// Windows 10 and later have Unix domain sockets (stream only), so the protocol is the same as on macOS.

private let familyUnix: Int32 = 1

/// `sockaddr_un` from afunix.h, which is not part of Swift's WinSDK module: a 2-byte family and 108 bytes of path.
private func withAddress<T>(_ path: String, _ body: (UnsafePointer<sockaddr>, Int32) -> T) throws -> T {
    let bytes = Array(path.utf8)
    guard bytes.count < 108 else { throw SocketError.pathTooLong }
    let size = 110
    let raw = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 8)
    defer { raw.deallocate() }
    raw.initializeMemory(as: UInt8.self, repeating: 0, count: size)
    raw.storeBytes(of: UInt16(familyUnix), as: UInt16.self)
    (raw + 2).copyMemory(from: bytes, byteCount: bytes.count)
    return body(UnsafePointer(raw.assumingMemoryBound(to: sockaddr.self)), Int32(size))
}

private func deleteFile(_ path: String) {
    _ = path.withCString(encodedAs: UTF16.self) { DeleteFileW($0) }
}

public enum SocketClient {
    /// Connects, writes `data`, closes. Returns false — without blocking past `timeout` (connect) or
    /// `writeTimeout` (everything) — when nobody listens or the write cannot finish.
    @discardableResult
    public static func send(_ data: Data, to path: String, timeout: TimeInterval, writeTimeout: TimeInterval? = nil) -> Bool {
        let start = Date()
        guard let fd = connect(path, deadline: start.addingTimeInterval(timeout)) else { return false }
        defer { Winsock.close(fd) }
        return Winsock.write(data, to: fd, deadline: start.addingTimeInterval(max(timeout, writeTimeout ?? timeout)))
    }

    /// Sends one request line and returns everything the server writes back before closing.
    public static func request(_ data: Data, to path: String, timeout: TimeInterval) -> Data? {
        let deadline = Date().addingTimeInterval(timeout)
        guard let fd = connect(path, deadline: deadline) else { return nil }
        defer { Winsock.close(fd) }
        guard Winsock.write(data, to: fd, deadline: deadline) else { return nil }
        shutdown(fd, 1 /* SD_SEND */)
        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while Winsock.wait(fd, for: Winsock.readable, until: deadline) {
            let count = Winsock.read(fd, into: &buffer)
            if count > 0 { response.append(contentsOf: buffer[..<count]) } else { break }
        }
        return response
    }

    private static func connect(_ path: String, deadline: Date) -> SOCKET? {
        guard let fd = Winsock.open(family: familyUnix) else { return nil }
        Winsock.setNonBlocking(fd, true)
        let result = (try? withAddress(path) { WinSDK.connect(fd, $0, $1) }) ?? -1
        if result == 0 { return fd }
        if WSAGetLastError() == WSAEWOULDBLOCK, Winsock.wait(fd, for: Winsock.writable, until: deadline) { return fd }
        Winsock.close(fd)
        return nil
    }
}

/// The open connection of a request answered later (a permission decision): `send` writes the answer
/// and closes it. Dropping it unanswered closes it too, and the hook falls back to the agent's own prompt.
public final class SocketReply: @unchecked Sendable {
    private let fd: SOCKET
    private let lock = NSLock()
    private var done = false

    init(fd: SOCKET) {
        self.fd = fd
    }

    deinit { finish(nil) }

    public func send(_ data: Data) { finish(data) }

    private func finish(_ data: Data?) {
        lock.lock()
        defer { lock.unlock() }
        guard !done else { return }
        done = true
        if let data { Winsock.write(data, to: fd) }
        Winsock.close(fd)
    }
}

/// Listens on a Unix domain socket and hands every received line to `handler`; see the macOS version.
public final class SocketServer: @unchecked Sendable {
    public typealias Handler = @Sendable (Data) -> Data?
    /// Returns a closure that takes over the connection when the line is to be answered later.
    public typealias HoldHandler = @Sendable (Data) -> (@Sendable (SocketReply) -> Void)?

    private let path: String
    private let handler: Handler
    private let holdHandler: HoldHandler?
    private var listener = Winsock.invalid
    /// Serial: events from different hook processes are handled in arrival order.
    private let connections = DispatchQueue(label: "agentscope.socket.connections")

    public init(path: String, handler: @escaping Handler, holdHandler: HoldHandler? = nil) {
        self.path = path
        self.handler = handler
        self.holdHandler = holdHandler
    }

    deinit { stop() }

    public func start() throws {
        // Access follows the folder's permissions: the user's profile is private to the user.
        if SocketClient.send(Data(), to: path, timeout: 0.05) { throw SocketError.alreadyRunning }
        deleteFile(path)
        guard let fd = Winsock.open(family: familyUnix) else { throw SocketError.system("socket", WSAGetLastError()) }
        guard try withAddress(path, { bind(fd, $0, $1) }) == 0 else {
            let code = WSAGetLastError()
            Winsock.close(fd)
            throw SocketError.system("bind", code)
        }
        guard listen(fd, 128) == 0 else {
            let code = WSAGetLastError()
            Winsock.close(fd)
            throw SocketError.system("listen", code)
        }
        listener = fd
        Winsock.acceptLoop(fd, name: "agentscope.socket.accept") { [connections, handler, holdHandler] client in
            Winsock.setTimeouts(client, milliseconds: 2000)
            connections.async { Self.serve(client, handler: handler, holdHandler: holdHandler) }
        }
    }

    public func stop() {
        guard listener != Winsock.invalid else { return }
        Winsock.close(listener)
        listener = Winsock.invalid
        deleteFile(path)
    }

    private static func serve(_ fd: SOCKET, handler: Handler, holdHandler: HoldHandler?) {
        var held = false
        defer { if !held { Winsock.close(fd) } }
        var pending = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = Winsock.read(fd, into: &buffer)
            if count > 0 { pending.append(contentsOf: buffer[..<count]) }
            while let newline = pending.firstIndex(of: 0x0A) {
                let line = Data(pending[pending.startIndex..<newline])
                pending = pending[(newline + 1)...]
                if line.isEmpty { continue }
                if let takeOver = holdHandler?(line) {
                    // The reply object owns the connection now.
                    held = true
                    takeOver(SocketReply(fd: fd))
                    return
                }
                if let response = handler(line) {
                    Winsock.write(response, to: fd)
                    return
                }
            }
            if count <= 0 { break }
        }
        if !pending.isEmpty { _ = handler(Data(pending)) }
    }
}

extension Spool {
    public static func append(_ line: Data, to url: URL) {
        // FILE_APPEND_DATA alone makes each write land at the end, also with several hooks at once.
        let handle = url.withUnsafeFileSystemRepresentation { path in
            String(cString: path!).withCString(encodedAs: UTF16.self) {
                CreateFileW($0, DWORD(FILE_APPEND_DATA | FILE_READ_ATTRIBUTES), DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE), nil,
                            DWORD(OPEN_ALWAYS), DWORD(FILE_ATTRIBUTE_NORMAL), nil)
            }
        }
        guard let handle, handle != INVALID_HANDLE_VALUE else { return }
        defer { CloseHandle(handle) }
        var size = LARGE_INTEGER()
        guard GetFileSizeEx(handle, &size), Int(size.QuadPart) + line.count <= maxBytes else { return }
        var written: DWORD = 0
        _ = line.withUnsafeBytes { WriteFile(handle, $0.baseAddress, DWORD($0.count), &written, nil) }
    }

    static func moveReplacing(_ from: URL, _ to: URL) -> Bool {
        from.path.withCString(encodedAs: UTF16.self) { source in
            to.path.withCString(encodedAs: UTF16.self) { MoveFileExW(source, $0, DWORD(MOVEFILE_REPLACE_EXISTING)) }
        }
    }
}

extension CodexConfigurator {
    static func sha256(_ data: Data) -> [UInt8] {
        // BCRYPT_SHA256_ALG_HANDLE, a cast macro Swift does not import.
        let algorithm = BCRYPT_ALG_HANDLE(bitPattern: 0x41)
        var digest = [UInt8](repeating: 0, count: 32)
        var input = [UInt8](data)
        _ = BCryptHash(algorithm, nil, 0, &input, ULONG(input.count), &digest, ULONG(digest.count))
        return digest
    }
}
#endif

#if os(Windows)
import Foundation
import WinSDK

/// Thin wrappers over Winsock shared by the Unix-domain socket and the local web server.
enum Winsock {
    static let invalid = ~SOCKET(0)
    // Function-like or cast macros in winsock2.h, which Swift does not import.
    static let readable: Int16 = 0x0100 | 0x0200
    static let writable: Int16 = 0x0010
    private static let hangup: Int16 = 0x0002
    private static let nonBlocking = Int32(bitPattern: 0x8004_667E)

    private static let started: Bool = {
        var data = WSADATA()
        return WSAStartup(0x0202, &data) == 0
    }()

    static func open(family: Int32) -> SOCKET? {
        guard started else { return nil }
        let fd = socket(family, Int32(SOCK_STREAM), 0)
        return fd == invalid ? nil : fd
    }

    static func setNonBlocking(_ fd: SOCKET, _ enabled: Bool) {
        var mode: UInt32 = enabled ? 1 : 0
        ioctlsocket(fd, nonBlocking, &mode)
    }

    static func setTimeouts(_ fd: SOCKET, milliseconds: DWORD) {
        var value = milliseconds
        withUnsafeBytes(of: &value) { raw in
            let pointer = raw.baseAddress!.assumingMemoryBound(to: CChar.self)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, pointer, Int32(raw.count))
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, pointer, Int32(raw.count))
        }
    }

    /// Waits until `fd` is ready for `events`, giving up at `deadline`.
    static func wait(_ fd: SOCKET, for events: Int16, until deadline: Date) -> Bool {
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 0 else { return false }
        var descriptor = WSAPOLLFD(fd: fd, events: events, revents: 0)
        return WSAPoll(&descriptor, 1, Int32(max(1, remaining * 1000))) > 0 && descriptor.revents & (events | hangup) != 0
    }

    /// Bytes read, 0 at the end of the stream, -1 on error or timeout.
    static func read(_ fd: SOCKET, into buffer: inout [UInt8]) -> Int {
        buffer.withUnsafeMutableBytes { Int(recv(fd, $0.baseAddress!.assumingMemoryBound(to: CChar.self), Int32($0.count), 0)) }
    }

    /// Writes everything, or gives up at `deadline`.
    @discardableResult
    static func write(_ data: Data, to fd: SOCKET, deadline: Date = Date().addingTimeInterval(2)) -> Bool {
        data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let pointer = (buffer.baseAddress! + offset).assumingMemoryBound(to: CChar.self)
                let count = send(fd, pointer, Int32(min(buffer.count - offset, 1 << 20)), 0)
                if count > 0 {
                    offset += Int(count)
                } else if WSAGetLastError() == WSAEWOULDBLOCK {
                    guard wait(fd, for: writable, until: deadline) else { return false }
                } else {
                    return false
                }
            }
            return true
        }
    }

    static func close(_ fd: SOCKET) { closesocket(fd) }

    /// Accepts connections on a thread of its own until the listener is closed.
    static func acceptLoop(_ listener: SOCKET, name: String, _ handle: @escaping @Sendable (SOCKET) -> Void) {
        let thread = Thread {
            while true {
                let client = accept(listener, nil, nil)
                if client != invalid { handle(client); continue }
                let code = WSAGetLastError()
                // A client that gave up before being accepted is not a reason to stop.
                guard code == WSAECONNRESET || code == WSAEINTR else { return }
            }
        }
        thread.name = name
        thread.start()
    }
}
#endif

#if os(Windows)
import Foundation
import WinSDK

extension HookCommand {
    /// Reads stdin until it closes, or until `stdinTimeout` for a pipe that stays open.
    static func readStdin() -> Data {
        guard let handle = GetStdHandle(STD_INPUT_HANDLE), handle != INVALID_HANDLE_VALUE else { return Data() }
        let type = GetFileType(handle)
        guard type == DWORD(FILE_TYPE_PIPE) || type == DWORD(FILE_TYPE_DISK) else { return Data() }
        let deadline = Date().addingTimeInterval(stdinTimeout)
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while data.count < maxStdinBytes, deadline.timeIntervalSinceNow > 0 {
            if type == DWORD(FILE_TYPE_PIPE) {
                // Pipes cannot be waited on; ReadFile would block, so look first.
                var available: DWORD = 0
                guard PeekNamedPipe(handle, nil, 0, nil, &available, nil) else { break }
                if available == 0 { Sleep(1); continue }
            }
            var count: DWORD = 0
            guard ReadFile(handle, &buffer, DWORD(buffer.count), &count, nil), count > 0 else { break }
            data.append(contentsOf: buffer[..<Int(count)])
        }
        return data
    }
}
#endif

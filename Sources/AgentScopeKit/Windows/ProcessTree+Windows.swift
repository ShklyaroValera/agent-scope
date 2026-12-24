#if os(Windows)
import Foundation
import WinSDK

/// Process lookups via the Win32 API. Names lose their ".exe" and paths use "/", so the shared
/// matching in `ProcessTree` works unchanged.
extension ProcessTree {
    public static func entry(pid: Int32) -> ProcessEntry? {
        guard let parent = parents()[pid] else { return nil }
        let path = executablePath(pid: pid)
        // Windows keeps the parent's pid after it exits, and may give that pid to a newer process.
        var ppid = parent.ppid
        if let own = startTime(pid), let other = startTime(ppid), other > own { ppid = 0 }
        return ProcessEntry(pid: pid, ppid: ppid, name: programName(path ?? parent.name), path: path)
    }

    /// Process start time (seconds since 1970); with the pid it identifies a process even after pid reuse.
    public static func startTime(_ pid: Int32) -> Double? {
        withProcess(pid) { handle in
            var created = FILETIME(), exited = FILETIME(), kernel = FILETIME(), user = FILETIME()
            guard GetProcessTimes(handle, &created, &exited, &kernel, &user) else { return nil }
            let ticks = UInt64(created.dwHighDateTime) << 32 | UInt64(created.dwLowDateTime)
            // 100 ns ticks since 1601.
            return Double(ticks) / 10_000_000 - 11_644_473_600
        }
    }

    public static func isAlive(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        guard let handle = OpenProcess(DWORD(PROCESS_QUERY_LIMITED_INFORMATION), false, DWORD(pid)) else {
            return GetLastError() == DWORD(ERROR_ACCESS_DENIED)
        }
        defer { CloseHandle(handle) }
        var code: DWORD = 0
        let stillActive: DWORD = 259
        return GetExitCodeProcess(handle, &code) && code == stillActive
    }

    public static func executablePath(pid: Int32) -> String? {
        withProcess(pid) { handle in
            var buffer = [WCHAR](repeating: 0, count: 32_768)
            var length = DWORD(buffer.count)
            guard QueryFullProcessImageNameW(handle, 0, &buffer, &length) else { return nil }
            return String(decoding: buffer.prefix(Int(length)), as: UTF16.self).replacingOccurrences(of: "\\", with: "/")
        }
    }

    /// Running Claude Code processes with their working directories. Windows does not tell another
    /// process's working directory, but Claude lists its live sessions in `~/.claude/sessions/<pid>.json`.
    public static func agentProcesses() -> [AgentProcess] {
        agentProcesses(home: URL(fileURLWithPath: NSHomeDirectory()))
    }

    static func agentProcesses(home: URL) -> [AgentProcess] {
        let directory = home.appending(path: ".claude/sessions")
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }.compactMap { file in
            guard let data = try? Data(contentsOf: file), let json = try? JSONValue(parsing: data),
                  let pid = json["pid"]?.intValue.flatMap(Int32.init(exactly:)), let cwd = json["cwd"]?.stringValue,
                  let path = executablePath(pid: pid), agentKind(executablePath: String(path.dropLast(path.hasSuffix(".exe") ? 4 : 0))) == .claude
            else { return nil }
            return AgentProcess(
                pid: pid, agent: .claude, launcher: Launcher(entrypoint: json["entrypoint"]?.stringValue) ?? .cli,
                cwd: URL(fileURLWithPath: cwd).standardizedFileURL.path
            )
        }
    }

    // MARK: - Helpers

    private static func programName(_ path: String) -> String {
        let name = path.split(separator: "/").last.map(String.init) ?? path
        return name.lowercased().hasSuffix(".exe") ? String(name.dropLast(4)) : name
    }

    private static func withProcess<T>(_ pid: Int32, _ body: (HANDLE) -> T?) -> T? {
        guard pid > 0, let handle = OpenProcess(DWORD(PROCESS_QUERY_LIMITED_INFORMATION), false, DWORD(pid)) else { return nil }
        defer { CloseHandle(handle) }
        return body(handle)
    }

    private static func parents() -> [Int32: (ppid: Int32, name: String)] {
        guard let snapshot = CreateToolhelp32Snapshot(DWORD(TH32CS_SNAPPROCESS), 0), snapshot != INVALID_HANDLE_VALUE else { return [:] }
        defer { CloseHandle(snapshot) }
        var result: [Int32: (ppid: Int32, name: String)] = [:]
        var entry = PROCESSENTRY32W()
        entry.dwSize = DWORD(MemoryLayout<PROCESSENTRY32W>.size)
        var more = Process32FirstW(snapshot, &entry)
        while more {
            let name = withUnsafeBytes(of: entry.szExeFile) { raw in
                String(decoding: raw.bindMemory(to: UInt16.self).prefix { $0 != 0 }, as: UTF16.self)
            }
            result[Int32(bitPattern: entry.th32ProcessID)] = (Int32(bitPattern: entry.th32ParentProcessID), name)
            more = Process32NextW(snapshot, &entry)
        }
        return result
    }

    /// `pid` and its parents, nearest first, from one snapshot (the hook has 100 ms in all).
    public static func ancestorChain(of pid: Int32, limit: Int = 12) -> [ProcessEntry] {
        let all = parents()
        var result: [ProcessEntry] = []
        var current = pid
        var childStart = Double.infinity
        while result.count < limit, current > 4, let parent = all[current] {
            let start = startTime(current)
            if let start, start > childStart { break }
            childStart = start ?? childStart
            let path = executablePath(pid: current)
            result.append(ProcessEntry(pid: current, ppid: parent.ppid, name: programName(path ?? parent.name), path: path))
            current = parent.ppid
        }
        return result
    }

    /// The process that started this one.
    public static func parentPid() -> Int32 {
        parents()[Int32(bitPattern: GetCurrentProcessId())]?.ppid ?? 0
    }
}
#endif

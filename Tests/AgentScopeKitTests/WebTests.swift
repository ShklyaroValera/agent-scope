import Foundation
import Testing
@testable import AgentScopeKit
#if os(Windows)
import WinSDK
#endif

struct WebRequestTests {
    @Test func parsesTheRequestHead() throws {
        let request = try #require(WebRequest(head: "GET /api/state?x=1 HTTP/1.1\r\nAccept: */*\r\nhost: 127.0.0.1:47615\r\n\r\n"))
        #expect(request.method == "GET")
        #expect(request.path == "/api/state")
        #expect(request.isLocal(port: 47615))
        #expect(WebRequest(head: "nonsense") == nil)
        #expect(WebRequest(head: "") == nil)
    }

    @Test func otherHostNamesAreRefused() throws {
        for host in ["evil.example:47615", "127.0.0.1", "127.0.0.1:80", "127.0.0.1:47615.evil.example"] {
            #expect(try #require(WebRequest(head: "GET / HTTP/1.1\r\nHost: \(host)\r\n")).isLocal(port: 47615) == false)
        }
        #expect(try #require(WebRequest(head: "GET / HTTP/1.1\r\n")).isLocal(port: 47615) == false)
    }
}

@MainActor
struct WebDashboardTests {
    @Test func describesTheMockSessions() throws {
        let now = Date()
        let json = WebDashboard.json(store: .mock(now: now), hooksInstalled: true, now: now)
        // The page parses this, so it has to survive a round trip.
        #expect(try JSONValue(parsing: json.compactText) == json)
        #expect(json["counts"]?["sessions"] == 4)
        #expect(json["counts"]?["needsYou"] == 1)
        #expect(json["today"]?["tokens"] == "3.1M")
        #expect(json["sessions"]?.arrayValue?.first?["status"] == "needsYou")

        let nodes = json["graph"]?["nodes"]?.arrayValue ?? []
        #expect(nodes.allSatisfy { $0["type"] != nil })
        #expect(Set(nodes.compactMap { $0["type"]?.stringValue }) == ["root", "session", "subagent", "tool", "permission"])
        let read = try #require(nodes.first { $0["title"] == "Read" })
        #expect(read["primary"] == "signals.ts")
        #expect(read["secondary"] == "src/strategy/")
        #expect(read["agentName"] == "Plan")
    }
}

@MainActor
struct AgentAlertsTests {
    private func store(_ now: Date) -> EventStore {
        let store = EventStore(now: now)
        store.apply(AgentEvent(ts: now, agent: .claude, sessionId: "s", cwd: "/dev/demo", kind: .promptSubmitted))
        return store
    }

    @Test func aRequestIsAnnouncedOnce() {
        let now = Date()
        let store = EventStore.mock(now: now)
        let alerts = AgentAlerts(launchedAt: now)
        let first = alerts.due(in: store, finishedTurns: true, now: now)
        #expect(first.filter { $0.title == "Copilot CLI needs you" }.map(\.body) == ["rm -rf ./build · dotfiles"])
        #expect(alerts.due(in: store, finishedTurns: true, now: now).isEmpty)
    }

    @Test func finishedTurnsFollowTheSetting() {
        let now = Date()
        let store = store(now)
        let alerts = AgentAlerts(launchedAt: now)
        store.apply(AgentEvent(ts: now.addingTimeInterval(60), agent: .claude, sessionId: "s", cwd: "/dev/demo", kind: .turnFinished))
        // Off: nothing now, and nothing later for the same turn.
        #expect(alerts.due(in: store, finishedTurns: false, now: now).isEmpty)
        #expect(alerts.due(in: store, finishedTurns: true, now: now).isEmpty)
        let fresh = AgentAlerts(launchedAt: now).due(in: store, finishedTurns: true, now: now)
        #expect(fresh.map(\.title) == ["Claude Code finished"])
        #expect(fresh.first?.body == "demo · 1m · 0 calls")
        // Turns from before the start are old news.
        #expect(AgentAlerts(launchedAt: now.addingTimeInterval(120)).due(in: store, finishedTurns: true, now: now).isEmpty)
    }
}

struct WindowsPathTests {
    @Test func pathsAreShownRelativeToTheFolder() {
        #expect(ToolSummary.relative(#"C:\dev\app\src\a.ts"#, to: #"c:\dev\app"#) == "src/a.ts")
        #expect(ToolSummary.relative("C:/dev/app/src/a.ts", to: #"C:\dev\app"#) == "src/a.ts")
        #expect(ToolSummary.relative(#"D:\other\a.ts"#, to: #"C:\dev\app"#) == "D:/other/a.ts")
        #expect(ToolSummary.relative("/dev/app/a.ts", to: "/dev/app") == "a.ts")
    }

    @Test func hookCommandsWithAnExeAreOurs() {
        #expect(ClaudeConfigurator.isOurs(ConfigFile.hookCommand(binary: "C:/Program Files/AgentScope/agentscope.exe", agent: .claude, event: "Stop")))
        #expect(ClaudeConfigurator.isOurs(ConfigFile.hookCommand(binary: "C:/tools/agentscope.exe", agent: .claude, event: "Stop")))
    }
}

#if os(Windows)
struct WindowsProcessTests {
    @Test func bothSpellingsOfATranscriptAreOneFile() {
        let monitor = TranscriptMonitor(home: FileManager.default.temporaryDirectory)
        monitor.track(sessionId: "s1", agent: .claude, path: "C:/Users/me/a.jsonl")
        #expect(monitor.isTracking(#"c:\Users\me\a.jsonl"#))
    }

    @Test func localTimeZoneMatchesTheWindowsClock() {
        var utc = SYSTEMTIME(), local = SYSTEMTIME()
        GetSystemTime(&utc)
        GetLocalTime(&local)
        let minutes = (Int(local.wHour) - Int(utc.wHour)) * 60 + Int(local.wMinute) - Int(utc.wMinute)
        let offset = LocalTimeZone.current.secondsFromGMT() / 60
        // Equal up to a day, and up to a minute ticking over between the two calls.
        let difference = ((offset - minutes) % 1440 + 1440) % 1440
        #expect(difference <= 1 || difference == 1439)
    }

    @Test func gitLookupStopsAtTheDriveRoot() {
        #expect(GitInfo.lookup(cwd: #"C:\no-such-folder\deeper"#) == nil)
    }

    @Test func seesItselfAndItsParents() throws {
        let pid = ProcessInfo.processInfo.processIdentifier
        #expect(ProcessTree.isAlive(pid))
        #expect(!ProcessTree.isAlive(-1))
        let started = try #require(ProcessTree.startTime(pid))
        #expect(started < Date().timeIntervalSince1970 && started > Date().timeIntervalSince1970 - 3600)
        let chain = ProcessTree.ancestorChain(of: pid)
        #expect(chain.first?.pid == pid)
        #expect(chain.count > 1)
        #expect(chain.first?.name.hasSuffix(".exe") == false)
        #expect(chain.dropFirst().first?.pid == ProcessTree.parentPid())
    }

    @Test func ignoresSessionFilesOfOtherPrograms() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "sessions-\(UUID().uuidString)")
        let directory = home.appending(path: ".claude/sessions")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // This test is running, but it is not Claude: the pid was reused.
        let own = ProcessInfo.processInfo.processIdentifier
        try Data(#"{"pid":\#(own),"cwd":"C:\\dev","entrypoint":"cli"}"#.utf8).write(to: directory.appending(path: "\(own).json"))
        try Data("broken".utf8).write(to: directory.appending(path: "1.json"))
        #expect(ProcessTree.agentProcesses(home: home).isEmpty)
    }

    @Test func webServerAnswersOnlyItsOwnAddress() async throws {
        let port = UInt16.random(in: 20_000..<40_000)
        let server = WebServer(port: port) { WebResponse(type: "text/plain", body: Data($0.path.utf8)) }
        try server.start()
        defer { server.stop() }
        // Not URLSession, which does not let the Host header be changed.
        func get(_ host: String) throws -> String {
            let fd = try #require(Winsock.open(family: AF_INET))
            defer { Winsock.close(fd) }
            var address = sockaddr_in()
            address.sin_family = ADDRESS_FAMILY(AF_INET)
            address.sin_port = port.bigEndian
            address.sin_addr.S_un.S_addr = UInt32(0x7F00_0001).bigEndian
            let connected = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, Int32(MemoryLayout<sockaddr_in>.size)) }
            }
            try #require(connected == 0)
            Winsock.setTimeouts(fd, milliseconds: 5000)
            Winsock.write(Data("GET /hello HTTP/1.1\r\nHost: \(host)\r\n\r\n".utf8), to: fd)
            var response = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while case let count = Winsock.read(fd, into: &buffer), count > 0 { response.append(contentsOf: buffer[..<count]) }
            let text = String(decoding: response, as: UTF8.self)
            return text.range(of: "\r\n\r\n").map { String(text[$0.upperBound...]) } ?? text
        }
        #expect(try get("127.0.0.1:\(port)") == "/hello")
        #expect(try get("evil.example:\(port)") == "403 Forbidden\n")
    }
}
#endif

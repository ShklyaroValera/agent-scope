#if os(Windows)
import AgentScopeKit
import Foundation

/// The parts of the macOS `AppModel` that do not depend on its windows.
@MainActor
public final class DashboardService {
    /// Keeps the running service alive.
    public static var current: DashboardService?

    private let paths = AgentScopePaths.default
    public let store: EventStore
    /// Called every second, after the store has caught up.
    public var onTick: (() -> Void)?
    private let transcripts: TranscriptCoordinator
    private let port: UInt16
    private let mock = ProcessInfo.processInfo.environment["AGENTSCOPE_MOCK"] == "1"
    private var server: SocketServer?
    private var web: WebServer?
    private var timer: DispatchSourceTimer?
    private var seconds = 0
    private var hooksInstalled = false

    public init(port: UInt16) {
        self.port = port
        store = mock ? .mock() : EventStore()
        transcripts = TranscriptCoordinator(store: store, paths: paths)
    }

    public func start() throws {
        try FileManager.default.createDirectory(at: paths.root, withIntermediateDirectories: true)
        let server = SocketServer(path: paths.socket.path) { [weak self] line in
            if StatusProtocol.isStatusRequest(line) {
                return DispatchQueue.main.sync {
                    MainActor.assumeIsolated { self.map { Data(($0.store.snapshot().json.compactText + "\n").utf8) } }
                }
            }
            guard let envelope = try? HookEnvelope(line: line) else { return nil }
            let events = Normalizer.normalize(envelope)
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.store.apply(events) } }
            // Allow/Deny is not offered here: answer at once, and Claude Code shows its own prompt.
            return envelope.decide ? Decision.noDecision : nil
        }
        try server.start()

        let web = WebServer(port: port) { [weak self] request in
            switch request.path {
            case "/":
                return WebResponse(type: "text/html; charset=utf-8", body: Data(PackageResources.index_html))
            case "/api/state":
                let json = DispatchQueue.main.sync {
                    MainActor.assumeIsolated { self.map { WebDashboard.json(store: $0.store, hooksInstalled: $0.hooksInstalled) } }
                }
                return WebResponse(type: "application/json", body: Data((json ?? .null).compactText.utf8))
            default:
                return .error("404 Not Found")
            }
        }
        do {
            try web.start()
        } catch {
            server.stop()
            throw error
        }
        self.server = server
        self.web = web

        if !mock {
            if let saved = DailyStatsFile.load(from: paths.dailyStats) { store.restore(toolCallsFrom: saved, dayStart: Date()) }
            replaySpool(after: 0)
            transcripts.loadPrices()
        }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: 1)
        timer.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.everySecond() } }
        timer.resume()
        self.timer = timer
    }

    public func stop() {
        timer?.cancel()
        web?.stop()
        server?.stop()
        if !mock { DailyStatsFile.save(store.today, day: Date(), to: paths.dailyStats) }
    }

    /// Same intervals as the macOS app.
    private func everySecond() {
        defer { seconds += 1 }
        if seconds % 60 == 0 { hooksInstalled = !ClaudeConfigurator().installedEvents().isEmpty }
        defer { onTick?() }
        guard !mock else { return }
        store.tick()
        if seconds % 2 == 0 { transcripts.poll(scan: seconds % 20 == 0, discover: seconds % 20 == 0) }
        if seconds % 5 == 0, FileManager.default.fileExists(atPath: paths.spool.path) { replaySpool(after: 0.2) }
        if seconds % 10 == 0 { transcripts.reap() }
        if seconds % 30 == 29 { DailyStatsFile.save(store.today, day: Date(), to: paths.dailyStats) }
        if seconds % 60 == 59 { store.refreshGit() }
    }

    /// `delay` lets a hook that opened the spool just before it was claimed finish writing.
    private func replaySpool(after delay: TimeInterval) {
        guard let claimed = Spool.claim(paths.spool) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            MainActor.assumeIsolated {
                for line in Spool.read(claimed) {
                    guard let envelope = try? HookEnvelope(line: line) else { continue }
                    self?.store.apply(Normalizer.normalize(envelope))
                }
            }
        }
    }
}
#endif

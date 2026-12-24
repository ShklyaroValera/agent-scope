import Foundation

/// Something worth a notification, with the texts of the macOS app's `Notifier`.
public struct AgentAlert: Identifiable, Hashable, Sendable {
    public var id: String
    public var sessionId: String
    public var title: String
    public var body: String
    /// The agent waits or is in trouble, as opposed to done.
    public var urgent: Bool
}

/// Decides which notifications are due: one per permission request, per finished turn and per problem.
@MainActor
public final class AgentAlerts {
    private let launchedAt: Date
    private var seen = Set<String>()

    public init(launchedAt: Date = Date()) {
        self.launchedAt = launchedAt
    }

    public func due(in store: EventStore, finishedTurns: Bool, now: Date = Date()) -> [AgentAlert] {
        var alerts: [AgentAlert] = store.snapshot(now: now).pending.map {
            AgentAlert(id: $0.id, sessionId: $0.sessionId, title: "\($0.agent.displayName) needs you",
                       body: "\($0.summary) · \($0.project)", urgent: true)
        }
        for state in store.sessions.values {
            let session = state.session
            if let warning = session.warning {
                let title = warning.hasPrefix("Context") ? "\(session.agent.displayName)'s context is almost full"
                    : "\(session.agent.displayName) looks stuck"
                alerts.append(AgentAlert(id: "stuck-\(session.id)|\(warning.prefix(12))", sessionId: session.id, title: title,
                                         body: "\(warning) · \(session.place)", urgent: true))
            }
            // Not turns from before launch, which the spool replays.
            if let finished = state.turnFinishedAt, finished > launchedAt {
                var parts = [session.place]
                if let turn = state.lastTurn {
                    parts.append(Format.elapsed(turn.duration))
                    parts.append("\(turn.calls) call\(turn.calls == 1 ? "" : "s")")
                    if turn.failed > 0 { parts.append("\(turn.failed) failed") }
                }
                alerts.append(AgentAlert(id: "finished-\(session.id)-\(finished.timeIntervalSince1970)", sessionId: session.id,
                                         title: "\(session.agent.displayName) finished", body: parts.joined(separator: " · "), urgent: false))
            }
        }
        // Turns that end while the setting is off count as seen, so turning it on does not replay them.
        return alerts.filter { seen.insert($0.id).inserted && ($0.urgent || finishedTurns) }
    }
}

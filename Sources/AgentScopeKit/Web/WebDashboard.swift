import Foundation

/// The JSON behind the browser dashboard (`agentscope serve`): the graph as laid out by `GraphBuilder`,
/// with every label already formatted, so the page only draws.
@MainActor
public enum WebDashboard {
    static let feedItems = 60

    public static func json(store: EventStore, hooksInstalled: Bool, now: Date = Date()) -> JSONValue {
        let states = EventStore.inboxOrder(Array(store.sessions.values))
        let snapshot = store.snapshot(now: now)
        let graph = GraphBuilder.build(sessions: states, now: now)
        let agents = states.reduce(0) { $0 + 1 + $1.activeSubagents.count }
        return .object(JSONObject([
            .init(key: "version", value: .string(AgentScopeVersion.current)),
            .init(key: "hooksInstalled", value: .bool(hooksInstalled)),
            .init(key: "counts", value: ["sessions": .int(states.count), "agents": .int(agents),
                                         "callsPerMinute": .int(snapshot.callsPerMinute),
                                         "needsYou": .int(states.filter { $0.session.status == .needsYou }.count)]),
            .init(key: "today", value: [
                "calls": .string(Format.count(snapshot.today.toolCalls)),
                "tokens": .string(Format.tokens(snapshot.today.tokens)),
                "cost": .string(Format.cost(snapshot.today.costUSD) + (snapshot.today.unpricedTokens > 0 ? "+" : "")),
            ]),
            .init(key: "sessions", value: .array(states.map { row($0, now: now) })),
            .init(key: "graph", value: [
                "width": number(graph.size.width), "height": number(graph.size.height),
                "nodes": .array(graph.nodes.map { node($0, sessions: store.sessions, now: now) }),
                "edges": .array(graph.edges.map(edge)),
            ]),
            .init(key: "feed", value: .array(store.feed.prefix(feedItems).map(feedItem))),
        ]))
    }

    // MARK: - Sidebar

    private static func row(_ state: SessionState, now: Date) -> JSONValue {
        let session = state.session
        return [
            "id": .string(session.id), "agent": .string(session.agent.rawValue), "badge": .string(session.agent.badge),
            "name": .string(session.agent.displayName), "place": .string(session.place),
            "status": .string(session.status.rawValue), "subtitle": .string(subtitle(state, now: now)),
            "warning": .bool(session.warning != nil),
        ]
    }

    static func subtitle(_ state: SessionState, now: Date) -> String {
        let session = state.session
        let place = session.place
        if let warning = session.warning { return "⚠ \(warning)" }
        switch session.status {
        case .needsYou:
            return "Needs you · \(place)"
        case .yourTurn:
            return "Your turn · \(Format.elapsed(now.timeIntervalSince(session.waitingSince ?? session.lastEventAt))) · \(place)"
        case .idle:
            return "\(place) · \(state.ended ? "ended" : "idle") \(Format.elapsed(now.timeIntervalSince(session.lastEventAt)))"
        default:
            let subagents = state.activeSubagents.count
            if subagents > 0 { return "\(place) · \(subagents) subagent\(subagents == 1 ? "" : "s")" }
            return state.activity.isEmpty ? place : "\(place) · \(state.activity)"
        }
    }

    // MARK: - Graph

    private static func node(_ node: GraphNode, sessions: [String: SessionState], now: Date) -> JSONValue {
        var object = JSONObject([
            .init(key: "id", value: .string(node.id)),
            .init(key: "status", value: .string(node.status.rawValue)),
            .init(key: "x", value: number(node.frame.minX)), .init(key: "y", value: number(node.frame.minY)),
            .init(key: "w", value: number(node.frame.width)), .init(key: "h", value: number(node.frame.height)),
        ])
        func set(_ values: KeyValuePairs<String, String>) {
            for (key, value) in values { object[key] = .string(value) }
        }
        switch node.kind {
        case .root(let active, let idle):
            set(["type": "root", "title": "This PC", "subtitle": "\(active) active · \(idle) idle"])
        case .session(let id):
            guard let state = sessions[id] else { break }
            let session = state.session
            set([
                "type": "session", "session": id, "agent": session.agent.rawValue, "badge": session.agent.badge,
                "title": session.agent.displayName,
                "subtitle": [session.model.map(Format.modelName), session.place].compactMap { $0 }.joined(separator: " · "),
                "pill": sessionPill(state), "activity": activity(state), "footer": lastCall(state.calls.last, none: "No tool calls yet"),
                "time": time(state, now: now), "context": session.contextUsed.map(Format.percent) ?? "—",
            ])
            object["contextUsed"] = session.contextUsed.map { .number(String($0)) } ?? .null
            object["warning"] = .bool(session.warning != nil)
        case .subagent(let id, let nodeId):
            guard let state = sessions[id], let agent = state.nodes.first(where: { $0.id == nodeId }) else { break }
            let calls = state.calls.filter { $0.agentNodeId == nodeId }
            let pill = switch node.status {
            case .working: calls.contains { $0.finishedAt == nil } ? "Tool" : "Thinking"
            case .needsYou: "Needs you"
            case .failed: "Failed"
            case .answered, .idle, .yourTurn: "Done"
            }
            set([
                "type": "subagent", "session": id, "title": agent.name, "pill": pill,
                "subtitle": ["subagent", agent.model.map(Format.modelName)].compactMap { $0 }.joined(separator: " · "),
                "footer": lastCall(calls.last, none: "Starting…"),
            ])
        case .tool(let id, let callId):
            guard let state = sessions[id], let call = state.calls.first(where: { $0.id == callId }) else { break }
            let card = ToolCard(tool: call.tool, summary: call.summary)
            let running = call.status == .working || call.status == .needsYou
            let duration = running ? Format.callDuration(now.timeIntervalSince(call.startedAt))
                : call.status == .failed ? "failed"
                : call.finishedAt.map { Format.callDuration($0.timeIntervalSince(call.startedAt)) } ?? "done"
            let error = call.error?.split(whereSeparator: \.isNewline).first.map(String.init)
            set([
                "type": "tool", "session": id, "title": card.name, "tag": card.tag, "primary": card.primary,
                "secondary": call.status == .failed ? Format.truncated(error ?? "Failed", to: 200) : card.secondary,
                "time": duration, "agentName": state.nodes.first { $0.id == call.agentNodeId }?.name ?? "main",
                "startedAt": String(Int(call.startedAt.timeIntervalSince1970 * 1000)),
            ])
            object["shell"] = .bool(card.kind == .shell)
        case .permission(let id):
            set(["type": "permission", "session": id, "primary": sessions[id]?.pending?.summary ?? ""])
        }
        return .object(object)
    }

    private static func sessionPill(_ state: SessionState) -> String {
        switch state.displayStatus {
        case .working: "Working"
        case .needsYou: "Needs you"
        case .failed: "Failed"
        case .answered: "Answered"
        case .yourTurn: "Your turn"
        case .idle: state.ended ? "Ended" : "Idle"
        }
    }

    private static func activity(_ state: SessionState) -> String {
        if let warning = state.session.warning { return "⚠ \(warning)" }
        if state.session.status == .needsYou, let summary = state.pendingSummary ?? state.pending?.summary, !summary.isEmpty {
            return "Wants to run \(summary)"
        }
        if !state.activity.isEmpty { return state.activity }
        switch state.displayStatus {
        case .yourTurn: return "Waiting for your reply"
        case .working: return "Thinking…"
        default: return "Nothing running"
        }
    }

    private static func lastCall(_ call: ToolCall?, none: String) -> String {
        guard let call else { return "↳ \(none)" }
        let name = ToolSummary.displayName(call.tool)
        if call.status == .failed { return "↳ \(name) failed" }
        return call.summary.isEmpty ? "↳ \(name)" : "↳ \(name) · \(call.summary)"
    }

    private static func time(_ state: SessionState, now: Date) -> String {
        let session = state.session
        switch state.displayStatus {
        case .working: return Format.elapsedPrecise(now.timeIntervalSince(session.startedAt))
        case .needsYou: return "waiting \(Format.elapsed(now.timeIntervalSince(state.pendingSince ?? session.lastEventAt)))"
        case .yourTurn: return Format.elapsed(now.timeIntervalSince(session.waitingSince ?? session.lastEventAt))
        case .failed, .answered, .idle: return "\(Format.elapsed(now.timeIntervalSince(session.lastEventAt))) ago"
        }
    }

    private static func edge(_ edge: GraphEdge) -> JSONValue {
        [
            "id": .string(edge.id), "status": .string(edge.status.rawValue),
            "flow": edge.flow.map { $0 == .down ? "down" : "up" } ?? .null,
            "points": .array(edge.points.map { [number($0.x), number($0.y)] }),
        ]
    }

    private static func feedItem(_ item: FeedItem) -> JSONValue {
        [
            "id": .int(item.id), "ts": .int(Int(item.ts.timeIntervalSince1970 * 1000)), "agent": .string(item.agent.rawValue),
            "session": .string(item.sessionId), "project": .string(item.project), "message": .string(item.message),
            "status": .string(item.status.rawValue),
        ]
    }

    private static func number(_ value: CGFloat) -> JSONValue { .int(Int(value.rounded())) }
}

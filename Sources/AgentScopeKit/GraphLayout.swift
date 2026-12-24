#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Foundation

public enum GraphNodeKind: Hashable, Sendable {
    case root(active: Int, idle: Int)
    case session(sessionId: String)
    case subagent(sessionId: String, nodeId: String)
    case tool(sessionId: String, callId: String)
    case permission(sessionId: String)
}

public struct GraphNode: Identifiable, Hashable, Sendable {
    public var id: String
    public var kind: GraphNodeKind
    public var status: NodeStatus
    public var frame: CGRect
}

/// Direction of the animated dots on an edge.
public enum EdgeFlow: Hashable, Sendable {
    /// A call travelling to the child.
    case down
    /// An answer travelling back up.
    case up
}

public struct GraphEdge: Identifiable, Hashable, Sendable {
    public var id: String
    /// Polyline, top to bottom.
    public var points: [CGPoint]
    public var status: NodeStatus
    public var flow: EdgeFlow?
}

public struct GraphModel: Sendable {
    public var nodes: [GraphNode]
    public var edges: [GraphEdge]
    public var size: CGSize

    public static let empty = GraphModel(nodes: [], edges: [], size: .zero)

    /// Agents drawn: sessions' main agents plus subagents.
    public var agentCount: Int {
        nodes.count { node in
            switch node.kind {
            case .session, .subagent: true
            case .root, .tool, .permission: false
            }
        }
    }

    /// The area a session and everything under it occupy, for focusing on it.
    public func bounds(ofSession sessionId: String) -> CGRect? {
        let frames = nodes.compactMap { node -> CGRect? in
            switch node.kind {
            case .session(let id), .subagent(let id, _), .tool(let id, _), .permission(let id): id == sessionId ? node.frame : nil
            case .root: nil
            }
        }
        guard let first = frames.first else { return nil }
        return frames.dropFirst().reduce(first) { $0.union($1) }.insetBy(dx: -24, dy: -24)
    }
}

/// Builds the agent tree "This Mac → sessions → subagents / permission → tool calls" and lays it out
/// top-down with orthogonal bus edges, after `design/main-window.html`.
public enum GraphBuilder {
    public struct Metrics: Sendable {
        public var root = CGSize(width: 170, height: 56)
        public var session = CGSize(width: 236, height: 120)
        public var subagent = CGSize(width: 156, height: 80)
        public var tool = CGSize(width: 220, height: 88)
        public var permission = CGSize(width: 210, height: 118)
        public var horizontalGap: CGFloat = 40
        public var verticalGap: CGFloat = 76
        public var padding: CGFloat = 24
        /// Between finished subagents listed in one column.
        public var stackGap: CGFloat = 12
        public init() {}
    }

    /// How long a finished call keeps its green "answer" flow.
    public static let answerFlowDuration: TimeInterval = 8
    public static let maxSubagents = 4
    /// Rows per column of finished subagents when every agent is shown.
    public static let finishedPerColumn = 6
    /// Finished subagents stay in the graph this long.
    public static let finishedSubagentRetention: TimeInterval = 20

    private struct Item {
        var id: String
        var kind: GraphNodeKind
        var status: NodeStatus
        var size: CGSize
        var flow: EdgeFlow?
        var children: [Item] = []
        /// Siblings listed right below this item, sharing its edge. Only on items without children.
        var stacked: [Item] = []
    }

    /// `showAll` adds what the graph normally leaves out: idle sessions, subagents over `maxSubagents`
    /// and those that finished a while ago.
    public static func build(sessions: [SessionState], now: Date, showAll: Bool = false, metrics: Metrics = Metrics()) -> GraphModel {
        let ordered = order(sessions)
        guard !ordered.isEmpty else { return .empty }
        let idle = ordered.filter { $0.session.status.isResting }.count
        var root = Item(
            id: "root", kind: .root(active: ordered.count - idle, idle: idle), status: idle == ordered.count ? .idle : .working,
            size: metrics.root
        )
        // Idle and ended sessions are only counted on the root node; the graph shows what is going on.
        root.children = ordered.filter { showAll || $0.displayStatus != .idle }
            .map { sessionItem($0, now: now, showAll: showAll, metrics: metrics) }

        var nodes: [GraphNode] = []
        var edges: [GraphEdge] = []
        let width = measure(root, metrics)
        place(root, left: metrics.padding, top: metrics.padding, width: width, metrics: metrics, nodes: &nodes, edges: &edges)
        let bounds = nodes.reduce(CGRect.null) { $0.union($1.frame) }
        return GraphModel(
            nodes: nodes, edges: edges,
            size: CGSize(width: bounds.maxX + metrics.padding, height: bounds.maxY + metrics.padding)
        )
    }

    /// Active sessions oldest first, then idle ones most recent first (same as the popover).
    public static func order(_ sessions: [SessionState]) -> [SessionState] {
        let active = sessions.filter { !$0.session.status.isResting }.sorted { $0.session.startedAt < $1.session.startedAt }
        let resting = sessions.filter { $0.session.status.isResting }.sorted { $0.session.lastEventAt > $1.session.lastEventAt }
        return active + resting
    }

    private static func sessionItem(_ state: SessionState, now: Date, showAll: Bool, metrics: Metrics) -> Item {
        let id = state.session.id
        let status = state.displayStatus
        var item = Item(
            id: "session:\(id)", kind: .session(sessionId: id), status: status, size: metrics.session,
            flow: status == .working ? .down : nil
        )
        let shown = recentSubagents(of: state, now: now, limit: showAll ? .max : maxSubagents)
        let earlier = showAll ? finishedColumns(of: state, excluding: shown, now: now, metrics: metrics) : []
        // Sessions that aren't working stay compact, apart from subagents that just handed back:
        // a background subagent's answer often arrives after main has ended its turn.
        guard !status.isResting else {
            item.children = shown.filter { showAll || !$0.isActive }
                .map { subagentItem($0, in: state, now: now, metrics: metrics) } + earlier
            return item
        }
        let mainNeedsYou = state.session.status == .needsYou && state.pendingAgentId == nil
        if let pending = state.pending, mainNeedsYou {
            item.children.append(Item(
                id: "permission:\(pending.id)", kind: .permission(sessionId: id), status: .needsYou, size: metrics.permission
            ))
        }

        item.children += shown.map { subagentItem($0, in: state, now: now, metrics: metrics) }

        // The permission card already shows the main agent's blocked call.
        if !mainNeedsYou {
            // Only the latest call; with subagents shown, only while it is still running.
            let mainCalls = calls(of: state.mainNodeId, in: state, limit: 1)
            let mainChain = shown.isEmpty ? mainCalls : mainCalls.filter { $0.finishedAt == nil }
            item.children += chain(mainChain, sessionId: id, now: now, metrics: metrics)
        }
        item.children += earlier
        return item
    }

    /// Running subagents, plus finished ones for a few seconds so the answer is seen arriving; in start order.
    private static func recentSubagents(of state: SessionState, now: Date, limit: Int) -> [AgentNode] {
        let subagents = state.nodes.filter { node in
            node.parentId != nil && (node.isActive || node.justFinished(at: now))
        }
        let shown = Set((subagents.filter(\.isActive) + subagents.filter { !$0.isActive }.reversed()).prefix(limit).map(\.id))
        return subagents.filter { shown.contains($0.id) }
    }

    /// Subagents that finished a while ago, in columns without their calls so dozens of them stay readable.
    private static func finishedColumns(of state: SessionState, excluding shown: [AgentNode], now: Date, metrics: Metrics) -> [Item] {
        let shownIds = Set(shown.map(\.id))
        let items = state.nodes.filter { $0.parentId != nil && !shownIds.contains($0.id) }.map { node in
            Item(
                id: "agent:\(node.id)", kind: .subagent(sessionId: state.session.id, nodeId: node.id),
                status: node.graphStatus(at: now), size: metrics.subagent
            )
        }
        return stride(from: 0, to: items.count, by: finishedPerColumn).map { start in
            var head = items[start]
            head.stacked = Array(items[(start + 1)..<max(start + 1, min(start + finishedPerColumn, items.count))])
            return head
        }
    }

    private static func subagentItem(_ node: AgentNode, in state: SessionState, now: Date, metrics: Metrics) -> Item {
        let status = node.graphStatus(at: now)
        var item = Item(
            id: "agent:\(node.id)", kind: .subagent(sessionId: state.session.id, nodeId: node.id), status: status,
            size: metrics.subagent, flow: status == .working ? .down : status == .answered ? .up : nil
        )
        item.children = chain(calls(of: node.id, in: state, limit: 1), sessionId: state.session.id, now: now, metrics: metrics)
        return item
    }

    /// The agent's latest calls, newest first.
    private static func calls(of nodeId: String, in state: SessionState, limit: Int) -> [ToolCall] {
        Array(state.calls.filter { $0.agentNodeId == nodeId }.suffix(limit).reversed())
    }

    /// Calls stacked vertically, newest on top.
    private static func chain(_ calls: [ToolCall], sessionId: String, now: Date, metrics: Metrics) -> [Item] {
        var next: [Item] = []
        for call in calls.reversed() {
            let recent = call.finishedAt.map { now.timeIntervalSince($0) < answerFlowDuration } ?? false
            var item = Item(
                id: "tool:\(call.id)", kind: .tool(sessionId: sessionId, callId: call.id), status: call.status, size: metrics.tool,
                flow: call.status == .working ? .down : (call.status == .answered && recent ? .up : nil)
            )
            item.children = next
            next = [item]
        }
        return next
    }

    private static func measure(_ item: Item, _ metrics: Metrics) -> CGFloat {
        let children = item.children.map { measure($0, metrics) }
        let childrenWidth = children.reduce(0, +) + metrics.horizontalGap * CGFloat(max(0, children.count - 1))
        return max(item.size.width, childrenWidth)
    }

    private static func place(
        _ item: Item, left: CGFloat, top: CGFloat, width: CGFloat, metrics: Metrics,
        nodes: inout [GraphNode], edges: inout [GraphEdge]
    ) {
        let centerX = (left + width / 2).rounded()
        let frame = CGRect(x: centerX - item.size.width / 2, y: top, width: item.size.width, height: item.size.height)
        nodes.append(GraphNode(id: item.id, kind: item.kind, status: item.status, frame: frame))
        var stackTop = frame.maxY + metrics.stackGap
        for other in item.stacked {
            nodes.append(GraphNode(
                id: other.id, kind: other.kind, status: other.status,
                frame: CGRect(x: frame.minX, y: stackTop, width: other.size.width, height: other.size.height)
            ))
            stackTop += other.size.height + metrics.stackGap
        }
        guard !item.children.isEmpty else { return }

        let widths = item.children.map { measure($0, metrics) }
        let total = widths.reduce(0, +) + metrics.horizontalGap * CGFloat(widths.count - 1)
        var x = left + (width - total) / 2
        let childTop = frame.maxY + metrics.verticalGap
        let busY = frame.maxY + metrics.verticalGap / 2
        var childCenters: [CGFloat] = []
        for (child, childWidth) in zip(item.children, widths) {
            childCenters.append((x + childWidth / 2).rounded())
            place(child, left: x, top: childTop, width: childWidth, metrics: metrics, nodes: &nodes, edges: &edges)
            x += childWidth + metrics.horizontalGap
        }

        if item.children.count == 1, abs(childCenters[0] - centerX) < 1 {
            let child = item.children[0]
            edges.append(GraphEdge(
                id: "\(item.id)->\(child.id)", points: [CGPoint(x: centerX, y: frame.maxY), CGPoint(x: centerX, y: childTop)],
                status: child.status, flow: child.flow
            ))
            return
        }
        edges.append(GraphEdge(
            id: "\(item.id)->bus", points: [CGPoint(x: centerX, y: frame.maxY), CGPoint(x: centerX, y: busY)], status: .idle, flow: nil
        ))
        let busLeft = min(childCenters.min()!, centerX)
        let busRight = max(childCenters.max()!, centerX)
        edges.append(GraphEdge(
            id: "\(item.id)-bus", points: [CGPoint(x: busLeft, y: busY), CGPoint(x: busRight, y: busY)], status: .idle, flow: nil
        ))
        for (child, childX) in zip(item.children, childCenters) {
            edges.append(GraphEdge(
                id: "bus->\(child.id)", points: [CGPoint(x: childX, y: busY), CGPoint(x: childX, y: childTop)],
                status: child.status, flow: child.flow
            ))
        }
    }
}

extension SessionState {
    /// Status for the graph: a session that failed and already moved on reads as working there,
    /// while the popover keeps saying "… failed · retrying".
    public var displayStatus: NodeStatus {
        session.status == .failed && retriedAfterFailure ? .working : session.status
    }
}

extension AgentNode {
    var isActive: Bool { status == .working || status == .needsYou }

    func justFinished(at now: Date) -> Bool {
        finishedAt.map { now.timeIntervalSince($0) < GraphBuilder.finishedSubagentRetention } ?? false
    }

    /// A subagent that handed back a moment ago reads as answered, even once main's Stop has reset it to idle.
    public func graphStatus(at now: Date) -> NodeStatus {
        !isActive && justFinished(at: now) ? .answered : status
    }
}

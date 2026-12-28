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
        /// Between subagents listed in one column when every agent is shown.
        public var stackGap: CGFloat = 12
        /// Width : height the sessions are wrapped towards when every agent is shown.
        public var aspect: CGFloat = 1.7
        public init() {}
    }

    /// How long a finished call keeps its green "answer" flow.
    public static let answerFlowDuration: TimeInterval = 8
    public static let maxSubagents = 4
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
    /// and those that finished a while ago. To fit them all, subagents form a grid under their session,
    /// sessions wrap into rows, and calls are only named on the agents' cards.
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
        if showAll {
            placeRows(root, metrics: metrics, nodes: &nodes, edges: &edges)
        } else {
            let width = measure(root, metrics)
            place(root, left: metrics.padding, top: metrics.padding, width: width, metrics: metrics, nodes: &nodes, edges: &edges)
        }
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
        // Sessions that aren't working stay compact, apart from subagents that just handed back:
        // a background subagent's answer often arrives after main has ended its turn.
        guard !status.isResting else {
            item.children = showAll ? subagentGrid(of: state, now: now, metrics: metrics) : recentSubagents(of: state, now: now)
                .filter { !$0.isActive }.map { subagentItem($0, in: state, now: now, metrics: metrics) }
            return item
        }
        let mainNeedsYou = state.session.status == .needsYou && state.pendingAgentId == nil
        if let pending = state.pending, mainNeedsYou {
            item.children.append(Item(
                id: "permission:\(pending.id)", kind: .permission(sessionId: id), status: .needsYou, size: metrics.permission
            ))
        }

        if showAll {
            item.children += subagentGrid(of: state, now: now, metrics: metrics)
            return item
        }

        let shown = recentSubagents(of: state, now: now)
        item.children += shown.map { subagentItem($0, in: state, now: now, metrics: metrics) }

        // The permission card already shows the main agent's blocked call.
        if !mainNeedsYou {
            // Only the latest call; with subagents shown, only while it is still running.
            let mainCalls = calls(of: state.mainNodeId, in: state, limit: 1)
            let mainChain = shown.isEmpty ? mainCalls : mainCalls.filter { $0.finishedAt == nil }
            item.children += chain(mainChain, sessionId: id, now: now, metrics: metrics)
        }
        return item
    }

    /// Running subagents, plus finished ones for a few seconds so the answer is seen arriving; in start order.
    private static func recentSubagents(of state: SessionState, now: Date) -> [AgentNode] {
        let subagents = state.nodes.filter { node in
            node.parentId != nil && (node.isActive || node.justFinished(at: now))
        }
        let shown = Set((subagents.filter(\.isActive) + subagents.filter { !$0.isActive }.reversed()).prefix(maxSubagents).map(\.id))
        return subagents.filter { shown.contains($0.id) }
    }

    /// Every subagent, running ones first, row by row in a roughly square grid. Each column hangs off its top card.
    private static func subagentGrid(of state: SessionState, now: Date, metrics: Metrics) -> [Item] {
        let subagents = state.nodes.filter { $0.parentId != nil }
        let items = (subagents.filter(\.isActive) + subagents.filter { !$0.isActive }).map { node in
            var item = subagentItem(node, in: state, now: now, metrics: metrics)
            item.children = []
            return item
        }
        let columns = Int(Double(items.count).squareRoot().rounded(.up))
        return (0..<columns).map { column in
            var head = items[column]
            head.stacked = stride(from: column + columns, to: items.count, by: columns).map { items[$0] }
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

    private static func height(_ item: Item, _ metrics: Metrics) -> CGFloat {
        let own = item.stacked.reduce(item.size.height) { $0 + metrics.stackGap + $1.size.height }
        return max(own, item.children.map { item.size.height + metrics.verticalGap + height($0, metrics) }.max() ?? 0)
    }

    /// Breaks the root's children into rows no wider than `limit` (a single wider child gets its own row).
    private static func rows(of items: [Item], limit: CGFloat, _ metrics: Metrics) -> [[Item]] {
        var rows: [[Item]] = []
        var width: CGFloat = 0
        for item in items {
            let itemWidth = measure(item, metrics)
            if rows.isEmpty || width + metrics.horizontalGap + itemWidth > limit {
                rows.append([item])
                width = itemWidth
            } else {
                rows[rows.count - 1].append(item)
                width += metrics.horizontalGap + itemWidth
            }
        }
        return rows
    }

    private static func width(of row: [Item], _ metrics: Metrics) -> CGFloat {
        row.reduce(-metrics.horizontalGap) { $0 + metrics.horizontalGap + measure($1, metrics) }
    }

    /// Lays the root's children out in as many rows as fill `metrics.aspect` best. Rows after the first
    /// hang off a trunk along the left side.
    private static func placeRows(_ root: Item, metrics: Metrics, nodes: inout [GraphNode], edges: inout [GraphEdge]) {
        let total = width(of: root.children, metrics)
        let candidates = (1...max(1, root.children.count)).map { rows(of: root.children, limit: total / CGFloat($0), metrics) }
        // The size a viewport of that aspect needs to show all rows; smaller means larger cards.
        func extent(_ rows: [[Item]]) -> CGFloat {
            let rowsWidth = rows.map { width(of: $0, metrics) }.max() ?? 0
            let rowsHeight = rows.reduce(root.size.height) { sum, row in
                sum + metrics.verticalGap + (row.map { height($0, metrics) }.max() ?? 0)
            }
            return max(rowsWidth, rowsHeight * metrics.aspect)
        }
        let best = candidates.min { extent($0) < extent($1) } ?? []
        guard best.count > 1 else {
            let only = max(measure(root, metrics), total)
            place(root, left: metrics.padding, top: metrics.padding, width: only, metrics: metrics, nodes: &nodes, edges: &edges)
            return
        }

        let trunkX = metrics.padding
        let left = trunkX + metrics.horizontalGap
        let rowsWidth = max(root.size.width, best.map { width(of: $0, metrics) }.max() ?? 0)
        let centerX = (left + rowsWidth / 2).rounded()
        let frame = CGRect(
            x: centerX - root.size.width / 2, y: metrics.padding, width: root.size.width, height: root.size.height
        )
        nodes.append(GraphNode(id: root.id, kind: root.kind, status: root.status, frame: frame))
        let firstBus = frame.maxY + metrics.verticalGap / 2
        edges.append(GraphEdge(
            id: "\(root.id)->bus", points: [CGPoint(x: centerX, y: frame.maxY), CGPoint(x: centerX, y: firstBus)], status: .idle, flow: nil
        ))
        var rowTop = frame.maxY + metrics.verticalGap
        var busY = firstBus
        for (index, row) in best.enumerated() {
            busY = rowTop - metrics.verticalGap / 2
            var x = left + (rowsWidth - width(of: row, metrics)) / 2
            var lastCenter = trunkX
            for child in row {
                let childWidth = measure(child, metrics)
                let childX = (x + childWidth / 2).rounded()
                place(child, left: x, top: rowTop, width: childWidth, metrics: metrics, nodes: &nodes, edges: &edges)
                edges.append(GraphEdge(
                    id: "bus->\(child.id)", points: [CGPoint(x: childX, y: busY), CGPoint(x: childX, y: rowTop)],
                    status: child.status, flow: child.flow
                ))
                lastCenter = childX
                x += childWidth + metrics.horizontalGap
            }
            let busRight = index == 0 ? max(lastCenter, centerX) : lastCenter
            edges.append(GraphEdge(
                id: "\(root.id)-bus\(index)", points: [CGPoint(x: trunkX, y: busY), CGPoint(x: busRight, y: busY)], status: .idle, flow: nil
            ))
            rowTop += (row.map { height($0, metrics) }.max() ?? 0) + metrics.verticalGap
        }
        edges.append(GraphEdge(
            id: "\(root.id)-trunk", points: [CGPoint(x: trunkX, y: firstBus), CGPoint(x: trunkX, y: busY)], status: .idle, flow: nil
        ))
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

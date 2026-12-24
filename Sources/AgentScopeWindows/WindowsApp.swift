import AgentScopeKit
import AgentScopeServer
import CWindowsUI
import Foundation
import WinSDK

/// AgentScope for Windows: `agentscope serve` with a window, a tray icon and notifications.
/// `--tray` starts it without opening the window.
@main
enum WindowsApp {
    @MainActor private static let alerts = AgentAlerts()

    @MainActor
    static func main() {
        LocalTimeZone.apply()
        if as_ui_activate_existing() { return }

        guard let port = startService() else { exit(1) }
        let folder = AgentScopePaths.default.root
        withWide("http://127.0.0.1:\(port)/") { url in
            withWide(folder.path.replacingOccurrences(of: "/", with: "\\")) { data in
                var options = as_ui_options()
                options.url = url
                options.data_folder = data
                options.show_window = !CommandLine.arguments.contains("--tray")
                options.notify_finished = notifiesFinished
                options.on_notify_finished = { enabled in WindowsApp.notifiesFinished = enabled }
                options.on_quit = {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { DashboardService.current?.stop() }
                        exit(0)
                    }
                }
                as_ui_start(&options)
            }
        }
        dispatchMain()
    }

    /// The port in use, trying a few when another program has the usual one.
    @MainActor
    private static func startService() -> UInt16? {
        for port in UInt16(47615)...47624 {
            let service = DashboardService(port: port)
            service.onTick = { [unowned service] in tick(service.store) }
            do {
                try service.start()
                DashboardService.current = service
                return port
            } catch SocketError.system(_, WSAEADDRINUSE), SocketError.system(_, WSAEACCES) {
                continue
            } catch SocketError.alreadyRunning {
                withWide("AgentScope is already running from a console (agentscope serve). Close it first.", as_ui_error)
                return nil
            } catch {
                withWide("AgentScope could not start: \(error)", as_ui_error)
                return nil
            }
        }
        withWide("AgentScope found no free port between 47615 and 47624.", as_ui_error)
        return nil
    }

    @MainActor
    private static func tick(_ store: EventStore) {
        let snapshot = store.snapshot()
        let dot = switch snapshot.attention {
        case .needsYou: AS_DOT_NEEDS_YOU
        case .failed: AS_DOT_FAILED
        case .yourTurn: AS_DOT_YOUR_TURN
        case nil: AS_DOT_NONE
        }
        let waiting = snapshot.pending.count
        let tooltip = "AgentScope · \(snapshot.workingCount) active" + (waiting > 0 ? " · \(waiting) needs you" : "")
            + "\nToday \(Format.tokens(snapshot.today.tokens)) tokens · \(Format.cost(snapshot.today.costUSD))"
        withWide(tooltip) { as_ui_update(Int32(snapshot.workingCount), Int32(dot), $0) }
        for alert in alerts.due(in: store, finishedTurns: notifiesFinished) {
            withWide(alert.title) { title in
                withWide(alert.body) { body in
                    withWide(alert.sessionId) { as_ui_notify(title, body, $0, alert.urgent) }
                }
            }
        }
    }

    /// A marker file rather than the registry, so it goes away with the data folder.
    private static var notifiesFinished: Bool {
        get { !FileManager.default.fileExists(atPath: marker.path) }
        set {
            if newValue { try? FileManager.default.removeItem(at: marker) } else { try? Data().write(to: marker) }
        }
    }
    private static var marker: URL { AgentScopePaths.default.root.appending(path: "no-finished-notifications") }

    private static func withWide<T>(_ text: String, _ body: (UnsafePointer<UInt16>) -> T) -> T {
        text.withCString(encodedAs: UTF16.self, body)
    }
}

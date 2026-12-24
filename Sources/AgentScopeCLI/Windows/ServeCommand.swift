#if os(Windows)
import AgentScopeKit
import AgentScopeServer
import ArgumentParser
import Foundation
import WinSDK

/// `agentscope serve`: the Windows counterpart of AgentScope.app. Receives hook events, reads
/// transcripts and shows the agent graph in the browser.
struct Serve: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Collect agent activity and show it in the browser.")

    @Option(help: "Port on 127.0.0.1.")
    var port: UInt16 = 47615

    @Flag(help: "Do not open the browser.")
    var noOpen = false

    func run() throws {
        LocalTimeZone.apply()
        let port = port, open = !noOpen
        let url = "http://127.0.0.1:\(port)/"
        try MainActor.assumeIsolated {
            let service = DashboardService(port: port)
            do {
                try service.start()
            } catch SocketError.alreadyRunning {
                print("AgentScope is already running.")
                if open { Self.openBrowser(url) }
                throw ExitCode.success
            } catch SocketError.system(_, WSAEADDRINUSE), SocketError.system(_, WSAEACCES) {
                throw ValidationError("Port \(port) is taken. Choose another one with --port.")
            }
            DashboardService.current = service
        }
        print("AgentScope is running at \(url)  (Ctrl+C stops it)")
        if open { Self.openBrowser(url) }
        dispatchMain()
    }

    private static func openBrowser(_ url: String) {
        url.withCString(encodedAs: UTF16.self) { target in
            "open".withCString(encodedAs: UTF16.self) { _ = ShellExecuteW(nil, $0, target, nil, nil, SW_SHOWNORMAL) }
        }
    }
}
#endif

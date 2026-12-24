import AgentScopeKit
import ArgumentParser
import Foundation

@main
enum Entry {
    @MainActor
    static func main() {
        // `hook` is called by agents on every event: it bypasses argument parsing so that no input,
        // however malformed, can make it print or exit non-zero.
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.first == "hook" {
            HookCommand.run(arguments: Array(arguments.dropFirst()))
            exit(0)
        }
        if arguments.first == "statusline" {
            exit(StatusLineCommand.run(arguments: Array(arguments.dropFirst())))
        }
        AgentScopeCommand.main()
    }
}

struct AgentScopeCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "agentscope",
        abstract: "See every AI coding agent running on this \(Platform.computer).",
        discussion: "`agentscope hook --agent <a> [--event <e>]` is called by agent hooks; you never run it yourself.",
        version: AgentScopeVersion.current,
        subcommands: Platform.commands
    )
}

/// What differs between the macOS CLI, a companion of the menu bar app, and the Windows one, which is
/// the whole program.
enum Platform {
    #if os(Windows)
    static let computer = "PC"
    static let startHint = "Run `agentscope serve` and try again."
    // Plan limits need Claude Code's status line wrapper, which is a bash script.
    static let commands: [any ParsableCommand.Type] = [Serve.self, Setup.self, Uninstall.self, Status.self, Doctor.self]
    #else
    static let computer = "Mac"
    static let startHint = "Open AgentScope.app and try again."
    static let commands: [any ParsableCommand.Type] = [Setup.self, Uninstall.self, Status.self, Limits.self, Doctor.self]
    #endif
}

struct Doctor: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Check that the app, socket and hooks are working.")

    func run() throws {
        let checks = AgentScopeKit.Doctor.run(hookBinary: HookBinary.current())
        for check in checks {
            print("\(check.level.symbol) \(check.title)")
            if let detail = check.detail { print("  \(detail)") }
        }
        if checks.contains(where: { $0.level == .failure }) { throw ExitCode.failure }
    }
}

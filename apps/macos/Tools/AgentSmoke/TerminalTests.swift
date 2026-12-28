@testable import Talos
import Foundation

@MainActor
func checkProjectTerminal(_ model: AppModel) async throws {
    typealias Failure = AgentSmoke.Failure
    func wait(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !ready() {
            guard ContinuousClock.now < deadline else { throw Failure("Terminal timed out") }
            try await Task.sleep(for: .milliseconds(25))
        }
    }
    let original = model.settings.sandboxMode
    let enabled = model.settings.enableShell
    let before = model.sessions
    defer {
        model.closeProjectTerminal()
        model.settings.enableShell = enabled
        model.settings.sandboxMode = original
        model.error = nil
    }
    model.settings.enableShell = false
    guard !model.submit("/terminal"), model.projectTerminal == nil else { throw Failure("Shell disabled") }
    model.settings.enableShell = true
    model.settings.sandboxMode = .readOnly
    guard !model.submit("/terminal echo untrusted"), model.projectTerminal == nil,
          model.submit("/terminal"), let shell = model.projectTerminal else { throw Failure("Shell launch") }
    model.error = nil
    func run(_ input: String) async throws {
        shell.input = input
        model.runProjectCommand(shell)
        try await wait { !shell.running }
        guard shell.error == nil else { throw Failure(shell.error!) }
    }
    shell.input = "export PANEL_STATE=unexpected"
    model.runProjectCommand(shell)
    shell.interrupt()
    try await wait { !shell.running }
    guard shell.output.contains("[exit 130]"), shell.error == nil else { throw Failure("Startup interrupt lost") }
    shell.clear()
    try await run("printenv PANEL_STATE")
    guard shell.output.contains("[exit 1]") else { throw Failure("Interrupted command executed during shell startup") }
    try await run("export PANEL_STATE=working")
    shell.clear()
    try await run("printenv PANEL_STATE")
    guard shell.output.contains("working"), shell.output.contains("[exit 0]") else { throw Failure("Shell state lost") }
    try await run("echo denied > panel-check")
    guard !FileManager.default.fileExists(atPath: shell.workspace.appendingPathComponent("panel-check").path),
          shell.output.contains("[exit 1]") else { throw Failure("Panel did not enforce read-only mode") }
    shell.input = "printf streaming; sleep 20"
    model.runProjectCommand(shell)
    try await wait { shell.current.contains("streaming") }
    shell.interrupt()
    try await wait { !shell.running }
    guard shell.output.contains("[exit 130]") else { throw Failure("Panel did not interrupt command") }
    model.settings.sandboxMode = .workspaceWrite
    guard model.projectTerminal == nil, model.sessions == before else { throw Failure("Shell or transcript leaked") }
    shell.input = "echo stale"
    model.runProjectCommand(shell)
    guard !shell.running, shell.input == "echo stale" else { throw Failure("Stale shell accepted input") }
    print("PASS project terminal, persistent PTY, output, interruption, sandbox and policy change")
}

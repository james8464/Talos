@testable import Talos
import Foundation
import UserNotifications

@main
struct AgentSmoke {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ detail: String) { description = detail }
    }

    @MainActor
    static func main() async throws {
        let home = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let endpoint = "http://127.0.0.1:" + CommandLine.arguments[2]
        let sessionFile = SessionPersistence().fileURL
        let recovering = CommandLine.arguments.last == "--recover"
        guard WorkspacePath.contains(sessionFile, in: home), FileManager.default.fileExists(atPath: sessionFile.path) == recovering
        else { throw Failure("Smoke test requires an isolated, empty application support directory.") }
        if CommandLine.arguments.last == "--preferences" {
            try checkGestures()
            try await checkDictationPermissions(home: home)
            try await checkSettingsCoverage(home: home)
            return
        }
        let defaults = UserDefaults.standard
        defaults.setVolatileDomain([
            "reasoningByModel": Data("{}".utf8), "mcpServers": Data("[]".utf8),
            "hooks": Data("[]".utf8), "agentProfiles": Data("[]".utf8), "activeProfile": "",
            "workspacePath": home.path, "localURL": endpoint, "selectedProvider": "local",
            "selectedModel": "fixture", "completionSound": false, "automaticChatTitles": false,
            "autoReviewTools": false, "notifyOnFinish": false, "enableComputerUse": false,
            "enableShell": false, "enableWeb": false, "enableBrowser": false
        ], forName: UserDefaults.argumentDomain)
        if CommandLine.arguments.last == "--routes" {
            try await checkProviderRoutes(endpoint: endpoint)
            return
        }
        let source = home.appendingPathComponent("source.swift")
        let output = home.appendingPathComponent("result.txt")
        try "let smokeValue = 42".write(to: source, atomically: true, encoding: .utf8)
        try "fixture-guide".write(to: home.appendingPathComponent("AGENTS.md"), atomically: true, encoding: .utf8)
        let personal = sessionFile.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: personal, withIntermediateDirectories: true)
        try #"[{"name":"audit","description":"Test audit","instructions":"audit-marker","tools":[],"provider":"local","model":"fixture-specialist"}]"#
            .write(to: personal.appendingPathComponent("agents.json"), atomically: true, encoding: .utf8)
        try checkTokenizer(missingResources: recovering)
        if !recovering && CommandLine.arguments.last != "--sessions" {
            try await checkAuditAndTitles()
            try await checkOpenCodeCatalog()
            try checkUsageTotals()
        }
        let policyStore = SettingsStore()
        let personalSandbox = policyStore.sandboxMode
        let personalApproval = policyStore.approvalPolicy
        let managedServer = MCPServerConfig(name: "managed", enabled: false)
        policyStore.applyManagedPolicy(ManagedPolicy(sandbox: .fullAccess, approval: .never, mcpServers: [managedServer]))
        let separate = SettingsStore()
        guard policyStore.mcpServers == [managedServer], policyStore.managedMCPLocked,
              separate.mcpServers.isEmpty, separate.sandboxMode == personalSandbox,
              separate.approvalPolicy == personalApproval else { throw Failure("Policy replaced personal preferences") }
        policyStore.clearManagedPolicy()
        guard !policyStore.managedMCPLocked, policyStore.mcpServers.isEmpty,
              policyStore.sandboxMode == personalSandbox, policyStore.approvalPolicy == personalApproval else {
            throw Failure("Managed preferences survived policy removal")
        }
        print("PASS managed overrides preserve personal settings")
        var store = SessionPersistence()
        let previous = try store.load()?.sessions.first { $0.title == "goal-relaunch" }
        let model = AppModel()
        func wait(_ label: String, until ready: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(10)
            while !ready() {
                guard ContinuousClock.now < deadline else {
                    throw Failure("Timeout waiting for \(label). \(model.error ?? "")")
                }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        try await wait("model discovery") { model.choices.contains(model.choice) }
        if CommandLine.arguments.last == "--sessions" {
            try await checkSessionCoverage(model, home: home)
            return
        }
        if recovering {
            guard let previous, let old = previous.runCheckpoint,
                  old.status == .running, old.requestedVerification == true, old.goalRounds == 3,
                  previous.approvedTools == ["write_file"] else { throw Failure("Missing checkpoint before relaunch") }
            try await wait("single automatic goal resumption") {
                !model.hasActiveRuns && model.selectedID == previous.id && model.selected?.runCheckpoint?.status == .paused
            }
            guard let interrupted = model.sessions.first(where: { $0.title == "interrupt-test" }),
                  interrupted.runCheckpoint?.status == .interrupted,
                  interrupted.runCheckpoint?.resumeAfterRelaunch == false,
                  interrupted.approvedTools.isEmpty, !model.hasActiveRuns, model.pendingApproval == nil,
                  !FileManager.default.fileExists(atPath: interrupted.projectPath + "/one.txt") else {
                throw Failure("An interrupted approval must never be replayed")
            }
            print("PASS fresh-process recovery at an approval boundary")
            guard let resumed = model.selected, let checkpoint = resumed.runCheckpoint, checkpoint.id != old.id,
                  checkpoint.goalRounds == 4, checkpoint.completedSteps == 1,
                  checkpoint.resumeAfterRelaunch == false, checkpoint.pauseReason == .goalUnverified,
                  checkpoint.evidence == old.evidence, checkpoint.verificationGap != nil,
                  resumed.approvedTools.isEmpty, resumed.compactionAnchor == "persisted goal",
                  resumed.messages.filter({ $0.toolName == "run_recovery" }).count == 1,
                  resumed.messages.filter({ $0.toolName == "verification" }).count == 1,
                  !resumed.messages.contains(where: { $0.isStreaming || $0.text.contains("[GOAL VERIFIED]") }) else {
                throw Failure("Restart lost the verification guard, budget, or approval boundary")
            }
            model.continueRun(resumed.id)
            try await wait("explicit verification") { !model.hasActiveRuns }
            guard let saved = try store.load()?.sessions.first(where: { $0.id == resumed.id }),
                  saved.runCheckpoint?.status == .completed, saved.runCheckpoint?.verificationGap == nil,
                  saved.messages.last?.text == "Verified saved state",
                  saved.messages.filter({ $0.toolStatus == .succeeded }).compactMap(\.toolName) == ["write_file", "read_file"],
                  saved.editHistory.latestPaths == ["goal.txt"], saved.approvedTools.isEmpty,
                  let disconnected = model.sessions.first(where: { $0.messages.first?.text == "stream disconnect" }),
                  disconnected.runCheckpoint?.status == .failed, disconnected.queue.map(\.text) == ["keep pending"] else {
                throw Failure("Resumed goal did not require fresh verification or failed work was replayed")
            }
            print("PASS fresh-process goal resumption, verification pause, explicit read-back and durable completion")
            return
        }
        try await wait("metadata") { model.localAgentNotice == .unadvertised }
        guard model.isSmallModel(model.choice) else { throw Failure("Missing hint for an opaque local model name") }
        let catalogEndpoint = model.settings.localURL
        model.settings.localURL = catalogEndpoint + "/other"
        guard !model.isSmallModel(model.choice) else { throw Failure("Stale size after endpoint change") }
        model.settings.localURL = catalogEndpoint
        try await checkChatAttention(model)
        try await checkSideChat(model)
        try await checkProjectTerminal(model)
        try await checkGoalControls(model)
        model.presentDebugSurface("hooktrust")
        guard let trust = model.pendingHookTrust else { throw Failure("No trust request") }
        model.resolveHookTrust(.skip, for: UUID())
        guard model.pendingHookTrust?.id == trust.id else { throw Failure("Stale trust decision accepted") }
        model.resolveHookTrust(.skip, for: trust.id)
        guard model.pendingHookTrust == nil else { throw Failure("Trust decision ignored") }
        let local = model.choice
        let gemma = ModelChoice(provider: .local, id: "gemma4:12b")
        let other = ModelChoice(provider: .local, id: "fixture-specialist")
        model.choose(other)
        try await wait("ordinary thinking default") { model.reasoningSelection == "off" }
        guard !model.isSmallModel(other), model.submit("/reasoning"), model.showReasoningPicker else {
            throw Failure("Stale size or missing reasoning picker")
        }
        model.showReasoningPicker = false
        guard model.submit("/reasoning on"), model.reasoningSelection == "on",
              !model.submit("/reasoning invalid"), model.reasoningSelection == "on" else {
            throw Failure("Reasoning command accepted an unsupported option or lost the previous level")
        }
        model.error = nil
        model.choose(gemma)
        try await wait("independent thinking default") { model.reasoningSelection == "off" }
        model.setReasoning("off")
        model.choose(other)
        model.setReasoning("on")
        model.choose(gemma)
        await model.refreshCapabilities()
        guard model.reasoningSelection == "off" else { throw Failure("Lost explicit Gemma preference") }
        model.choose(other)
        await model.refreshCapabilities()
        guard model.reasoningSelection == "on" else { throw Failure("Reasoning carried over from another model") }
        model.choose(local)
        await model.refreshCapabilities()
        guard model.reasoningSelection == nil else { throw Failure("Reasoning applied to unsupported model") }
        print("PASS model-specific reasoning defaults and explicit overrides")
        let cloud = ModelChoice(provider: .openCode, id: "fixture")
        model.settings.openCodeBase = endpoint + "/v1"
        model.choices.append(cloud)
        model.settings.useOpenCodeLogin("fixture-current")
        model.rejectOpenCodeKey("fixture-stale")
        guard model.choices.contains(cloud), !model.settings.openCodeRejected else {
            throw Failure("A stale rejection invalidated a new credential")
        }
        model.choose(cloud)
        guard let cloudID = model.selectedID, await model.submitWithHooks("auth failure", sessionID: cloudID)
        else { throw Failure("Cannot start 401 fixture") }
        try await wait("rejected credential") { !model.isStreaming }
        guard model.settings.openCodeRejected, model.settings.key(for: .openCode) == nil,
              model.selected?.runCheckpoint?.status == .failed,
              model.selected?.runCheckpoint?.detail == OpenCodeAuth.rejectedKeyMessage,
              !model.choices.contains(cloud), model.choices.contains(local), model.choice == cloud else {
            throw Failure("Rejected provider remained available")
        }
        model.settings.useOpenCodeLogin("fixture-replacement")
        guard !model.settings.openCodeRejected else { throw Failure("Replacement credential stayed rejected") }
        model.settings.useOpenCodeLogin(nil)
        model.choose(local)
        model.newSession()
        print("PASS loopback inference 401, rejected credential removal and stale response isolation")
        model.choose(other)
        await model.refreshCapabilities()
        guard let nativeID = model.selectedID,
              await model.submitWithHooks("native read", sessionID: nativeID) else {
            throw Failure("Cannot submit native read")
        }
        try await wait("native tool round trip") { !model.hasActiveRuns }
        guard model.selected?.messages.last?.text == "native result verified",
              model.selected?.messages.contains(where: { $0.text.contains("If this satisfies the request") }) == false else {
            throw Failure("Lost the native call or result")
        }
        print("PASS native Ollama read and follow-up tool result")
        // A read result includes a file attachment and deliberately uses the
        // local estimate. Use the same text-only turn for all three modes.
        model.newSession()
        guard let meterID = model.selectedID,
              await model.submitWithHooks("counter sample", sessionID: meterID) else {
            throw Failure("Cannot start text-only counter fixture")
        }
        try await wait("counter sample") { !model.hasActiveRuns }
        model.settings.exactProviderTokenCounting = true
        for (mode, count) in [(ConversationMode.chat, 500), (.plan, 505), (.agent, 507)] {
            guard model.setMode(mode) else { throw Failure("Cannot change context mode") }
            try await wait("provider count for \(mode)") {
                model.tokenizerLabel == "Ollama prompt_eval" && model.contextUsage.used == count
            }
        }
        model.settings.exactProviderTokenCounting = false
        model.scheduleProviderContextCount()
        guard model.tokenizerLabel != "Ollama prompt_eval" else { throw Failure("Stale provider count") }
        model.settings.exactProviderTokenCounting = true
        print("PASS native schema counts change across chat, plan and agent")
        model.newSession()
        guard let previewID = model.selectedID,
              await model.submitWithHooks("targeted preview", sessionID: previewID) else {
            throw Failure("Cannot submit targeted preview test")
        }
        try await wait("targeted approval") { model.pendingApproval != nil }
        guard let preview = model.pendingApproval?.proposedWrite,
              preview.path == "source.swift", preview.oldText == "42", preview.content == "43" else {
            throw Failure("Approval did not show the exact proposed change")
        }
        model.resolveApproval(.deny)
        try await wait("rejected targeted change") { !model.hasActiveRuns }
        guard try String(contentsOf: source, encoding: .utf8) == "let smokeValue = 42",
              model.selected?.runCheckpoint?.pauseReason == .approvalDenied else {
            throw Failure("Denied replacement ran or failed to pause")
        }
        print("PASS targeted write approval and denial")
        model.newSession()
        guard model.submit("/plan plan check"), model.selected?.mode == .plan else {
            throw Failure("Cannot start planning")
        }
        try await wait("clarification") { model.pendingQuestion != nil }
        guard let question = model.pendingQuestion, question.options == ["One", "Two"],
              model.selected?.runCheckpoint?.status == .waitingForInput,
              !model.setMode(.agent) else { throw Failure("Unexpected input request or mode change") }
        model.answerQuestion(UUID(), answer: "Stale")
        guard model.pendingQuestion?.id == question.id else { throw Failure("Accepted a stale answer") }
        model.answerQuestion(question.id, answer: "Two")
        try await wait("plan blocked a mixed write batch") { !model.hasActiveRuns }
        guard model.selected?.runCheckpoint?.pauseReason == .planRestriction, model.pendingApproval == nil,
              model.selected?.messages.contains(where: { $0.toolName == "read_file" }) == false,
              !FileManager.default.fileExists(atPath: output.path) else { throw Failure("Plan mode executed a forbidden batch") }
        guard let planID = model.selectedID,
              !(await model.submitFromComposer("/goal reject", attachments: [], sessionID: planID)) else {
            throw Failure("Accepted a goal in Plan mode")
        }
        model.newSession()
        guard model.submit("/plan skip question") else { throw Failure("Cannot ask to skip") }
        try await wait("skip request") { model.pendingQuestion != nil }
        guard let skipped = model.pendingQuestion else { throw Failure("Missing question") }
        model.answerQuestion(skipped.id, answer: nil)
        try await wait("skip pauses") { !model.hasActiveRuns }
        guard model.selected?.runCheckpoint?.pauseReason == .questionSkipped else { throw Failure("Skip replayed") }
        model.newSession()
        guard model.submit("/agent stop question") else { throw Failure("Cannot ask to stop") }
        try await wait("stop request") { model.pendingQuestion != nil }
        model.stop()
        guard model.pendingQuestion == nil, model.selected?.runCheckpoint?.status == .cancelled else {
            throw Failure("Stopping left a question pending")
        }
        let before = model.selected?.messages.count
        guard model.submit("/resume plan"), model.showQuickSwitcher, model.resumeQuery == "plan",
              model.selected?.messages.count == before else { throw Failure("Resume polluted the transcript") }
        model.showQuickSwitcher = false
        model.resumeQuery = nil
        model.choose(local)
        await model.refreshCapabilities()
        model.newSession()
        print("PASS native schema scope, read-only planning, question answer/skip/stop, resume search")
        model.settings.enableFileEdits = false
        guard model.submit("/review --staged"), !model.hasActiveRuns,
              model.error?.contains("File reads and edits") == true else {
            throw Failure("Review ignored the file access control")
        }
        model.settings.enableFileEdits = true
        try await checkSkillsAndUndo(model: model, home: home, personal: personal)
        model.newSession()
        guard !model.submit("/steer idle"), model.setMode(.agent),
              let steeringID = model.selectedID, await model.submitWithHooks("steering", sessionID: steeringID)
        else { throw Failure("Steering accepted without a run or fixture failed to start") }
        try await wait("active response") { FileManager.default.fileExists(atPath: home.appendingPathComponent("steering").path) }
        guard let generation = model.selected?.runCheckpoint?.id, model.submit("/queue later"),
              !model.submit("/steer invalid", attachments: ["unavailable.txt"]),
              await model.submitFromComposer("/steer replace", attachments: [], sessionID: steeringID),
              !model.submit("/steer duplicate"), model.selected?.queue.map(\.text) == ["replace", "later"],
              model.selected?.queue.first?.steeringRunID == generation,
              let later = model.selected?.queue.last else { throw Failure("Invalid steering queue") }
        model.removeQueued(later.id)
        try Data().write(to: home.appendingPathComponent("redirected"))
        try await wait("steering") { !model.isStreaming || model.pendingApproval != nil }
        guard model.pendingApproval == nil, model.selected?.runCheckpoint?.id == generation,
              model.selected?.runCheckpoint?.status == .completed, model.selected?.runCheckpoint?.completedSteps == 0,
              model.selected?.queue.isEmpty == true, model.selected?.messages.last?.text == "corrected",
              !FileManager.default.fileExists(atPath: home.appendingPathComponent("stale.txt").path)
        else { throw Failure("Steering did not suppress stale tools and redirect the same run") }
        print("PASS mid-run correction, queue priority and stale tool suppression")
        model.newSession()
        guard let emptyID = model.selectedID, await model.submitWithHooks("empty reply", sessionID: emptyID)
        else { throw Failure("Cannot submit empty response fixture") }
        try await wait("empty reply retry") { !model.isStreaming }
        guard model.selected?.messages.last?.text == "recovered", model.selected?.runCheckpoint?.status == .completed else {
            throw Failure("Empty local reply did not recover")
        }
        model.newSession()
        guard let actionID = model.selectedID, await model.submitWithHooks("empty after action", sessionID: actionID)
        else { throw Failure("Cannot submit post-action fixture") }
        try await wait("empty reply after action") { !model.isStreaming }
        guard model.selected?.runCheckpoint?.status == .failed,
              model.selected?.runCheckpoint?.completedSteps == 1 else {
            throw Failure("A tool run was replayed or accepted after an empty reply")
        }
        model.newSession()
        print("PASS empty local completion retries once before actions and stops after actions")
        model.setChatOnly(true)
        guard model.localAgentNotice == nil else { throw Failure("Warning shown in chat mode") }
        model.setChatOnly(false)
        for task in ["Read absent.txt", "Read source.swift"] {
            guard let target = model.selectedID, await model.submitWithHooks(task, sessionID: target)
            else { throw Failure("Cannot submit local refusal test") }
            try await wait("local refusal") { !model.isStreaming }
            guard let session = model.selected,
                  session.messages.filter({ $0.toolName == "tool_batch" }).count == 1
            else { throw Failure("Expected exactly one local tool reminder") }
            if task == "Read absent.txt" {
                guard session.runCheckpoint?.pauseReason == .missingFileAction,
                      session.runCheckpoint?.status == .paused,
                      session.runCheckpoint?.completedSteps == 0
                else { throw Failure("Repeated refusal did not pause safely") }
            } else {
                guard session.runCheckpoint?.status == .completed,
                      session.messages.last?.text == "verified read"
                else { throw Failure("File read did not recover") }
            }
            model.newSession()
        }
        print("PASS local model notice, bounded file retry, refusal pause and successful recovery")
        let previousLimit = model.settings.maxToolSteps
        model.settings.maxToolSteps = 1
        for task in ["last read", "extra call"] {
            guard let target = model.selectedID, await model.submitWithHooks(task, sessionID: target)
            else { throw Failure("Cannot submit tool limit case") }
            try await wait("tool-free final answer") { !model.isStreaming }
            guard let session = model.selected, session.messages.filter({ $0.toolName == "read_file" }).count == 1,
                  session.runCheckpoint?.completedSteps == 1 else { throw Failure("Tool budget exceeded") }
            if task == "last read" {
                guard session.runCheckpoint?.status == .completed, session.messages.last?.text == "read complete"
                else { throw Failure("Missing summary after last read") }
            } else if session.runCheckpoint?.pauseReason != .toolStepLimit {
                throw Failure("Additional call did not pause")
            }
            model.newSession()
        }
        model.settings.maxToolSteps = previousLimit
        print("PASS final inspection gets one answer without another tool call")
        guard let id = model.selectedID, model.projectURL.standardizedFileURL.path == home.standardizedFileURL.path,
              await model.submitWithHooks("first", attachments: [source.path], sessionID: id)
        else { throw Failure("Could not submit fixture") }
        try await wait("approval") { model.pendingApproval?.toolName == "write_file" }
        guard model.pendingApproval?.proposedWrite?.path == "result.txt",
              model.pendingApproval?.proposedWrite?.content == "42",
              !FileManager.default.fileExists(atPath: output.path), model.enqueue("next") else {
            throw Failure("Write ran without approval or enqueue failed")
        }
        try "changed".write(to: source, atomically: true, encoding: .utf8)
        model.resolveApproval(.allowOnce)
        try await wait("queue completion") {
            !model.isStreaming && model.selected?.messages.last?.text == "queue complete"
        }
        guard try String(contentsOf: output, encoding: .utf8) == "42",
              let session = try store.load()?.sessions.first(where: { $0.id == id }),
              session.queue.isEmpty, session.runCheckpoint?.status == .completed,
              session.messages.contains(where: { $0.role == .tool && $0.text.contains("Retry only write_file") }),
              session.messages.filter({ $0.toolStatus == .succeeded }).count == 2
        else { throw Failure("Missing tool evidence, output, or queue persistence") }
        guard await model.submitWithHooks("switch", sessionID: id) else { throw Failure("Second submission failed") }
        try await wait("second approval") { model.pendingApproval != nil }
        model.settings.localURL = endpoint + "/different"
        model.resolveApproval(.allowOnce)
        try await wait("destination pause") { !model.isStreaming }
        guard model.selected?.runCheckpoint?.pauseReason == .destinationChanged,
              try String(contentsOf: output, encoding: .utf8) == "42" else {
            throw Failure("Destination change did not prevent write")
        }
        model.settings.localURL = endpoint
        guard model.submit("/subagent waiting"), model.isStreaming, model.activeRunSessionID == id else {
            throw Failure("Delegated run did not claim its session")
        }
        try await wait("delegated request") {
            FileManager.default.fileExists(atPath: home.appendingPathComponent("waiting").path)
        }
        model.stop()
        guard !model.isStreaming, model.activeRunSessionID == nil, model.submit("/fanout alpha | beta") else {
            throw Failure("Stop did not release delegation")
        }
        try await wait("fan-out") { !model.isStreaming }
        let report = model.selected?.messages.last?.text ?? ""
        guard report.contains("alpha finished"), report.contains("beta finished"),
              !model.sessions.flatMap(\.messages).contains(where: { $0.text.contains("stale report") }) else {
            throw Failure("Missing fan-out results or stale delegated reply")
        }
        model.submit("/subagent @audit distinct")
        try await wait("specialist reply") { !model.isStreaming }
        guard model.selected?.messages.last?.text.contains("specialist verified") == true else {
            throw Failure("Specialist routing did not reach the requested model")
        }
        print("PASS personal specialist model and instruction routing")

        func project(_ name: String) throws -> Project {
            let root = home.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try "fixture-guide-\(name)".write(to: root.appendingPathComponent("AGENTS.md"), atomically: true, encoding: .utf8)
            return model.projects.open(path: root.path)
        }
        let left = try project("left")
        let right = try project("right")
        model.newChat(in: left)
        guard let a = model.selectedID, await model.submitWithHooks("left", sessionID: a) else {
            throw Failure("Cannot launch first project")
        }
        try await wait("first project approval") { model.pendingApproval?.sessionID == a }
        model.newChat(in: left)
        guard let sibling = model.selectedID, model.conflictingSession(for: sibling) == a,
              case .failure = model.startRun(sessionID: sibling, text: "conflict") else {
            throw Failure("Concurrent writes allowed in the same workspace")
        }
        model.choose(ModelChoice(provider: .local, id: "fixture-specialist"))
        model.newChat(in: right)
        guard let b = model.selectedID, await model.submitWithHooks("right", sessionID: b) else {
            throw Failure("Cannot launch independent project")
        }
        try await wait("overlapping runs") {
            model.isRunning(a) && model.isRunning(b) && model.selected?.runCheckpoint?.status == .waitingForApproval
        }
        guard model.pendingApproval?.sessionID == a else { throw Failure("Approval was displaced") }
        model.resolveApproval(.allowForTask)
        try await wait("second project approval") { model.pendingApproval?.sessionID == b }
        model.stop()
        try await wait("independent first project completion") { !model.hasActiveRuns }
        let leftRoot = URL(fileURLWithPath: left.path)
        let paths = ["one.txt", "two.txt"]
        guard model.sessions.first(where: { $0.id == a })?.runCheckpoint?.status == .completed,
              model.selected?.runCheckpoint?.status == .cancelled, model.pendingApproval == nil,
              !FileManager.default.fileExists(atPath: right.path + "/one.txt"),
              try store.load()?.sessions.first(where: { $0.id == a })?.editHistory.latestPaths == paths
        else { throw Failure("Concurrent approval isolation or durable history failed") }
        model.choose(ModelChoice(provider: .local, id: "fixture"))
        model.selectedID = a
        model.submit("/undo-turn")
        guard paths.allSatisfy({ FileManager.default.fileExists(atPath: leftRoot.appendingPathComponent($0).path) }) else {
            throw Failure("Preview modified files")
        }
        model.submit("/undo-turn confirm")
        guard paths.allSatisfy({ !FileManager.default.fileExists(atPath: leftRoot.appendingPathComponent($0).path) }),
              model.selected?.editHistory.latestPaths.isEmpty == true else { throw Failure("Turn restore failed") }
        print("PASS concurrent workspaces, ordered approvals, independent stop and multi-file undo")
        print("PASS delegation cancellation and fan-out")
        print("PASS AppModel discovery, instructions, attachment replay, approval, write, read, queue, persistence and destination pause")

        let cycles = Int(ProcessInfo.processInfo.environment["TALOS_SMOKE_CYCLES"] ?? "") ?? 3
        for iteration in 0..<max(1, cycles) {
            let pair = [left, right]
            var ids: [UUID] = []
            for project in pair {
                model.newChat(in: project)
                guard let id = model.selectedID, await model.submitWithHooks("stress-\(iteration)", sessionID: id),
                      model.enqueue("queued-\(iteration)") else { throw Failure("Stress submission failed") }
                ids.append(id)
            }
            try await wait("parallel queue drain") {
                ids.allSatisfy { id in
                    guard let session = model.sessions.first(where: { $0.id == id }) else { return false }
                    return !model.isRunning(id) && session.messages.last?.text == "done-queued-\(iteration)"
                }
            }
            for id in ids {
                guard let persisted = try store.load()?.sessions.first(where: { $0.id == id }),
                      persisted.queue.isEmpty, persisted.runCheckpoint?.status == .completed,
                      persisted.messages.filter({ $0.role == .user }).count == 2 else {
                    throw Failure("Lost or duplicated queued work")
                }
            }
        }
        print("PASS \(max(1, cycles) * 4) concurrent and queued turns")
        let recovery = try project("recovery")
        try await checkBranches(model: model, project: project("branches"), other: recovery)
        for task in ["transient fault", "long rate limit", "stream disconnect"] {
            model.newChat(in: recovery)
            guard let faultID = model.selectedID, await model.submitWithHooks(task, sessionID: faultID) else {
                throw Failure("Could not launch \(task)")
            }
            if task == "stream disconnect" {
                guard model.enqueue("keep pending") else { throw Failure("Queue failed during disconnect") }
            }
            try await wait(task) { !model.hasActiveRuns || model.pendingApproval != nil }
            guard model.pendingApproval == nil, let saved = try store.load()?.sessions.first(where: { $0.id == faultID }),
                  saved.runCheckpoint?.status == (task == "transient fault" ? .completed : .failed),
                  saved.runCheckpoint?.completedSteps == 0, saved.messages.count == 2,
                  !saved.messages.contains(where: { $0.isStreaming || $0.role == .tool }) else {
                throw Failure("Unexpected state after \(task)")
            }
            let reply = saved.messages.last?.text ?? ""
            guard task != "transient fault" || reply == "retry verified",
                  task != "long rate limit" || saved.runCheckpoint?.detail?.contains("429") == true,
                  task != "stream disconnect" || (reply.contains("partial evidence") && reply.contains("Request failed.")
                    && saved.queue.map(\.text) == ["keep pending"] && !FileManager.default.fileExists(atPath: recovery.path + "/lost.txt"))
            else { throw Failure("Wrong outcome for \(task)") }
        }
        print("PASS transient HTTP retry, long rate-limit stop and disconnected stream without tool replay")

        model.newChat(in: recovery)
        model.settings.setContextWindowOverride(65_536, for: model.choice)
        guard let goalID = model.selectedID else { throw Failure("Missing goal session") }
        model.commitRename(goalID, title: "goal-relaunch")
        for prompt in ["archive turn", "recent correction"] {
            guard await model.submitWithHooks(prompt, sessionID: goalID) else { throw Failure("Cannot build long history") }
            try await wait("long history") { !model.hasActiveRuns }
        }
        guard let original = model.selected?.messages, original.count == 4, original[1].text.count > 48_000 else {
            throw Failure("Expected multiple compaction pages")
        }
        guard await model.submitFromComposer("/compact retain timeline", attachments: [], sessionID: goalID)
        else { throw Failure("Could not submit focused compaction") }
        try await wait("compaction failure") { !model.hasActiveRuns }
        guard model.error?.contains("400") == true, model.selected?.messages == original,
              try store.load()?.sessions.first(where: { $0.id == goalID })?.messages == original else {
            throw Failure("Partial compaction replaced original history")
        }
        guard model.submit("/compact retain timeline") else { throw Failure("Cannot retry compaction") }
        try await wait("compaction retry") { !model.hasActiveRuns }
        guard let compact = try store.load()?.sessions.first(where: { $0.id == goalID }),
              compact.compactionAnchor == "archive turn", compact.messages.count == 3,
              compact.messages.first?.text.hasSuffix("timeline both pages") == true,
              compact.messages.suffix(2).elementsEqual(original.suffix(2)) else {
            throw Failure("Successful compaction lost the latest user correction")
        }
        print("PASS multi-page compaction failure, intact on-disk history and complete retry")

        guard await model.submitWithHooks("persisted goal", sessionID: goalID, goalMode: true) else {
            throw Failure("Cannot launch goal")
        }
        try await wait("goal approval") { model.pendingApproval?.sessionID == goalID }
        guard model.pendingApproval?.proposedWrite?.path == "goal.txt" else { throw Failure("Unexpected goal edit") }
        model.resolveApproval(.allowForTask)
        try await wait("unverified goal boundary") { FileManager.default.fileExists(atPath: home.path + "/interrupt-goal") }
        guard let boundary = try store.load()?.sessions.first(where: { $0.id == goalID }),
              boundary.runCheckpoint?.status == .running, boundary.runCheckpoint?.goalRounds == 3,
              boundary.runCheckpoint?.requestedVerification == true, boundary.runCheckpoint?.evidence?.pending == [.workspace],
              boundary.approvedTools == ["write_file"],
              try String(contentsOfFile: recovery.path + "/goal.txt", encoding: .utf8) == "saved state" else {
            throw Failure("Unverified write missing from the goal checkpoint")
        }
        model.newChat(in: right)
        guard let pending = model.selectedID, await model.submitWithHooks("right", sessionID: pending, goalMode: true) else {
            throw Failure("Could not reach recovery scenario")
        }
        try await wait("interrupting approval") { model.pendingApproval?.sessionID == pending }
        model.commitRename(pending, title: "interrupt-test")
        guard model.saveSessions() else { throw Failure("Unable to persist interrupted approval") }
        // Leave both the approval and a second project's model request pending.
        // Only the goal between tools may automatically resume on relaunch.
    }

    private static func checkAuditAndTitles() async throws {
        // Build requests only. Never ask for notification permission or
        // post a banner while running the automated checks.
        let notice = NotificationManager.completionRequest(title: "Fixture", body: "Done 🥕")
        let next = NotificationManager.completionRequest(title: "Fixture", body: "Done 🥕")
        guard notice.identifier != next.identifier, notice.trigger == nil,
              notice.content.title == "Fixture", notice.content.body == "Done 🥕",
              notice.content.sound == nil, notice.content.userInfo.isEmpty else {
            throw Failure("Expected distinct immediate notifications without a second sound")
        }
        print("PASS distinct silent completion requests without posting notifications")
        let cancelledTitle = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await OnDeviceChatTitle.generate(prompt: "Fixture", instructions: "Title")
        }.value
        guard cancelledTitle == nil else { throw Failure("Cancelled on-device title reached the transcript") }
        let old = Session(title: "Old", messages: [ChatMessage(role: .user, text: "excluded body",
                                                               attachments: ["excluded attachment"])],
                          archived: true, updatedAt: Date(timeIntervalSince1970: 1))
        let fork = Session(title: "New", approvedTools: ["write_file"], forkedFromSessionID: old.id)
        func usage(_ id: UUID?, _ input: Int, _ output: Int) -> UsageRecord {
            UsageRecord(provider: .local, model: "fixture", promptTokens: input, completionTokens: output,
                        estimated: false, tokenizer: true, sessionID: id)
        }
        let records = [usage(old.id, 7, 3), usage(old.id, 2, 1), usage(old.id, -1, 99), usage(nil, 100, 10),
                       usage(fork.id, Int.max, 0), usage(fork.id, 1, 0)]
        let output = String(repeating: "é", count: 4_000)
        let hook = HookLogEntry(hookName: "fixture", event: .postToolUse, status: "OK", output: output + "excluded tail")
        let document = AuditExport.document(sessions: [old, fork], usage: records, hooks: [hook],
                                            workspace: "/fixture", model: "fixture", approvalPolicy: "onRequest",
                                            sandbox: "workspaceWrite", network: false, managedPolicy: true)
        let data = try AuditExport.data(document)
        guard let decoded = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              decoded["schema"] as? String == "talos.audit.v1",
              let policy = decoded["policy"] as? [String: Any], policy["network"] as? Bool == false,
              policy["managed"] as? Bool == true, let sessions = decoded["sessions"] as? [[String: Any]],
              sessions.count == 2, sessions[0]["id"] as? String == fork.id.uuidString,
              sessions[0]["forkedFromSessionID"] as? String == old.id.uuidString,
              sessions[0]["tokens"] as? Int == Int.max, sessions[1]["tokens"] as? Int == 13,
              sessions[1]["forkedFromSessionID"] is NSNull, sessions[1]["messageCount"] as? Int == 1,
              let rows = decoded["usage"] as? [[String: Any]], rows.count == records.count,
              rows[3]["sessionID"] is NSNull, rows[3]["tokenizer"] as? Bool == true,
              let hooks = decoded["hooks"] as? [[String: Any]], hooks.first?["output"] as? String == output,
              !String(decoding: data, as: UTF8.self).contains("excluded") else {
            throw Failure("Audit export lost metadata, miscounted tokens or included private transcript content")
        }
        print("PASS audit JSON, scoped token totals, saturation, hook bounds and transcript exclusion")

        // Both adapters are pure fixtures. No model is loaded or contacted.
        let local = URL(string: "http://127.0.0.1:11434")
        let prompt = String(repeating: "👩🏽‍💻", count: 1_500)
        var attempts = 0
        func fallback(_ url: URL, _ model: String, _ text: String, _ instructions: String, _ keep: String) async throws -> String? {
            attempts += 1
            guard url == local, model == "fixture", text == prompt, !instructions.contains("excluded"), keep == "1m"
            else { throw Failure("Invalid local title request") }
            return "Local title"
        }
        let first = await ChatTitleGenerator.generate(prompt: prompt + "excluded", localURL: local, localModel: "fixture",
            keepAlive: "1m", onDevice: { text, _ in text == prompt ? "Device title" : nil }, local: fallback)
        guard first == "Device title", attempts == 0 else { throw Failure("On-device title preference failed") }
        let second = await ChatTitleGenerator.generate(prompt: prompt + "excluded", localURL: local, localModel: "fixture",
            keepAlive: "1m", onDevice: { _, _ in nil }, local: fallback)
        guard second == "Local title", attempts == 1 else { throw Failure("Local title fallback failed") }
        for (url, model) in [(URL(string: "https://example.invalid"), "fixture"), (local, "  ")] {
            let refused = await ChatTitleGenerator.generate(prompt: prompt, localURL: url, localModel: model,
                keepAlive: "1m", onDevice: { _, _ in nil }, local: fallback)
            guard refused == nil, attempts == 1 else { throw Failure("Invalid title destination reached inference") }
        }
        print("PASS title routing, bounded Unicode excerpt, loopback-only fallback and missing model")
    }

    @MainActor
    private static func checkBranches(model: AppModel, project: Project, other: Project) async throws {
        func wait(_ label: String, until ready: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(10)
            while !ready() {
                guard ContinuousClock.now < deadline else { throw Failure("Timeout waiting for \(label). \(model.error ?? "")") }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        let attachment = URL(fileURLWithPath: project.path).appendingPathComponent("note.txt")
        try "frozen attachment".write(to: attachment, atomically: true, encoding: .utf8)
        model.newChat(in: project)
        guard let id = model.selectedID,
              await model.submitFromComposer("lineage source", attachments: [attachment.path], sessionID: id)
        else { throw Failure("Cannot launch branch source") }
        try await wait("branch source") { !model.hasActiveRuns }
        guard let first = model.selected, let user = first.messages.first, let reply = first.messages.last,
              reply.text == "original result", model.submit("/todos"),
              let notice = model.selected?.messages.last, notice.model == "Command",
              case .failure = await model.retryMessage(id, notice.id), !model.hasActiveRuns
        else { throw Failure("Missing initial reply or command") }
        try "modified attachment".write(to: attachment, atomically: true, encoding: .utf8)
        guard await model.submitFromComposer("/retry", attachments: [], sessionID: id) else { throw Failure("Retry rejected") }
        try await wait("retry after local command") {
            !model.hasActiveRuns && model.selected?.runCheckpoint?.id != first.runCheckpoint?.id
        }
        guard let retried = model.selected, let answer = retried.messages.last, answer.text == "original result",
              retried.messages.count == 2, retried.messages.first?.revisionOf == user.id,
              answer.parentID == retried.messages.first?.id else { throw Failure("Invalid retry or attachment snapshot") }
        guard answer.retryOf == reply.id else { throw Failure("Retry referenced command output") }
        guard await model.submitFromComposer("prior plan", attachments: [], sessionID: id)
        else { throw Failure("Cannot create earlier plan") }
        try await wait("earlier plan") { !model.hasActiveRuns }
        guard let earlier = model.selected, earlier.plan.map(\.title) == ["retained step"],
              earlier.messages.last(where: { $0.toolName == "update_plan" })?.planSnapshot == earlier.plan
        else { throw Failure("Earlier plan did not produce a restorable snapshot") }
        guard await model.submitFromComposer("/goal branch plan", attachments: [], sessionID: id)
        else { throw Failure("Cannot start branch goal") }
        try await wait("branch edit") { model.pendingApproval?.sessionID == id }
        guard model.pendingApproval?.proposedWrite?.path == "branch.txt" else { throw Failure("Unexpected branch edit") }
        model.resolveApproval(.allowForTask)
        try await wait("completed branch goal") { !model.hasActiveRuns }
        guard model.submit("/rename Branch history"), model.submit("/queue pending note"), let source = model.selected,
              source.title == "Branch history", let final = source.messages.last, final.text == "branch complete",
              source.approvedTools == ["write_file"], source.editHistory.latestPaths == ["branch.txt"],
              source.plan.first?.title == "future step", source.compactionAnchor == "branch plan",
              let goal = source.messages.last(where: { $0.role == .user }) else { throw Failure("Incomplete source state") }

        guard model.submit("/fork"), let fork = model.selected, fork.forkedFromSessionID == id,
              fork.id != id, fork.messages.map(\.text) == source.messages.map(\.text),
              Set(fork.messages.map(\.id)).isDisjoint(with: source.messages.map(\.id)),
              fork.messages[1].parentID == fork.messages[0].id, fork.plan == source.plan,
              fork.compactionAnchor == source.compactionAnchor, fork.queue.isEmpty, fork.approvedTools.isEmpty,
              fork.editHistory.latestPaths.isEmpty, fork.runCheckpoint == nil, model.submit("/archive")
        else { throw Failure("Fork leaked permissions, pending work or message identities") }
        model.newChat(in: other)
        guard model.submit("/resume LINEAGE SOURCE"), model.showQuickSwitcher, let query = model.resumeQuery,
              SessionSearch.results(model.sessions, query: query, resuming: true).map(\.id) == [id],
              model.selected?.messages.isEmpty == true else { throw Failure("Resume search missed source or showed archived fork") }
        model.selectedID = id
        model.showQuickSwitcher = false
        model.resumeQuery = nil
        try await wait("project selection after resume") { model.projectURL.path == project.path }

        guard model.submit("/branch"), let branch = model.selected, branch.forkedFromSessionID == id,
              model.submit("/rewind"), let rewound = model.selected, rewound.messages.count == earlier.messages.count + 1,
              rewound.messages.dropLast().elementsEqual(branch.messages.prefix(earlier.messages.count)),
              rewound.messages.last?.model == "Command", rewound.compactionAnchor == nil,
              try String(contentsOfFile: project.path + "/branch.txt", encoding: .utf8) == "preserved"
        else { throw Failure("Rewind changed prior messages or restored a file") }
        guard rewound.plan == earlier.plan else { throw Failure("Rewind did not restore the previous plan") }
        guard model.submit("/clear"), model.selected?.messages.isEmpty == true,
              model.selected?.forkedFromSessionID == nil else { throw Failure("Clearing a branch retained lineage") }

        let early = try model.forkMessage(id, answer.id).get()
        guard model.selected?.forkedFromMessageID == answer.id, model.selected?.messages.count == 2
        else { throw Failure("Message fork copied later turns") }
        guard model.selected?.compactionAnchor == nil, model.selected?.plan.isEmpty == true else {
            throw Failure("Message fork retained later goal or plan")
        }
        let editable = try model.forkMessage(id, final.id).get()
        guard model.selected?.plan == source.plan, model.selected?.compactionAnchor == source.compactionAnchor,
              let original = model.selected?.messages.last(where: { $0.role == .user }) else { throw Failure("Missing goal") }
        model.editMessage(editable, original.id)
        guard let target = model.editingMessage else { throw Failure("Edit unavailable") }
        let revised = try await model.commitEditMessage(target, text: "revised request").get()
        try await wait("edited branch") { !model.hasActiveRuns }
        guard let revision = model.selected?.messages.first(where: { $0.id == revised }),
              revision.revisionOf == original.id, model.selected?.messages.last?.parentID == revised
        else { throw Failure("Edit did not preserve revision lineage") }
        guard model.selected?.messages.last?.text == "clean revision" else { throw Failure("Edited branch leaked removed plan") }
        var store = SessionPersistence()
        guard let saved = try store.load(), saved.sessions.first(where: { $0.id == id }) == source,
              saved.sessions.first(where: { $0.id == fork.id })?.archived == true,
              saved.sessions.first(where: { $0.id == early })?.forkedFromMessageID == answer.id
        else { throw Failure("Branch operations changed original history or lost saved changes") }
        let unanswered = try model.forkMessage(id, goal.id).get()
        guard !(await model.submitFromComposer("/retry", attachments: [], sessionID: unanswered)),
              model.selected?.messages.last?.role == .user, !model.hasActiveRuns else {
            throw Failure("Retry accepted an older reply on a branch ending in a user turn")
        }
        print("PASS retry lineage and frozen attachments, fork isolation, resume search, rewind and edited branch context")
    }

    @MainActor
    private static func checkSkillsAndUndo(model: AppModel, home: URL, personal: URL) async throws {
        func write(_ path: String, _ body: String) throws {
            let url = home.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try body.write(to: url, atomically: true, encoding: .utf8)
        }
        func wait(_ label: String, until ready: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(15)
            while !ready() {
                guard ContinuousClock.now < deadline else { throw Failure("Timeout waiting for \(label)") }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        try "personal-marker".write(to: personal.appendingPathComponent("AGENTS.md"), atomically: true, encoding: .utf8)
        try write("nested/AGENTS.md", "subtree-marker")
        try write("nested/fixture.txt", "nested-file-marker")
        try write(".claude/commands/inspect.md", """
        ---
        name: Manual Check
        description: private-manual-marker
        disable-model-invocation: true
        ---
        Inspect $ARGUMENTS
        """)
        try write(".agents/skills/helper/SKILL.md", """
        ---
        user-invocable: false
        description: advertised-helper-marker
        ---
        loaded-helper-marker
        """)
        model.reloadSkills()
        guard let skillID = model.selectedID,
              let manual = model.skills.skills.first(where: { $0.name == "Manual Check" }) else {
            throw Failure("Did not discover project commands")
        }
        let command = "/skill \"Manual Check\" task-$HOME"
        model.skills.setEnabled(manual, false)
        for rejected in [command, "/skill missing", "/skill helper"] {
            guard !(await model.submitFromComposer(rejected, attachments: [], sessionID: skillID)),
                  !model.hasActiveRuns, model.selected?.messages.isEmpty == true else {
                throw Failure("Unavailable skill started a run or changed the transcript")
            }
        }
        model.skills.setEnabled(manual, true)
        guard await model.submitFromComposer(command, attachments: [], sessionID: skillID) else {
            throw Failure("Explicit skill invocation rejected")
        }
        try await wait("skill round trip") { !model.hasActiveRuns }
        guard model.selected?.runCheckpoint?.status == .completed,
              model.selected?.messages.last?.text == "skill context verified",
              model.selected?.messages.filter({ $0.toolStatus == .succeeded }).compactMap(\.toolName) == ["read_skill", "read_file"]
        else { throw Failure("Skill controls or layered instructions failed") }
        print("PASS explicit skill invocation, disabled and unknown skills, personal and nested guides")

        model.newSession()
        guard let undoID = model.selectedID else { throw Failure("Missing undo session") }
        try write("history.txt", "original")
        let edited = home.appendingPathComponent("history.txt")
        let created = home.appendingPathComponent("created.txt")
        for (step, path) in ["history.txt", "created.txt", "history.txt"].enumerated() {
            let task = "history step \(step)"
            guard await model.submitWithHooks(task, sessionID: undoID) else { throw Failure("Cannot submit \(task)") }
            try await wait("edit approval") { model.pendingApproval != nil || !model.hasActiveRuns }
            guard let proposed = model.pendingApproval?.proposedWrite,
                  proposed.path == path, proposed.content == task else { throw Failure("Unexpected undo fixture edit") }
            model.resolveApproval(.allowOnce)
            try await wait("approved edit") { !model.hasActiveRuns && !model.submitting }
            guard model.selected?.runCheckpoint?.status == .completed,
                  try String(contentsOf: home.appendingPathComponent(path), encoding: .utf8) == task else {
                throw Failure("Approved edit missing")
            }
        }
        // A mismatched confirmation must only show a fresh preview.
        for preview in ["/undo-turn 3", "/undo-turn 2 confirm", "/undo-turn 3"] {
            guard model.submit(preview), let text = model.selected?.messages.last?.text,
                  text.contains("history.txt"), text.contains("created.txt"),
                  try String(contentsOf: edited, encoding: .utf8) == "history step 2",
                  try String(contentsOf: created, encoding: .utf8) == "history step 1" else {
                throw Failure("Undo preview changed files or omitted a path")
            }
        }
        var persistence = SessionPersistence()
        guard model.submit("/undo-turn 3 confirm"),
              try String(contentsOf: edited, encoding: .utf8) == "original",
              !FileManager.default.fileExists(atPath: created.path),
              let saved = try persistence.load()?.sessions.first(where: { $0.id == undoID }),
              saved.editHistory.latestPaths.isEmpty, saved.messages.filter({ $0.role == .user }).count == 3 else {
            throw Failure("Multi-turn undo did not restore files, preserve the transcript and persist history")
        }
        print("PASS three-turn undo preview, mismatched confirmation and durable restore")
    }
}

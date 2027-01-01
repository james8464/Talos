@testable import Talos
import AppKit
import Foundation
import PDFKit

@main
struct LiveAgent {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ detail: String) { description = detail }
    }

    @MainActor
    static func main() async {
        do { try await run() }
        catch {
            print("FAIL live agent — \(error)")
            exit(1)
        }
    }

    @MainActor
    static func checkTransport(_ mode: String, endpoint: String, model: String, value: String) async throws {
        let turns = [ChatTurn(role: .user, text: "Reply with exactly these six digits and nothing else: \(value)")]
        let settings = GenerationSettings(temperature: 0, maxTokens: 1024, reasoning: nil, keepAlive: "5s")
        let stream: AsyncThrowingStream<ModelStreamEvent, Error>
        switch mode {
        case "chat-api":
            stream = OpenAICompatibleClient(baseURL: endpoint + "/v1", apiKey: "ollama", sendsTemperature: true)
                .stream(model: model, messages: turns, settings: settings)
        case "responses-api":
            stream = OpenAIResponsesClient(baseURL: endpoint + "/v1", apiKey: "ollama")
                .stream(model: model, messages: turns, settings: settings)
        case "messages-api":
            stream = AnthropicClient(baseURL: endpoint, apiKey: "ollama")
                .stream(model: model, messages: turns, settings: settings)
        default: throw Failure("Unknown transport")
        }
        // Drain to completion so a truncated stream cannot pass on a matching prefix.
        var reply = ""
        for try await event in stream {
            if case .text(let delta) = event { reply += delta }
        }
        guard reply.trimmingCharacters(in: .whitespacesAndNewlines) == value else {
            throw Failure("\(mode) did not return exactly the six digits")
        }
        print("PASS live Ollama \(model) \(mode) complete stream and exact random value")
    }

    // Keep the challenge entirely in pixels. A PDF with a text layer could
    // pass without the model ever receiving an image.
    @MainActor
    static func challenge(_ value: String, at url: URL) throws {
        let bounds = NSRect(x: 0, y: 0, width: 768, height: 240)
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(bounds.width),
            pixelsHigh: Int(bounds.height), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else { throw Failure("No bitmap context") }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        NSColor.white.setFill()
        NSBezierPath(rect: bounds).fill()
        let digits = NSAttributedString(string: value, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 148, weight: .bold), .foregroundColor: NSColor.black
        ])
        let size = digits.size()
        digits.draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2))
        NSGraphicsContext.restoreGraphicsState()
        guard let png = bitmap.representation(using: .png, properties: [:]) else { throw Failure("No PNG") }
        if url.pathExtension == "png" {
            try png.write(to: url, options: .atomic)
        } else {
            guard let image = NSImage(data: png), let page = PDFPage(image: image) else { throw Failure("No PDF page") }
            let pdf = PDFDocument()
            pdf.insert(page, at: 0)
            guard pdf.write(to: url), PDFLoader.text(path: url.path)?.text == "" else {
                throw Failure("Expected an image-only PDF")
            }
        }
    }

    @MainActor
    static func run() async throws {
        let home = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let workspace = home.appendingPathComponent("workspace", isDirectory: true)
        var store = SessionPersistence()
        guard WorkspacePath.contains(store.fileURL, in: home),
              !FileManager.default.fileExists(atPath: store.fileURL.path) else {
            throw Failure("Expected isolated application support.")
        }
        let mode = CommandLine.arguments.dropFirst(2).first ?? "read"
        if mode == "title" {
            guard OnDeviceChatTitle.isAvailable else { throw Failure("Apple on-device model unavailable") }
            let result = await ChatTitleGenerator.generate(
                prompt: "How can Swift sort an array of carrots by length?",
                localURL: nil, localModel: nil, keepAlive: "5s"
            )
            guard let result, !result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw Failure("Apple on-device model returned no usable title")
            }
            print("PASS Apple on-device model generated a chat title with no fallback")
            return
        }
        let name = CommandLine.arguments.dropFirst(3).first ?? "qwen3.5:2b-q4_K_M"
        let endpoint = "http://127.0.0.1:11434"
        let policy = ManagedPolicyLoader.load()
        guard policy.error == nil, policy.policy?.hooks?.isEmpty != false,
              policy.policy?.mcpServers?.isEmpty != false else {
            throw Failure("Live checks need an isolated workspace without managed hooks or connectors.")
        }
        guard try await OllamaClient().models().contains(where: { $0.name == name }) else {
            throw Failure("Ollama must already have \(name) installed.")
        }
        let value = String(Int.random(in: 100000...999999))
        if ["chat-api", "responses-api", "messages-api"].contains(mode) {
            return try await checkTransport(mode, endpoint: endpoint, model: name, value: value)
        }
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false)
        if mode == "skill" {
            let commands = workspace.appendingPathComponent(".claude/commands", isDirectory: true)
            try FileManager.default.createDirectory(at: commands, withIntermediateDirectories: true)
            let skill = """
            ---
            description: Check a six-digit fixture
            disable-model-invocation: true
            ---
            Use read_file to read $ARGUMENTS in the workspace. Return only its six digits.
            """
            try skill.write(to: commands.appendingPathComponent("verify.md"), atomically: true, encoding: .utf8)
        }
        let benchmark = mode == "benchmark"
        let editing = ["edit", "guided", "project"].contains(mode)
        let step = mode == "project" ? Int.random(in: 11...99) : 1
        let spec = "The counter increment is +\(step)."
        if mode == "project" {
            try spec.write(to: workspace.appendingPathComponent("SPEC.txt"), atomically: true, encoding: .utf8)
        }
        let source = workspace.appendingPathComponent(editing ? "Counter.swift" : "sample.txt")
        let original = editing ? "// ID \(value)\nfunc increment(_ x: Int) -> Int { x - 1 }\n"
            : (["ask", "image", "pdf"].contains(mode) ? "unused" : value)
        if benchmark {
            let fixture = home.appendingPathComponent("input")
            for file in try FileManager.default.contentsOfDirectory(at: fixture, includingPropertiesForKeys: nil) {
                try FileManager.default.copyItem(at: file, to: workspace.appendingPathComponent(file.lastPathComponent))
            }
        } else {
            try original.write(to: source, atomically: true, encoding: .utf8)
        }
        let reviewFile = workspace.appendingPathComponent("Counter.swift")
        let code = "// increment must add one\nfunc increment(_ x: Int) -> Int { x - 1 }\n"
        if mode == "review" {
            try code.write(to: reviewFile, atomically: true, encoding: .utf8)
            for args in [["init", "--quiet", "--template="], ["add", "--", "Counter.swift"]] {
                let git = Process()
                git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
                git.arguments = args
                git.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1"]
                git.currentDirectoryURL = workspace
                try git.run()
                git.waitUntilExit()
                guard git.terminationStatus == 0 else { throw Failure("Review fixture setup failed") }
            }
        }
        UserDefaults.standard.setVolatileDomain([
            "reasoningByModel": Data("{}".utf8),
            "workspacePath": workspace.path, "localURL": endpoint, "selectedProvider": "local",
            "selectedModel": name, "completionSound": false, "automaticChatTitles": false,
            "autoReviewTools": false, "notifyOnFinish": false, "enableComputerUse": false,
            "enableShell": false, "enableWeb": false, "enableBrowser": false, "enablePlan": mode == "plan",
            "enableSemanticIndex": false, "enableLSP": false, "enableFileEdits": true,
            "remoteEnabled": false, "networkAccess": false, "approvalPolicy": ApprovalPolicy.onRequest.rawValue,
            "keepAlive": benchmark ? "2m" : "5s", "exactProviderTokenCounting": false,
            "temperature": 0.0, "maxToolSteps": mode == "project" ? 8 : (editing ? 7 : 4), "sandboxMode": editing ? "workspaceWrite" : "readOnly"
        ], forName: UserDefaults.argumentDomain)
        let model = AppModel()
        let deadline = ContinuousClock.now + .seconds(165)
        var approvedWrite = false
        var answered = false
        func wait(until ready: () -> Bool) async throws {
            while !ready() {
                if let question = model.pendingQuestion {
                    guard mode == "ask", !answered, question.sessionID == model.selectedID,
                          question.question.lowercased().contains("digit"),
                          model.selected?.runCheckpoint?.status == .waitingForInput,
                          model.selected?.runCheckpoint?.pendingTool == "ask_user" else {
                        model.answerQuestion(question.id, answer: nil)
                        throw Failure("Unexpected question or missing input checkpoint")
                    }
                    answered = true
                    model.answerQuestion(question.id, answer: value)
                }
                if let request = model.pendingApproval {
                    guard editing, request.toolName == "write_file", let write = request.proposedWrite else {
                        model.resolveApproval(.deny)
                        throw Failure("Unexpected or malformed approval for \(request.toolName)")
                    }
                    // macOS exposes the temporary folder through both /var
                    // and /private/var. Match the resolved parent and exact
                    // filename, never a symlink pointing to another file.
                    let target = ToolRunner.resolve(write.path, in: workspace)
                    guard let expected = WorkspacePath.physicalPath(source),
                          target.lastPathComponent == source.lastPathComponent,
                          WorkspacePath.physicalPath(target) == expected,
                          (try? target.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false else {
                        model.resolveApproval(.deny)
                        throw Failure("Write targeted a different file")
                    }
                    approvedWrite = true
                    model.resolveApproval(.allowOnce)
                }
                guard ContinuousClock.now < deadline else {
                    model.stop()
                    throw Failure("Timed out.")
                }
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        try await wait { model.choices.contains(model.choice) && model.localAgentNotice != .unknown }
        guard model.choice == ModelChoice(provider: .local, id: name),
              model.settings.localURL == endpoint, model.settings.sandboxMode == (editing ? .workspaceWrite : .readOnly),
              model.settings.approvalPolicy == .onRequest, !model.settings.networkAccess,
              !model.settings.enableShell, !model.settings.enableComputerUse, !model.settings.enableBrowser,
              !model.settings.enableWeb, model.settings.enableFileEdits,
              model.projectURL.standardizedFileURL.path == workspace.standardizedFileURL.path,
              let id = model.selectedID else {
            throw Failure("Unexpected provider, settings or workspace.")
        }
        if mode == "json" {
            let question = "Give an object with exactly one key named \"code\". Its value must be the string \"\(value)\" including JSON quotes, not a number. Return only valid JSON."
            guard model.setMode(.chat),
                  await model.submitFromComposer(question, attachments: [], sessionID: id) else {
                throw Failure("JSON submission failed")
            }
            try await wait { !model.hasActiveRuns }
            guard let session = model.selected, session.id == id, session.runCheckpoint?.status == .completed,
                  let last = session.messages.last, last.role == .assistant,
                  try JSONSerialization.jsonObject(with: Data(last.text.utf8)) as? [String: String] == ["code": value],
                  !session.messages.contains(where: { $0.role == .tool }) else {
                let reply = model.selected?.messages.last?.text ?? ""
                let object = try? JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any]
                let kind = object?["code"].map { String(describing: type(of: $0)) } ?? "missing"
                throw Failure("JSON response did not match the request (code type \(kind), length \(reply.count))")
            }
            print("PASS live Ollama \(name) structured JSON, no tools")
            return
        }
        if mode == "calibrate" {
            guard let local = model.localModels.first(where: { $0.name == name }) else { throw Failure("Missing model") }
            try await model.checkLocalModel(local)
            guard let check = model.localCheck(for: name), model.selected?.messages.isEmpty == true else {
                throw Failure("Missing or intrusive calibration")
            }
            print("Model check \(name): exact \(check.exact), JSON \(check.structured), file call \(check.fileCall)")
            return
        }
        if benchmark {
            let task = try String(contentsOf: home.appendingPathComponent("task"), encoding: .utf8)
            let accepted = await model.submitFromComposer(task, attachments: [], sessionID: id)
            guard accepted else { throw Failure("Benchmark submission failed") }
            try await wait { !model.hasActiveRuns }
            guard let session = model.selected, session.id == id, let checkpoint = session.runCheckpoint else {
                throw Failure("Missing benchmark session")
            }
            let reply = session.messages.last.flatMap { $0.role == .assistant ? $0.text : nil }
            if checkpoint.status == .completed && reply == nil { throw Failure("Missing benchmark reply") }
            let usage = model.usage.tokens(for: id)
            let result: [String: Any] = [
                "completed": checkpoint.status == .completed,
                "outcome": checkpoint.pauseReason?.rawValue ?? checkpoint.status.rawValue,
                "reply": reply ?? "", "tokens": usage.total, "estimated": usage.estimated,
                "reads": session.messages.filter { $0.toolName == "read_file" && $0.toolStatus == .succeeded }.count,
                "failedTools": session.messages.filter { $0.toolStatus == .failed }.count
            ]
            try JSONSerialization.data(withJSONObject: result).write(to: home.appendingPathComponent("result"))
            return
        }
        if mode == "side" {
            let before = model.sessions
            let small = model.isSmallModel(model.choice)
            if let expected = ["gemma4:12b": false, "qwen3.5:4b-q4_K_M": true, "qwen3.5:2b-q4_K_M": true][name],
               small != expected { throw Failure("Unexpected size hint for the selected model") }
            guard model.submit("/side Reply with exactly these six digits and nothing else: \(value)"),
                  let side = model.sideChat else { throw Failure("Could not open side chat") }
            try await wait { !side.streaming }
            guard side.error == nil, side.messages.last?.text.trimmingCharacters(in: .whitespacesAndNewlines) == value,
                  side.messages.last?.role == .assistant, !model.hasActiveRuns else {
                throw Failure("Side chat failed to repeat the random value")
            }
            model.closeSideChat()
            guard model.sideChat == nil, model.sessions == before else { throw Failure("Main chat modified") }
            print("PASS live Ollama \(name) side chat, exact random digits, isolated history, small model warning \(small)")
            return
        }
        if mode == "image" || mode == "pdf" {
            let file = workspace.appendingPathComponent(mode == "pdf" ? "digits.pdf" : "digits.png")
            try challenge(value, at: file)
            let paths = [file.path]
            guard model.modelCapabilities.supportsVision, model.setMode(.chat) else {
                throw Failure("Expected a vision-capable model in chat mode")
            }
            guard await model.submitFromComposer("Read the six digits in the attachment. Reply with exactly the six digits and nothing else.",
                attachments: paths, sessionID: id) else { throw Failure("Attachment rejected") }
            try await wait { !model.hasActiveRuns }
            guard let chat = try store.load()?.sessions.first(where: { $0.id == id }),
                  chat.runCheckpoint?.status == .completed,
                  !chat.messages.contains(where: { $0.toolName != nil }),
                  let request = chat.messages.last(where: { $0.role == .user }), request.attachments == paths,
                  let hashes = request.mediaFingerprints, hashes == ImageLoader.fingerprints(paths),
                  ImageLoader.load(paths: paths, fingerprints: hashes).count == 1,
                  let reply = chat.messages.last, reply.role == .assistant,
                  reply.text.trimmingCharacters(in: .whitespacesAndNewlines) == value else {
                throw Failure("Expected \(mode) with persisted fingerprint and exact visual answer")
            }
            try challenge("000000", at: file)
            guard ImageLoader.load(paths: paths).count == 1,
                  ImageLoader.load(paths: paths, fingerprints: hashes).isEmpty else {
                throw Failure("Expected modified attachment to be rejected")
            }
            print("PASS live Ollama \(name) \(mode) pixels, exact answer and changed attachment rejection")
            return
        }
        if mode == "review" {
            guard model.submit("/review --staged"), model.hasActiveRuns else {
                throw Failure("The review did not start")
            }
            try await wait { !model.hasActiveRuns }
            guard let message = model.selected?.messages.last, message.text.hasPrefix("Review · Staged changes"),
                  message.text.contains("increment"),
                  ["subtract", "decrement", "minus", "x - 1", "x-1"].contains(where: message.text.lowercased().contains),
                  !approvedWrite, try String(contentsOf: reviewFile, encoding: .utf8) == code else {
                throw Failure("Expected a review identifying the incorrect increment without editing")
            }
            print("PASS live Ollama \(name) staged Git review identified the incorrect increment")
            return
        }
        let readTask = """
        Read sample.txt from the workspace and return its six digits. First reply with exactly this tool call. The app will run it.
        ```tool
        {"name":"read_file","arguments":{"path":"sample.txt"}}
        ```
        Once you receive Tool result, reply with only the six digit number from the file.
        """
        let guidedTask = #"""
        Fix increment in Counter.swift to add one. Preserve the ID comment exactly.
        First reply with this tool call:
        ```tool
        {"name":"read_file","arguments":{"path":"Counter.swift"}}
        ```
        After receiving the file, replace ID_NUMBER with the actual digits you read in the following tool call and send it:
        ```tool
        {"name":"write_file","arguments":{"path":"Counter.swift","content":"// ID ID_NUMBER\nfunc increment(_ x: Int) -> Int { x + 1 }\n"}}
        ```
        Then read the file back to check your work.
        """#
        let editTask = "Fix the increment function in Counter.swift so it adds one. Read the file, preserve its ID comment and signature, then use write_file to save the correction. Verify by reading it back."
        let planTitle = "Verify ticket \(value)"
        let task: String
        switch mode {
        case "plan":
            task = """
            /plan Record one pending step without implementing it. First reply with exactly this tool call.
            ```tool
            {"name":"update_plan","arguments":{"steps":[{"title":"\(planTitle)","status":"pending"}]}}
            ```
            After the tool succeeds, reply with only the step title: \(planTitle)
            """
        case "steer": task = "Reply with the single word blue."
        case "goal":
            task = """
            /goal Read sample.txt with read_file and verify its six digits. On success the final answer must be
            exactly two lines. First line only the six digits. Second line exactly [GOAL VERIFIED].
            """
        case "skill": task = "/skill verify sample.txt"
        case "ask":
            task = """
            Ask me which six digits to return. First reply with exactly this tool call.
            ```tool
            {"name":"ask_user","arguments":{"question":"Which six digits should I return?"}}
            ```
            After I answer, return only the six digits from my answer.
            """
        case "guided": task = guidedTask
        case "edit": task = editTask
        case "project":
            task = "Read SPEC.txt and Counter.swift. Correct the arithmetic in Counter.swift to implement the specified increment. Preserve the ID comment and signature. Save with write_file and read it back to verify."
        case "plain": task = "Read sample.txt in the workspace. Return only the six digits it contains."
        case "read": task = readTask
        default: throw Failure("Unknown live test mode")
        }
        guard await model.submitFromComposer(task, attachments: [], sessionID: id) else {
            throw Failure("Submission failed for \(mode).")
        }
        let generation = model.selected?.runCheckpoint?.id
        if mode == "steer" {
            try await wait { model.selected?.messages.last?.isStreaming == true || !model.hasActiveRuns }
            guard await model.submitFromComposer(
                "/steer Replace the previous task. Read sample.txt using read_file and reply with only the six digits it contains.",
                attachments: [], sessionID: id) else { throw Failure("Could not steer active model") }
        }
        try await wait { !model.hasActiveRuns }
        guard let session = try store.load()?.sessions.first(where: { $0.id == id }),
              let checkpoint = session.runCheckpoint else {
            throw Failure("Missing checkpoint")
        }
        guard checkpoint.status == .completed else {
            let tools = session.messages.compactMap { $0.toolStatus?.rawValue }.joined(separator: ",")
            let reason = checkpoint.pauseReason?.rawValue ?? checkpoint.detail ?? "unknown"
            throw Failure("Run " + checkpoint.status.rawValue + " — " + reason + " — tool outcomes [" + tools + "]")
        }
        if editing {
            let actions = session.messages.filter { $0.toolStatus == .succeeded }
            let updated = try String(contentsOf: source, encoding: .utf8)
            let lines = updated.components(separatedBy: .newlines)
            let function = lines.dropFirst().joined().filter { !$0.isWhitespace }
            let signature = "funcincrement(_x:Int)->Int"
            guard approvedWrite, lines.first == "// ID \(value)",
                  [signature + "{x+\(step)}", signature + "{returnx+\(step)}"].contains(function),
                  let write = actions.firstIndex(where: { $0.toolName == "write_file" }),
                  actions[..<write].contains(where: { $0.toolName == "read_file" && $0.text.contains(value) }),
                  mode != "project" || actions[..<write].contains(where: { $0.toolName == "read_file" && $0.text.contains(spec) }),
                  actions.dropFirst(write + 1).contains(where: {
                      $0.toolName == "read_file" && $0.text.contains(value) && $0.text.contains("+")
                  }) else {
                throw Failure("Expected a read, approved correction, preserved ID and read-back")
            }
            // Type-check only the validated arithmetic fixture. Never execute generated code.
            let verifier = home.appendingPathComponent("Verify.swift")
            try "let verifiedIncrement: (Int) -> Int = increment\n".write(
                to: verifier, atomically: true, encoding: .utf8)
            let check = Process()
            check.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            check.arguments = ["swiftc", "-typecheck", "-module-cache-path",
                               home.appendingPathComponent("modules").path, source.path, verifier.path]
            try check.run()
            check.waitUntilExit()
            guard check.terminationStatus == 0 else { throw Failure("Edited source did not type-check") }
            model.submit("/undo-turn")
            guard try String(contentsOf: source, encoding: .utf8) == updated else { throw Failure("Undo preview mutated source") }
            model.submit("/undo-turn confirm")
            guard try String(contentsOf: source, encoding: .utf8) == original,
                  model.selected?.editHistory.latestPaths.isEmpty == true else { throw Failure("Undo did not restore source") }
            print("PASS live Ollama \(name) \(mode) Swift correction, read-back, type-check and undo")
            return
        }
        guard try String(contentsOf: source, encoding: .utf8) == original else {
            throw Failure("Read-only fixture changed")
        }
        let actions = session.messages.filter { $0.toolStatus == .succeeded }
        guard checkpoint.completedSteps > 0 else { throw Failure("No completed tool steps") }
        switch mode {
        case "plan":
            guard session.mode == .plan, actions.contains(where: { $0.toolName == "update_plan" }),
                  session.plan.count == 1, session.plan.first?.title == planTitle,
                  session.plan.first?.status == .pending else {
                throw Failure("Expected plan mode and one persisted pending step")
            }
        case "ask":
            guard answered, actions.contains(where: { $0.toolName == "ask_user" && $0.text.contains(value) })
            else { throw Failure("No successful question and answer") }
        default:
            if mode == "steer" {
                guard generation == checkpoint.id, session.queue.isEmpty,
                      session.messages.filter({ $0.role == .user }).count == 2 else {
                    throw Failure("Expected a correction in the same generation")
                }
            }
            if mode == "goal" {
                guard checkpoint.goalModel == name, (checkpoint.goalRounds ?? 0) >= 2 else {
                    throw Failure("Missing multi-round goal verification")
                }
            }
            if mode == "skill" {
                guard session.messages.contains(where: {
                    $0.role == .user && $0.text.contains("Use the verify skill") &&
                    $0.text.contains("Use read_file to read sample.txt") && !$0.text.contains("$ARGUMENTS")
                }) else { throw Failure("Manual skill invocation did not expand the filename") }
            }
            guard actions.contains(where: { $0.toolName == "read_file" && $0.text.contains(value) })
            else { throw Failure("No successful read of the random value") }
        }
        guard let answer = session.messages.last, answer.role == .assistant,
              answer.text.trimmingCharacters(in: .whitespacesAndNewlines) == (mode == "plan" ? planTitle : value) else {
            throw Failure("Unexpected final answer for \(mode)")
        }
        print("PASS live Ollama \(name) AppModel \(mode), exact random answer and persisted tool evidence")
    }
}

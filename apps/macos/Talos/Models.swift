import Foundation
import CryptoKit
import TalosToolParser

enum Role: String, Codable {
    case system
    case user
    case assistant
    case tool

    var chatRole: String {
        self == .tool ? "user" : rawValue
    }
}

enum ToolStatus: String, Codable {
    case succeeded
    case failed
    case denied
}

enum ApprovalDecision {
    case deny
    case allowOnce
    case allowForTask
}

enum PlanStatus: String, Codable, CaseIterable {
    case pending
    case inProgress
    case completed

    var title: String {
        switch self {
        case .pending: return "Pending"
        case .inProgress: return "In progress"
        case .completed: return "Completed"
        }
    }

    var symbol: String {
        switch self {
        case .pending: return "circle"
        case .inProgress: return "circle.dotted"
        case .completed: return "checkmark.circle.fill"
        }
    }
}

struct PlanStep: Identifiable, Codable, Equatable {
    var id = UUID()
    var title: String
    var status: PlanStatus = .pending

    private enum CodingKeys: String, CodingKey {
        case id, title, status
    }

    /// Reject the whole replacement on a malformed step. A partial plan
    /// silently deletes previously accepted tasks.
    static func replacement(_ raw: Any?) -> [PlanStep]? {
        guard let items = raw as? [[String: String]], !items.isEmpty else { return nil }
        var result: [PlanStep] = []
        for item in items {
            guard item.keys.allSatisfy({ $0 == "title" || $0 == "status" }),
                  let title = item["title"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !title.isEmpty else { return nil }
            let status: PlanStatus
            switch item["status"]?.lowercased() ?? "pending" {
            case "pending": status = .pending
            case "in_progress", "in-progress", "active": status = .inProgress
            case "completed", "done": status = .completed
            default: return nil
            }
            result.append(PlanStep(title: title, status: status))
        }
        return result
    }

    init(id: UUID = UUID(), title: String, status: PlanStatus = .pending) {
        self.id = id
        self.title = title
        self.status = status
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
        status = try container.decodeIfPresent(PlanStatus.self, forKey: .status) ?? .pending
    }
}

/// Ephemeral call metadata for a provider follow-up. Never store a second
/// copy of proposed file contents in the session or replay it across runs.
struct NativeFileReceipt: Equatable, Sendable {
    let id: String
    let name: String
    let argumentsJSON: String
    let failed: Bool
    let cost: Int

    var arguments: [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(argumentsJSON.utf8)) as? [String: Any]) ?? [:]
    }

    init?(id: UUID, call: ToolCall, failed: Bool) {
        guard ["read_file", "list_files", "search_files", "write_file", "apply_patch", "ask_user", "update_plan"].contains(call.name),
              let data = try? JSONSerialization.data(withJSONObject: call.arguments.mapValues(\.anyValue),
                                                      options: [.sortedKeys, .withoutEscapingSlashes]),
              data.count <= 64 * 1024 else { return nil }
        self.id = "call_" + id.uuidString.replacingOccurrences(of: "-", with: "")
        name = call.name
        argumentsJSON = String(decoding: data, as: UTF8.self)
        self.failed = failed
        cost = 32 + (data.count + 2) / 3
        guard NativeFileTools.readWrite.interactive(enablePlan: true).accepts(name, arguments: arguments) else { return nil }
    }
}

struct ChatMessage: Identifiable, Codable, Equatable {
    var id = UUID()
    let role: Role
    var text: String
    var isStreaming = false
    var model: String? = nil
    var toolName: String? = nil
    var toolActivity: String? = nil
    var toolStatus: ToolStatus? = nil
    var attachmentPath: String? = nil
    var attachments: [String] = []
    var attachmentText: String?
    var mediaFingerprints: [String: Data]?
    var createdAt = Date()
    var parentID: UUID? = nil
    var revisionOf: UUID? = nil
    var retryOf: UUID? = nil
    // Only the validated replacement belongs to the tool result. Never save
    // raw call arguments or a partial plan that would silently lose steps.
    private(set) var planSnapshot: [PlanStep]?
    var isSuccessfulPlanUpdate: Bool {
        role == .tool && toolName == "update_plan" && toolStatus == .succeeded
    }

    private static func boundedPlan(_ steps: [PlanStep]?) -> [PlanStep]? {
        guard let steps, (1...64).contains(steps.count) else { return nil }
        var remaining = 8_192
        for step in steps {
            let bytes = step.title.utf8.count
            guard bytes <= remaining, !step.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            remaining -= bytes
        }
        return steps
    }

    // Only populated on the outgoing copy, excluded from CodingKeys.
    var fileReceipt: NativeFileReceipt?

    private enum CodingKeys: String, CodingKey {
        case id, role, text, isStreaming, model, toolName, toolActivity, toolStatus
        case attachmentPath, attachments, attachmentText, mediaFingerprints, createdAt
        case parentID, revisionOf, retryOf, planSnapshot
    }

    init(id: UUID = UUID(), role: Role, text: String, isStreaming: Bool = false,
         model: String? = nil, toolName: String? = nil, toolActivity: String? = nil, toolStatus: ToolStatus? = nil,
         attachmentPath: String? = nil, attachments: [String] = [], mediaFingerprints: [String: Data]? = nil, createdAt: Date = Date(),
         parentID: UUID? = nil, revisionOf: UUID? = nil, retryOf: UUID? = nil, planSnapshot: [PlanStep]? = nil) {
        self.id = id
        self.role = role
        self.text = text
        self.isStreaming = isStreaming
        self.model = model
        self.toolName = toolName
        self.toolActivity = toolActivity
        self.toolStatus = toolStatus
        self.attachmentPath = attachmentPath
        self.mediaFingerprints = mediaFingerprints
        self.attachments = attachments
        self.createdAt = createdAt
        self.parentID = parentID
        self.revisionOf = revisionOf
        self.retryOf = retryOf
        if isSuccessfulPlanUpdate { self.planSnapshot = Self.boundedPlan(planSnapshot) }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        role = try container.decode(Role.self, forKey: .role)
        text = try container.decodeIfPresent(String.self, forKey: .text) ?? ""
        isStreaming = try container.decodeIfPresent(Bool.self, forKey: .isStreaming) ?? false
        model = try container.decodeIfPresent(String.self, forKey: .model)
        // Older /remote responses stored the device control token. Redact only
        // command-generated links, before compaction, export or provider replay.
        if role == .assistant, model == "Command", text.hasPrefix("Phone control:\nhttp://"),
           text.contains("/?token=") || text.contains("/#token=") {
            text = "Phone control link removed. Open Settings → Remote for the current link."
        }
        toolName = try container.decodeIfPresent(String.self, forKey: .toolName)
        toolActivity = try container.decodeIfPresent(String.self, forKey: .toolActivity)
        toolStatus = try container.decodeIfPresent(ToolStatus.self, forKey: .toolStatus)
        attachmentPath = try container.decodeIfPresent(String.self, forKey: .attachmentPath)
        attachmentText = try container.decodeIfPresent(String.self, forKey: .attachmentText)
        mediaFingerprints = try container.decodeIfPresent([String: Data].self, forKey: .mediaFingerprints)
        attachments = try container.decodeIfPresent([String].self, forKey: .attachments) ?? []
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        parentID = try container.decodeIfPresent(UUID.self, forKey: .parentID)
        revisionOf = try container.decodeIfPresent(UUID.self, forKey: .revisionOf)
        retryOf = try container.decodeIfPresent(UUID.self, forKey: .retryOf)
        if isSuccessfulPlanUpdate {
            planSnapshot = Self.boundedPlan(try? container.decodeIfPresent([PlanStep].self, forKey: .planSnapshot))
        }
    }
}

struct QueuedPrompt: Identifiable, Codable, Equatable {
    var id = UUID()
    var text: String
    var attachments: [String] = []
    var attachmentText: String?
    var mediaFingerprints: [String: Data]?
    var createdAt = Date()

    var provider: String?
    var model: String?

    var destination: Data?
    // A correction belongs to exactly one generation. On interruption the user
    // may inspect, edit or explicitly send it as a new request.
    var steeringRunID: UUID?

    func canSendAutomatically(provider: String, model: String, destination: Data?) -> Bool {
        steeringRunID == nil && destination != nil && self.destination == destination
            && self.provider == provider && self.model == model
    }

    private enum CodingKeys: String, CodingKey {
        case id, text, attachments, attachmentText, mediaFingerprints, createdAt, provider, model, destination, steeringRunID
    }

    init(id: UUID = UUID(), text: String, attachments: [String] = [], createdAt: Date = Date(),
         provider: String? = nil, model: String? = nil) {
        self.id = id
        self.text = text
        self.attachments = attachments
        self.createdAt = createdAt
        self.provider = provider
        self.model = model
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        text = try container.decodeIfPresent(String.self, forKey: .text) ?? ""
        attachmentText = try container.decodeIfPresent(String.self, forKey: .attachmentText)
        mediaFingerprints = try container.decodeIfPresent([String: Data].self, forKey: .mediaFingerprints)
        attachments = try container.decodeIfPresent([String].self, forKey: .attachments) ?? []
        destination = try container.decodeIfPresent(Data.self, forKey: .destination)
        steeringRunID = try container.decodeIfPresent(UUID.self, forKey: .steeringRunID)
        provider = try container.decodeIfPresent(String.self, forKey: .provider)
        model = try container.decodeIfPresent(String.self, forKey: .model)
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
    }
}

enum SessionTitleSource: String, Codable {
    case placeholder, prompt, generated, custom
}

struct PatchCheckpoint: Codable, Equatable, Sendable {
    let patch: String
    let workspace: String
}

/// A bounded snapshot for the most recent native write in a conversation.
struct FileWriteCheckpoint: Codable, Equatable, Sendable {
    static let byteLimit = 256 * 1024

    let path: String
    let before: Data?
    let writtenDigest: Data
    let workspace: String

    static func capture(file: URL, root: URL, written: Data) -> Self? {
        guard written.count <= byteLimit, let relative = safeRelativePath(file, root: root) else { return nil }
        do {
            let before = try contents(file)
            guard before != written else { return nil }
            return Self(path: relative, before: before, writtenDigest: Data(SHA256.hash(data: written)), workspace: WorkspacePath.canonical(root).path)
        } catch {
            return nil
        }
    }

    func restore(in root: URL) throws {
        let file = root.appendingPathComponent(path).standardizedFileURL
        guard WorkspacePath.canonical(root).path == workspace,
              Self.safeRelativePath(file, root: root) == path,
              let current = try Self.contents(file),
              Data(SHA256.hash(data: current)) == writtenDigest else {
            throw ToolError.message("The file changed since Talos wrote it. Review the changes before restoring it.")
        }
        if let before {
            try before.write(to: file, options: .atomic)
        } else {
            try FileManager.default.trashItem(at: file, resultingItemURL: nil)
        }
    }

    private static func safeRelativePath(_ file: URL, root: URL) -> String? {
        let base = WorkspacePath.canonical(root).path
        let path = WorkspacePath.canonical(file).path
        let lexicalRoot = root.standardizedFileURL.path
        let lexicalFile = file.standardizedFileURL.path
        guard lexicalFile.hasPrefix(lexicalRoot + "/") else { return nil }
        let relative = String(lexicalFile.dropFirst(lexicalRoot.count + 1))
        guard path == base + "/" + relative,
              !relative.split(separator: "/").contains(where: { $0.lowercased() == ".git" }) else { return nil }
        return relative
    }

    private static func contents(_ file: URL) throws -> Data? {
        let manager = FileManager.default
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try manager.attributesOfItem(atPath: file.path)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code) {
            return nil
        }
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber, size.intValue <= byteLimit else {
            throw ToolError.message("Only small regular workspace files can be restored.")
        }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: byteLimit + 1) ?? Data()
        guard data.count <= byteLimit else {
            throw ToolError.message("The file is too large to restore.")
        }
        return data
    }
}

/// A single pass over historical turns. Only the current page and rolling
/// summary need to be held alongside the session snapshot.
struct CompactionPages: IteratorProtocol {
    private let messages: [ChatMessage]
    private let retained: Set<Int>
    private let limit: Int
    private var index = 0
    private var pending: Substring = ""

    static func retainedIndices(_ messages: [ChatMessage], goalRequestID: UUID? = nil) -> Set<Int> {
        var indices = Set(messages.indices.suffix(2))
        if let latest = messages.lastIndex(where: { $0.role == .user }) {
            indices.insert(latest)
        }
        if let goalRequestID,
           let original = messages.firstIndex(where: { $0.role == .user && $0.id == goalRequestID }) {
            indices.insert(original)
        }
        return indices
    }

    init(_ messages: [ChatMessage], characterLimit: Int, goalRequestID: UUID? = nil) {
        self.messages = messages
        retained = Self.retainedIndices(messages, goalRequestID: goalRequestID)
        limit = max(1, characterLimit)
    }

    mutating func next() -> String? {
        var page = ""
        var remaining = limit
        while remaining > 0 {
            if pending.isEmpty {
                guard index < messages.count else { break }
                let position = index
                index += 1
                let message = messages[position]
                if retained.contains(position) || message.role == .system { continue }
                if message.role == .assistant && message.text.isEmpty { continue }
                let label = message.role == .tool
                    ? "Tool result (\(message.toolName ?? "tool"), \(message.toolStatus?.rawValue ?? "unknown"))"
                    : message.role.rawValue
                var paths = message.attachments
                if let path = message.attachmentPath, !paths.contains(path) { paths.append(path) }
                let files = paths.isEmpty ? "" : "\nAttachments: " + paths.joined(separator: ", ")
                pending = "\(label):\n\(message.contextText)\(files)\n\n"[...]
            }
            let part = pending.prefix(remaining)
            page.append(contentsOf: part)
            remaining -= part.count
            pending = pending[part.endIndex...]
        }
        return page.isEmpty ? nil : page
    }
}

struct ConversationBudget {
    let window: Int
    let output: Int

    init(window: Int?, requestedOutput: Int) {
        self.window = min(4_000_000, max(1, window ?? 16_384))
        output = max(1, min(requestedOutput, self.window / 4))
    }

    var input: Int { max(1, window - output - 128) }
    var pageCharacters: Int { min(48_000, max(1, window - 512)) }
    var summaryTokens: Int { min(2048, max(1, window / 6)) }

    /// Keep exact instructions. Only shorten results in the outgoing request,
    /// retaining both the beginning and final diagnostics of large outputs.
    func request(_ messages: [ChatMessage], receipts: [UUID: NativeFileReceipt] = [:]) throws -> [ChatMessage] {
        var remaining = input - 4 * messages.count
        var results: [(index: Int, cost: Int)] = []
        for (i, message) in messages.enumerated() {
            let cost = TokenEstimator.estimate(message.text)
            if message.role == .tool && message.toolName != "ask_user" {
                results.append((i, cost))
            } else {
                remaining -= cost
            }
        }
        guard remaining >= 0 else { throw overflow }
        var turns = messages
        // Allocate small receipts first. A large early result should never be
        // clipped simply because many short tool replies follow it.
        results.sort { $0.cost == $1.cost ? $0.index < $1.index : $0.cost < $1.cost }
        for (offset, item) in results.enumerated() {
            let allowance = remaining / (results.count - offset)
            if item.cost <= allowance {
                remaining -= item.cost
                continue
            }
            guard allowance >= 64 else { throw overflow }
            let marker = "\n[… tool output shortened for context …]\n"
            let side = (allowance * 4 - marker.count) / 2
            let text = turns[item.index].text
            let clipped = String(text.prefix(side)) + marker + text.suffix(side)
            turns[item.index].text = clipped
            remaining -= TokenEstimator.estimate(clipped)
        }
        // Keep the textual results even when prior calls no longer fit.
        if !receipts.isEmpty {
            for i in turns.indices.reversed() where turns[i].role == .tool {
                guard let receipt = receipts[turns[i].id], receipt.name == turns[i].toolName,
                      receipt.cost <= remaining else { continue }
                turns[i].fileReceipt = receipt
                remaining -= receipt.cost
            }
        }
        return turns
    }

    private var overflow: ToolError {
        .message(String(localized: "The conversation exceeds the model’s context window. Shorten the request or choose a larger context window."))
    }
}

struct Session: Identifiable, Codable, Equatable {
    var id = UUID()
    var title: String
    var titleSource: SessionTitleSource = .custom
    var isPinned = false
    var isUnread = false
    var projectPath: String = ""
    var messages: [ChatMessage] = []
    var plan: [PlanStep] = []
    var queue: [QueuedPrompt] = []
    var chatOnly = false
    private var planOnly = false
    var mode: ConversationMode {
        get { chatOnly ? .chat : (planOnly ? .plan : .agent) }
        set {
            if newValue != mode { approvedTools = [] }
            chatOnly = newValue == .chat
            planOnly = newValue == .plan
        }
    }
    var approvedTools: [String] = []
    var archived = false
    var createdAt = Date()
    var updatedAt = Date()
    var forkedFromSessionID: UUID? = nil
    var forkedFromMessageID: UUID? = nil
    var runCheckpoint: RunCheckpoint? = nil
    var fileWriteCheckpoint: FileWriteCheckpoint? = nil
    var patchCheckpoint: PatchCheckpoint? = nil
    var editHistory = EditHistory()
    var compactionAnchor: String? = nil

    var awaitingUser: Bool {
        runCheckpoint?.status == .waitingForApproval || runCheckpoint?.status == .waitingForInput
    }

    var needsAttention: Bool { !archived && (isUnread || awaitingUser) }

    static func nextAttentionID(in sessions: [Session], after selection: UUID?) -> UUID? {
        // Cycle across all projects without getting stuck on a still-pending request.
        let start = sessions.firstIndex { $0.id == selection }.map { $0 + 1 } ?? 0
        return sessions[start...].first(where: \.needsAttention)?.id
            ?? sessions.prefix(max(0, start - 1)).first(where: \.needsAttention)?.id
    }

    var planContext: String? {
        guard !chatOnly, !plan.isEmpty else { return nil }
        let open = plan.filter { $0.status != .completed }
        let completed = plan.count - open.count
        guard !open.isEmpty else { return nil }
        var lines = ["Saved plan (progress only, later user requests take priority). \(completed) of \(plan.count) complete."]
        let ordered = open.filter { $0.status == .inProgress } + open.filter { $0.status == .pending }
        for step in ordered.prefix(12) {
            lines.append("- [\(step.status.title)] " + step.title.prefix(160))
        }
        if open.count > 12 { lines.append("\(open.count - 12) more pending steps omitted.") }
        return lines.joined(separator: "\n")
    }

    mutating func discardEditCheckpoints() {
        editHistory = EditHistory()
        fileWriteCheckpoint = nil
        patchCheckpoint = nil
        runCheckpoint?.evidence = nil
        runCheckpoint?.lastToolStatus = nil
        runCheckpoint?.requestedVerification = nil
    }

    mutating func clearConversation() {
        isUnread = false
        messages = []
        plan = []
        queue = []
        approvedTools = []
        runCheckpoint = nil
        discardEditCheckpoints()
        compactionAnchor = nil
        forkedFromMessageID = nil
        forkedFromSessionID = nil
        if titleSource != .custom {
            title = String(localized: "New chat")
            titleSource = .placeholder
        }
        updatedAt = Date()
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, titleSource, isPinned, isUnread, projectPath, messages, plan, queue, chatOnly, planOnly, approvedTools, archived, createdAt, updatedAt
        case forkedFromSessionID, forkedFromMessageID, runCheckpoint, fileWriteCheckpoint, patchCheckpoint, editHistory, compactionAnchor
    }

    init(id: UUID = UUID(), title: String, titleSource: SessionTitleSource = .custom, isPinned: Bool = false, projectPath: String = "", messages: [ChatMessage] = [],
         plan: [PlanStep] = [], queue: [QueuedPrompt] = [], approvedTools: [String] = [],
         archived: Bool = false, createdAt: Date = Date(), updatedAt: Date = Date(),
         forkedFromSessionID: UUID? = nil, forkedFromMessageID: UUID? = nil) {
        self.id = id
        self.title = title
        self.titleSource = titleSource
        self.isPinned = isPinned
        self.projectPath = projectPath
        self.messages = messages
        self.plan = plan
        self.queue = queue
        self.approvedTools = approvedTools
        self.archived = archived
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.forkedFromSessionID = forkedFromSessionID
        self.forkedFromMessageID = forkedFromMessageID
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        title = try container.decodeIfPresent(String.self, forKey: .title) ?? "New Task"
        // Old titles may have been manually named. Never overwrite them.
        titleSource = try container.decodeIfPresent(SessionTitleSource.self, forKey: .titleSource) ?? .custom
        isPinned = try container.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
        isUnread = try container.decodeIfPresent(Bool.self, forKey: .isUnread) ?? false
        projectPath = try container.decodeIfPresent(String.self, forKey: .projectPath) ?? ""
        messages = try container.decodeIfPresent([ChatMessage].self, forKey: .messages) ?? []
        plan = try container.decodeIfPresent([PlanStep].self, forKey: .plan) ?? []
        queue = try container.decodeIfPresent([QueuedPrompt].self, forKey: .queue) ?? []
        chatOnly = try container.decodeIfPresent(Bool.self, forKey: .chatOnly) ?? false
        planOnly = try container.decodeIfPresent(Bool.self, forKey: .planOnly) ?? false
        approvedTools = try container.decodeIfPresent([String].self, forKey: .approvedTools) ?? []
        archived = try container.decodeIfPresent(Bool.self, forKey: .archived) ?? false
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt) ?? createdAt
        forkedFromSessionID = try container.decodeIfPresent(UUID.self, forKey: .forkedFromSessionID)
        forkedFromMessageID = try container.decodeIfPresent(UUID.self, forKey: .forkedFromMessageID)
        runCheckpoint = try container.decodeIfPresent(RunCheckpoint.self, forKey: .runCheckpoint)
        fileWriteCheckpoint = try container.decodeIfPresent(FileWriteCheckpoint.self, forKey: .fileWriteCheckpoint)
        editHistory = try container.decodeIfPresent(EditHistory.self, forKey: .editHistory) ?? EditHistory()
        patchCheckpoint = try container.decodeIfPresent(PatchCheckpoint.self, forKey: .patchCheckpoint)
        compactionAnchor = try container.decodeIfPresent(String.self, forKey: .compactionAnchor)
    }

    @discardableResult
    mutating func applyGeneratedTitle(_ value: String, replacing expectedTitle: String) -> Bool {
        guard titleSource == .prompt, title == expectedTitle else { return false }
        title = value
        titleSource = .generated
        return true
    }

    mutating func move(toProjectPath path: String) {
        guard projectPath != path else { return }
        projectPath = path
        discardEditCheckpoints()
        runCheckpoint?.resumeAfterRelaunch = false
        approvedTools = []
        updatedAt = Date()
    }

    /// Steering and Continue both add a newer user turn. The goal editor
    /// still needs the exact original request while the goal is resumable.
    var retainedGoalID: UUID? {
        guard let checkpoint = runCheckpoint, checkpoint.goalModel != nil, checkpoint.status != .completed else { return nil }
        return checkpoint.goalRequestID
    }

    @discardableResult
    mutating func applyCompaction(_ summary: String, replacing snapshot: [ChatMessage]) -> Bool {
        let cleaned = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, messages == snapshot else { return false }
        if compactionAnchor == nil, let first = snapshot.first(where: { $0.role == .user }) {
            compactionAnchor = String(first.text.prefix(8_000))
        }
        let retained = CompactionPages.retainedIndices(snapshot, goalRequestID: retainedGoalID).sorted().map { snapshot[$0] }
        messages = [ChatMessage(role: .assistant,
                               text: "Earlier conversation summary:\n\(cleaned)", model: "Context summary")] + retained
        updatedAt = Date()
        return true
    }

    mutating func stopStreaming() {
        guard let last = messages.lastIndex(where: { $0.isStreaming }) else { return }
        if messages[last].text.isEmpty { messages[last].text = "Stopped." }
        messages[last].isStreaming = false
    }

    var preview: String {
        guard let reply = messages.last(where: { $0.role == .assistant && !$0.text.isEmpty }) else {
            return messages.isEmpty
                ? String(localized: "No messages yet")
                : String(localized: "Waiting for reply")
        }
        let line = reply.text
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return line.isEmpty ? String(localized: "Reply") : String(line.prefix(90))
    }
}

struct ReasoningOption: Identifiable, Hashable {
    let id: String
    let titleKey: String
    let detailKey: String

    init(id: String, title: String, detail: String) {
        self.id = id
        self.titleKey = title
        self.detailKey = detail
    }

    var title: String { String(localized: String.LocalizationValue(titleKey)) }
    var detail: String { String(localized: String.LocalizationValue(detailKey)) }
}

struct ModelCapabilities: Equatable {
    var reasoningOptions: [ReasoningOption] = []
    var defaultReasoning: String?
    var contextWindow: Int?
    var supportsVision = false
    var summary: String = String(localized: "Reasoning not exposed by this model.")

    static let none = ModelCapabilities()

    func applyingVisionOverride(_ value: Bool?) -> ModelCapabilities {
        guard let value else { return self }
        var copy = self
        copy.supportsVision = value
        copy.summary += value
            ? String(localized: " · vision override: image input enabled")
            : String(localized: " · vision override: text only")
        return copy
    }
}

/// Recognize explicit output constraints. Never extract values from prose.
enum LocalReplyFormat: Equatable {
    case json, digits(Int), expression

    static func requested(in request: String) -> Self? {
        let text = request.suffix(1200).lowercased()
        let verb = #"(?:^|[.!?\n]\s*)(?:please\s+)?(?:return|reply with|respond with|output)\s+"#
        if text.range(of: verb + #"(?:only (?:valid )?json|(?:valid )?json only)\s*(?:[.!]|$)"#,
                      options: .regularExpression) != nil { return .json }
        // An expression is the value portion of a statement. Clarify the
        // constraint at generation time, never strip keywords from source.
        let expression = #"(?:only (?:the |an? )?(?:[\w+#.-]+ ){0,4}expression|(?:an? )?(?:[\w+#.-]+ ){0,4}expression only)\b"#
        if !text.contains("regular expression"), text.range(of: verb + expression, options: .regularExpression) != nil {
            return .expression
        }
        let pattern = verb + #"(?:only|exactly) (?:its |the |these )?([a-z]+|[0-9]{1,2}) digits\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        let number = String(text[range])
        let words = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten"]
        guard let count = Int(number) ?? words.firstIndex(of: number), (1...64).contains(count) else { return nil }
        return .digits(count)
    }

    func validated(_ reply: String) -> String? {
        var text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasSuffix("\n```"), let start = text.firstIndex(of: "\n"),
           ["```", self == .json ? "```json" : "```text"].contains(String(text[..<start]).lowercased()) {
            text = String(text[start...].dropLast(4)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        switch self {
        case .expression:
            return nil // Preserve the entire generated source, including any tool calls.
        case .json:
            guard (try? JSONSerialization.jsonObject(with: Data(text.utf8))) != nil else { return nil }
        case .digits(let count):
            // Allow an answer label, never a best-guess substring of a sentence.
            for label in ["answer:", "result:", "digits:"] where text.lowercased().hasPrefix(label) {
                text = String(text.dropFirst(label.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
            if text.hasPrefix("`"), text.hasSuffix("`") { text = String(text.dropFirst().dropLast()) }
            guard text.utf8.count == count, text.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        }
        return text
    }
}

struct GenerationSettings {
    var localJSON = false
    var temperature: Double
    var maxTokens: Int
    var reasoning: String?
    var keepAlive: String
    var allowImages = false
    var fileTools: NativeFileTools = .disabled
}

struct TokenUsage: Codable, Equatable, Sendable {
    var prompt: Int
    var completion: Int
    var estimated: Bool
    var tokenizer: Bool? = nil

    /// Even valid provider reports can exceed Int.max when combined.
    static func addingCounts(_ lhs: Int, _ rhs: Int) -> Int {
        let (sum, overflow) = max(0, lhs).addingReportingOverflow(max(0, rhs))
        return overflow ? Int.max : sum
    }

    var total: Int { Self.addingCounts(prompt, completion) }
}

enum ModelStreamEvent: Sendable {
    case text(String)
    case usage(TokenUsage)
}

enum TokenEstimator {
    static func estimate(_ text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        return max(1, (text.count + 3) / 4)
    }

    static func estimate(_ messages: [ChatMessage]) -> Int {
        messages.reduce(0) { total, message in
            total + estimate(message.contextText) + 4 + (message.fileReceipt?.cost ?? 0)
        }
    }

    static func estimatedUsage(prompt: [ChatMessage], completion: String) -> TokenUsage {
        TokenUsage(
            prompt: estimate(prompt),
            completion: estimate(completion),
            estimated: true
        )
    }

    static func format(_ count: Int) -> String {
        if count >= 1_000_000 {
            return String(format: "%.1fm", Double(count) / 1_000_000)
        }
        if count >= 1_000 {
            return String(format: "%.1fk", Double(count) / 1_000)
        }
        return "\(count)"
    }
}

struct SlashCommand: Identifiable {
    var requiresInput: Bool {
        ["/goal", "/goal-run", "/rename", "/merge", "/skill", "/steer", "/implement-parallel", "/subagent", "/fanout"].contains(id)
    }

    let id: String
    let detail: String
}

enum SlashCommands {
    static let all: [SlashCommand] = [
        SlashCommand(id: "/new", detail: String(localized: "Start a new task")),
        SlashCommand(id: "/clear", detail: String(localized: "Clear this task")),
        SlashCommand(id: "/compact", detail: String(localized: "Summarize earlier messages")),
        SlashCommand(id: "/stop", detail: String(localized: "Stop the current response")),
        SlashCommand(id: "/retry", detail: String(localized: "Retry the last turn")),
        SlashCommand(id: "/terminal", detail: String(localized: "Open or close the project terminal")),
        SlashCommand(id: "/side", detail: String(localized: "Ask a temporary side question")),
        SlashCommand(id: "/pin", detail: String(localized: "Pin or unpin this chat")),
        SlashCommand(id: "/project", detail: String(localized: "Open a project folder")),
        SlashCommand(id: "/memories", detail: String(localized: "Edit persistent memories and goals")),
        SlashCommand(id: "/reasoning", detail: String(localized: "List or set reasoning levels")),
        SlashCommand(id: "/fork", detail: String(localized: "Fork this task")),
        SlashCommand(id: "/archive", detail: String(localized: "Archive this task")),
        SlashCommand(id: "/rename", detail: String(localized: "Rename this task")),
        SlashCommand(id: "/model", detail: "Open the model picker"),
        SlashCommand(id: "/steer", detail: "Redirect this run before the next action"),
        SlashCommand(id: "/queue", detail: "Show or add to the queue"),
        SlashCommand(id: "/context", detail: "Break down context usage"),
        SlashCommand(id: "/status", detail: "Show model and tool state"),
        SlashCommand(id: "/usage", detail: "Show token usage"),
        SlashCommand(id: "/cost", detail: "Show token usage"),
        SlashCommand(id: "/worktree", detail: "Create a Git worktree"),
        SlashCommand(id: "/worktrees", detail: "Manage worktrees and branches"),
        SlashCommand(id: "/merge", detail: "Merge a managed branch"),
        SlashCommand(id: "/diff", detail: "Open the changes panel"),
        SlashCommand(id: "/pr", detail: "Create or review a GitHub pull request"),
        SlashCommand(id: "/review", detail: "Review a diff, --staged, --base branch or --commit revision"),
        SlashCommand(id: "/subagent", detail: "Delegate a read-only research task"),
        SlashCommand(id: "/implement-parallel", detail: "Run two or three coding tasks in separate local worktrees"),
        SlashCommand(id: "/fanout", detail: "Run parallel read-only research tasks"),
        SlashCommand(id: "/plan", detail: "Inspect this project and propose a plan without editing files"),
        SlashCommand(id: "/agent", detail: "Switch to Agent mode"),
        SlashCommand(id: "/chat", detail: "Switch to Chat only"),
        SlashCommand(id: "/goal", detail: "Run a goal and check the outcome"),
        SlashCommand(id: "/goal-run", detail: "Run a goal with a larger budget and safe relaunch recovery"),
        SlashCommand(id: "/security-review", detail: "Review changes for security risks"),
        SlashCommand(id: "/rewind", detail: "Remove the last turn"),
        SlashCommand(id: "/undo-patch", detail: "Preview or reverse the latest native patch"),
        SlashCommand(id: "/undo-turn", detail: "Preview and undo the last N tracked edit turns"),
        SlashCommand(id: "/agents", detail: "List configured specialists"),
        SlashCommand(id: "/undo-edit", detail: "Review or undo the latest native file write"),
        SlashCommand(id: "/export", detail: "Export this task as Markdown"),
        SlashCommand(id: "/doctor", detail: "Check local configuration"),
        SlashCommand(id: "/instructions", detail: "Open active project instructions"),
        SlashCommand(id: "/init", detail: "Create AGENTS.md"),
        SlashCommand(id: "/resume", detail: "Search and reopen a conversation"),
        SlashCommand(id: "/memory", detail: "Edit persistent memories and goals"),
        SlashCommand(id: "/chronicle", detail: "Review activity and ambient suggestions"),
        SlashCommand(id: "/permissions", detail: "Open approvals and sandbox"),
        SlashCommand(id: "/config", detail: "Open Settings"),
        SlashCommand(id: "/providers", detail: "Configure providers"),
        SlashCommand(id: "/models", detail: "Configure models"),
        SlashCommand(id: "/skill", detail: "Run an enabled skill by name with optional task text"),
        SlashCommand(id: "/skills", detail: "List local skills"),
        SlashCommand(id: "/plugins", detail: "List local plugins"),
        SlashCommand(id: "/marketplace", detail: "Browse the plugin marketplace"),
        SlashCommand(id: "/profiles", detail: "Switch or edit config profiles"),
        SlashCommand(id: "/policy", detail: "Show the managed policy"),
        SlashCommand(id: "/hooks", detail: "Configure event hooks"),
        SlashCommand(id: "/mcp", detail: "List connected MCP tools"),
        SlashCommand(id: "/remote", detail: "Show the phone-control URL"),
        SlashCommand(id: "/browser", detail: "Read the front browser page"),
        SlashCommand(id: "/todos", detail: "Show the current plan"),
        SlashCommand(id: "/help", detail: "Show commands"),
    ]
}

enum ResponseSpeed: String, CaseIterable, Identifiable, Codable {
    case fast
    case balanced
    case thorough

    var id: String { rawValue }

    var title: String {
        switch self {
        case .fast: return String(localized: "Fast")
        case .balanced: return String(localized: "Balanced")
        case .thorough: return String(localized: "Thorough")
        }
    }

    var summary: String {
        switch self {
        case .fast:
            return String(localized: "Short answers with a small output budget. Quickest turnaround.")
        case .balanced:
            return String(localized: "The default output budget for most conversations.")
        case .thorough:
            return String(localized: "Room for long answers, patches, and explanations.")
        }
    }

    var maxTokens: Int {
        switch self {
        case .fast: return 1024
        case .balanced: return 4096
        case .thorough: return 8192
        }
    }
}

enum ApprovalPolicy: String, CaseIterable, Identifiable, Codable {
    case onRequest
    case never

    var id: String { rawValue }

    var title: String {
        switch self {
        case .onRequest: return String(localized: "Ask before high-impact tools")
        case .never: return String(localized: "Never ask")
        }
    }

    var summary: String {
        switch self {
        case .onRequest:
            return String(localized: "Running commands, editing files, and controlling the desktop require approval.")
        case .never:
            return String(localized: "Tools run automatically inside the sandbox you choose.")
        }
    }
}

enum SandboxMode: String, CaseIterable, Identifiable, Codable {
    case readOnly
    case workspaceWrite
    case fullAccess

    var id: String { rawValue }

    var title: String {
        switch self {
        case .readOnly: return String(localized: "Read only")
        case .workspaceWrite: return String(localized: "Workspace write")
        case .fullAccess: return String(localized: "Full access")
        }
    }

    var summary: String {
        switch self {
        case .readOnly:
            return String(localized: "Read files and run read-only commands. Writes are blocked.")
        case .workspaceWrite:
            return String(localized: "Read and write inside the workspace and temporary folders.")
        case .fullAccess:
            return String(localized: "No filesystem sandbox. Only use this when you trust the task.")
        }
    }
}

/// Marshal native calls through the normal parser. Check that appending calls
/// to visible prose neither duplicates a write nor changes a fence boundary.
private struct NativeCalls {
    private var calls: [String] = []
    mutating func append(_ name: String, arguments: [String: Any], invalid: ToolError) throws {
        guard calls.count < 8, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw invalid }
        let encoded = try JSONSerialization.data(withJSONObject: ["name": name, "arguments": arguments],
                                                 options: [.sortedKeys, .withoutEscapingSlashes])
        guard encoded.count <= 1_048_576 else { throw invalid }
        let json = String(decoding: encoded, as: UTF8.self)
        guard !calls.contains(json) else { throw invalid }
        calls.append(json)
    }

    func suffix(after text: String, invalid: ToolError) throws -> String {
        guard !calls.isEmpty else { return "" }
        let suffix = calls.map { "\n```tool\n" + $0 + "\n```" }.joined()
        let parsed = ToolParser.extractAll(from: text + suffix)
        let expected = ToolParser.extractAll(from: suffix)
        guard parsed.rejectedCallCount == 0, parsed.calls.count == calls.count,
              parsed.calls.elementsEqual(expected.calls, by: {
                  $0.name == $1.name && $0.arguments == $1.arguments
              }) else {
            // Ambiguous hybrid response. Never replay a write in two formats.
            throw invalid
        }
        return suffix
    }
}

/// Function arguments can span many SSE events and several interleaved calls.
/// Keep them out of the visible transcript until the provider confirms success.
private struct HostedCalls {
    struct Fragment {
        let name: String
        let id: String
        var itemID: String?
        var arguments = ""
        var argumentsDone = false
        var closed = false
    }
    let tools: NativeFileTools
    private var fragments: [Int: Fragment] = [:]
    private var ids: Set<String> = []
    var isEmpty: Bool { fragments.isEmpty }
    private var invalid: ToolError { .message(String(localized: "The provider returned an invalid response.")) }

    init(_ tools: NativeFileTools) { self.tools = tools }

    mutating func start(_ index: Int?, name: Any?, id: Any?, itemID: Any? = nil) throws {
        guard tools != .disabled, let index, index >= 0, fragments.count < 8,
              fragments[index] == nil, let name = name as? String, !name.isEmpty,
              let id = id as? String, !id.isEmpty, ids.insert(id).inserted else { throw invalid }
        fragments[index] = Fragment(name: name, id: id)
        try bind(itemID, to: index)
    }

    // A Responses item ID is distinct from its call ID. A fragment with
    // a matching output index but a different item must never be spliced in.
    private mutating func bind(_ itemID: Any?, to index: Int) throws {
        guard let itemID else { return }
        guard let id = itemID as? String, !id.isEmpty,
              !fragments.contains(where: { $0.key != index && $0.value.itemID == id }) else { throw invalid }
        if let known = fragments[index]?.itemID, known != id { throw invalid }
        fragments[index]?.itemID = id
    }

    mutating func add(_ value: Any?, at index: Int?, itemID: Any? = nil) throws {
        guard let index, let delta = value as? String, fragments[index]?.closed == false,
              fragments[index]?.argumentsDone == false,
              let count = fragments[index]?.arguments.utf8.count, count + delta.utf8.count <= 1_048_576
        else { throw invalid }
        try bind(itemID, to: index)
        fragments[index]?.arguments += delta
    }

    mutating func confirmArguments(_ value: Any?, at index: Int?, itemID: Any?) throws {
        guard let index, let json = value as? String, !json.isEmpty, json.utf8.count <= 1_048_576,
              let prior = fragments[index], !prior.closed,
              prior.arguments.isEmpty || prior.arguments.utf8.elementsEqual(json.utf8) else { throw invalid }
        try bind(itemID, to: index)
        fragments[index]?.arguments = json
        fragments[index]?.argumentsDone = true
    }

    mutating func chat(_ value: Any) throws {
        guard let calls = value as? [[String: Any]] else { throw invalid }
        for call in calls {
            guard let index = ProviderTransport.nonnegativeInteger(call["index"]), index < 8,
                  let function = call["function"] as? [String: Any] else { throw invalid }
            if fragments[index] == nil {
                guard call["type"] as? String == "function" else { throw invalid }
                try start(index, name: function["name"], id: call["id"])
            } else {
                // Some compatible endpoints serialize absent repeated fields as null.
                if let id = call["id"], !(id is NSNull) { throw invalid }
                if let name = function["name"], !(name is NSNull) { throw invalid }
                if let type = call["type"], !(type is NSNull), type as? String != "function" { throw invalid }
            }
            if let arguments = function["arguments"] { try add(arguments, at: index) }
        }
    }

    mutating func close(_ index: Int?, allowEmptyInput: Bool = false) throws {
        guard let index, fragments[index] != nil else { return }
        guard fragments[index]?.closed == false else { throw invalid }
        // Anthropic begins tool_use with {} and can omit all argument deltas
        // for a no-argument call. Required fields are still checked in suffix.
        if allowEmptyInput, fragments[index]?.arguments.isEmpty == true {
            fragments[index]?.arguments = "{}"
        }
        fragments[index]?.closed = true
    }

    mutating func confirmItem(_ item: [String: Any], at index: Int?) throws {
        guard let index, item["status"] as? String == "completed" else { throw invalid }
        if let prior = fragments[index] {
            guard prior.name == item["name"] as? String, prior.id == item["call_id"] as? String else { throw invalid }
        } else {
            try start(index, name: item["name"], id: item["call_id"], itemID: item["id"])
        }
        try confirmArguments(item["arguments"], at: index, itemID: item["id"])
    }

    // A done event only confirms a fragment. Close calls exclusively against
    // the complete, ordered output at response.completed.
    mutating func snapshot(_ response: [String: Any]) throws {
        let output = response["output"] as? [[String: Any]] ?? []
        for (index, item) in output.enumerated() where item["type"] as? String == "function_call" {
            try confirmItem(item, at: index)
            try close(index)
        }
    }

    func suffix(after text: String, chat: Bool = false) throws -> String? {
        guard !isEmpty else { return nil }
        var calls = NativeCalls()
        for (offset, index) in fragments.keys.sorted().enumerated() {
            guard let fragment = fragments[index], chat ? index == offset : fragment.closed,
                  let arguments = try? JSONSerialization.jsonObject(with: Data(fragment.arguments.utf8)) as? [String: Any],
                  tools.accepts(fragment.name, arguments: arguments) else { throw invalid }
            try calls.append(fragment.name, arguments: arguments, invalid: invalid)
        }
        return try calls.suffix(after: text, invalid: invalid)
    }
}

/// Stream text for display, but require a successful end before parsing tools.
struct HostedResponseStream {
    enum Format { case chat, responses, anthropic }
    let format: Format
    private var stopped = false
    private var prompt: Int?
    private var responseText = ""
    private var calls: HostedCalls
    private var startedAnthropicMessage = false
    private var activeAnthropicCall: Int?
    private(set) var finished = false
    private(set) var usage: TokenUsage?

    init(_ format: Format, tools: NativeFileTools = .disabled) {
        self.format = format
        self.calls = HostedCalls(tools)
    }

    private var invalid: ToolError {
        .message(String(localized: "The provider returned an invalid response."))
    }
    private var incomplete: ToolError {
        .message(String(localized: "The provider stopped before completing the reply."))
    }

    mutating func receive(_ line: String) throws -> String? {
        guard !finished else { throw invalid }
        guard line.hasPrefix("data:") else {
            if line.isEmpty || [":", "event:", "id:", "retry:"].contains(where: line.hasPrefix) { return nil }
            throw invalid
        }
        let raw = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
        if raw == "[DONE]" {
            guard format == .chat, calls.isEmpty || stopped else { throw incomplete }
            let suffix = try calls.suffix(after: responseText, chat: true)
            finished = true
            return suffix
        }
        guard let event = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any] else {
            throw invalid
        }
        if let error = event["error"], !(error is NSNull) { throw incomplete }
        let type = event["type"] as? String
        if type == "error" { throw incomplete }
        switch format {
        case .chat:
            if let counts = event["usage"] as? [String: Any] {
                record(ProviderTransport.nonnegativeInteger(counts["prompt_tokens"]),
                       ProviderTransport.nonnegativeInteger(counts["completion_tokens"]))
            }
            // Talos requests one completion. Never join separate alternatives
            // into a single executable command or set of tool arguments.
            guard let choices = event["choices"] as? [[String: Any]], choices.count <= 1 else { throw invalid }
            guard let choice = choices.first else { return nil }
            guard !stopped, choice["index"] == nil || ProviderTransport.nonnegativeInteger(choice["index"]) == 0
            else { throw invalid }
            let delta = choice["delta"] as? [String: Any]
            if let raw = choice["delta"], !(raw is NSNull), delta == nil { throw invalid }
            if let role = delta?["role"], !(role is NSNull), role as? String != "assistant" { throw invalid }
            if let tools = delta?["tool_calls"], !(tools is NSNull) { try calls.chat(tools) }
            if let reason = choice["finish_reason"], !(reason is NSNull) {
                guard reason as? String == (calls.isEmpty ? "stop" : "tool_calls") else { throw incomplete }
                stopped = true // Usage can arrive in a final chunk with empty choices.
            }
            guard let delta else {
                if stopped { return nil }
                throw invalid
            }
            guard let content = delta["content"], !(content is NSNull) else { return nil }
            guard let text = content as? String else { throw invalid }
            if calls.tools != .disabled { responseText += text }
            return text
        case .responses:
            guard let type else { throw invalid }
            let index = ProviderTransport.nonnegativeInteger(event["output_index"])
            switch type {
            case "response.output_item.added":
                if let item = event["item"] as? [String: Any], item["type"] as? String == "function_call" {
                    try calls.start(index, name: item["name"], id: item["call_id"], itemID: item["id"])
                    if let arguments = item["arguments"] { try calls.add(arguments, at: index) }
                }
            case "response.function_call_arguments.delta":
                try calls.add(event["delta"], at: index, itemID: event["item_id"])
            case "response.function_call_arguments.done":
                try calls.confirmArguments(event["arguments"], at: index, itemID: event["item_id"])
            case "response.output_item.done":
                if let item = event["item"] as? [String: Any], item["type"] as? String == "function_call" {
                    try calls.confirmItem(item, at: index)
                }
            case "response.output_text.delta":
                guard let text = event["delta"] as? String else { throw invalid }
                responseText += text
                return text
            case "response.completed":
                guard let response = event["response"] as? [String: Any] else { throw invalid }
                if let status = response["status"], status as? String != "completed" { throw incomplete }
                if let error = response["error"], !(error is NSNull) { throw incomplete }
                if let details = response["incomplete_details"], !(details is NSNull) { throw incomplete }
                // Some gateways buffer output until completion. Never duplicate
                // a streamed tool call or run it if the final text disagrees.
                let snapshot = try assistantSnapshot(response)
                if !responseText.isEmpty, let snapshot, !snapshot.utf8.elementsEqual(responseText.utf8) {
                    throw incomplete
                }
                if let counts = response["usage"] as? [String: Any] {
                    record(ProviderTransport.nonnegativeInteger(counts["input_tokens"]),
                           ProviderTransport.nonnegativeInteger(counts["output_tokens"]))
                }
                try calls.snapshot(response)
                let suffix = try calls.suffix(after: snapshot ?? responseText)
                finished = true
                if let suffix { return (responseText.isEmpty ? snapshot ?? "" : "") + suffix }
                return responseText.isEmpty ? snapshot : nil
            case "response.incomplete", "response.failed", "response.cancelled": throw incomplete
            default: break
            }
        case .anthropic:
            guard let type else { throw invalid }
            let index = ProviderTransport.nonnegativeInteger(event["index"])
            switch type {
            case "message_start":
                guard !startedAnthropicMessage, let message = event["message"] as? [String: Any],
                      message["role"] == nil || message["role"] as? String == "assistant" else { throw invalid }
                startedAnthropicMessage = true
                let counts = message["usage"] as? [String: Any]
                prompt = counts.flatMap(Self.anthropicInput)
            case "content_block_start":
                startedAnthropicMessage = true
                guard !stopped, activeAnthropicCall == nil,
                      let block = event["content_block"] as? [String: Any] else { throw invalid }
                if block["type"] as? String == "text" {
                    guard let text = block["text"] as? String else { throw invalid }
                    if calls.tools != .disabled { responseText += text }
                    return text.isEmpty ? nil : text
                }
                if block["type"] as? String == "tool_use" {
                    guard let input = block["input"] as? [String: Any], input.isEmpty else { throw invalid }
                    try calls.start(index, name: block["name"], id: block["id"])
                    activeAnthropicCall = index
                }
            case "content_block_delta":
                startedAnthropicMessage = true
                guard !stopped, let delta = event["delta"] as? [String: Any],
                      let kind = delta["type"] as? String else { throw invalid }
                if let activeAnthropicCall, kind != "input_json_delta" || index != activeAnthropicCall { throw invalid }
                if kind == "text_delta" {
                    guard let text = delta["text"] as? String else { throw invalid }
                    if calls.tools != .disabled { responseText += text }
                    return text
                }
                if kind == "input_json_delta" {
                    try calls.add(delta["partial_json"], at: index)
                }
            case "content_block_stop":
                guard !stopped else { throw invalid }
                if let activeAnthropicCall, index != activeAnthropicCall { throw invalid }
                try calls.close(index, allowEmptyInput: true)
                activeAnthropicCall = nil
            case "message_delta":
                startedAnthropicMessage = true
                guard activeAnthropicCall == nil else { throw incomplete }
                let delta = event["delta"] as? [String: Any]
                if event["delta"] != nil, delta == nil { throw invalid }
                if let reason = delta?["stop_reason"], !(reason is NSNull) {
                    guard let reason = reason as? String, !stopped,
                          calls.isEmpty ? ["end_turn", "stop_sequence"].contains(reason) : reason == "tool_use"
                    else { throw incomplete }
                    stopped = true
                }
                let counts = event["usage"] as? [String: Any]
                record(prompt, ProviderTransport.nonnegativeInteger(counts?["output_tokens"]))
            case "message_stop":
                guard calls.isEmpty || stopped else { throw incomplete }
                let suffix = try calls.suffix(after: responseText)
                finished = true
                return suffix
            default: break
            }
        }
        return nil
    }

    private func assistantSnapshot(_ response: [String: Any]) throws -> String? {
        guard let output = response["output"] else { return nil }
        guard let items = output as? [[String: Any]] else { throw invalid }
        var text = ""
        for item in items where item["type"] as? String == "message" {
            guard item["role"] as? String == "assistant", let content = item["content"] as? [[String: Any]]
            else { throw invalid }
            if let status = item["status"], status as? String != "completed" { throw incomplete }
            for part in content where part["type"] as? String == "output_text" {
                guard let value = part["text"] as? String else { throw invalid }
                text += value
            }
        }
        return text
    }

    // Anthropic reports cache reads and writes separately from uncached input.
    private static func anthropicInput(_ counts: [String: Any]) -> Int? {
        guard var total = ProviderTransport.nonnegativeInteger(counts["input_tokens"]) else { return nil }
        for key in ["cache_read_input_tokens", "cache_creation_input_tokens"] {
            guard let raw = counts[key] else { continue }
            guard let count = ProviderTransport.nonnegativeInteger(raw), total <= Int.max - count else { return nil }
            total += count
        }
        return total
    }

    private mutating func record(_ input: Int?, _ output: Int?) {
        guard let input, let output, input >= 0, output >= 0, input <= Int.max - output else { return }
        usage = TokenUsage(prompt: input, completion: output, estimated: false)
    }

    func validateEnd() throws {
        guard finished || (format == .chat && stopped && calls.isEmpty) else { throw URLError(.networkConnectionLost) }
    }
}

/// Decode one Ollama response. Only complete streams may reach tool parsing.
struct LocalResponseStream {
    private struct Event: Decodable {
        struct Message: Decodable {
            struct NativeCall: Decodable {}
            let role: String?
            let content: String?
            let tool_calls: [NativeCall]?
        }
        let message: Message?
        let error: String?
        let done: Bool?
        let done_reason: String?
        let prompt_eval_count: Int?
        let eval_count: Int?
    }

    private let decoder = JSONDecoder()
    private let tools: NativeFileTools
    private var pending = ""
    private var insideReasoning = false
    private var visibleSegments = [""]
    private var nativeCalls = NativeCalls()
    private(set) var finished = false
    private(set) var usage: TokenUsage?

    init(tools: NativeFileTools = .disabled) { self.tools = tools }

    mutating func receive(_ data: Data) throws -> String {
        guard !finished, let event = try? decoder.decode(Event.self, from: data),
              event.message?.role == nil || event.message?.role == "assistant" else {
            throw ToolError.message(String(localized: "The local model returned an invalid response."))
        }
        if let message = event.error { throw ToolError.message(message) }
        if event.message?.tool_calls?.isEmpty == false {
            try collectNativeCalls(data)
        }
        let visible = filter(event.message?.content ?? "")
        guard event.done == true else { return visible }
        if event.done_reason == "length" {
            throw ToolError.message(String(localized: "The local model reached its output limit. Try a larger response budget."))
        }
        guard event.done_reason == nil || event.done_reason == "stop" else {
            throw ToolError.message(String(localized: "The provider stopped before completing the reply."))
        }
        if let prompt = event.prompt_eval_count, let completion = event.eval_count,
           prompt >= 0, completion >= 0, prompt <= Int.max - completion {
            usage = TokenUsage(prompt: prompt, completion: completion, estimated: false)
        }
        let tail = insideReasoning ? "" : pending
        visibleSegments[visibleSegments.count - 1] += tail
        let text = visibleSegments.joined()
        let invalid = ToolError.message(String(localized: "The local model returned an invalid response."))
        if visibleSegments.count > 1 {
            // Removing a reasoning block can silently change a path, file body
            // or command. Only accept calls that were intact in visible text.
            let calls = ToolParser.extractAll(from: text).calls
            if !calls.isEmpty {
                let intact = visibleSegments.flatMap { ToolParser.extractAll(from: $0).calls }
                guard calls.elementsEqual(intact, by: { $0.name == $1.name && $0.arguments == $1.arguments })
                else { throw invalid }
            }
        }
        let suffix = try nativeCalls.suffix(after: text, invalid: invalid)
        finished = true
        return visible + tail + suffix
    }

    // Ollama can emit structured calls even when the prompt requests text
    // fences. Buffer them until a clean stop, then use the normal parser and
    // approval path. Never execute function payloads from partial events.
    private mutating func collectNativeCalls(_ data: Data) throws {
        let invalid = ToolError.message(String(localized: "The local model returned an invalid response."))
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let message = root["message"] as? [String: Any],
              let calls = message["tool_calls"] as? [[String: Any]],
              calls.count <= 8 else { throw invalid }
        for call in calls {
            guard var function = call["function"] as? [String: Any] else { throw invalid }
            // Gemma may wrap the requested {name, arguments} envelope in a
            // function named "tool". Only unwrap that exact shape, once.
            if function["name"] as? String == "tool",
               let nested = function["arguments"] as? [String: Any],
               Set(nested.keys) == ["name", "arguments"] {
                function = nested
            }
            guard let name = function["name"] as? String,
                  !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  var arguments = function["arguments"] as? [String: Any] else { throw invalid }
            // Some local models encode a read or interaction inside a single
            // "arguments" string. Unwrap once before normal schema validation.
            // Never reinterpret writes or merge conflicting fields.
            if tools != .disabled, arguments.count == 1, let wrapped = arguments["arguments"] as? String,
               ["ask_user", "update_plan", "read_file", "list_files", "search_files"].contains(name) {
                guard wrapped.utf8.count <= 64 * 1024,
                      let object = try? JSONSerialization.jsonObject(with: Data(wrapped.utf8)) as? [String: Any]
                else { throw invalid }
                arguments = object
            }
            guard tools == .disabled || tools.accepts(name, arguments: arguments) else { throw invalid }
            try nativeCalls.append(name, arguments: arguments, invalid: invalid)
        }
    }

    func requireCompletion() throws {
        guard finished else { throw URLError(.networkConnectionLost) }
    }

    /// Retain only a possible partial delimiter between events, including
    /// inside a reasoning block so a split closing tag cannot hide the reply.
    private mutating func filter(_ text: String) -> String {
        var rest = (pending + text)[...]
        pending = ""
        var result = ""
        func emit(_ part: Substring) {
            result += part
            visibleSegments[visibleSegments.count - 1] += part
        }
        while !rest.isEmpty {
            let tag = insideReasoning ? "</think>" : "<think>"
            if let range = rest.range(of: tag) {
                if !insideReasoning {
                    emit(rest[..<range.lowerBound])
                    if visibleSegments.last?.isEmpty == false { visibleSegments.append("") }
                }
                rest = rest[range.upperBound...]
                insideReasoning.toggle()
                continue
            }
            var suffix = rest.suffix(tag.count - 1)
            while !suffix.isEmpty && !tag.hasPrefix(suffix) { suffix = suffix.dropFirst() }
            pending = String(suffix)
            if !insideReasoning { emit(rest[..<suffix.startIndex]) }
            break
        }
        return result
    }
}

import SwiftUI
import AppKit

struct MessageRow: View {
    @EnvironmentObject private var settings: SettingsStore
    let message: ChatMessage
    var match: TranscriptMatch? = nil
    var onEdit: (() -> Void)? = nil
    var onRetry: (() -> Void)? = nil
    var onFork: (() -> Void)? = nil
    @State private var hovering = false

    var body: some View {
        Group {
            if message.role == .tool {
                ToolCard(message: message, match: match)
            } else if message.role == .user {
                userRow
            } else {
                assistantRow
            }
        }
        .onHover { hovering = $0 }
        .contextMenu {
            if let onEdit {
                Button("Edit and Resend…") { onEdit() }
            }
            if let onRetry {
                Button("Retry This Message") { onRetry() }
            }
            if let onFork {
                Button("Fork From Here") { onFork() }
            }
            if !message.text.isEmpty {
                Button("Copy") { copy() }
            }
        }
    }

    private var userRow: some View {
        HStack(alignment: .top, spacing: 0) {
            Spacer(minLength: 70)
            VStack(alignment: .trailing, spacing: 4) {
                messageText
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Color.primary.opacity(0.055),
                                in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                attachments
            }
        }
    }

    private var assistantRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            if message.revisionOf != nil || message.retryOf != nil {
                Text(LocalizedStringKey(message.revisionOf != nil ? "edited branch" : "retry branch"))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            if message.text.isEmpty && message.isStreaming {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Thinking…").font(.callout).foregroundStyle(.secondary)
                }
            } else {
                messageText
                    .help(message.model ?? String(localized: "Assistant"))
            }
            attachments
            if !message.text.isEmpty && !message.isStreaming {
                HStack(spacing: 12) {
                    Button(action: copy) {
                        Image(systemName: "doc.on.doc")
                    }
                    .buttonStyle(.borderless)
                    .help("Copy response")
                    .accessibilityLabel("Copy response")
                    if let onRetry {
                        Button(action: onRetry) { Image(systemName: "arrow.clockwise") }
                            .help("Retry This Message")
                            .accessibilityLabel("Retry This Message")
                    }
                    if let onFork {
                        Button(action: onFork) { Image(systemName: "arrow.triangle.branch") }
                            .help("Fork From Here")
                            .accessibilityLabel("Fork From Here")
                    }
                    Spacer()
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .buttonStyle(.plain)
                .opacity(hovering ? 1 : 0.65)
            }
        }
    }

    private var messageText: some View {
        TranscriptMessageText(text: message.text, fontSize: settings.transcriptFontSize,
                              speaker: roleTitle, rendersMarkdown: message.role == .assistant, match: match)
            .equatable()
    }

    @ViewBuilder
    private var attachments: some View {
        if !message.attachments.isEmpty {
            HStack(spacing: 6) {
                ForEach(message.attachments, id: \.self) { path in
                    AttachmentPill(url: URL(fileURLWithPath: path))
                }
            }
        }
    }

    private var roleTitle: String {
        message.role == .user ? String(localized: "You") : (message.model ?? String(localized: "Assistant"))
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(message.text, forType: .string)
    }
}

private struct ToolCard: View {
    @EnvironmentObject private var settings: SettingsStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let message: ChatMessage
    let match: TranscriptMatch?
    @State private var expanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 10) {
                if let path = message.attachmentPath {
                    AttachmentPreview(path: path)
                }
                if !message.text.isEmpty {
                    ScrollView([.horizontal, .vertical]) {
                        (match?.highlighted(AttributedString(message.text)) ?? Text(verbatim: message.text))
                            .font(.system(size: max(11, settings.transcriptFontSize - 1), design: .monospaced))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: true, vertical: true)
                            .padding(12)
                    }
                    .frame(height: outputHeight)
                    .environment(\.layoutDirection, .leftToRight)
                    .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
                }
            }
            .padding(.top, 8)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Image(systemName: symbol)
                        .frame(width: 16)
                        .accessibilityHidden(true)
                    Text(toolTitle).lineLimit(1).layoutPriority(1)
                    if let activity = message.toolActivity {
                        Text(verbatim: activity)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 0)
                    Label(statusTitle, systemImage: statusSymbol)
                        .font(.caption)
                        .foregroundStyle(status == .succeeded ? Color.secondary : statusColor)
                        .fixedSize()
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(.vertical, 4)
                if !expanded, let match {
                    match.preview.font(.callout.monospaced()).lineLimit(2).padding(.leading, 24)
                } else if !expanded, status != .succeeded, !message.text.isEmpty {
                    Text(verbatim: String(message.text.prefix(240)))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .padding(.leading, 24)
                }
            }
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: expanded)
        .help(message.toolName ?? String(localized: "Tool"))
        .accessibilityElement(children: .contain)
    }

    private var toolTitle: String {
        switch message.toolName {
        case "shell": return String(localized: "Terminal")
        case "read_file": return String(localized: "Read file")
        case "write_file": return String(localized: "Save file")
        case "apply_patch": return String(localized: "Apply changes")
        case "lsp": return String(localized: "Diagnostics")
        case "computer": return String(localized: "Computer")
        case "web_fetch", "web_search": return String(localized: "Web search")
        case "browser": return String(localized: "Browser")
        case "view_image": return String(localized: "Image")
        case "update_plan": return String(localized: "Plan")
        default: return message.toolName ?? String(localized: "Tool")
        }
    }

    private var outputHeight: CGFloat {
        let lines = message.text.split(separator: "\n", maxSplits: 16, omittingEmptySubsequences: false).count
        let lineHeight = max(11, settings.transcriptFontSize - 1) + 3
        return min(260, CGFloat(lines) * lineHeight + 24)
    }

    private var status: ToolStatus { message.toolStatus ?? .succeeded }

    private var statusTitle: String {
        switch status {
        case .succeeded: return String(localized: "Done")
        case .failed: return String(localized: "Failed")
        case .denied: return String(localized: "Denied")
        }
    }

    private var statusSymbol: String {
        switch status {
        case .succeeded: return "checkmark.circle.fill"
        case .failed: return "xmark.octagon.fill"
        case .denied: return "hand.raised.fill"
        }
    }

    private var statusColor: Color {
        switch status {
        case .succeeded: return .green
        case .failed: return .red
        case .denied: return .orange
        }
    }

    private var symbol: String {
        switch message.toolName {
        case "shell": return "terminal"
        case "read_file": return "doc.text"
        case "write_file": return "square.and.pencil"
        case "apply_patch": return "doc.badge.gearshape"
        case "computer": return "cursorarrow.rays"
        case "web_fetch", "web_search": return "safari"
        case "browser": return "globe"
        case "view_image": return "photo"
        case "update_plan": return "checklist"
        default: return "wrench.and.screwdriver"
        }
    }
}

private struct AttachmentPreview: View {
    let path: String

    private var url: URL { URL(fileURLWithPath: path) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let image = NSImage(contentsOf: url) {
                Button {
                    NSWorkspace.shared.open(url)
                } label: {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(maxHeight: 240)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open attachment: \(url.lastPathComponent)")
            }

            HStack(spacing: 8) {
                Image(systemName: imageSymbol)
                Text(url.lastPathComponent)
                    .font(.caption)
                    .lineLimit(1)
                Spacer()
                Button("Open") { NSWorkspace.shared.open(url) }
                    .buttonStyle(.borderless)
                Button("Reveal") {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
                .buttonStyle(.borderless)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    private var imageSymbol: String {
        NSImage(contentsOf: url) == nil ? "doc" : "photo"
    }
}

struct PlanStrip: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let plan: [PlanStep]
    @State private var expanded = false

    private var completed: Int { plan.filter { $0.status == .completed }.count }
    private var current: PlanStep? {
        plan.first(where: { $0.status == .inProgress }) ?? plan.first(where: { $0.status == .pending })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "checklist")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                Text("Plan")
                    .font(.caption.weight(.semibold))
                Text("\(completed)/\(plan.count)")
                    .font(.caption2.monospacedDigit())
                    .contentTransition(.numericText())
                    .foregroundStyle(.secondary)
                if !expanded, let current {
                    Text("·")
                        .foregroundStyle(.tertiary)
                    Text(current.title)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button {
                    if reduceMotion {
                        expanded.toggle()
                    } else {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            expanded.toggle()
                        }
                    }
                } label: {
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(expanded ? String(localized: "Collapse plan") : String(localized: "Expand plan"))
            }

            ProgressView(value: Double(completed), total: Double(max(plan.count, 1)))
                .progressViewStyle(.linear)
                .tint(Color.accentColor)
                .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: completed)

            if expanded {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(plan) { step in
                        HStack(alignment: .firstTextBaseline, spacing: 7) {
                            Image(systemName: step.status.symbol)
                                .font(.system(size: 10))
                                .foregroundStyle(color(for: step.status))
                            Text(step.title)
                                .font(.caption)
                                .strikethrough(step.status == .completed)
                                .foregroundStyle(step.status == .completed ? .secondary : .primary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(.top, 3)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(reduceTransparency ? AnyShapeStyle(Color(nsColor: .controlBackgroundColor)) : AnyShapeStyle(.thinMaterial))
        }
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 1)
        )
        .padding(.horizontal, 24)
        .padding(.top, 10)
    }

    private func color(for status: PlanStatus) -> Color {
        switch status {
        case .completed: return .green
        case .inProgress: return Color.accentColor
        case .pending: return .secondary
        }
    }
}

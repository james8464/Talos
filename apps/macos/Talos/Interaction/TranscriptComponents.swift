import AppKit
import SwiftUI

/// Only user live-scroll notifications change follow mode. Programmatic scrolling
/// and a growing response must not be mistaken for the reader scrolling away.
struct TranscriptScrollObserver: NSViewRepresentable {
    var onScroll: (Bool) -> Void

    func makeNSView(context _: Context) -> ObserverView {
        let view = ObserverView()
        view.onScroll = onScroll
        return view
    }
    func updateNSView(_ nsView: ObserverView, context _: Context) {
        nsView.onScroll = onScroll
    }

    final class ObserverView: NSView {
        var onScroll: ((Bool) -> Void)?
        private var observation: NSObjectProtocol?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let observation { NotificationCenter.default.removeObserver(observation) }
            observation = nil
            guard window != nil else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, window != nil, observation == nil, let scroll = enclosingScrollView else { return }
                observation = NotificationCenter.default.addObserver(
                    forName: NSScrollView.didLiveScrollNotification, object: scroll, queue: .main
                ) { [weak self, weak scroll] _ in
                    guard let scroll, let document = scroll.documentView else { return }
                    let visible = scroll.documentVisibleRect
                    let atBottom = document.isFlipped
                        ? document.bounds.maxY - visible.maxY < 60
                        : visible.minY - document.bounds.minY < 60
                    self?.onScroll?(atBottom)
                }
            }
        }
        deinit {
            if let observation { NotificationCenter.default.removeObserver(observation) }
        }
    }
}

struct TranscriptMessageText: View, Equatable {
    let text: String
    let fontSize: Double
    let speaker: String
    let rendersMarkdown: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if rendersMarkdown {
                ForEach(TranscriptParser.blocks(text)) { block in
                    switch block.kind {
                    case .prose:
                        Text(inlineMarkdown(block.text))
                            .textSelection(.enabled)
                    case .code(let language):
                        TranscriptCodeBlock(code: block.text, language: language, fontSize: fontSize)
                    }
                }
            } else {
                Text(verbatim: text)
                    .textSelection(.enabled)
            }
        }
        .font(.system(size: fontSize))
        .lineSpacing(2.5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(speaker)
    }

    private func inlineMarkdown(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }
}

private struct TranscriptCodeBlock: View {
    let code: String
    let language: String
    let fontSize: Double
    @State private var copied = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language.isEmpty ? String(localized: "Code") : language)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
                    copied = true
                } label: {
                    Label(copied ? String(localized: "Copied") : String(localized: "Copy Code"),
                          systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                .buttonStyle(.borderless)
                .font(.caption)
                .accessibilityLabel(copied ? String(localized: "Copied") : String(localized: "Copy Code"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            Divider()
            ScrollView(.horizontal) {
                Text(verbatim: code)
                    .font(.system(size: max(11, fontSize - 1), design: .monospaced))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: true, vertical: true)
                    .padding(12)
            }
            .environment(\.layoutDirection, .leftToRight)
        }
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator.opacity(0.5)))
        .onChange(of: code) { copied = false }
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { copied = false }
        }
    }
}

struct QueuedMessageEditor: View {
    @Environment(\.dismiss) private var dismiss
    let item: QueuedPrompt
    let save: (String) -> Bool
    @State private var text: String
    @State private var noLongerQueued = false

    init(item: QueuedPrompt, save: @escaping (String) -> Bool) {
        self.item = item
        self.save = save
        // Intentional one-time editable snapshot; saving checks queue membership.
        _text = State(initialValue: item.text)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Edit Queued Message").font(.headline)
            TextEditor(text: $text)
                .font(.body)
                .frame(minHeight: 130)
                .accessibilityLabel("Queued message")
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(.separator))
            if !item.attachments.isEmpty {
                Label("\(item.attachments.count) attachments retained", systemImage: "paperclip")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    if save(text) { dismiss() } else { noLongerQueued = true }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(24)
        .frame(width: 480)
        .alert("Message Already Sent", isPresented: $noLongerQueued) {
            Button("OK") { dismiss() }
        } message: {
            Text("This message has left the queue. Your changes were not sent.")
        }
    }
}

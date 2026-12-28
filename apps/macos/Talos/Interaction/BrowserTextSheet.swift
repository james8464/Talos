import SwiftUI

struct BrowserTextSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var page: SavedBrowserPage?
    @State private var selectionOnly = false
    @State private var failure: String?
    @State private var originalSession: UUID?
    let sessionID: UUID
    @Binding var draft: String

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Saved browser text").font(.headline)
            if let page {
                if !page.title.isEmpty { Text(verbatim: page.title).lineLimit(2) }
                if !page.excerpt(selectionOnly: true).isEmpty && !page.excerpt(selectionOnly: false).isEmpty {
                    Picker("Include", selection: $selectionOnly) {
                        Text("Selection").tag(true)
                        Text("Page text").tag(false)
                    }
                    .pickerStyle(.segmented)
                }
                ScrollView {
                    Text(verbatim: page.quotation(selectionOnly: selectionOnly))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(height: 230)
                Text("Only the previewed text will be added to your draft. Review it before sending.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if let failure {
                Text(failure)
            } else {
                ProgressView()
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                if let page {
                    Button("Add to Draft") {
                        guard sessionID == originalSession, model.selectedID == sessionID, model.sideChat == nil else { return }
                        let quote = page.quotation(selectionOnly: selectionOnly)
                        guard !quote.isEmpty else { return }
                        draft += (draft.isEmpty ? "" : "\n\n") + quote
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.sideChat != nil || sessionID != originalSession)
                }
            }
        }
        .padding(20)
        .frame(width: 490)
        .onChange(of: model.selectedID) { dismiss() }
        .task {
            originalSession = sessionID
            do {
                let saved = try await Task.detached(priority: .userInitiated) {
                    try SavedBrowserPage.load(from: .applicationSupportDirectory)
                }.value
                guard !Task.isCancelled else { return }
                selectionOnly = !saved.excerpt(selectionOnly: true).isEmpty
                page = saved
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}

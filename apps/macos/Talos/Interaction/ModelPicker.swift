import SwiftUI
import AppKit

struct ModelPickerButton: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Button {
            model.showModelPicker.toggle()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: model.choice.provider.symbol)
                    .imageScale(.small)
                Text(model.choice.id)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
            }
            .frame(maxWidth: 220, alignment: .trailing)
            .font(.callout.weight(.medium))
            .foregroundStyle(.primary)
        }
        .buttonStyle(.plain)
        .popover(isPresented: $model.showModelPicker, arrowEdge: model.selected?.messages.isEmpty == true ? .top : .bottom) {
            ModelPickerPopover(isPresented: $model.showModelPicker)
        }
        .help(Text("Model — \(model.choice.display)"))
    }
}

private struct ModelPickerPopover: View {
    @EnvironmentObject private var model: AppModel
    @Binding var isPresented: Bool
    @State private var query = ""
    @State private var refreshing = false
    @State private var highlighted: String?
    @FocusState private var searching: Bool

    private var filtered: [ModelChoice] {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let groups = Dictionary(grouping: model.choices.filter {
            search.isEmpty || $0.display.localizedCaseInsensitiveContains(search)
        }, by: \.provider)
        return Provider.allCases.flatMap { groups[$0] ?? [] }
    }

    private func select(_ choice: ModelChoice) {
        model.choose(choice)
        isPresented = false
    }

    var body: some View {
        let results = filtered
        let ids = results.map(\.display)
        let groups = Dictionary(grouping: results, by: \.provider)
        let active = highlighted.flatMap { ids.contains($0) ? $0 : nil }
            ?? (query.isEmpty && ids.contains(model.choice.display) ? model.choice.display : ids.first)
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Model")
                        .font(.headline)
                    Text(model.status)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    Task {
                        refreshing = true
                        await model.refreshChoices()
                        refreshing = false
                    }
                } label: {
                    if refreshing {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .buttonStyle(.borderless)
                .help("Refresh models")
            }
            .padding(12)

            TextField("Search models", text: $query)
                .textFieldStyle(.roundedBorder)
                .focused($searching)
                .onSubmit {
                    if let choice = results.first(where: { $0.display == active }) { select(choice) }
                }
                .onChange(of: query) { highlighted = nil }
                .onKeyPress(.downArrow) {
                    highlighted = ResultSelection.move(active, by: 1, in: ids)
                    return .handled
                }
                .onKeyPress(.upArrow) {
                    highlighted = ResultSelection.move(active, by: -1, in: ids)
                    return .handled
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 8)

            if model.choices.isEmpty {
                ContentUnavailableView(
                    "No Models",
                    systemImage: "cpu",
                    description: Text("Start Ollama or add a provider key in Settings.")
                )
            } else if results.isEmpty {
                ContentUnavailableView.search(text: query)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(Provider.allCases) { provider in
                                if let items = groups[provider] {
                                    if provider == .local && model.selected?.chatOnly == false {
                                        Label("For coding, choose a model that reliably uses tools.", systemImage: "exclamationmark.triangle")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .padding(.horizontal, 8)
                                    }
                                    Text(provider.title)
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 8)
                                        .padding(.top, 6)
                                        .accessibilityAddTraits(.isHeader)
                                    ForEach(items) { choice in
                                        modelRow(choice)
                                            .background(choice.display == active
                                                ? Color.accentColor.opacity(0.13) : Color.clear,
                                                in: RoundedRectangle(cornerRadius: 8))
                                            .id(choice.display)
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 8)
                    }
                    .onAppear { if let active { proxy.scrollTo(active, anchor: .center) } }
                    .onChange(of: active) { if let active { proxy.scrollTo(active) } }
                }
            }

            Divider()

            HStack {
                Button("Model Settings…") {
                    isPresented = false
                    model.openSettings(.models)
                }
                Spacer()
                Text("\(results.count) available")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(10)
        }
        .onAppear { searching = true }
        .frame(width: 390)
        .frame(minHeight: 260, idealHeight: 400, maxHeight: 440)
    }

    private func modelRow(_ choice: ModelChoice) -> some View {
        Button {
            select(choice)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: choice.provider.symbol)
                    .frame(width: 16)
                VStack(alignment: .leading, spacing: 1) {
                    Text(choice.id)
                        .lineLimit(1)
                    Text(detail(for: choice))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if choice == model.suggestedLocalModel {
                    Label("Passed model checks", systemImage: "checkmark.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if model.isSmallModel(choice) {
                    Label("Small model", systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
                if choice == model.choice {
                    Image(systemName: "checkmark")
                        .foregroundStyle(.tint)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func detail(for choice: ModelChoice) -> String {
        if choice.provider == .local,
           let found = model.localModels.first(where: { $0.name == choice.id }) {
            return found.detail.isEmpty ? choice.provider.title : found.detail
        }
        return choice.provider.title
    }
}

struct ReasoningMenu: View {
    @EnvironmentObject private var model: AppModel

    @ViewBuilder
    var body: some View {
        if model.modelCapabilities.reasoningOptions.isEmpty {
            EmptyView()
        } else {
            Menu {
                Section("Reasoning") {
                    ForEach(model.modelCapabilities.reasoningOptions) { option in
                        Button {
                            model.setReasoning(option.id)
                        } label: {
                            if option.id == model.reasoningSelection {
                                Label(option.title, systemImage: "checkmark")
                            } else {
                                Text(option.title)
                            }
                        }
                    }
                }
                Divider()
                Text(selectedDetail)
            } label: {
                Label("Reasoning: \(model.reasoningTitle)", systemImage: "brain")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help(Text("Reasoning — \(selectedDetail)"))
        }
    }

    private var selectedDetail: String {
        model.modelCapabilities.reasoningOptions
            .first(where: { $0.id == model.reasoningSelection })?
            .detail ?? model.modelCapabilities.summary
    }
}

struct SpeedMenu: View {
    @EnvironmentObject private var settings: SettingsStore

    var body: some View {
        Menu {
            Section("Response speed") {
                ForEach(ResponseSpeed.allCases) { speed in
                    Button {
                        settings.speed = speed
                    } label: {
                        if speed == settings.speed {
                            Label(speed.title, systemImage: "checkmark")
                        } else {
                            Text(speed.title)
                        }
                    }
                }
            }
            Divider()
            Text(settings.speed.summary)
        } label: {
            Label("Response speed: \(settings.speed.title)", systemImage: "speedometer")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help(Text("Response speed — \(settings.speed.summary)"))
    }
}

struct ReasoningPicker: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Reasoning").font(.headline)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text(model.choice.display).font(.callout).foregroundStyle(.secondary)
            ForEach(model.modelCapabilities.reasoningOptions) { option in
                Button {
                    model.setReasoning(option.id)
                    dismiss()
                } label: {
                    HStack {
                        VStack(alignment: .leading) {
                            Text(option.title).fontWeight(.medium)
                            Text(option.detail).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if model.reasoningSelection == option.id {
                            Image(systemName: "checkmark").foregroundStyle(.tint)
                        }
                    }
                    .padding(6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(model.managedPolicy?.reasoning != nil)
            }
        }
        .padding(18)
        .frame(width: 390)
        .onChange(of: model.choice) { dismiss() }
    }
}

import AppKit
import SwiftUI

/// The search window behind Recent Dictations. A menu cannot hold a text
/// field, and an `NSWindow` made by hand never opens by itself at launch, which
/// a SwiftUI `Window` scene does before macOS 15.
enum HistoryWindow {
    private static var window: NSWindow?

    static func show() {
        let window = window ?? make()
        self.window = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private static func make() -> NSWindow {
        let window = NSWindow(contentViewController: NSHostingController(rootView: HistoryView()))
        window.title = "Dictations"
        window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 520, height: 460))
        window.center()
        window.setFrameAutosaveName("Dictations")
        return window
    }
}

struct HistoryView: View {
    @ObservedObject private var history = DictationHistory.shared
    @State private var query = ""
    @State private var selection: Set<UUID> = []
    @State private var copied = false
    @FocusState private var searching: Bool

    /// Every word has to be there, in any order, whatever the accents.
    static func matches(_ text: String, query: String) -> Bool {
        query.split(whereSeparator: \.isWhitespace).allSatisfy { word in
            text.range(of: word, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
    }

    var body: some View {
        let found = history.records.filter { Self.matches($0.text, query: query) }
        VStack(spacing: 0) {
            TextField("Search dictations", text: $query)
                .textFieldStyle(.roundedBorder)
                .focused($searching)
                .onSubmit { if let first = found.first { copy([first.id]) } }
                .padding(12)

            if found.isEmpty {
                ContentUnavailableView(
                    history.records.isEmpty ? "No dictations" : "No results for “\(query)”",
                    systemImage: history.records.isEmpty ? "waveform" : "magnifyingglass"
                )
                .frame(maxHeight: .infinity)
            } else {
                List(found, selection: $selection) { record in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(record.text)
                            .lineLimit(selection.contains(record.id) ? nil : 2)
                        Text(record.date.formatted(date: .abbreviated, time: .shortened))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 3)
                }
                .contextMenu(forSelectionType: UUID.self) { ids in
                    if !ids.isEmpty {
                        Button("Copy") { copy(ids) }
                        Button("Delete", role: .destructive) { history.remove(ids) }
                    }
                } primaryAction: { copy($0) }
                .onCopyCommand { [NSItemProvider(object: text(of: selection) as NSString)] }
                .onDeleteCommand { history.remove(selection) }
            }

            Divider()
            HStack {
                Text(copied ? "Copied" : "\(found.count) \(found.count == 1 ? "dictation" : "dictations")")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Delete", role: .destructive) { history.remove(shown(found)) }
                    .disabled(shown(found).isEmpty)
                Button("Copy") { copy(shown(found)) }
                    .disabled(shown(found).isEmpty)
            }
            .padding(12)
        }
        .frame(minWidth: 380, minHeight: 300)
        .onAppear { searching = true }
    }

    /// The selection without the rows the search has hidden: a button must not
    /// delete something that is not on screen.
    private func shown(_ found: [DictationRecord]) -> Set<UUID> {
        selection.intersection(found.map(\.id))
    }

    private func text(of ids: Set<UUID>) -> String {
        history.records.filter { ids.contains($0.id) }.map(\.text).joined(separator: "\n")
    }

    private func copy(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text(of: ids), forType: .string)
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
    }
}

/// Settings → General → History.
struct HistorySettingsSection: View {
    @ObservedObject private var history = DictationHistory.shared
    /// Custom is open: the field shows before its number is confirmed.
    @State private var editingCustom = false
    @State private var customCount = 200
    @State private var proposed: HistoryLimit?

    private static let presets = [10, 25, 50, 100]

    private enum Choice: Hashable {
        case untilQuit, preset(Int), custom, unlimited
    }

    private var choice: Choice {
        if editingCustom { return .custom }
        switch history.limit {
        case .untilQuit: return .untilQuit
        case .unlimited: return .unlimited
        case .last(let count): return Self.presets.contains(count) ? .preset(count) : .custom
        }
    }

    var body: some View {
        Section {
            Picker("Keep dictations", selection: Binding(get: { choice }, set: select)) {
                Text("Until you quit").tag(Choice.untilQuit)
                ForEach(Self.presets, id: \.self) { count in
                    Text("Last \(count)").tag(Choice.preset(count))
                }
                Text("Custom").tag(Choice.custom)
                Text("Unlimited").tag(Choice.unlimited)
            }
            if choice == .custom {
                LabeledContent("Number of dictations") {
                    HStack {
                        TextField("Number of dictations", value: $customCount, format: .number)
                            .labelsHidden()
                            .multilineTextAlignment(.trailing)
                            .frame(width: 80)
                            .onSubmit(applyCustom)
                        Button("Apply", action: applyCustom)
                            .disabled(customCount < 1 || history.limit == .last(customCount))
                    }
                }
            }
        } header: {
            Text("History")
        } footer: {
            Text("Sottovoce saves your dictations on this Mac in an encrypted file. You can find them in the menu, under Recent Dictations. Other apps on your Mac can read them with the history command. With “Until you quit”, Sottovoce saves nothing and shows only the last \(HistoryLimit.inMemory).")
        }
        .onAppear {
            if case .last(let count) = history.limit { customCount = count }
        }
        .alert(
            "Delete \(excess) \(excess == 1 ? "dictation" : "dictations")?",
            isPresented: Binding(get: { proposed != nil }, set: { if !$0 { proposed = nil } }),
            presenting: proposed
        ) { limit in
            Button("Delete", role: .destructive) { apply(limit) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("The new limit is lower than the number of saved dictations. Sottovoce will delete the oldest ones. You cannot undo this.")
        }
    }

    private var excess: Int { proposed.map(history.excess) ?? 0 }

    private func select(_ choice: Choice) {
        editingCustom = choice == .custom
        switch choice {
        case .untilQuit: propose(.untilQuit)
        case .preset(let count): propose(.last(count))
        case .unlimited: propose(.unlimited)
        case .custom: break
        }
    }

    private func applyCustom() {
        guard customCount >= 1 else { return }
        propose(.last(customCount))
    }

    private func propose(_ limit: HistoryLimit) {
        if history.excess(over: limit) > 0 {
            proposed = limit
        } else {
            apply(limit)
        }
    }

    private func apply(_ limit: HistoryLimit) {
        history.setLimit(limit)
        if case .last(let count) = limit { customCount = count }
        editingCustom = false
    }
}

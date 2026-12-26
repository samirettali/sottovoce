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
        let onScreen = shown(selection, in: found)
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
                .contextMenu(forSelectionType: UUID.self) { selected in
                    let ids = shown(selected, in: found)
                    if !ids.isEmpty {
                        Button("Copy") { copy(ids) }
                        Button("Delete", role: .destructive) { history.remove(ids) }
                    }
                } primaryAction: { copy(shown($0, in: found)) }
                .onCopyCommand {
                    let ids = shown(selection, in: found)
                    return ids.isEmpty ? [] : [NSItemProvider(object: text(of: ids) as NSString)]
                }
                .onDeleteCommand { history.remove(shown(selection, in: found)) }
            }

            Divider()
            HStack {
                Text(copied ? "Copied" : "\(found.count) \(found.count == 1 ? "dictation" : "dictations")")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Delete", role: .destructive) { history.remove(onScreen) }
                    .disabled(onScreen.isEmpty)
                Button("Copy") { copy(onScreen) }
                    .disabled(onScreen.isEmpty)
            }
            .padding(12)
        }
        .frame(minWidth: 380, minHeight: 300)
        .onAppear { searching = true }
    }

    /// The selection without the rows the search has hidden, which stay in it:
    /// nothing may delete a dictation that is not on screen.
    private func shown(_ ids: Set<UUID>, in found: [DictationRecord]) -> Set<UUID> {
        ids.intersection(found.map(\.id))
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
    @State private var proposed: Proposal?
    /// Goes up at every choice, so that a late answer to an earlier one leaves
    /// the controls alone.
    @State private var choices = 0

    private struct Proposal {
        let limit: HistoryLimit
        /// Nil when the file cannot be read, and so counted.
        let excess: Int?
    }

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
        .onAppear(perform: showLimitInForce)
        .alert(
            proposalTitle,
            isPresented: Binding(get: { proposed != nil }, set: { if !$0 { proposed = nil } }),
            presenting: proposed
        ) { proposal in
            Button("Delete", role: .destructive) {
                propose(proposal.limit, deleting: proposal.excess ?? .max)
            }
            Button("Cancel", role: .cancel, action: showLimitInForce)
        } message: { proposal in
            Text(proposal.excess == nil
                ? "Sottovoce cannot read the saved dictations now, so it does not know how many there are. You cannot undo this."
                : "The new limit is lower than the number of saved dictations. Sottovoce will delete the oldest ones. You cannot undo this.")
        }
    }

    private var proposalTitle: String {
        guard let excess = proposed?.excess else { return "Delete all the saved dictations?" }
        return "Delete \(excess) \(excess == 1 ? "dictation" : "dictations")?"
    }

    private func select(_ choice: Choice) {
        choices += 1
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

    private func propose(_ limit: HistoryLimit, deleting agreed: Int = 0) {
        choices += 1
        let mine = choices
        history.setLimit(limit, deleting: agreed) { change in
            guard mine == choices else { return }
            if case .unconfirmed(let excess) = change {
                proposed = Proposal(limit: limit, excess: excess)
            } else {
                showLimitInForce()
            }
        }
    }

    private func showLimitInForce() {
        if case .last(let count) = history.limit { customCount = count }
        editingCustom = false
    }
}

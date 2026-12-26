import AppKit

/// Everything on a pasteboard at one moment, every item in every type it
/// carries, so a picture, a file or styled text can be put back as it was.
struct PasteboardSnapshot {
    /// On restored content, the change count of the copy it comes from, so a
    /// clipboard history can tell a copy it has already seen from a new one.
    static var originType: NSPasteboard.PasteboardType { .init("com.samirettali.pasteboard-origin") }
    private static var transientType: NSPasteboard.PasteboardType { .init("org.nspasteboard.TransientType") }

    private let origin: Int
    private let items: [[(type: NSPasteboard.PasteboardType, data: Data)]]

    /// An application may render a type only when it is read, and the read
    /// blocks. Once `budget` seconds are spent, only the text, the file, the
    /// first type of each item and the markers are still read.
    init(of pasteboard: NSPasteboard, budget: TimeInterval = 0.3) {
        let deadline = ProcessInfo.processInfo.systemUptime + budget
        origin = pasteboard.changeCount
        items = (pasteboard.pasteboardItems ?? []).map { item in
            let types = item.types
            let needed = types.filter { $0 == types.first || Self.alwaysRead($0) }
            var data: [NSPasteboard.PasteboardType: Data] = [:]
            for type in needed { data[type] = item.data(forType: type) }
            for type in types where !needed.contains(type) {
                guard ProcessInfo.processInfo.systemUptime < deadline else { break }
                data[type] = item.data(forType: type)
            }
            return types.compactMap { type in data[type].map { (type, $0) } }
        }
    }

    private static func alwaysRead(_ type: NSPasteboard.PasteboardType) -> Bool {
        type == .string || type == .fileURL || type == originType
            || type.rawValue.hasPrefix("org.nspasteboard.")
            || type.rawValue == "org.chromium.source-url"
    }

    /// Marked transient, or clipboard managers would record the same copy
    /// again after every paste.
    func restore(to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        let restored = items.filter { !$0.isEmpty }.map { flavors in
            let item = NSPasteboardItem()
            for flavor in flavors { item.setData(flavor.data, forType: flavor.type) }
            return item
        }
        guard let first = restored.first else { return }
        if !first.types.contains(Self.transientType) {
            first.setString("", forType: Self.transientType)
            first.setString(String(origin), forType: Self.originType)
        }
        pasteboard.writeObjects(restored)
    }
}

/// Lends the pasteboard to a text for the length of a paste, then puts back
/// what was there. Loans may overlap: the original outlives all of them.
final class PasteboardLoan {
    private let pasteboard: NSPasteboard
    private var original: PasteboardSnapshot?
    private var lentChange = 0

    init(_ pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    /// What the user has on the pasteboard, also while a text is lent over it.
    func snapshot() -> PasteboardSnapshot {
        if let original, pasteboard.changeCount == lentChange { return original }
        return PasteboardSnapshot(of: pasteboard)
    }

    /// Returns the loan to hand to `giveBack`. The markers keep the text out
    /// of clipboard managers: it can be a password or a private dictation.
    func lend(_ text: String) -> Int {
        original = snapshot()
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        pasteboard.setString("", forType: .init("org.nspasteboard.TransientType"))
        pasteboard.setString("", forType: .init("org.nspasteboard.ConcealedType"))
        lentChange = pasteboard.changeCount
        return lentChange
    }

    /// Does nothing when a later loan has replaced this one, and leaves alone
    /// a copy made in the meantime.
    func giveBack(_ loan: Int) {
        guard loan == lentChange else { return }
        if pasteboard.changeCount == lentChange { original?.restore(to: pasteboard) }
        original = nil
    }
}

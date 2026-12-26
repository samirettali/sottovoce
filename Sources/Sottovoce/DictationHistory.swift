import AppKit
import CryptoKit
import Foundation
import Security

struct DictationRecord: Codable, Identifiable, Equatable {
    let id: UUID
    let text: String
    let date: Date

    init(text: String, date: Date = Date()) {
        id = UUID()
        self.text = text
        self.date = date
    }
}

/// How many dictations stay on disk. Stored as a number: 0 keeps them in
/// memory only, a negative one keeps them all.
enum HistoryLimit: Equatable {
    case untilQuit
    case last(Int)
    case unlimited

    /// What the menu can show when nothing is written to disk.
    static let inMemory = 20

    init(rawValue: Int) {
        self = rawValue == 0 ? .untilQuit : rawValue < 0 ? .unlimited : .last(rawValue)
    }

    var rawValue: Int {
        switch self {
        case .untilQuit: return 0
        case .last(let count): return count
        case .unlimited: return -1
        }
    }

    /// Most records this limit lets through.
    var capacity: Int {
        switch self {
        case .untilQuit: return Self.inMemory
        case .last(let count): return count
        case .unlimited: return .max
        }
    }

    var isOnDisk: Bool { self != .untilQuit }
}

/// The history file: JSON sealed with AES-GCM, newest first. The app and the
/// `history` command both write it, so every change reads it again under a
/// lock.
struct HistoryFile {
    enum Failure: LocalizedError {
        case unreadable, noKey

        var errorDescription: String? {
            switch self {
            case .unreadable: return "The dictation history cannot be decrypted."
            case .noKey: return "The Keychain did not return the key of the dictation history."
            }
        }
    }

    let url: URL
    /// Returns the key, making one when asked to and there is none.
    let key: (_ create: Bool) -> SymmetricKey?

    static let standard = HistoryFile(
        url: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Sottovoce/history.enc"),
        key: HistoryKey.load
    )

    var exists: Bool { FileManager.default.fileExists(atPath: url.path) }

    func read() throws -> [DictationRecord] {
        guard exists else { return [] }
        let data = try Data(contentsOf: url)
        guard let key = key(false) else { throw Failure.noKey }
        guard let box = try? AES.GCM.SealedBox(combined: data),
              let json = try? AES.GCM.open(box, using: key),
              let records = try? JSONDecoder().decode([DictationRecord].self, from: json)
        else { throw Failure.unreadable }
        return records
    }

    /// Throws rather than starting over when the file cannot be read: writing
    /// then would replace every dictation with the last one.
    @discardableResult
    func update(_ change: (inout [DictationRecord]) -> Void) throws -> [DictationRecord] {
        try locked {
            var records = try read()
            change(&records)
            // A new key never replaces the one an existing file needs.
            guard let key = key(!exists) else { throw Failure.noKey }
            guard let sealed = try AES.GCM.seal(JSONEncoder().encode(records), using: key).combined else {
                throw Failure.unreadable
            }
            try sealed.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return records
        }
    }

    func delete() throws {
        try locked {
            if exists { try FileManager.default.removeItem(at: url) }
        }
    }

    /// The lock is a file of its own: the history is replaced at every write,
    /// and a lock on the replaced file would hold nobody back.
    private func locked<T>(_ body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let descriptor = open(url.path + ".lock", O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else { throw CocoaError(.fileLocking) }
        return try body()
    }
}

private enum HistoryKey {
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.samirettali.sottovoce",
        kSecAttrAccount as String: "history-key",
    ]

    static func load(create: Bool) -> SymmetricKey? {
        var item: CFTypeRef?
        let status = SecItemCopyMatching(
            query.merging([kSecReturnData as String: true]) { $1 } as CFDictionary, &item
        )
        if status == errSecSuccess, let data = item as? Data { return SymmetricKey(data: data) }
        // Any other failure (a locked Keychain) is not a missing key.
        guard create, status == errSecItemNotFound else { return nil }

        let key = SymmetricKey(size: .bits256)
        let attributes: [String: Any] = [
            kSecAttrLabel as String: "Sottovoce dictation history",
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: key.withUnsafeBytes { Data($0) },
        ]
        let added = SecItemAdd(query.merging(attributes) { $1 } as CFDictionary, nil)
        return added == errSecSuccess ? key : nil
    }
}

/// The history as the app shows it, newest first. Main thread only; the file
/// is read and written on a queue of its own.
final class DictationHistory: ObservableObject {
    static let shared = DictationHistory()

    /// Posted by the `history` command after it changes the file.
    static let changedElsewhere = Notification.Name("com.samirettali.sottovoce.history-changed")

    @Published private(set) var records: [DictationRecord] = []
    @Published private(set) var limit: HistoryLimit
    var onError: ((String) -> Void)?

    private let file: HistoryFile
    private let store: (HistoryLimit) -> Void
    private let queue = DispatchQueue(label: "com.samirettali.sottovoce.history", qos: .utility)
    /// Dictations a failed write left out of the file. They stay on screen and
    /// go in with the next one.
    private var unsaved: [DictationRecord] = []

    init(
        file: HistoryFile = .standard,
        limit: HistoryLimit = Prefs.historyLimit,
        store: @escaping (HistoryLimit) -> Void = { Prefs.historyLimit = $0 }
    ) {
        self.file = file
        self.limit = limit
        self.store = store
    }

    func start() {
        DistributedNotificationCenter.default().addObserver(
            forName: Self.changedElsewhere, object: nil, queue: .main
        ) { [weak self] _ in self?.reload() }
        reload()
    }

    func reload() {
        guard limit.isOnDisk else { return }
        perform { try $0.read() }
    }

    func add(_ text: String) {
        let record = DictationRecord(text: text)
        let capacity = limit.capacity
        records = Array(([record] + records).prefix(capacity))
        guard limit.isOnDisk else { return }
        let new = [record] + unsaved
        perform {
            try $0.update { $0 = Array(Self.merged(new, $0).prefix(capacity)) }
        } done: { error in
            if let error {
                // Deleted while the write was under way.
                guard self.records.contains(record) else { return nil }
                self.unsaved = Self.merged([record], self.unsaved)
                return "\(error.localizedDescription) This dictation is not saved yet. Sottovoce will try again after the next one."
            }
            self.unsaved.removeAll { new.contains($0) }
            return nil
        }
    }

    func remove(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        records.removeAll { ids.contains($0.id) }
        unsaved.removeAll { ids.contains($0.id) }
        guard limit.isOnDisk else { return }
        perform { try $0.update { $0.removeAll { ids.contains($0.id) } } }
    }

    func clear() {
        records = []
        unsaved = []
        perform {
            try $0.delete()
            return nil
        }
    }

    /// Hands over how many dictations moving to `newLimit` would delete, or nil
    /// when the file cannot be read. Counted in the file: what is in memory may
    /// be less, when the Keychain was locked at launch or an earlier
    /// installation left the file behind.
    func excess(over newLimit: HistoryLimit, then: @escaping (Int?) -> Void) {
        let inMemory = records
        queue.async { [file] in
            let saved = try? file.read()
            DispatchQueue.main.async {
                then(saved.map { max(0, Self.merged(inMemory, $0).count - newLimit.capacity) })
            }
        }
    }

    func setLimit(_ newLimit: HistoryLimit) {
        guard newLimit != limit else { return }
        let old = limit
        let new = old.isOnDisk ? unsaved : records
        limit = newLimit
        store(newLimit)
        perform {
            guard newLimit.isOnDisk else {
                try $0.delete()
                return nil
            }
            return try $0.update { $0 = Array(Self.merged(new, $0).prefix(newLimit.capacity)) }
        } done: { error in
            if error == nil {
                self.unsaved.removeAll { new.contains($0) }
            } else if self.limit == newLimit {
                self.limit = old
                self.store(old)
            }
            return error?.localizedDescription
        }
    }

    /// Both lists in one, newest first.
    private static func merged(_ some: [DictationRecord], _ others: [DictationRecord]) -> [DictationRecord] {
        guard !some.isEmpty else { return others }
        let ids = Set(some.map(\.id))
        return (some + others.filter { !ids.contains($0.id) }).sorted { $0.date > $1.date }
    }

    /// Runs on the queue, in order, and shows what the file holds afterwards,
    /// nil when nothing is kept there. `done` returns the error to show.
    private func perform(
        _ work: @escaping (HistoryFile) throws -> [DictationRecord]?,
        done: @escaping (Error?) -> String? = { $0?.localizedDescription }
    ) {
        pending += 1
        queue.async { [file] in
            let result = Result { try work(file) }
            DispatchQueue.main.async {
                self.pending -= 1
                switch result {
                case .success(let saved):
                    _ = done(nil)
                    // A later change is already on screen and still to be
                    // written: this answer would undo it for a moment.
                    if self.pending == 0 {
                        self.records = saved.map { Self.merged(self.unsaved, $0) }
                            ?? Array(self.records.prefix(self.limit.capacity))
                    }
                case .failure(let error):
                    if let message = done(error) { self.onError?(message) }
                }
            }
        }
    }
    private var pending = 0
}

/// `Sottovoce history …`: the history for scripts and for Sottomano. It runs in
/// the app's own executable because the Keychain lets that signature read the
/// key without asking.
enum HistoryCommand {
    private static let usage = """
    usage: Sottovoce history list [--json]
           Sottovoce history remove <id>

    """

    static func run(_ arguments: [String]) -> Int32 {
        let file = HistoryFile.standard
        do {
            switch arguments {
            case [], ["list"]:
                for record in try file.read() {
                    print(plainLine(record))
                }
            case ["list", "--json"]:
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                FileHandle.standardOutput.write(try encoder.encode(file.read()))
            case let words where words.count == 2 && words[0] == "remove":
                guard let id = UUID(uuidString: words[1]) else { return fail("not an id: \(words[1])") }
                var found = false
                if file.exists {
                    try file.update { records in
                        found = records.contains { $0.id == id }
                        records.removeAll { $0.id == id }
                    }
                }
                guard found else { return fail("no dictation with id \(id)") }
                DistributedNotificationCenter.default().postNotificationName(
                    DictationHistory.changedElsewhere, object: nil, deliverImmediately: true
                )
            default:
                FileHandle.standardError.write(Data(usage.utf8))
                return 64
            }
            return 0
        } catch {
            return fail(error.localizedDescription)
        }
    }

    /// Id, date and text separated by tabs, always on one line.
    static func plainLine(_ record: DictationRecord) -> String {
        let text = record.text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\t", with: "\\t")
        return "\(record.id)\t\(record.date.formatted(.iso8601))\t\(text)"
    }

    private static func fail(_ message: String) -> Int32 {
        FileHandle.standardError.write(Data("Sottovoce: \(message)\n".utf8))
        return 1
    }
}

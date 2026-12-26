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
    func update(_ change: (inout [DictationRecord]) throws -> Void) throws -> [DictationRecord] {
        try locked {
            var records = try read()
            try change(&records)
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

    /// What became of a new limit.
    enum LimitChange: Equatable {
        case applied
        /// Nothing changed: the limit deletes this many dictations, nil when the
        /// file cannot be read and so counted, and the user has to agree first.
        case unconfirmed(Int?)
        case failed
    }

    private struct Unconfirmed: Error { let excess: Int? }

    /// Belongs to the queue, so every change starts from what the one before it
    /// really did. The published values are a copy for the interface.
    private struct State {
        var limit: HistoryLimit
        var records: [DictationRecord] = []
        /// Dictations a failed write left out of the file. They are in
        /// `records` too, and go in with the next write.
        var unsaved: [DictationRecord] = []
    }

    @Published private(set) var records: [DictationRecord] = []
    @Published private(set) var limit: HistoryLimit
    /// Changes the queue has not answered yet.
    private(set) var pending = 0
    var onError: ((String) -> Void)?

    private let file: HistoryFile
    private let store: (HistoryLimit) -> Void
    private let queue = DispatchQueue(label: "com.samirettali.sottovoce.history", qos: .utility)
    private var state: State

    init(
        file: HistoryFile = .standard,
        limit: HistoryLimit = Prefs.historyLimit,
        store: @escaping (HistoryLimit) -> Void = { Prefs.historyLimit = $0 }
    ) {
        self.file = file
        self.limit = limit
        self.store = store
        state = State(limit: limit)
    }

    func start() {
        DistributedNotificationCenter.default().addObserver(
            forName: Self.changedElsewhere, object: nil, queue: .main
        ) { [weak self] _ in self?.reload() }
        reload()
    }

    func reload() {
        perform { [file] state in
            guard state.limit.isOnDisk else { return }
            state.records = Self.merged(state.unsaved, try file.read())
        }
    }

    func add(_ text: String) {
        let record = DictationRecord(text: text)
        records = Array(([record] + records).prefix(limit.capacity))
        perform { [file] state in
            state.records = Array(Self.merged([record], state.records).prefix(state.limit.capacity))
            guard state.limit.isOnDisk else { return }
            state.unsaved.insert(record, at: 0)
            try Self.save(&state, to: file)
        } then: { error in
            guard let error else { return }
            self.onError?("\(error.localizedDescription) This dictation is not saved yet. Sottovoce will try again after the next one.")
        }
    }

    func remove(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        records.removeAll { ids.contains($0.id) }
        perform { [file] state in
            // These are in no file, so no failure can keep them.
            let inMemory = Set((state.limit.isOnDisk ? state.unsaved : state.records).map(\.id)).intersection(ids)
            state.unsaved.removeAll { inMemory.contains($0.id) }
            state.records.removeAll { inMemory.contains($0.id) }
            guard state.limit.isOnDisk, inMemory != ids else { return }
            try Self.save(&state, to: file, without: ids)
        }
    }

    func clear() {
        records = []
        perform { [file] state in
            try file.delete()
            state.records = []
            state.unsaved = []
        }
    }

    /// Applies a limit unless it deletes more dictations than the user agreed
    /// to: `.max` also accepts a file that cannot be read. They are counted in
    /// the file, by the same access that cuts it, because memory may hold less
    /// when the Keychain was locked at launch.
    func setLimit(
        _ newLimit: HistoryLimit, deleting agreed: Int = 0,
        then: @escaping (LimitChange) -> Void = { _ in }
    ) {
        perform { [file, store] state in
            guard newLimit != state.limit else { return }
            func cut(_ all: [DictationRecord]) throws -> [DictationRecord] {
                let excess = all.count - newLimit.capacity
                guard excess <= agreed else { throw Unconfirmed(excess: excess) }
                return Array(all.prefix(newLimit.capacity))
            }

            let records: [DictationRecord]
            if newLimit.isOnDisk {
                let new = state.limit.isOnDisk ? state.unsaved : state.records
                records = try file.update { $0 = try cut(Self.merged(new, $0)) }
            } else {
                if let saved = try? file.read() {
                    records = try cut(Self.merged(state.unsaved, saved))
                } else {
                    guard agreed == .max else { throw Unconfirmed(excess: nil) }
                    records = Array(state.records.prefix(newLimit.capacity))
                }
                try file.delete()
            }
            state = State(limit: newLimit, records: records)
            store(newLimit)
        } then: { error in
            switch error {
            case nil: then(.applied)
            case let error as Unconfirmed: then(.unconfirmed(error.excess))
            case let error?:
                self.onError?(error.localizedDescription)
                then(.failed)
            }
        }
    }

    private static func save(_ state: inout State, to file: HistoryFile, without ids: Set<UUID> = []) throws {
        let (unsaved, capacity) = (state.unsaved, state.limit.capacity)
        state.records = try file.update { saved in
            saved.removeAll { ids.contains($0.id) }
            saved = Array(merged(unsaved, saved).prefix(capacity))
        }
        state.unsaved = []
    }

    /// Both lists in one, newest first.
    private static func merged(_ some: [DictationRecord], _ others: [DictationRecord]) -> [DictationRecord] {
        guard !some.isEmpty else { return others }
        let ids = Set(some.map(\.id))
        return (some + others.filter { !ids.contains($0.id) }).sorted { $0.date > $1.date }
    }

    /// Runs on the queue, in order, then shows the outcome, failures included.
    private func perform(_ work: @escaping (inout State) throws -> Void, then: ((Error?) -> Void)? = nil) {
        pending += 1
        queue.async {
            var failure: Error?
            do { try work(&self.state) } catch { failure = error }
            let state = self.state
            DispatchQueue.main.async {
                self.pending -= 1
                if self.limit != state.limit { self.limit = state.limit }
                // A later change is already on screen and still to be made:
                // these records would undo it for a moment.
                if self.pending == 0 { self.records = state.records }
                if let then {
                    then(failure)
                } else if let failure {
                    self.onError?(failure.localizedDescription)
                }
            }
        }
    }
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

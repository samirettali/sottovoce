import CryptoKit
import XCTest
@testable import Sottovoce

final class DictationHistoryTests: XCTestCase {
    private var folder: URL!

    override func setUp() {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("sottovoce-\(UUID().uuidString)")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
    }

    private func file(key: SymmetricKey?) -> HistoryFile {
        HistoryFile(url: folder.appendingPathComponent("history.enc"), key: { _ in key })
    }

    func testRecordsComeBackAndTheTextIsNotOnDisk() throws {
        let file = file(key: SymmetricKey(size: .bits256))
        let record = DictationRecord(text: "due parole\ne una riga")
        try file.update { $0.insert(record, at: 0) }
        XCTAssertEqual(try file.read(), [record])
        XCTAssertNil(try Data(contentsOf: file.url).range(of: Data("parole".utf8)))
    }

    func testAFileThatCannotBeReadIsLeftAlone() throws {
        try file(key: SymmetricKey(size: .bits256)).update { $0 = [DictationRecord(text: "vecchia")] }
        let url = file(key: nil).url
        let before = try Data(contentsOf: url)

        XCTAssertThrowsError(try file(key: nil).update { $0 = [] })
        XCTAssertThrowsError(try file(key: SymmetricKey(size: .bits256)).update { $0 = [] })
        XCTAssertEqual(try Data(contentsOf: url), before)
    }

    func testConcurrentWritersLoseNothing() throws {
        let file = file(key: SymmetricKey(size: .bits256))
        DispatchQueue.concurrentPerform(iterations: 40) { index in
            try? file.update { $0.append(DictationRecord(text: "\(index)")) }
        }
        XCTAssertEqual(Set(try file.read().map(\.text)).count, 40)
    }

    func testLimitsSurviveBeingStored() {
        for limit in [HistoryLimit.untilQuit, .last(10), .last(333), .unlimited] {
            XCTAssertEqual(HistoryLimit(rawValue: limit.rawValue), limit)
        }
        XCTAssertFalse(HistoryLimit(rawValue: 0).isOnDisk)
    }

    func testSearchWantsEveryWordInAnyOrder() {
        XCTAssertTrue(HistoryView.matches("Perché il server è giù", query: "SERVER perche"))
        XCTAssertTrue(HistoryView.matches("qualsiasi", query: " "))
        XCTAssertFalse(HistoryView.matches("Perché il server è giù", query: "server su"))
    }

    func testAPlainLineStaysOnOneLine() {
        let line = HistoryCommand.plainLine(DictationRecord(text: "una\ndue\ttre"))
        XCTAssertEqual(line.components(separatedBy: "\t").count, 3)
        XCTAssertFalse(line.contains("\n"))
    }

    // MARK: - The list the app shows

    private let key = SymmetricKey(size: .bits256)

    /// Refuses the key as many times as asked, then gives it.
    private final class Keychain {
        var refusals: Int
        init(refusals: Int = 0) { self.refusals = refusals }
    }

    private final class Stored { var limit: HistoryLimit? }

    private func history(
        _ limit: HistoryLimit, keychain: Keychain = Keychain(), stored: Stored = Stored()
    ) -> DictationHistory {
        let file = HistoryFile(url: folder.appendingPathComponent("history.enc"), key: { [key] _ in
            guard keychain.refusals == 0 else {
                keychain.refusals -= 1
                return nil
            }
            return key
        })
        return DictationHistory(file: file, limit: limit, store: { stored.limit = $0 })
    }

    private func settle(_ history: DictationHistory) {
        let deadline = Date(timeIntervalSinceNow: 5)
        while history.pending > 0, Date() < deadline {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.005))
        }
        XCTAssertEqual(history.pending, 0)
    }

    private func change(
        _ history: DictationHistory, to limit: HistoryLimit, deleting agreed: Int = 0
    ) -> DictationHistory.LimitChange? {
        var result: DictationHistory.LimitChange?
        history.setLimit(limit, deleting: agreed) { result = $0 }
        settle(history)
        return result
    }

    private func seed(_ count: Int) throws {
        try file(key: key).update { records in
            records = (0..<count).map {
                DictationRecord(text: "old \($0)", date: Date(timeIntervalSinceNow: -100 - Double($0)))
            }
        }
    }

    private func saved() throws -> [String] { try file(key: key).read().map(\.text) }

    func testALowerLimitDeletesOnlyWhatWasAgreed() throws {
        try seed(12)
        // Never loaded: memory is empty, as after a launch with a locked Keychain.
        let history = history(.unlimited)
        XCTAssertEqual(change(history, to: .last(10)), .unconfirmed(2))
        XCTAssertEqual(change(history, to: .last(10), deleting: 1), .unconfirmed(2))
        XCTAssertEqual(try saved().count, 12)
        XCTAssertEqual(history.limit, .unlimited)
        XCTAssertEqual(change(history, to: .last(10), deleting: 2), .applied)
        XCTAssertEqual(try saved().count, 10)
        XCTAssertEqual(history.limit, .last(10))
    }

    func testRefusedLimitsLeaveNoTrace() throws {
        try seed(12)
        let stored = Stored()
        let history = history(.unlimited, keychain: Keychain(refusals: 2), stored: stored)
        var errors = 0
        history.onError = { _ in errors += 1 }
        history.setLimit(.last(5))
        history.setLimit(.last(10))
        history.add("new")
        settle(history)
        XCTAssertEqual(errors, 2)
        XCTAssertEqual(history.limit, .unlimited)
        XCTAssertNil(stored.limit)
        XCTAssertEqual(try saved().count, 13)
        XCTAssertEqual(history.records.count, 13)
    }

    func testTurningItOnKeepsAnEarlierFile() throws {
        try seed(1)
        let history = history(.untilQuit)
        history.add("new")
        XCTAssertEqual(change(history, to: .last(10)), .applied)
        XCTAssertEqual(try saved(), ["new", "old 0"])
        XCTAssertEqual(history.records.map(\.text), ["new", "old 0"])
    }

    func testADictationMadeWhileTurningItOnFailsStaysInMemory() {
        let history = history(.untilQuit, keychain: Keychain(refusals: 1))
        history.setLimit(.last(10))
        history.add("new")
        settle(history)
        XCTAssertEqual(history.limit, .untilQuit)
        XCTAssertEqual(history.records.map(\.text), ["new"])
        XCTAssertFalse(file(key: key).exists)
    }

    func testTurningItOffKeepsTheLastOnesInMemory() throws {
        try seed(15)
        let history = history(.unlimited)
        XCTAssertEqual(change(history, to: .untilQuit), .applied)
        XCTAssertEqual(history.records.count, 15)
        XCTAssertFalse(file(key: key).exists)

        history.add("new")
        settle(history)
        XCTAssertEqual(history.records.count, 16)
    }

    func testTurningItOffAsksAboutTheOthersAndAboutAFileItCannotRead() throws {
        try seed(25)
        XCTAssertEqual(change(history(.unlimited), to: .untilQuit), .unconfirmed(5))
        let locked = history(.unlimited, keychain: Keychain(refusals: 3))
        XCTAssertEqual(change(locked, to: .untilQuit), .unconfirmed(nil))
        XCTAssertEqual(change(locked, to: .untilQuit, deleting: 5), .unconfirmed(nil))
        XCTAssertEqual(try saved().count, 25)
        XCTAssertEqual(change(locked, to: .untilQuit, deleting: .max), .applied)
        XCTAssertFalse(file(key: key).exists)
    }

    func testADictationMadeWhileTurningItOffFailsIsSavedLater() throws {
        try seed(1)
        let manager = FileManager.default
        try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        defer { try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        let history = history(.last(10))
        history.setLimit(.untilQuit)
        history.add("first")
        settle(history)
        XCTAssertEqual(history.limit, .last(10))

        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        history.add("second")
        settle(history)
        XCTAssertEqual(try saved(), ["second", "first", "old 0"])
        XCTAssertEqual(history.records.map(\.text), ["second", "first", "old 0"])
    }

    func testAFailedSaveGoesInWithTheNextOne() throws {
        try seed(1)
        let history = history(.last(10), keychain: Keychain(refusals: 1))
        history.add("first")
        settle(history)
        XCTAssertEqual(history.records.map(\.text), ["first"])
        history.reload()
        settle(history)
        XCTAssertEqual(history.records.map(\.text), ["first", "old 0"])
        history.add("second")
        settle(history)
        XCTAssertEqual(try saved(), ["second", "first", "old 0"])
    }

    func testAnUnsavedDictationCanBeDeletedAndASavedOneComesBackOnFailure() throws {
        try seed(1)
        let keychain = Keychain()
        let history = history(.last(10), keychain: keychain)
        history.reload()
        settle(history)
        keychain.refusals = 2
        history.add("unsaved")
        settle(history)
        history.remove([history.records[0].id])
        settle(history)
        XCTAssertEqual(history.records.map(\.text), ["old 0"])
        history.remove([history.records[0].id])
        settle(history)
        XCTAssertEqual(history.records.map(\.text), ["old 0"])
        history.remove([history.records[0].id])
        settle(history)
        XCTAssertEqual(history.records, [])
        XCTAssertEqual(try saved(), [])
    }
}

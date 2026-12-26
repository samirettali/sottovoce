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

    private final class Keychain {
        var key: SymmetricKey?
        init(_ key: SymmetricKey?) { self.key = key }
    }

    private final class Stored { var limit: HistoryLimit? }

    private func history(_ keychain: Keychain, limit: HistoryLimit, stored: Stored = Stored()) -> DictationHistory {
        DictationHistory(
            file: HistoryFile(url: folder.appendingPathComponent("history.enc"), key: { _ in keychain.key }),
            limit: limit,
            store: { stored.limit = $0 }
        )
    }

    /// The file work is over once `excess`, last in the queue, has answered.
    private func settle(_ history: DictationHistory) {
        _ = excess(history, over: .unlimited)
    }

    private func excess(_ history: DictationHistory, over limit: HistoryLimit) -> Int? {
        let answered = expectation(description: "excess")
        var result: Int?
        history.excess(over: limit) { result = $0; answered.fulfill() }
        wait(for: [answered], timeout: 5)
        return result
    }

    private func seed(_ key: SymmetricKey, _ texts: [String]) throws {
        try file(key: key).update { records in
            records = texts.enumerated().map {
                DictationRecord(text: $1, date: Date(timeIntervalSinceNow: -100 - Double($0)))
            }
        }
    }

    func testTheExcessIsCountedInTheFile() throws {
        let key = SymmetricKey(size: .bits256)
        try seed(key, (0..<12).map(String.init))
        // Never loaded: memory is empty, as after a launch with a locked Keychain.
        XCTAssertEqual(excess(history(Keychain(key), limit: .unlimited), over: .last(10)), 2)
        XCTAssertNil(excess(history(Keychain(nil), limit: .unlimited), over: .last(10)))
    }

    func testTurningItOnKeepsAnEarlierFile() throws {
        let key = SymmetricKey(size: .bits256)
        try seed(key, ["old"])
        let history = history(Keychain(key), limit: .untilQuit)
        history.add("new")
        history.setLimit(.last(10))
        settle(history)
        XCTAssertEqual(try file(key: key).read().map(\.text), ["new", "old"])
        XCTAssertEqual(history.records.map(\.text), ["new", "old"])
    }

    func testALimitThatCannotBeAppliedIsPutBack() throws {
        try seed(SymmetricKey(size: .bits256), ["old"])
        let stored = Stored()
        let history = history(Keychain(nil), limit: .untilQuit, stored: stored)
        var errors = 0
        history.onError = { _ in errors += 1 }
        history.setLimit(.last(10))
        settle(history)
        XCTAssertEqual(history.limit, .untilQuit)
        XCTAssertEqual(stored.limit, .untilQuit)
        XCTAssertEqual(errors, 1)
    }

    func testAFailedSaveGoesInWithTheNextOne() throws {
        let key = SymmetricKey(size: .bits256)
        try seed(key, ["old"])
        let keychain = Keychain(nil)
        let history = history(keychain, limit: .last(10))
        history.add("first")
        settle(history)
        XCTAssertEqual(history.records.map(\.text), ["first"])

        keychain.key = key
        history.reload()
        settle(history)
        XCTAssertEqual(history.records.map(\.text), ["first", "old"])
        history.add("second")
        settle(history)
        XCTAssertEqual(try file(key: key).read().map(\.text), ["second", "first", "old"])
    }

    func testADictationMadeWhileTheFileIsDeletedStays() throws {
        let key = SymmetricKey(size: .bits256)
        let history = history(Keychain(key), limit: .last(10))
        history.add("before")
        settle(history)
        history.setLimit(.untilQuit)
        history.add("after")
        settle(history)
        XCTAssertEqual(history.records.map(\.text), ["after", "before"])
        XCTAssertFalse(file(key: key).exists)
    }
}

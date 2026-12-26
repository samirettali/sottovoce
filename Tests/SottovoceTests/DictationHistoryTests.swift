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
}

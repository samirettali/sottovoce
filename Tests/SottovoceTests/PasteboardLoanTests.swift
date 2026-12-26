import AppKit
import XCTest
@testable import Sottovoce

final class PasteboardLoanTests: XCTestCase {
    private let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    private let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    private var board: NSPasteboard!

    override func setUp() {
        board = .withUniqueName()
        board.clearContents()
    }

    override func tearDown() { board.releaseGlobally() }

    private func lendAndRestore() {
        let loan = PasteboardLoan(board)
        loan.giveBack(loan.lend("dictation"))
    }

    func testTextComesBackMarkedTransient() {
        board.setString("hello", forType: .string)
        lendAndRestore()
        XCTAssertEqual(board.string(forType: .string), "hello")
        XCTAssertEqual(board.types?.contains(transient), true)
    }

    func testPictureComesBack() throws {
        let image = NSImage(size: NSSize(width: 4, height: 4), flipped: false) { rect in
            NSColor.red.setFill()
            rect.fill()
            return true
        }
        board.writeObjects([image])
        let before = try XCTUnwrap(board.data(forType: .tiff))
        lendAndRestore()
        XCTAssertEqual(board.data(forType: .tiff), before)
        XCTAssertNil(board.string(forType: .string))
    }

    func testEveryFileComesBack() {
        let files = [URL(fileURLWithPath: "/etc/hosts"), URL(fileURLWithPath: "/etc/shells")]
        board.writeObjects(files.map { $0 as NSURL })
        lendAndRestore()
        XCTAssertEqual(board.readObjects(forClasses: [NSURL.self]) as? [URL], files)
    }

    func testConcealedMarkerSurvives() {
        board.setString("secret", forType: .string)
        board.setString("", forType: concealed)
        lendAndRestore()
        XCTAssertEqual(board.string(forType: .string), "secret")
        XCTAssertEqual(board.types?.contains(concealed), true)
    }

    func testEmptyClipboardStaysEmpty() {
        lendAndRestore()
        XCTAssertNil(board.string(forType: .string))
    }

    func testOverlappingLoansRestoreTheOriginal() {
        board.setString("original", forType: .string)
        let loan = PasteboardLoan(board)
        let first = loan.lend("one")
        let second = loan.lend("two")
        loan.giveBack(first)
        XCTAssertEqual(board.string(forType: .string), "two")
        loan.giveBack(second)
        XCTAssertEqual(board.string(forType: .string), "original")
    }

    func testACopyMadeDuringALoanWins() {
        board.setString("original", forType: .string)
        let loan = PasteboardLoan(board)
        let lent = loan.lend("one")
        board.clearContents()
        board.setString("newer", forType: .string)
        loan.giveBack(lent)
        XCTAssertEqual(board.string(forType: .string), "newer")
    }

    func testACopyMadeBetweenLoansBecomesTheOriginal() {
        board.setString("original", forType: .string)
        let loan = PasteboardLoan(board)
        _ = loan.lend("one")
        board.clearContents()
        board.setString("newer", forType: .string)
        loan.giveBack(loan.lend("two"))
        XCTAssertEqual(board.string(forType: .string), "newer")
    }
}

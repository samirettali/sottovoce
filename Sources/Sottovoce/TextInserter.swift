import AppKit
import CoreGraphics

/// Inserts text into the frontmost app, either by pasting (with clipboard
/// restore) or by synthesizing unicode keyboard events.
enum TextInserter {
    private static let loan = PasteboardLoan()

    static func insert(_ text: String, timing: InsertionTiming) {
        guard !text.isEmpty else { return }
        switch timing {
        case .onStop:
            enqueue(settle: pasteSettle) { paste(text) }
        case .whileSpeaking:
            enqueue {
                type(text)
                // Typing never touches the clipboard, so the preference has to
                // put the text there itself for the two timings to mean the
                // same thing.
                if Prefs.keepInClipboard { copy(text) }
            }
        }
    }

    /// A voice command's keystroke, synthesised like the ⌘V of a paste.
    static func press(_ command: KeyCommand) {
        enqueue {
            switch command {
            case .return: postKeystroke(keyCode: 36, flags: [])
            case .doubleReturn:
                postKeystroke(keyCode: 36, flags: [])
                postKeystroke(keyCode: 36, flags: [])
            case .tab: postKeystroke(keyCode: 48, flags: [])
            case .commandReturn: postKeystroke(keyCode: 36, flags: .maskCommand)
            }
        }
    }

    // MARK: - Ordering

    /// How long the target app gets to read the clipboard after a ⌘V. A paste
    /// posted sooner overwrites it first, and the target pastes the second
    /// text twice; a voice command in paste mode splits a dictation into
    /// text, key, text, which is exactly that.
    private static let pasteSettle: TimeInterval = 0.15
    private static var nextSlot = DispatchTime.now()
    private static var queue: [(run: () -> Void, settle: TimeInterval)] = []
    private static var drainScheduled = false

    /// Runs `operation` now when nothing is waiting for a paste to settle, and
    /// after it otherwise, in call order. Main thread only.
    private static func enqueue(settle: TimeInterval = 0, _ operation: @escaping () -> Void) {
        queue.append((operation, settle))
        drain()
    }

    private static func drain() {
        while !queue.isEmpty {
            if nextSlot > .now() {
                guard !drainScheduled else { return }
                drainScheduled = true
                DispatchQueue.main.asyncAfter(deadline: nextSlot) {
                    drainScheduled = false
                    drain()
                }
                return
            }
            let next = queue.removeFirst()
            next.run()
            if next.settle > 0 { nextSlot = .now() + next.settle }
        }
    }

    // MARK: - Paste

    private static func paste(_ text: String) {
        // Keeping it means there is nothing to restore: whatever was on the
        // clipboard before is deliberately gone.
        guard !Prefs.keepInClipboard else {
            copy(text)
            postKeystroke(keyCode: 9, flags: .maskCommand) // ⌘V
            return
        }

        let lent = loan.lend(text)
        postKeystroke(keyCode: 9, flags: .maskCommand) // ⌘V
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { loan.giveBack(lent) }
    }

    /// Deliberate copy: no transient markers, the point is for it to be kept.
    private static func copy(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    private static func postKeystroke(keyCode: CGKeyCode, flags: CGEventFlags) {
        let source = CGEventSource(stateID: .combinedSessionState)
        for keyDown in [true, false] {
            guard let event = CGEvent(
                keyboardEventSource: source, virtualKey: keyCode, keyDown: keyDown
            ) else { continue }
            event.flags = flags
            event.setIntegerValueField(.eventSourceUserData, value: HotkeyManager.syntheticEventMarker)
            event.post(tap: .cghidEventTap)
        }
    }

    // MARK: - Typing

    private static func type(_ text: String) {
        let source = CGEventSource(stateID: .combinedSessionState)
        let units = Array(text.utf16)
        // keyboardSetUnicodeString caps out around 20 UTF-16 units per event.
        let chunkSize = 20
        var index = 0
        while index < units.count {
            let end = min(index + chunkSize, units.count)
            var chunk = Array(units[index..<end])
            index = end

            for keyDown in [true, false] {
                guard let event = CGEvent(
                    keyboardEventSource: source, virtualKey: 0, keyDown: keyDown
                ) else { continue }
                event.flags = []
                event.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
                event.setIntegerValueField(.eventSourceUserData, value: HotkeyManager.syntheticEventMarker)
                event.post(tap: .cghidEventTap)
            }
            usleep(3000)
        }
    }
}

import AppKit
import AVFoundation
import Combine

/// Central state machine. Everything here runs on the main thread: the hotkey
/// tap lives on the main run loop, and audio/WebSocket callbacks hop to main.
final class AppState: ObservableObject {
    static let shared = AppState()

    enum Phase: Equatable {
        case idle
        case holdRecording   // key held down (push-to-talk)
        case pendingLock     // one short tap; waiting for the second to lock
        case lockedRecording // hands-free until double-tap
        case pendingUnlock   // one short tap while locked; waiting for the second
        case finishing       // draining final transcripts

        var isRecording: Bool {
            switch self {
            case .holdRecording, .pendingLock, .lockedRecording, .pendingUnlock: return true
            default: return false
            }
        }

        var isLocked: Bool {
            self == .lockedRecording || self == .pendingUnlock
        }
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var level: Float = 0
    @Published private(set) var previewText = ""
    @Published private(set) var sessionReady = false
    @Published private(set) var flashDone = false
    @Published private(set) var overlayPreview = false
    @Published private(set) var recordingStartedAt: Date?
    @Published private(set) var recordingEndedAt: Date?
    @Published private(set) var capturingHotkey = false
    @Published private(set) var hotkeyName = ""
    @Published var errorMessage: String?

    let hotkey = HotkeyManager()
    private let audio = AudioCapture()
    private let mediaPauser = MediaPauser()
    private var client: TranscriptionSession?
    private var overlay: OverlayController?

    private var keyDownTime: CFTimeInterval = 0
    private var ignoreNextKeyUp = false
    private var pendingTapWork: DispatchWorkItem?
    private var errorDismissWork: DispatchWorkItem?
    private var flashWork: DispatchWorkItem?
    private var previewWork: DispatchWorkItem?

    /// Transcript state for the current session.
    private var insertedText = ""
    /// Read once per dictation: the model and the way text goes in must agree
    /// even if the setting changes halfway.
    private var timing = InsertionTiming.onStop
    /// Text typed live from deltas for the current (uncommitted) item.
    private var itemTyped = ""
    /// The deltas of the current item as the provider sent them, before the
    /// vocabulary pipeline: the final transcript is compared against these.
    private var itemRaw = ""
    /// Unstable in-progress utterance (Gemini Live interims): preview only.
    private var interimText = ""
    /// Filler removal and replacement rules for the current session.
    private var pipeline: VocabularyPipeline?

    private let holdThreshold: CFTimeInterval = 0.30
    private let doubleTapWindow: CFTimeInterval = 0.40

    private init() {
        Prefs.registerDefaults()
        hotkeyName = KeyNames.name(for: Prefs.hotkeyKeyCode)
    }

    // MARK: - Bootstrap

    func bootstrap() {
        overlay = OverlayController()

        DictationHistory.shared.onError = { [weak self] in self?.showError($0) }
        DictationHistory.shared.start()

        hotkey.keyCode = Prefs.hotkeyKeyCode
        hotkey.onDown = { [weak self] in self?.hotkeyDown() }
        hotkey.onUp = { [weak self] in self?.hotkeyUp() }
        hotkey.onEscape = { [weak self] in
            guard let self, self.phase.isRecording else { return false }
            self.cancelSession()
            return true
        }
        hotkey.start()

        promptForPermissions()

        preloadLocalModelIfNeeded()

        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            self?.overlay?.reposition()
        }
    }

    private func promptForPermissions() {
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { _ in }
        }
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        AXIsProcessTrustedWithOptions(options)
    }

    // MARK: - Hotkey state machine

    private func now() -> CFTimeInterval { CACurrentMediaTime() }

    func hotkeyDown() {
        switch phase {
        case .idle:
            keyDownTime = now()
            startSession()

        case .pendingLock:
            // Second tap: lock hands-free mode.
            pendingTapWork?.cancel()
            pendingTapWork = nil
            ignoreNextKeyUp = true
            setPhase(.lockedRecording)

        case .lockedRecording:
            keyDownTime = now()

        case .pendingUnlock:
            // Second tap while locked: stop and insert.
            pendingTapWork?.cancel()
            pendingTapWork = nil
            ignoreNextKeyUp = true
            finishSession()

        case .holdRecording, .finishing:
            break
        }
    }

    func hotkeyUp() {
        if ignoreNextKeyUp {
            ignoreNextKeyUp = false
            return
        }
        let duration = now() - keyDownTime

        switch phase {
        case .holdRecording:
            if duration >= holdThreshold {
                finishSession()
            } else {
                // Quick tap: give the user a beat to tap again and lock;
                // otherwise it was accidental — discard.
                setPhase(.pendingLock)
                schedulePendingTap { [weak self] in self?.cancelSession() }
            }

        case .lockedRecording:
            if duration < holdThreshold {
                setPhase(.pendingUnlock)
                schedulePendingTap { [weak self] in self?.setPhase(.lockedRecording) }
            }

        default:
            break
        }
    }

    private func schedulePendingTap(_ action: @escaping () -> Void) {
        pendingTapWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.pendingTapWork = nil
            action()
        }
        pendingTapWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + doubleTapWindow, execute: work)
    }

    private func setPhase(_ newPhase: Phase) {
        phase = newPhase
    }

    // MARK: - Session lifecycle

    /// Brings the on-device models into memory ahead of time.
    ///
    /// Without this the first load happens inside `transcribe`, which for a
    /// batch provider runs *after* the user stops speaking — so the first
    /// dictation of every launch stalls with nothing on screen. Fire and
    /// forget: a failure here is not worth reporting, the dictation path
    /// retries and surfaces its own error.
    func preloadLocalModelIfNeeded() {
        guard Prefs.provider == .parakeet, ParakeetEngine.modelsDownloaded else { return }
        Task.detached(priority: .utility) {
            try? await ParakeetEngine.shared.prepare()
        }
    }

    private func startSession() {
        let provider = Prefs.provider
        let apiKey = KeychainStore.loadAPIKey(for: provider)
        if provider.requiresAPIKey, apiKey == nil {
            showError("Add your \(provider.displayName) API key in Settings (menu bar icon → Settings…).")
            return
        }
        if provider == .parakeet, !ParakeetEngine.modelsDownloaded {
            showError("Download the on-device model in Settings → Providers first.")
            return
        }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            promptForPermissions()
            showError("Sottovoce needs microphone access — grant it in System Settings.")
            return
        }

        // Overlaps a cold load with the user speaking, which hides most of it.
        // `loadTask` dedupes, so this costs nothing when already resident.
        preloadLocalModelIfNeeded()

        timing = Prefs.effectiveTiming
        insertedText = ""
        itemTyped = ""
        itemRaw = ""
        interimText = ""
        previewText = ""
        pipeline = Prefs.makeVocabularyPipeline(sentenceStart: true)
        sessionReady = false
        flashWork?.cancel()
        flashDone = false
        errorMessage = nil
        overlay?.reposition()

        // Non-nil for every provider that needs it — checked above.
        let key = apiKey ?? ""
        let client: TranscriptionSession
        switch provider {
        case .openai:
            var options = TranscriptionClient.Options.fromPrefs()
            options.prompt = composedContextPrompt()
            client = timing == .whileSpeaking
                ? TranscriptionClient(apiKey: key, options: options)
                : OpenAIBatchClient(apiKey: key, options: options)
        case .gemini:
            let languages = Prefs.languages
            let keywords = Prefs.transcriptionKeywords
            client = timing == .whileSpeaking
                ? GeminiLiveClient(apiKey: key, languages: languages, keywords: keywords)
                : GeminiClient(apiKey: key, languages: languages, keywords: keywords)
        case .parakeet:
            client = ParakeetClient(languageHint: Prefs.languages.first, keywords: Prefs.transcriptionKeywords)
        }
        self.client = client

        client.onReady = { [weak self, weak client] in
            guard let self, self.isCurrent(client) else { return }
            self.sessionReady = true
        }
        client.onDelta = { [weak self, weak client] delta in
            guard let self, self.isCurrent(client) else { return }
            self.handleDelta(delta)
        }
        client.onInterim = { [weak self, weak client] text in
            guard let self, self.isCurrent(client) else { return }
            self.interimText = text
            self.updatePreview()
        }
        client.onCompleted = { [weak self, weak client] transcript in
            guard let self, self.isCurrent(client) else { return }
            self.handleCompleted(transcript)
        }
        // Always the end of the session, also when it arrives just after the
        // hotkey is released: a live client then never calls `onFinished`.
        client.onError = { [weak self, weak client] message in
            guard let self, self.isCurrent(client) else { return }
            self.showError(message)
            self.teardownSession()
            self.keepInserted()
        }
        client.onFinished = { [weak self, weak client] in
            guard let self, self.isCurrent(client) else { return }
            self.completeFinish()
        }

        client.connect()

        do {
            try audio.start(
                onChunk: { [weak client] chunk in client?.sendAudio(chunk) },
                onLevel: { [weak self] level in
                    DispatchQueue.main.async {
                        guard let self else { return }
                        self.level = 0.35 * level + 0.65 * self.level
                    }
                }
            )
        } catch {
            client.cancel()
            self.client = nil
            showError(error.localizedDescription)
            return
        }

        audio.onInterrupted = { [weak self] in
            guard let self, self.phase.isRecording else { return }
            self.showError("The microphone became unavailable — dictation stopped.")
            self.client?.cancel()
            self.teardownSession()
            self.keepInserted()
        }
        if let notice = audio.deviceFallbackNotice {
            showError(notice)
        }

        if Prefs.pauseMediaWhileDictating {
            mediaPauser.pauseActivePlayers()
        }

        recordingStartedAt = Date()
        recordingEndedAt = nil
        setPhase(.holdRecording)
        Sounds.play("Pop")
    }

    /// A client can still answer after its session is over, when the next one
    /// may be running.
    private func isCurrent(_ client: TranscriptionSession?) -> Bool {
        client != nil && self.client === client
    }

    /// User context prompt plus light per-app context, so the model can adapt
    /// jargon and tone to where the text is going (e.g. code vs prose).
    private func composedContextPrompt() -> String {
        var parts: [String] = []
        let userPrompt = Prefs.transcriptionPrompt
        if !userPrompt.isEmpty {
            parts.append(userPrompt)
        }
        if let frontApp = NSWorkspace.shared.frontmostApplication?.localizedName {
            parts.append("The user is dictating into the macOS app \"\(frontApp)\".")
        }
        return parts.joined(separator: " ")
    }

    private func finishSession() {
        guard phase.isRecording else { return }
        audio.stop()
        level = 0
        recordingEndedAt = Date()
        setPhase(.finishing)
        Sounds.play("Tink")
        client?.finish()
    }

    private func completeFinish() {
        teardownSession()
        if keepInserted() {
            flashDone = true
            let work = DispatchWorkItem { [weak self] in self?.flashDone = false }
            flashWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
        }
    }

    /// Puts what reached the target app in the history, and on the clipboard
    /// when asked to. A dictation that ends with an error counts too: its text
    /// is already typed.
    @discardableResult
    private func keepInserted() -> Bool {
        let text = insertedText
        insertedText = ""
        guard !text.isEmpty else { return false }
        DictationHistory.shared.add(text)
        if Prefs.keepInClipboard { TextInserter.keep(text) }
        return true
    }

    private func cancelSession() {
        client?.cancel()
        teardownSession()
    }

    private func teardownSession() {
        // Left alone, it would change the phase of a session that is over.
        pendingTapWork?.cancel()
        pendingTapWork = nil
        mediaPauser.resumePausedPlayers()
        audio.stop()
        client = nil
        level = 0
        previewText = ""
        itemTyped = ""
        itemRaw = ""
        interimText = ""
        pipeline = nil
        sessionReady = false
        recordingStartedAt = nil
        recordingEndedAt = nil
        setPhase(.idle)
    }

    // MARK: - Transcript handling

    /// Only the live OpenAI model sends deltas. They are append-only, so they
    /// are typed into the frontmost app as they arrive, through the pipeline,
    /// which holds back what a rule could still change.
    private func handleDelta(_ delta: String) {
        itemRaw += delta
        if let pipeline {
            insert(pipeline.push(delta))
        }
        updatePreview()
    }

    private func handleCompleted(_ transcript: String) {
        guard phase.isRecording || phase == .finishing else { return }
        interimText = ""

        // Deltas were already typed; the final transcript should extend them —
        // type only the missing tail. If the model revised earlier text
        // instead, the typed text stands (we can't retro-edit).
        let raw = itemRaw
        itemRaw = ""
        if raw.isEmpty {
            insertSegment(transcript)
        } else if let pipeline {
            if transcript.hasPrefix(raw) {
                let tail = String(transcript.dropFirst(raw.count))
                if !tail.isEmpty {
                    insert(pipeline.push(tail))
                }
            }
            insert(pipeline.flush())
        }
        itemTyped = ""
        updatePreview()
    }

    private func insertSegment(_ transcript: String) {
        let segment = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !segment.isEmpty, let pipeline else { return }
        insert(pipeline.process(segment))
    }

    /// Insert what the pipeline released, in order. The first text of an item
    /// gets a joining space when the target text runs straight into it; later
    /// deltas carry their own spacing and may even split a word, so they are
    /// inserted verbatim.
    private func insert(_ events: [VocabularyEvent]) {
        for event in events {
            switch event {
            case .text(let text):
                var toInsert = text
                if itemTyped.isEmpty, needsJoiningSpace(before: text) {
                    toInsert = " " + text
                }
                TextInserter.insert(toInsert, timing: timing)
                itemTyped += toInsert
                insertedText += toInsert
            case .key(let key):
                TextInserter.press(key)
                // Recorded as its text so the preview and history show the
                // break and the next word gets no joining space.
                itemTyped += key.text
                insertedText += key.text
            }
        }
    }

    private func needsJoiningSpace(before text: String) -> Bool {
        guard let last = insertedText.last, let first = text.first else { return false }
        return !last.isWhitespace && !first.isWhitespace && !first.isPunctuation
    }

    private func updatePreview() {
        var combined = insertedText + (pipeline?.pending ?? "")
        if !interimText.isEmpty {
            combined += (combined.isEmpty ? "" : " ") + interimText
        }
        previewText = String(combined.suffix(120))
    }

    // MARK: - Errors

    func showError(_ message: String) {
        Sounds.play("Basso", volume: 0.3)
        errorMessage = message
        errorDismissWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.errorMessage = nil }
        errorDismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.5, execute: work)
    }

    // MARK: - Settings actions

    func beginHotkeyCapture() {
        guard !capturingHotkey else { return }
        capturingHotkey = true
        hotkey.beginCapture { [weak self] code in
            DispatchQueue.main.async {
                guard let self else { return }
                self.capturingHotkey = false
                guard let code else { return }
                Prefs.hotkeyKeyCode = code
                self.hotkey.keyCode = code
                self.hotkeyName = KeyNames.name(for: code)
            }
        }
    }

    func cancelHotkeyCapture() {
        guard capturingHotkey else { return }
        hotkey.cancelCapture()
    }

    func overlayPositionChanged() {
        overlay?.reposition()
        overlayPreview = true
        previewWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.overlayPreview = false }
        previewWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4, execute: work)
    }
}

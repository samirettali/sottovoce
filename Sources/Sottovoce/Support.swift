import AppKit
import SwiftUI
import Carbon.HIToolbox
import Security

// MARK: - Preferences

enum TranscriptionProvider: String, CaseIterable, Identifiable {
    case openai
    case gemini
    case parakeet

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .openai: return "OpenAI"
        case .gemini: return "Gemini"
        case .parakeet: return "On-device"
        }
    }

    /// Local providers have nothing to authenticate against.
    var requiresAPIKey: Bool { self != .parakeet }

    /// Whether there is a model that transcribes while the user speaks.
    var supportsLive: Bool { self != .parakeet }

    /// The model a dictation uses. Each cloud provider has two, and the live
    /// one costs more, so it is only used when the text goes in live.
    func modelName(for timing: InsertionTiming) -> String {
        switch (self, timing) {
        case (.openai, .whileSpeaking): return "gpt-live-transcribe"
        case (.openai, .onStop): return "gpt-transcribe"
        case (.gemini, .whileSpeaking): return "gemini-transcribe-live-1"
        case (.gemini, .onStop): return "gemini-transcribe-1"
        case (.parakeet, _): return "Parakeet Ultra"
        }
    }

    /// What the user will notice about that model, for Settings.
    func modelNote(for timing: InsertionTiming) -> String {
        switch (self, timing) {
        case (.gemini, .whileSpeaking):
            return "It writes exactly what you say, phrase by phrase."
        case (.gemini, .onStop):
            return "It cleans up the text and applies your spoken corrections. It also follows instructions: if you say “make it more formal”, it rewrites the text."
        case (_, .whileSpeaking):
            return "It writes word by word while you speak."
        case (_, .onStop):
            return "It writes the whole text when you stop."
        }
    }

    var keychainAccount: String {
        switch self {
        case .openai: return "openai-api-key"
        case .gemini: return "gemini-api-key"
        case .parakeet: return "parakeet-unused"
        }
    }

    struct Capabilities {
        /// How text lands in the target app while the user is speaking.
        let liveInsertion: String
        /// Multiple languages mixed within one dictation (code-switching).
        let codeSwitching: Bool
        /// How the Languages hint field is interpreted.
        let languageHints: String
        let keywords: Bool
        let contextPrompt: Bool
        let delayTuning: Bool
        let livePricing: String
        let stopPricing: String
    }

    var capabilities: Capabilities {
        switch self {
        case .openai:
            return Capabilities(
                liveInsertion: "Word by word",
                codeSwitching: true,
                languageHints: "Several or auto",
                keywords: true,
                contextPrompt: true,
                delayTuning: true,
                livePricing: "$0.017/min",
                stopPricing: "$0.0045/min"
            )
        case .gemini:
            return Capabilities(
                liveInsertion: "By phrase",
                codeSwitching: true,
                languageHints: "Several or auto",
                keywords: true,
                contextPrompt: false,
                delayTuning: false,
                livePricing: "$0.0064/min",
                stopPricing: "$0.0032/min"
            )
        case .parakeet:
            // Multilingual within its 25 European languages, but a language
            // hint only biases token filtering — it doesn't gate detection.
            return Capabilities(
                liveInsertion: "Not available",
                codeSwitching: true,
                languageHints: "One or auto",
                keywords: true,
                contextPrompt: false,
                delayTuning: false,
                livePricing: "Not available",
                stopPricing: "Free"
            )
        }
    }
}

enum PrefKey {
    static let provider = "provider"
    static let hotkeyKeyCode = "hotkeyKeyCode"
    static let overlayPosition = "overlayPosition"
    static let showIdleOverlay = "showIdleOverlay"
    static let microphonePriority = "microphonePriority"
    /// Replaced by `microphonePriority`; read once to seed it.
    static let legacyInputDeviceUID = "inputDeviceUID"
    static let insertionTiming = "insertionTiming"
    /// Replaced by `insertionTiming`; read once to seed it.
    static let legacyInsertionMethod = "insertionMethod"
    static let keepInClipboard = "keepInClipboard"
    static let playSounds = "playSounds"
    static let historyLimit = "historyLimit"
    static let pauseMediaWhileDictating = "pauseMediaWhileDictating"
    static let languages = "languages"
    static let transcriptionPrompt = "transcriptionPrompt"
    static let transcriptionKeywords = "transcriptionKeywords"
    static let transcriptionDelay = "transcriptionDelay"
    static let removeFillers = "removeFillers"
    static let fillerWords = "fillerWords"
    static let vocabularyRules = "vocabularyRules"
}

enum TranscriptionDelay: String, CaseIterable, Identifiable {
    case apiDefault = ""
    case minimal, low, medium, high, xhigh

    var id: String { rawValue }
    var label: String {
        switch self {
        case .apiDefault: return "Default"
        case .minimal: return "Minimal — fastest"
        case .low: return "Low"
        case .medium: return "Medium"
        case .high: return "High"
        case .xhigh: return "Extra high — most accurate"
        }
    }
}

/// When a dictation reaches the target app. It decides the model too, and how
/// the text goes in: typed while speaking, pasted in one go on stop.
enum InsertionTiming: String, CaseIterable, Identifiable {
    case whileSpeaking
    case onStop

    var id: String { rawValue }
    var label: String {
        switch self {
        case .whileSpeaking: return "While you speak"
        case .onStop: return "When you stop"
        }
    }

    /// What the settings of 0.4 amount to. Live and batch models were separate
    /// providers then, and `insertionMethod` ("type" or "paste") did not say
    /// when the text arrived.
    static func migrated(provider: String?, insertionMethod: String?) -> InsertionTiming {
        switch provider {
        case "geminiLive": return .whileSpeaking
        // These wrote at the end whatever the setting said.
        case "gemini", "groq", "fishAudio": return .onStop
        default: return insertionMethod == "paste" ? .onStop : .whileSpeaking
        }
    }
}

enum OverlayPosition: String, CaseIterable, Identifiable {
    case topLeft, topCenter, topRight
    case bottomLeft, bottomCenter, bottomRight

    var id: String { rawValue }

    var alignment: Alignment {
        switch self {
        case .topLeft: return .topLeading
        case .topCenter: return .top
        case .topRight: return .topTrailing
        case .bottomLeft: return .bottomLeading
        case .bottomCenter: return .bottom
        case .bottomRight: return .bottomTrailing
        }
    }

    var isTop: Bool {
        switch self {
        case .topLeft, .topCenter, .topRight: return true
        default: return false
        }
    }

    func origin(panelSize: CGSize, in visibleFrame: CGRect) -> CGPoint {
        let x: CGFloat
        switch self {
        case .topLeft, .bottomLeft:
            x = visibleFrame.minX
        case .topCenter, .bottomCenter:
            x = visibleFrame.midX - panelSize.width / 2
        case .topRight, .bottomRight:
            x = visibleFrame.maxX - panelSize.width
        }
        let y = isTop ? visibleFrame.maxY - panelSize.height : visibleFrame.minY
        return CGPoint(x: x, y: y)
    }
}

enum Prefs {
    static let defaults = UserDefaults.standard

    static func registerDefaults() {
        migrateInsertionMethod()
        defaults.register(defaults: [
            PrefKey.provider: TranscriptionProvider.openai.rawValue,
            PrefKey.hotkeyKeyCode: 61, // Right Option
            PrefKey.overlayPosition: OverlayPosition.bottomCenter.rawValue,
            PrefKey.showIdleOverlay: false,
            PrefKey.keepInClipboard: false,
            PrefKey.playSounds: true,
            PrefKey.pauseMediaWhileDictating: false,
            PrefKey.languages: "",
            PrefKey.transcriptionPrompt: "",
            PrefKey.transcriptionKeywords: "",
            PrefKey.transcriptionDelay: "",
            PrefKey.removeFillers: true,
            PrefKey.fillerWords: "ehm, uhm, um, uh",
            PrefKey.vocabularyRules: (try? JSONEncoder().encode(VocabularyRule.defaultCommands)) ?? Data("[]".utf8),
        ])
    }

    static var provider: TranscriptionProvider {
        get { TranscriptionProvider(rawValue: defaults.string(forKey: PrefKey.provider) ?? "") ?? .openai }
        set { defaults.set(newValue.rawValue, forKey: PrefKey.provider) }
    }

    static var hotkeyKeyCode: CGKeyCode {
        get { CGKeyCode(defaults.integer(forKey: PrefKey.hotkeyKeyCode)) }
        set { defaults.set(Int(newValue), forKey: PrefKey.hotkeyKeyCode) }
    }

    static var overlayPosition: OverlayPosition {
        get { OverlayPosition(rawValue: defaults.string(forKey: PrefKey.overlayPosition) ?? "") ?? .bottomCenter }
        set { defaults.set(newValue.rawValue, forKey: PrefKey.overlayPosition) }
    }

    /// Microphones in the order a dictation tries them, stored as JSON.
    /// `nil` until the list is first seeded — see
    /// `AudioDevices.resolvePreferredInput`.
    static var microphonePriority: [PreferredMicrophone]? {
        get {
            guard let data = defaults.data(forKey: PrefKey.microphonePriority) else { return nil }
            return try? JSONDecoder().decode([PreferredMicrophone].self, from: data)
        }
        set {
            guard let newValue, let data = try? JSONEncoder().encode(newValue) else {
                defaults.removeObject(forKey: PrefKey.microphonePriority)
                return
            }
            defaults.set(data, forKey: PrefKey.microphonePriority)
        }
    }

    /// The single microphone preference the priority list replaced: a UID,
    /// empty for the system default.
    static var legacyInputDeviceUID: String {
        defaults.string(forKey: PrefKey.legacyInputDeviceUID) ?? ""
    }

    static func removeLegacyInputDeviceUID() {
        defaults.removeObject(forKey: PrefKey.legacyInputDeviceUID)
    }

    /// The timing the user chose, kept while a provider that cannot follow it
    /// is active. A dictation uses `effectiveTiming`.
    static var insertionTiming: InsertionTiming {
        get { InsertionTiming(rawValue: defaults.string(forKey: PrefKey.insertionTiming) ?? "") ?? .whileSpeaking }
        set { defaults.set(newValue.rawValue, forKey: PrefKey.insertionTiming) }
    }

    static var effectiveTiming: InsertionTiming {
        provider.supportsLive ? insertionTiming : .onStop
    }

    /// Always leaves a stored value behind, so it runs once: from then on
    /// `gemini` names the provider and says nothing about the timing.
    private static func migrateInsertionMethod() {
        guard defaults.object(forKey: PrefKey.insertionTiming) == nil else { return }
        let oldProvider = defaults.string(forKey: PrefKey.provider)
        insertionTiming = .migrated(
            provider: oldProvider,
            insertionMethod: defaults.string(forKey: PrefKey.legacyInsertionMethod)
        )
        if oldProvider == "geminiLive" { provider = .gemini }
        defaults.removeObject(forKey: PrefKey.legacyInsertionMethod)
    }

    /// Whether a dictation stays on the clipboard once it has been inserted.
    /// Off, the clipboard is only borrowed by `paste` insertion and restored.
    static var keepInClipboard: Bool {
        get { defaults.bool(forKey: PrefKey.keepInClipboard) }
        set { defaults.set(newValue, forKey: PrefKey.keepInClipboard) }
    }

    static var historyLimit: HistoryLimit {
        get { HistoryLimit(rawValue: defaults.integer(forKey: PrefKey.historyLimit)) }
        set { defaults.set(newValue.rawValue, forKey: PrefKey.historyLimit) }
    }

    static var playSounds: Bool {
        get { defaults.bool(forKey: PrefKey.playSounds) }
        set { defaults.set(newValue, forKey: PrefKey.playSounds) }
    }

    static var pauseMediaWhileDictating: Bool {
        get { defaults.bool(forKey: PrefKey.pauseMediaWhileDictating) }
        set { defaults.set(newValue, forKey: PrefKey.pauseMediaWhileDictating) }
    }

    /// Optional comma-separated ISO language hints, e.g. "en, it".
    static var languages: [String] {
        get {
            (defaults.string(forKey: PrefKey.languages) ?? "")
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                .filter { !$0.isEmpty }
        }
        set { defaults.set(newValue.joined(separator: ", "), forKey: PrefKey.languages) }
    }

    /// Optional free-text context for the transcription (recording setting, topic…).
    static var transcriptionPrompt: String {
        get { (defaults.string(forKey: PrefKey.transcriptionPrompt) ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        set { defaults.set(newValue, forKey: PrefKey.transcriptionPrompt) }
    }

    /// Optional comma-separated literal terms (product names, acronyms…).
    /// The API forbids `<`, `>` and newlines inside keywords.
    static var transcriptionKeywords: [String] {
        get {
            (defaults.string(forKey: PrefKey.transcriptionKeywords) ?? "")
                .split(separator: ",")
                .map {
                    $0.trimmingCharacters(in: .whitespacesAndNewlines)
                        .replacingOccurrences(of: "<", with: "")
                        .replacingOccurrences(of: ">", with: "")
                }
                .filter { !$0.isEmpty }
        }
        set { defaults.set(newValue.joined(separator: ", "), forKey: PrefKey.transcriptionKeywords) }
    }

    /// Latency/quality trade-off; empty string means the API default.
    static var transcriptionDelay: TranscriptionDelay {
        get { TranscriptionDelay(rawValue: defaults.string(forKey: PrefKey.transcriptionDelay) ?? "") ?? .apiDefault }
        set { defaults.set(newValue.rawValue, forKey: PrefKey.transcriptionDelay) }
    }

    static var removeFillers: Bool {
        get { defaults.bool(forKey: PrefKey.removeFillers) }
        set { defaults.set(newValue, forKey: PrefKey.removeFillers) }
    }

    /// Comma-separated words dropped from the transcript when `removeFillers` is on.
    static var fillerWords: [String] {
        get {
            (defaults.string(forKey: PrefKey.fillerWords) ?? "")
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }
        set { defaults.set(newValue.joined(separator: ", "), forKey: PrefKey.fillerWords) }
    }

    /// Replacement rules, stored as JSON. Rules with an empty phrase are
    /// unfinished rows in Settings and are skipped here.
    static var vocabularyRules: [VocabularyRule] {
        get {
            guard let data = defaults.data(forKey: PrefKey.vocabularyRules),
                  let rules = try? JSONDecoder().decode([VocabularyRule].self, from: data) else { return [] }
            return rules
        }
        set {
            guard let data = try? JSONEncoder().encode(newValue) else { return }
            defaults.set(data, forKey: PrefKey.vocabularyRules)
        }
    }

    /// The pipeline for one dictation, built from the current preferences.
    static func makeVocabularyPipeline(sentenceStart: Bool) -> VocabularyPipeline {
        VocabularyPipeline(
            rules: vocabularyRules.filter { !$0.phrase.trimmingCharacters(in: .whitespaces).isEmpty },
            fillers: removeFillers ? fillerWords : [],
            sentenceStart: sentenceStart
        )
    }
}

// MARK: - Keychain

enum KeychainStore {
    private static let service = "com.samirettali.sottovoce"

    private static func baseQuery(for provider: TranscriptionProvider) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: provider.keychainAccount,
        ]
    }

    static func loadAPIKey(for provider: TranscriptionProvider) -> String? {
        var query = baseQuery(for: provider)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let key = String(data: data, encoding: .utf8)
        else { return nil }
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func saveAPIKey(_ key: String, for provider: TranscriptionProvider) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            deleteAPIKey(for: provider)
            return
        }
        // Delete + add instead of update-in-place: recreating the item makes
        // the current app its owner, so reads never prompt. An update would
        // keep the ACL of whichever (possibly older-signed) build created it.
        deleteAPIKey(for: provider)
        var query = baseQuery(for: provider)
        query[kSecValueData as String] = Data(trimmed.utf8)
        SecItemAdd(query as CFDictionary, nil)
    }

    static func deleteAPIKey(for provider: TranscriptionProvider) {
        SecItemDelete(baseQuery(for: provider) as CFDictionary)
    }
}

// MARK: - Sounds

enum Sounds {
    static func play(_ name: String, volume: Float = 0.4) {
        guard Prefs.playSounds else { return }
        guard let sound = NSSound(named: NSSound.Name(name)) else { return }
        sound.volume = volume
        sound.play()
    }
}

// MARK: - Key names

enum KeyNames {
    static let modifierMasks: [CGKeyCode: CGEventFlags] = [
        54: .maskCommand, 55: .maskCommand,
        56: .maskShift, 60: .maskShift,
        58: .maskAlternate, 61: .maskAlternate,
        59: .maskControl, 62: .maskControl,
        63: .maskSecondaryFn,
    ]

    static func isModifier(_ code: CGKeyCode) -> Bool {
        modifierMasks[code] != nil
    }

    private static let special: [CGKeyCode: String] = [
        36: "Return", 48: "Tab", 49: "Space", 51: "Delete", 53: "Esc",
        54: "Right ⌘", 55: "Left ⌘",
        56: "Left ⇧", 60: "Right ⇧",
        58: "Left ⌥", 61: "Right ⌥",
        59: "Left ⌃", 62: "Right ⌃",
        63: "fn",
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6",
        98: "F7", 100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12",
        105: "F13", 107: "F14", 113: "F15", 106: "F16", 64: "F17",
        79: "F18", 80: "F19", 90: "F20",
        123: "←", 124: "→", 125: "↓", 126: "↑",
        116: "Page Up", 121: "Page Down", 115: "Home", 119: "End",
        117: "Fwd Delete", 71: "Clear", 76: "Enter",
    ]

    static func name(for code: CGKeyCode) -> String {
        if let name = special[code] { return name }
        if let char = layoutCharacter(for: code) { return char }
        return "Key \(code)"
    }

    private static func layoutCharacter(for code: CGKeyCode) -> String? {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let layoutPtr = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
        else { return nil }
        let layoutData = Unmanaged<CFData>.fromOpaque(layoutPtr).takeUnretainedValue() as Data

        var deadKeyState: UInt32 = 0
        var chars = [UniChar](repeating: 0, count: 4)
        var length = 0
        let status = layoutData.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) -> OSStatus in
            guard let layout = buffer.bindMemory(to: UCKeyboardLayout.self).baseAddress else {
                return OSStatus(paramErr)
            }
            return UCKeyTranslate(
                layout, UInt16(code), UInt16(kUCKeyActionDisplay), 0,
                UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysBit),
                &deadKeyState, chars.count, &length, &chars
            )
        }
        guard status == noErr, length > 0 else { return nil }
        let result = String(utf16CodeUnits: chars, count: length)
        return result.isEmpty ? nil : result.uppercased()
    }
}

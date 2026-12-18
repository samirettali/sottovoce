import AVFoundation
import Combine
import CoreAudio
import Foundation

/// A Core Audio input device.
///
/// Identified by its UID, not by its `AudioDeviceID`: the numeric id is handed
/// out by Core Audio at runtime and is reassigned across reboots and
/// reconnections, so storing it in a preference would silently start pointing
/// at a different microphone. The UID is stable for a given piece of hardware
/// on a given port.
struct AudioInputDevice: Identifiable, Hashable {
    let uid: String
    /// Independent of the port, unlike the UID of a USB device without a
    /// serial number, which embeds its location id.
    let modelUID: String?
    let name: String
    var id: String { uid }
}

/// One entry of the microphone priority list in Settings.
struct PreferredMicrophone: Codable, Hashable, Identifiable {
    var uid: String
    var modelUID: String?
    var name: String
    var id: String { uid }

    init(uid: String, modelUID: String?, name: String) {
        self.uid = uid
        self.modelUID = modelUID
        self.name = name
    }

    init(_ device: AudioInputDevice) {
        self.init(uid: device.uid, modelUID: device.modelUID, name: device.name)
    }
}

/// Picks the microphone to dictate with: the first connected entry of the
/// list the user built in Settings, or the system default when none is.
/// Pure, so it can be tested without hardware.
enum MicrophonePriority {
    struct Resolution: Equatable {
        /// The list with UIDs and names refreshed from the connected devices.
        /// The caller stores it when it changed.
        var list: [PreferredMicrophone]
        /// `nil` when no entry is connected: the system default applies.
        var chosen: AudioInputDevice?
        /// The devices the list was resolved against.
        var connected: [AudioInputDevice]
    }

    /// Matches by UID first, then by model among the devices no other entry
    /// claimed: a USB microphone without a serial number gets a new UID on
    /// another port, and would otherwise stay "not connected" for good. A
    /// model match adopts the new UID.
    static func resolve(list: [PreferredMicrophone], connected: [AudioInputDevice]) -> Resolution {
        var list = list
        var matched = [AudioInputDevice?](repeating: nil, count: list.count)
        var claimed = Set<String>()

        for (index, entry) in list.enumerated() {
            if let device = connected.first(where: { $0.uid == entry.uid && !claimed.contains($0.uid) }) {
                matched[index] = device
                claimed.insert(device.uid)
            }
        }
        for (index, entry) in list.enumerated() where matched[index] == nil {
            guard let model = entry.modelUID,
                  let device = connected.first(where: { $0.modelUID == model && !claimed.contains($0.uid) })
            else { continue }
            matched[index] = device
            claimed.insert(device.uid)
        }
        for (index, device) in matched.enumerated() {
            if let device { list[index] = PreferredMicrophone(device) }
        }
        return Resolution(list: list, chosen: matched.lazy.compactMap { $0 }.first, connected: connected)
    }

    /// The first list, from the single microphone that could be picked before
    /// the list existed; empty when that was the system default.
    static func seed(legacyUID: String, connected: [AudioInputDevice]) -> [PreferredMicrophone] {
        guard !legacyUID.isEmpty else { return [] }
        return [
            connected.first { $0.uid == legacyUID }.map(PreferredMicrophone.init)
                ?? PreferredMicrophone(uid: legacyUID, modelUID: nil, name: "Previously selected microphone"),
        ]
    }
}

enum AudioDevices {
    /// Every input-capable device, in the order Core Audio reports them.
    /// Private aggregates are left out: `AVAudioEngine` creates one per
    /// process (`CADefaultDeviceAggregate-<pid>-0`) and it is no microphone.
    static func inputs() -> [AudioInputDevice] {
        allDeviceIDs().compactMap { id in
            guard hasInput(id), !isPrivateAggregate(id), let uid = uid(of: id), let name = name(of: id) else { return nil }
            return AudioInputDevice(uid: uid, modelUID: modelUID(of: id), name: name)
        }
    }

    static func systemDefaultInputID() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id
        )
        guard status == noErr, id != AudioDeviceID(kAudioObjectUnknown) else { return nil }
        return id
    }

    /// Resolves a stored UID back to the ephemeral id the audio unit wants.
    /// `nil` means the device isn't currently attached.
    static func deviceID(uid wanted: String) -> AudioDeviceID? {
        allDeviceIDs().first { hasInput($0) && uid(of: $0) == wanted }
    }

    /// Applies the priority list to what is connected right now and stores
    /// the refreshed list. Seeds the list on first use, from the single
    /// microphone preference it replaced.
    @discardableResult
    static func resolvePreferredInput() -> MicrophonePriority.Resolution {
        let connected = inputs()
        let stored = Prefs.microphonePriority
        let resolution = MicrophonePriority.resolve(
            list: stored ?? MicrophonePriority.seed(legacyUID: Prefs.legacyInputDeviceUID, connected: connected),
            connected: connected
        )
        if resolution.list != stored {
            Prefs.microphonePriority = resolution.list
        }
        Prefs.removeLegacyInputDeviceUID()
        return resolution
    }

    /// Points an input audio unit at the first connected microphone of the
    /// priority list. Returns a message to surface when the audio unit
    /// refused it; `nil` when all is well.
    ///
    /// Must be called before anything reads the node's format: the format
    /// belongs to the device, so reading it first describes the wrong one.
    /// The device is always set explicitly, even when it falls back to the
    /// system default: the audio unit remembers the last device it was given.
    @discardableResult
    static func applyPreferredInput(to unit: AUAudioUnit) -> String? {
        let chosen = resolvePreferredInput().chosen
        guard let target = chosen.flatMap({ deviceID(uid: $0.uid) }) ?? systemDefaultInputID() else {
            return nil
        }
        do {
            try unit.setDeviceID(target)
        } catch {
            return "Could not use the selected microphone — using the system default."
        }
        return nil
    }
}

// MARK: - Core Audio plumbing

private extension AudioDevices {
    static func allDeviceIDs() -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size
        ) == noErr else { return [] }

        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard !ids.isEmpty else { return [] }
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids
        ) == noErr else { return [] }
        return ids
    }

    /// Output-only devices answer with an empty input stream configuration,
    /// which is how they're told apart from microphones.
    static func hasInput(_ id: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else {
            return false
        }
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw) == noErr else {
            return false
        }
        let buffers = UnsafeMutableAudioBufferListPointer(
            raw.assumingMemoryBound(to: AudioBufferList.self)
        )
        return buffers.contains { $0.mNumberChannels > 0 }
    }

    /// These properties follow Core Foundation's copy semantics — the string
    /// comes back retained, hence `takeRetainedValue`.
    static func string(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr else {
            return nil
        }
        return value?.takeRetainedValue() as String?
    }

    static func uid(of id: AudioDeviceID) -> String? { string(id, kAudioDevicePropertyDeviceUID) }
    static func name(of id: AudioDeviceID) -> String? { string(id, kAudioObjectPropertyName) }
    static func modelUID(of id: AudioDeviceID) -> String? { string(id, kAudioDevicePropertyModelUID) }

    static func isPrivateAggregate(_ id: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &transport) == noErr,
              transport == kAudioDeviceTransportTypeAggregate else { return false }

        address.mSelector = kAudioAggregateDevicePropertyComposition
        var composition: Unmanaged<CFDictionary>?
        size = UInt32(MemoryLayout<Unmanaged<CFDictionary>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &composition) == noErr,
              let dictionary = composition?.takeRetainedValue() as? [String: Any] else { return false }
        return (dictionary[kAudioAggregateDeviceIsPrivateKey] as? NSNumber)?.boolValue ?? false
    }
}

// MARK: - Live list for Settings

/// Keeps the microphone list fresh while Settings is open. Core Audio
/// notifies on devices appearing and disappearing, so the list and the
/// microphone in use don't go stale when AirPods connect halfway through.
@MainActor
final class AudioInputDeviceList: ObservableObject {
    @Published private(set) var priority: [PreferredMicrophone] = []
    /// Connected microphones not in the list, for the Add menu.
    @Published private(set) var available: [AudioInputDevice] = []
    @Published private(set) var connectedUIDs: Set<String> = []
    /// The microphone a dictation started now would use; `nil` for the
    /// system default.
    @Published private(set) var activeUID: String?

    private var address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    private var listener: AudioObjectPropertyListenerBlock?
    private var pendingRefresh: DispatchWorkItem?

    init() {
        refresh()
        // A USB device arrives as a burst of notifications while it
        // enumerates, and starting an engine in the middle of that burst can
        // spin inside AVFAudio; refresh once it has gone quiet.
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            MainActor.assumeIsolated { self?.scheduleRefresh() }
        }
        if AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, DispatchQueue.main, block
        ) == noErr {
            listener = block
        }
    }

    deinit {
        // deinit isn't main-actor isolated; the listener block only touches
        // Core Audio, which is thread-safe for removal.
        pendingRefresh?.cancel()
        guard let listener else { return }
        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, DispatchQueue.main, listener
        )
    }

    private func scheduleRefresh() {
        pendingRefresh?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.refresh() }
        pendingRefresh = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    func refresh() {
        let resolution = AudioDevices.resolvePreferredInput()
        let listed = Set(resolution.list.map(\.uid))
        priority = resolution.list
        available = resolution.connected.filter { !listed.contains($0.uid) }
        connectedUIDs = Set(resolution.connected.map(\.uid))
        activeUID = resolution.chosen?.uid
    }

    func add(_ device: AudioInputDevice) {
        save(priority + [PreferredMicrophone(device)])
    }

    func remove(_ microphone: PreferredMicrophone) {
        save(priority.filter { $0.uid != microphone.uid })
    }

    /// Moves an entry one place up (`-1`) or down (`+1`).
    func move(_ microphone: PreferredMicrophone, by offset: Int) {
        guard let index = priority.firstIndex(of: microphone),
              priority.indices.contains(index + offset) else { return }
        var list = priority
        list.swapAt(index, index + offset)
        save(list)
    }

    private func save(_ list: [PreferredMicrophone]) {
        Prefs.microphonePriority = list
        refresh()
    }
}

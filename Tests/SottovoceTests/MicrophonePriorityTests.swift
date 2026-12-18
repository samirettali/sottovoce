import XCTest
@testable import Sottovoce

final class MicrophonePriorityTests: XCTestCase {
    private let tonor = AudioInputDevice(uid: "usb:tonor:1120000:2", modelUID: "TONOR:0D8C:016C", name: "TONOR")
    private let builtIn = AudioInputDevice(uid: "BuiltInMicrophoneDevice", modelUID: "Digital Mic", name: "MacBook Pro Microphone")
    private let airPods = AudioInputDevice(uid: "bt:airpods", modelUID: "AirPods", name: "AirPods")

    private func entries(_ devices: AudioInputDevice...) -> [PreferredMicrophone] {
        devices.map(PreferredMicrophone.init)
    }

    func testFirstConnectedEntryWins() {
        let list = entries(tonor, builtIn)
        XCTAssertEqual(MicrophonePriority.resolve(list: list, connected: [builtIn, tonor]).chosen, tonor)
        XCTAssertEqual(MicrophonePriority.resolve(list: list, connected: [builtIn]).chosen, builtIn)
    }

    func testDisconnectedEntryKeepsItsPlace() {
        let resolution = MicrophonePriority.resolve(list: entries(tonor, builtIn), connected: [builtIn])
        XCTAssertEqual(resolution.list, entries(tonor, builtIn))
    }

    func testMicrophonesOutsideTheListAreNeverAddedOrChosen() {
        let resolution = MicrophonePriority.resolve(list: entries(tonor, builtIn), connected: [airPods, builtIn])
        XCTAssertEqual(resolution.list, entries(tonor, builtIn))
        XCTAssertEqual(resolution.chosen, builtIn)
    }

    func testNoListedMicrophoneConnectedFallsBackToTheSystemDefault() {
        XCTAssertNil(MicrophonePriority.resolve(list: entries(tonor), connected: [airPods, builtIn]).chosen)
    }

    func testSameModelOnAnotherPortIsRecognised() {
        let moved = AudioInputDevice(uid: "usb:tonor:2220000:2", modelUID: tonor.modelUID, name: "TONOR")
        let resolution = MicrophonePriority.resolve(list: entries(tonor, builtIn), connected: [builtIn, moved])
        XCTAssertEqual(resolution.chosen, moved)
        XCTAssertEqual(resolution.list, entries(moved, builtIn))
    }

    func testModelMatchNeverTakesADeviceWithItsOwnEntry() {
        let second = AudioInputDevice(uid: "usb:tonor:3330000:2", modelUID: tonor.modelUID, name: "TONOR")
        let resolution = MicrophonePriority.resolve(list: entries(tonor, builtIn, second), connected: [builtIn, second])
        XCTAssertEqual(resolution.chosen, builtIn)
        XCTAssertEqual(resolution.list, entries(tonor, builtIn, second))
    }

    func testSeedKeepsOnlyThePreviousChoice() {
        XCTAssertEqual(MicrophonePriority.seed(legacyUID: tonor.uid, connected: [airPods, tonor, builtIn]), entries(tonor))
    }

    func testSeedWithoutAPreviousChoiceIsEmpty() {
        XCTAssertEqual(MicrophonePriority.seed(legacyUID: "", connected: [airPods, builtIn]), [])
    }

    func testSeedKeepsADisconnectedPreviousChoice() {
        XCTAssertEqual(MicrophonePriority.seed(legacyUID: tonor.uid, connected: [builtIn]).map(\.uid), [tonor.uid])
    }
}

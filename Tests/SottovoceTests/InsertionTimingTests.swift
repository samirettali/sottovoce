import AVFoundation
import XCTest
@testable import Sottovoce

final class InsertionTimingTests: XCTestCase {
    func testOldGeminiProvidersKeepTheirTiming() {
        XCTAssertEqual(InsertionTiming.migrated(provider: "geminiLive", insertionMethod: "paste"), .whileSpeaking)
        XCTAssertEqual(InsertionTiming.migrated(provider: "gemini", insertionMethod: "type"), .onStop)
    }

    func testOtherProvidersFollowTheOldMethod() {
        XCTAssertEqual(InsertionTiming.migrated(provider: "openai", insertionMethod: "paste"), .onStop)
        XCTAssertEqual(InsertionTiming.migrated(provider: "openai", insertionMethod: "type"), .whileSpeaking)
        XCTAssertEqual(InsertionTiming.migrated(provider: nil, insertionMethod: nil), .whileSpeaking)
    }

    /// They wrote at the end whatever the method said.
    func testRemovedBatchProvidersKeepWritingAtTheEnd() {
        XCTAssertEqual(InsertionTiming.migrated(provider: "groq", insertionMethod: "type"), .onStop)
        XCTAssertEqual(InsertionTiming.migrated(provider: "fishAudio", insertionMethod: "type"), .onStop)
    }

    /// Thirty minutes is what the buffer holds, 25 MB what OpenAI accepts.
    func testTheLongestDictationFitsAnOpenAIUpload() throws {
        let second = (0..<24_000).map { _ in Int16.random(in: -8_000...8_000) }.withUnsafeBytes { Data($0) }
        var pcm = Data(capacity: second.count * 1_800)
        for _ in 0..<1_800 { pcm.append(second) }
        let audio = try OpenAIBatchClient.aacFile(pcm: pcm)
        XCTAssertLessThan(audio.count, 25_000_000)

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        try audio.write(to: url)
        let file = try AVAudioFile(forReading: url)
        XCTAssertEqual(Double(file.length) / file.fileFormat.sampleRate, 1_800, accuracy: 1)
    }
}

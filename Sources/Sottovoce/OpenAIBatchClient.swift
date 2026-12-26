import AVFoundation
import Foundation

/// Batch transcription with `gpt-transcribe`: the whole dictation goes up in
/// one request on stop, at about a quarter of the price of the live model.
final class OpenAIBatchClient: BatchTranscriptionClient {
    private let apiKey: String
    private let options: TranscriptionClient.Options

    /// The API takes files up to 25 MB, under nine minutes of the capture's
    /// WAV. Past this the dictation is sent as AAC, which fits the full 30
    /// minutes the buffer holds.
    private static let wavLimit = 24 * 1_000 * 1_000

    init(apiKey: String, options: TranscriptionClient.Options) {
        self.apiKey = apiKey
        self.options = options
    }

    override var providerName: String { "OpenAI" }

    override func processBuffer(_ pcm: Data) {
        guard pcm.count > Self.wavLimit else {
            super.processBuffer(pcm)
            return
        }
        do {
            upload(makeRequest(audio: try Self.aacFile(pcm: pcm), filename: "dictation.m4a", type: "audio/mp4"))
        } catch {
            fail("Could not compress the dictation: \(error.localizedDescription)")
        }
    }

    override func makeRequest(wav: Data) -> URLRequest {
        makeRequest(audio: wav, filename: "dictation.wav", type: "audio/wav")
    }

    private func makeRequest(audio: Data, filename: String, type: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "https://api.openai.com/v1/audio/transcriptions")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 120
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")

        var form = MultipartForm()
        form.addField(name: "model", value: "gpt-transcribe")
        if !options.prompt.isEmpty {
            form.addField(name: "prompt", value: options.prompt)
        }
        for language in options.languages {
            form.addField(name: "languages[]", value: language)
        }
        for keyword in options.keywords {
            form.addField(name: "keywords[]", value: keyword)
        }
        form.addFile(name: "file", filename: filename, contentType: type, data: audio)

        request.setValue(form.contentType, forHTTPHeaderField: "Content-Type")
        request.httpBody = form.finalized()
        return request
    }

    override func parseTranscript(from data: Data) -> String? {
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        return json?["text"] as? String
    }

    override func errorMessage(forStatus status: Int) -> String {
        switch status {
        case 400: return "OpenAI rejected the audio — check the Languages and Keywords settings."
        case 429: return "OpenAI refused the request — check your credits, or wait a moment and retry."
        default: return super.errorMessage(forStatus: status)
        }
    }

    /// AVFoundation only encodes to a file, so the dictation touches the disk
    /// here, in the user's private temporary folder, until it has been read.
    static func aacFile(pcm: Data) throws -> Data {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("sottovoce-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: url) }

        let frames = AVAudioFrameCount(pcm.count / 2)
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatInt16, sampleRate: 24_000, channels: 1, interleaved: true
        ), let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else {
            throw CocoaError(.fileWriteUnknown)
        }
        buffer.frameLength = frames
        pcm.withUnsafeBytes { raw in
            guard let source = raw.baseAddress, let target = buffer.int16ChannelData else { return }
            memcpy(target[0], source, Int(frames) * 2)
        }

        // The file is finished when it is released, hence the scope.
        do {
            let file = try AVAudioFile(
                forWriting: url,
                settings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: 24_000,
                    AVNumberOfChannelsKey: 1,
                    AVEncoderBitRateKey: 64_000,
                ],
                commonFormat: .pcmFormatInt16, interleaved: true
            )
            try file.write(from: buffer)
        }
        return try Data(contentsOf: url)
    }
}

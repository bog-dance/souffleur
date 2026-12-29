import AVFoundation
import Foundation

/// Opt-in: every dictation as FLAC with a JSON beside it, to compare models on your own voice or train one on it.
enum Corpus {
    struct Entry: Encodable {
        var time: String
        var key: String
        var engine: String
        var model: String
        var language: String
        var audioMs: Int
        var decodeMs: Int
        var text: String
        /// What was pasted, when post-processing changed the text.
        var output: String?
        var error: String?

        enum CodingKeys: String, CodingKey {
            case time, key, engine, model, language, text, output, error
            case audioMs = "audio_ms"
            case decodeMs = "decode_ms"
        }
    }

    /// What speech models listen to; the microphone's 48 kHz would only triple the size.
    private static let rate: Double = 16000
    private static let queue = DispatchQueue(label: "souffleur.corpus", qos: .utility)

    static func save(_ audio: [Float], sampleRate: Double, entry: Entry, to directory: String, date: Date = Date()) {
        guard !directory.isEmpty, !audio.isEmpty else { return }
        queue.async {
            do {
                try write(audio, sampleRate: sampleRate, entry: entry, to: directory, date: date)
            } catch {
                print("Corpus: recording not saved: \(error)")
            }
        }
    }

    @discardableResult
    static func write(_ audio: [Float], sampleRate: Double, entry: Entry, to directory: String, date: Date) throws -> URL {
        let files = FileManager.default
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyy-MM"
        let folder = URL(fileURLWithPath: directory).appendingPathComponent(stamp.string(from: date))
        try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        stamp.dateFormat = "yyyy-MM-dd-HHmmss-SSS"
        let base = folder.appendingPathComponent(stamp.string(from: date))
        let sound = base.appendingPathExtension("flac")

        let samples = try resampled(audio, from: sampleRate)
        do {
            // the file is complete only once AVAudioFile is gone
            let file = try AVAudioFile(forWriting: sound, settings: [
                AVFormatIDKey: kAudioFormatFLAC,
                AVSampleRateKey: rate,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
            ], commonFormat: .pcmFormatInt16, interleaved: true)
            try file.write(from: samples)
        }
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: sound.path)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let note = base.appendingPathExtension("json")
        try encoder.encode(entry).write(to: note, options: .atomic)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: note.path)
        return sound
    }

    private static func resampled(_ audio: [Float], from sampleRate: Double) throws -> AVAudioPCMBuffer {
        guard let source = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false),
              let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: rate, channels: 1, interleaved: true),
              let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(audio.count)),
              let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(Double(audio.count) * rate / sampleRate) + 1024),
              let channel = input.floatChannelData?[0],
              let converter = AVAudioConverter(from: source, to: target) else { throw CocoaError(.fileWriteUnknown) }
        audio.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: audio.count) }
        input.frameLength = AVAudioFrameCount(audio.count)
        converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue

        var given = false
        var failure: NSError?
        converter.convert(to: output, error: &failure) { _, status in
            status.pointee = given ? .endOfStream : .haveData
            defer { given = true }
            return given ? nil : input
        }
        if let failure { throw failure }
        return output
    }
}

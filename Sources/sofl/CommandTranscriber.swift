import AVFoundation
import Foundation

/// Runs any speech model as a separate process that stays loaded and talks over stdio.
///
/// The process first sends one empty reply when it is ready. Then for every utterance it gets
/// a UInt32 sample count and that many Float32 samples (16 kHz mono), and answers with
/// a UInt32 byte length and the UTF-8 text. All numbers are little-endian.
class CommandTranscriber: @unchecked Sendable, TranscriberBackend {
    enum CommandError: LocalizedError {
        case emptyCommand
        case died(String)

        var errorDescription: String? {
            switch self {
            case .emptyCommand: "model is empty: it must hold the command to run"
            case .died(let command): "\(command) stopped answering"
            }
        }
    }

    private static let sampleRate = 16000.0

    let engineName: String
    /// Stays true once the command has worked: if it dies later, the next phrase starts it again.
    private(set) var isReady = false
    private let arguments: [String]
    private let queue = DispatchQueue(label: "souffleur.command", qos: .userInitiated)
    private var process: Process?
    private var input: FileHandle?
    private var output: FileHandle?

    init(alias: String, command: String) {
        self.engineName = alias
        self.arguments = command.split(separator: " ").map { (String($0) as NSString).expandingTildeInPath }
    }

    func ensureModel() async throws {
        try await onQueue { try self.startIfNeeded() }
    }

    func transcribe(audio: [Float], sampleRate: Double) async throws -> String {
        let samples = Self.resample(audio, from: sampleRate)
        guard !samples.isEmpty else { return "" }
        var request = Data()
        withUnsafeBytes(of: UInt32(samples.count).littleEndian) { request.append(contentsOf: $0) }
        samples.withUnsafeBytes { request.append(contentsOf: $0) }
        return try await onQueue { [request] in
            let attempt = {
                try self.startIfNeeded()
                return try self.exchange(request, timeout: 10 + Double(samples.count) / Self.sampleRate)
            }
            let text: String
            do {
                text = try attempt()
            } catch {
                print("\(self.engineName): \(error.localizedDescription) Restarting it.")
                text = try attempt()
            }
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private func onQueue<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try work() }) }
        }
    }

    private func startIfNeeded() throws {
        if process?.isRunning == true { return }
        guard let executable = arguments.first else { throw CommandError.emptyCommand }

        let process = Process()
        let stdin = Pipe(), stdout = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = Array(arguments.dropFirst())
        process.standardInput = stdin
        process.standardOutput = stdout
        // A write to a dead process must fail, not kill the daemon.
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()

        self.process = process
        input = stdin.fileHandleForWriting
        output = stdout.fileHandleForReading
        _ = try exchange(nil, timeout: 60)
        isReady = true
        print("\(engineName): \(executable) is ready.")
    }

    private func exchange(_ request: Data?, timeout: Double) throws -> String {
        guard let process, let input, let output else { throw CommandError.died(engineName) }
        let watchdog = DispatchWorkItem { process.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
        defer { watchdog.cancel() }
        do {
            if let request { try input.write(contentsOf: request) }
            let header = try read(4, from: output)
            let length = header.reversed().reduce(0) { $0 << 8 | Int($1) }
            return String(decoding: try read(length, from: output), as: UTF8.self)
        } catch {
            process.terminate()
            self.process = nil
            throw error
        }
    }

    private func read(_ count: Int, from handle: FileHandle) throws -> Data {
        var data = Data()
        while data.count < count {
            guard let chunk = try handle.read(upToCount: count - data.count), !chunk.isEmpty else {
                throw CommandError.died(engineName)
            }
            data.append(chunk)
        }
        return data
    }

    private static func resample(_ audio: [Float], from rate: Double) -> [Float] {
        guard abs(rate - sampleRate) > 1, !audio.isEmpty else { return audio }
        guard let source = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false),
              let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: source, to: target),
              let inBuffer = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(audio.count)),
              let outBuffer = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(Double(audio.count) * sampleRate / rate) + 1024)
        else { return [] }
        inBuffer.frameLength = AVAudioFrameCount(audio.count)
        audio.withUnsafeBufferPointer { inBuffer.floatChannelData![0].update(from: $0.baseAddress!, count: audio.count) }

        var consumed = false
        converter.convert(to: outBuffer, error: nil) { _, status in
            status.pointee = consumed ? .endOfStream : .haveData
            defer { consumed = true }
            return consumed ? nil : inBuffer
        }
        return Array(UnsafeBufferPointer(start: outBuffer.floatChannelData![0], count: Int(outBuffer.frameLength)))
    }
}

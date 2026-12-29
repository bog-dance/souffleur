import ArgumentParser
import AVFoundation
import Foundation

struct Service: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Manage souffleur daemon",
        subcommands: [Start.self, Stop.self, Install.self, Uninstall.self, Restart.self, Status.self],
        defaultSubcommand: Start.self
    )

    struct Start: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Start the service")

        @Flag(name: .long, help: "Run the daemon in the foreground (used by launchd; not for manual use)")
        var daemon = false

        @Flag(name: .long, help: "Enable debug logging (unbuffered output)")
        var debug = false

        func run() throws {
            // Without --daemon this is the user-facing command: (re)load the launchd service.
            guard daemon else {
                ServiceManager.start()
                return
            }
            if debug {
                setbuf(stdout, nil)
                setbuf(stderr, nil)
            } else {
                // The log is a file, so stdout would otherwise flush only every few KB.
                setvbuf(stdout, nil, _IOLBF, 0)
            }
            StableBinary.execFromStableCopy()

            let config = Config.load()

            print("Starting souffleur daemon...")
            if debug {
                for (alias, m) in config.models {
                    print("Model \(alias): \(m.model) (engine: \(m.engine))")
                }
                for entry in config.hotkey.entries {
                    print("Hotkey \(entry.name): \(entry.key) (stt: \(entry.stt), pp: \(entry.postprocess), enter: \(entry.autoEnter))")
                }
            }

            // Build transcribers from config
            var transcribers: [String: TranscriberBackend] = [:]
            // Find which STT aliases are actually used by hotkeys
            let usedAliases = Set(config.hotkey.entries.map { $0.stt })

            for alias in usedAliases {
                guard let modelConfig = config.models[alias] else {
                    print("Warning: hotkey references stt=\(alias) but no [models.\(alias)] defined")
                    continue
                }
                let backend: TranscriberBackend
                switch modelConfig.engine {
                case "fluidaudio":
                    backend = Transcriber(alias: alias, modelName: modelConfig.model, language: config.transcription.language, vocabulary: config.vocabulary)
                case "whisperkit":
                    backend = WhisperKitTranscriber(alias: alias, modelName: modelConfig.model, language: config.transcription.language)
                case "command":
                    backend = CommandTranscriber(alias: alias, command: modelConfig.model)
                default:
                    print("Warning: unknown engine '\(modelConfig.engine)' for model \(alias)")
                    continue
                }
                transcribers[alias] = backend
            }

            guard !transcribers.isEmpty else {
                print("Error: no transcribers configured")
                throw ExitCode.failure
            }

            // Terms are rebuilt per utterance, so an edit to vocabulary.toml reaches
            // the next phrase without reloading the models.
            let boosted = transcribers.values.compactMap { $0 as? Transcriber }
            let watcher = VocabularyWatcher(initial: config.vocabulary) { vocabulary in
                for transcriber in boosted { transcriber.updateVocabulary(vocabulary) }
            }
            watcher.start()

            // Models load in the background (Daemon.run); F3 before that plays the loading sound.

            let daemon = Daemon(config: config, transcribers: transcribers, debug: debug)
            daemon.run()
        }
    }

    struct Stop: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Stop the service (stays down until started again)")
        func run() { ServiceManager.stop() }
    }

    struct Install: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Install and start service")
        func run() { ServiceManager.install() }
    }

    struct Uninstall: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Stop and remove service")
        func run() { ServiceManager.uninstall() }
    }

    struct Restart: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Restart service")
        func run() { ServiceManager.restart() }
    }

    struct Status: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Show service status")
        func run() { ServiceManager.status() }
    }
}

struct Test: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Test recording and transcription"
    )

    /// One recorder through all the cases, as in the daemon: a case must not poison the next one.
    private static func checkMicRecovery(_ config: AudioConfig) -> Bool {
        let recorder = AudioRecorder(config: config)
        let cases: [(name: String, silent: Int, hold: Double, expectAudio: Bool)] = [
            ("healthy mic", 0, 1.0, true),
            ("one silent start", 1, 2.0, true),
            ("three silent starts", 3, 3.0, true),
            ("dead mic", 1000, 2.5, false),
            ("right after the dead mic", 0, 1.0, true),
            ("released before the check", 1, 0.2, false),
            ("right after the quick release", 0, 1.0, true),
        ]
        var passed = true
        for c in cases {
            recorder.silentStarts = c.silent
            recorder.start()
            Thread.sleep(forTimeInterval: c.hold)
            let audio = recorder.stop().audio
            let ok = audio.isEmpty != c.expectAudio
            passed = passed && ok
            let latency = recorder.firstBufferLatency.map { String(format: "%.0f ms", $0 * 1000) } ?? "none"
            print("\(ok ? "PASS" : "FAIL") \(c.name): \(audio.count) samples, first audio \(latency)")
        }
        return passed
    }

    @Option(name: .shortAndLong, help: "Recording duration in seconds")
    var duration: Double = 3.0

    @Option(name: .shortAndLong, help: "STT model alias (as defined in config [models])")
    var engine: String?

    @Option(name: .long, help: "How many record/transcribe rounds to run in one process")
    var rounds: Int = 1

    @Option(name: .long, help: "Transcribe these audio files instead of recording (repeatable)")
    var file: [String] = []

    @Flag(name: .long, help: "Clean the result up with Claude, as the prettify hotkey does")
    var prettify = false

    @Option(name: .long, help: "Prettify this text instead of recording (repeatable)")
    var text: [String] = []

    @Flag(name: .long, help: "Check that a mic which starts but delivers nothing is reopened during the recording")
    var micRecovery = false

    func run() throws {
        let config = Config.load()

        if micRecovery {
            guard Self.checkMicRecovery(config.audio) else { throw ExitCode.failure }
            return
        }
        if !text.isEmpty {
            for t in text {
                print("In:  \(t)")
                print("Out: \(Self.prettify(t, config: config.postprocess))")
            }
            return
        }
        let alias = engine ?? config.hotkey.entries.first?.stt ?? "parakeet"

        guard let modelConfig = config.models[alias] else {
            print("Error: no model '\(alias)' in config. Available: \(config.models.keys.joined(separator: ", "))")
            throw ExitCode.failure
        }

        let transcriber: TranscriberBackend
        switch modelConfig.engine {
        case "fluidaudio":
            transcriber = Transcriber(alias: alias, modelName: modelConfig.model, language: config.transcription.language, vocabulary: config.vocabulary)
        case "whisperkit":
            transcriber = WhisperKitTranscriber(alias: alias, modelName: modelConfig.model, language: config.transcription.language)
        case "command":
            transcriber = CommandTranscriber(alias: alias, command: modelConfig.model)
        default:
            print("Error: unknown engine '\(modelConfig.engine)'")
            throw ExitCode.failure
        }

        let total = file.isEmpty ? max(rounds, 1) : file.count
        for round in 1...total {
        if total > 1 { print("--- round \(round)/\(total)") }

        let audio: [Float]
        let sampleRate: Double
        if file.isEmpty {
            print("Recording for \(duration) seconds...")
            let recorder = AudioRecorder(config: config.audio)
            recorder.start()
            Thread.sleep(forTimeInterval: duration)
            (audio, sampleRate) = recorder.stop()
            if let latency = recorder.firstBufferLatency {
                print(String(format: "First audio %.0f ms after start", latency * 1000))
            }
        } else {
            print("File: \(file[round - 1])")
            (audio, sampleRate) = try Self.readMono(file[round - 1])
        }

        guard audio.count > 0 else {
            print("No audio captured.")
            return
        }

        print("Transcribing with \(alias) (\(modelConfig.model))...")

        let semaphore = DispatchSemaphore(value: 0)
        var result = ""
        var err: Error?

        let thread = Thread {
            Task {
                do {
                    result = try await transcriber.transcribe(audio: audio, sampleRate: sampleRate)
                } catch {
                    err = error
                }
                semaphore.signal()
            }
            RunLoop.current.run(until: Date.distantFuture)
        }
        thread.start()
        semaphore.wait()
        thread.cancel()

        if let error = err {
            print("Transcription error: \(error)")
            throw ExitCode.failure
        }

        if result.isEmpty {
            print("No speech detected.")
        } else {
            print("Result: \(result)")
            if prettify { print("Prettified: \(Self.prettify(result, config: config.postprocess))") }
        }
        }
    }

    /// Same call and fallback as the daemon: on any error the raw text comes back.
    private static func prettify(_ text: String, config: PostProcessConfig) -> String {
        let pp = PostProcessor(config: config)
        let semaphore = DispatchSemaphore(value: 0)
        var out = text
        let start = CFAbsoluteTimeGetCurrent()
        Task.detached {
            do {
                out = try await pp.process(text, mode: .prettify)
            } catch {
                print("Prettify failed, raw text kept: \(error)")
            }
            semaphore.signal()
        }
        semaphore.wait()
        print(String(format: "[prettify %.0f ms]", (CFAbsoluteTimeGetCurrent() - start) * 1000))
        return out
    }

    private static func readMono(_ path: String) throws -> ([Float], Double) {
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
        let format = file.processingFormat
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length)),
              (try? file.read(into: buffer)) != nil,
              let channels = buffer.floatChannelData else { return ([], format.sampleRate) }
        let frames = Int(buffer.frameLength)
        let count = Int(format.channelCount)
        var mono = [Float](repeating: 0, count: frames)
        for c in 0..<count {
            for i in 0..<frames { mono[i] += channels[c][i] / Float(count) }
        }
        return (mono, format.sampleRate)
    }
}

struct Devices: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "List audio input devices"
    )

    func run() {
        let devices = AudioRecorder.listDevices()
        if devices.isEmpty {
            print("No input devices found.")
            return
        }
        for device in devices {
            print("[\(device.id)] \(device.name) (\(Int(device.sampleRate)) Hz, \(device.channels) ch)")
        }
    }
}

struct ShowConfig: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "config",
        abstract: "Show current configuration"
    )

    func run() {
        let config = Config.load()
        print("Config: \(Config.configPath)")
        print("")
        print("[models]")
        for (alias, m) in config.models {
            print("\(alias) = \"\(m.model)\" (engine: \(m.engine))")
        }
        print("")
        print("[hotkey]")
        for entry in config.hotkey.entries {
            print("\(entry.key) = \(entry.name) (stt: \(entry.stt), postprocess: \(entry.postprocess), auto_enter: \(entry.autoEnter))")
        }
        print("cancel_delay = \(config.hotkey.cancelDelay)")
        print("")
        print("[audio]")
        print("device = \"\(config.audio.device)\"")
        print("sample_rate = \(config.audio.sampleRate)")
        print("")
        print("[transcription]")
        print("language = \"\(config.transcription.language)\"")
        print("")
        print("[output]")
        print("auto_paste = \(config.output.autoPaste)")
        print("enter_delay_ms = \(config.output.enterDelayMs)")
        print("")
        print("[corpus]")
        print("directory = \"\(config.corpus.directory)\"")
        print("")
        print("[overlay]")
        print("enabled = \(config.overlay.enabled)")
        print("")
        print("[beep]")
        print("enabled = \(config.beep.enabled)")
        print("volume = \(config.beep.volume)")
        print("sound = \"\(config.beep.sound)\"")
        print("loading_sound = \"\(config.beep.loadingSound)\"")
        print("")
        print("[postprocess]")
        print("enabled = \(config.postprocess.enabled)")
        print("model = \"\(config.postprocess.model)\"")
        print("anthropic_model = \"\(config.postprocess.anthropicModel)\" (prettify; key: Keychain \(PostProcessor.keychainService), \(PostProcessor.keychainValue(PostProcessor.keychainService) == nil ? "missing" : "present"); prettify_url = \"\(config.postprocess.prettifyUrl)\", token \(PostProcessor.keychainValue(PostProcessor.shikiKeychainService) == nil ? "missing" : "present"))")
    }
}

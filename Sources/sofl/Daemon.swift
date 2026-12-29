import AppKit
import Foundation

class Daemon: @unchecked Sendable {
    let config: Config
    let stateManager: AppStateManager
    let transcriberMap: [String: TranscriberBackend]
    let debug: Bool
    let postProcessor: PostProcessor?
    var recorder: AudioRecorder?
    var hotkeyListener: HotkeyListener?
    var menuBar: MenuBarController?
    var overlay: OverlayController?
    var beep: Beep?
    var loadingBeep: Beep?
    /// Main-thread only. The utterance whose text may still be pasted; Escape clears it.
    private var pendingJob: Int?
    /// Zellij session to type into, taken at hotkey press (see OutputConfig.zellijTargetFile).
    private var dictateTarget: String?
    private var lastJob = 0
    private var cacheTimer: Timer?
    /// Main-thread only. The models are still loading after start; Escape must not stop the blinking icon.
    private var isPreloading = false

    init(config: Config, transcribers: [String: TranscriberBackend], debug: Bool = false) {
        self.config = config
        self.stateManager = AppStateManager()
        self.transcriberMap = transcribers
        self.debug = debug
        self.postProcessor = PostProcessor(config: config.postprocess)
    }

    private func transcriber(for entry: HotkeyEntry) -> TranscriberBackend? {
        return transcriberMap[entry.stt]
    }

    private func postMode(for entry: HotkeyEntry) -> PostProcessMode? {
        switch entry.postprocess {
        case "prettify": return .prettify
        case "normalize" where config.postprocess.enabled: return .normalize
        case "translate" where config.postprocess.enabled: return .translate
        default: return nil
        }
    }

    private func keep(_ audio: [Float], sampleRate: Double, entry: HotkeyEntry, backend: TranscriberBackend, decodeMs: Int, text: String,
                      output: String? = nil, error: Error? = nil) {
        let note = Corpus.Entry(time: ISO8601DateFormatter().string(from: Date()), key: entry.name, engine: backend.engineName,
                                model: config.models[entry.stt]?.model ?? entry.stt, language: config.transcription.language,
                                audioMs: Int(Double(audio.count) / sampleRate * 1000), decodeMs: decodeMs, text: text,
                                output: output == text ? nil : output, error: error.map { "\($0)" })
        Corpus.save(audio, sampleRate: sampleRate, entry: note, to: config.corpus.directory)
    }

    private func log(_ message: String) {
        if debug { print(message) }
    }


    func run() {
        setupSignalHandlers()

        recorder = AudioRecorder(config: config.audio)

        hotkeyListener = HotkeyListener(
            config: config.hotkey,
            onPress: { [weak self] entry in
                self?.onHotkeyPress(entry)
            },
            onRelease: { [weak self] entry in
                self?.onHotkeyRelease(entry)
            },
            onCancel: { [weak self] in
                self?.onCancel()
            },
            onToggleStart: { [weak self] entry in
                self?.onToggleStart(entry)
            },
            onToggleStop: { [weak self] entry in
                self?.onToggleStop(entry)
            }
        )
        hotkeyListener?.hasPendingOutput = { [weak self] in self?.pendingJob != nil }
        hotkeyListener?.debug = debug
        hotkeyListener?.start()

        if config.overlay.enabled {
            overlay = OverlayController(stateManager: stateManager)
        }
        if config.beep.enabled {
            beep = Beep(volume: config.beep.volume, sound: config.beep.sound)
            loadingBeep = Beep(volume: config.beep.volume, sound: config.beep.loadingSound)
        }
        menuBar = MenuBarController(stateManager: stateManager, onQuit: { [weak self] in
            self?.stop()
            // Boot the launchd job out so KeepAlive doesn't relaunch us a second later.
            ServiceManager.stop()
            NSApp.terminate(nil)
        })

        stateManager.transition(to: .idle)
        setAppIcon()
        print("Ready.")

        NeuralCache.pin()
        NeuralCache.removeLeftovers()
        // aned drops compiled models whose folder it cannot find, so a deleted symlink should not stay missing for long
        cacheTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in NeuralCache.pin() }

        let pending = transcriberMap.filter { !$0.value.isReady }
        if !pending.isEmpty {
            isPreloading = true
            stateManager.transition(to: .loading)
            Task.detached { [self] in
                for (alias, backend) in pending {
                    print("Loading \(alias) model in background...")
                    do {
                        try await backend.ensureModel()
                    } catch {
                        print("Failed to load \(alias) model: \(error)")
                    }
                }
                DispatchQueue.main.async { [self] in
                    isPreloading = false
                    if stateManager.state == .loading { stateManager.transition(to: .idle) }
                }
            }
        }

        NSApplication.shared.run()
    }

    private func onHotkeyPress(_ entry: HotkeyEntry) {
        guard let recorder = recorder else { return }
        // No recording while the model loads: the audio would only queue another load.
        if let backend = transcriber(for: entry), !backend.isReady {
            log("Model still loading, ignoring [\(entry.name)]")
            loadingBeep?.play()
            return
        }
        dictateTarget = Output.zellijTarget(config.output)
        log("Recording... [\(entry.name)]\(dictateTarget.map { " -> zellij \($0)" } ?? "")")
        beep?.play()
        stateManager.transition(to: .recording)
        recorder.start()
    }

    private func onHotkeyRelease(_ entry: HotkeyEntry) {
        guard let recorder = recorder, recorder.isRecording else { return }
        let (audio, sampleRate) = recorder.stop()
        if let latency = recorder.firstBufferLatency {
            log(String(format: "First audio %.0f ms after F3", latency * 1000))
        }

        let minSamples = Int(Double(sampleRate) * 0.3)
        guard audio.count >= minSamples else {
            log("Audio too short, skipping.")
            stateManager.transition(to: .idle)
            return
        }

        guard let backend = transcriber(for: entry) else {
            log("No transcriber for stt=\(entry.stt), skipping.")
            stateManager.transition(to: .idle)
            return
        }
        let mode = postMode(for: entry)
        let job = beginJob()

        if config.hotkey.cancelDelay > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + config.hotkey.cancelDelay) { [self] in
                guard pendingJob == job else { return }
                transcribeAndOutput(audio: audio, sampleRate: sampleRate, entry: entry, postMode: mode, backend: backend, job: job)
            }
        } else {
            transcribeAndOutput(audio: audio, sampleRate: sampleRate, entry: entry, postMode: mode, backend: backend, job: job)
        }
    }

    private func beginJob() -> Int {
        lastJob += 1
        pendingJob = lastJob
        return lastJob
    }

    /// Ends the job and says whether its text should still be pasted.
    private func finishJob(_ job: Int) -> Bool {
        guard pendingJob == job else {
            log("Cancelled after release, nothing pasted.")
            return false
        }
        pendingJob = nil
        return true
    }

    private func transcribeAndOutput(audio: [Float], sampleRate: Double, entry: HotkeyEntry, postMode: PostProcessMode?, backend: TranscriberBackend, job: Int) {
        if !backend.isReady {
            stateManager.transition(to: .loading, text: "loading \(entry.stt)")
            if let wk = backend as? WhisperKitTranscriber {
                wk.onProgress = { [weak self] text in
                    DispatchQueue.main.async {
                        self?.stateManager.transition(to: .loading, text: text)
                    }
                }
            }
        } else {
            stateManager.transition(to: .processing)
        }
        let audioDuration = Double(audio.count) / sampleRate
        log("Transcribing \(String(format: "%.1f", audioDuration))s audio via \(backend.engineName) [\(entry.name)]...")
        let startTime = CFAbsoluteTimeGetCurrent()
        let cpuBefore = Self.getCPUTime()

        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let semaphore = DispatchSemaphore(value: 0)
            var result = ""
            var err: Error?

            Task.detached {
                do {
                    result = try await backend.transcribe(audio: audio, sampleRate: sampleRate)
                } catch {
                    err = error
                }
                semaphore.signal()
            }
            semaphore.wait()

            let elapsed = CFAbsoluteTimeGetCurrent() - startTime
            let latencyMs = Int(elapsed * 1000)

            DispatchQueue.main.async {
                guard self.pendingJob == job else {
                    _ = self.finishJob(job)
                    return
                }
                if let error = err {
                    print("Transcription error: \(error)")
                    self.keep(audio, sampleRate: sampleRate, entry: entry, backend: backend, decodeMs: latencyMs, text: "", error: error)
                    _ = self.finishJob(job)
                    self.stateManager.transition(to: .idle)
                } else if result.isEmpty {
                    self.log("No speech detected. (\(latencyMs)ms)")
                    _ = self.finishJob(job)
                    self.stateManager.transition(to: .idle)
                } else {
                    let rtf = elapsed / audioDuration
                    let rss = Self.getRSSMB()
                    let cpuAfter = Self.getCPUTime()
                    let cpuMs = Int((cpuAfter - cpuBefore) * 1000)
                    self.log("[\(latencyMs)ms, cpu \(cpuMs)ms, RTF \(String(format: "%.2f", rtf)), RSS \(rss)MB] \(result)")

                    if let mode = postMode, let pp = self.postProcessor {
                        let ppLabel = switch mode {
                        case .translate: "translating"
                        case .prettify: "prettify"
                        case .normalize: "postprocess"
                        }
                        self.stateManager.transition(to: .postprocessing, text: ppLabel)
                        Task.detached {
                            let ppStart = CFAbsoluteTimeGetCurrent()
                            var finalText = result
                            var ppFailed = false
                            do {
                                finalText = try await pp.process(result, mode: mode)
                                let ppMs = Int((CFAbsoluteTimeGetCurrent() - ppStart) * 1000)
                                self.log("[pp \(ppMs)ms] \(finalText)")
                            } catch {
                                ppFailed = true
                                self.log("Post-process failed, using raw: \(error)")
                            }
                            DispatchQueue.main.async {
                                guard self.finishJob(job) else { return }
                                self.keep(audio, sampleRate: sampleRate, entry: entry, backend: backend, decodeMs: latencyMs, text: result, output: finalText)
                                var outConfig = self.config.output
                                outConfig.autoEnter = entry.autoEnter
                        outConfig.zellijTarget = self.dictateTarget
                                Output.outputText(finalText, config: outConfig)
                                if ppFailed {
                                    self.stateManager.transition(to: .error, text: "postprocess error")
                                } else {
                                    self.stateManager.transition(to: .done)
                                }
                            }
                        }
                    } else {
                        guard self.finishJob(job) else { return }
                        self.keep(audio, sampleRate: sampleRate, entry: entry, backend: backend, decodeMs: latencyMs, text: result)
                        var outConfig = self.config.output
                        outConfig.autoEnter = entry.autoEnter
                        outConfig.zellijTarget = self.dictateTarget
                        Output.outputText(result, config: outConfig)
                        self.stateManager.transition(to: .done)
                    }
                }
            }
        }
    }

    private func onToggleStart(_ entry: HotkeyEntry) {
        guard recorder?.isRecording == true else {
            hotkeyListener?.resetToggle()
            return
        }
        log("Toggle mode: recording... tap again to stop [\(entry.name)]")
    }

    private func onToggleStop(_ entry: HotkeyEntry) {
        guard let recorder = recorder, recorder.isRecording else { return }
        let (audio, sampleRate) = recorder.stop()
        log("Toggle mode: stopped [\(entry.name)]")

        let minSamples = Int(Double(sampleRate) * 0.3)
        guard audio.count >= minSamples else {
            log("Audio too short, skipping.")
            stateManager.transition(to: .idle)
            return
        }

        guard let backend = transcriber(for: entry) else {
            log("No transcriber for stt=\(entry.stt), skipping.")
            stateManager.transition(to: .idle)
            return
        }
        let mode = postMode(for: entry)
        transcribeAndOutput(audio: audio, sampleRate: sampleRate, entry: entry, postMode: mode, backend: backend, job: beginJob())
    }

    private func onCancel() {
        if let recorder = recorder, recorder.isRecording {
            _ = recorder.stop()
        }
        hotkeyListener?.resetToggle()
        pendingJob = nil
        log("Cancelled.")
        stateManager.transition(to: isPreloading ? .loading : .idle)
    }

    func stop() {
        hotkeyListener?.stop()
        if let recorder = recorder, recorder.isRecording {
            _ = recorder.stop()
        }
        log("Daemon stopped.")
    }

    private static func getRSSMB() -> Int {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), intPtr, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return Int(info.resident_size) / 1024 / 1024
    }

    private static func getCPUTime() -> Double {
        var info = task_thread_times_info()
        var count = mach_msg_type_number_t(MemoryLayout<task_thread_times_info>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_THREAD_TIMES_INFO), intPtr, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        let user = Double(info.user_time.seconds) + Double(info.user_time.microseconds) / 1_000_000
        let sys = Double(info.system_time.seconds) + Double(info.system_time.microseconds) / 1_000_000
        return user + sys
    }

    private func setAppIcon() {
        if let url = Bundle.module.url(forResource: "AppIcon", withExtension: "png"),
           let img = NSImage(contentsOf: url) {
            NSApplication.shared.applicationIconImage = img
        }
    }

    private func setupSignalHandlers() {
        signal(SIGINT) { _ in
            print("\nShutting down...")
            exit(0)
        }
        signal(SIGTERM) { _ in
            print("\nShutting down...")
            exit(0)
        }
    }
}

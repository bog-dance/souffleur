import AppKit
import CoreGraphics
import Foundation

enum Output {
    private static let vkReturn: CGKeyCode = 36
    private static let vkV: CGKeyCode = 9

    /// The session named in zellijTargetFile, if the file is there and fresh (10 min: a launcher that died keeps no hold).
    static func zellijTarget(_ config: OutputConfig) -> String? {
        let path = config.zellijTargetFile
        guard !path.isEmpty, let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let mtime = attrs[.modificationDate] as? Date, Date().timeIntervalSince(mtime) < 600,
              let name = try? String(contentsOfFile: path, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty else { return nil }
        return name
    }

    static func typeIntoZellij(_ text: String, session: String, enter: Bool) {
        let zellij = ["/opt/homebrew/bin/zellij", "/usr/local/bin/zellij"].first { FileManager.default.isExecutableFile(atPath: $0) } ?? "zellij"
        func run(_ args: [String]) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: zellij)
            p.arguments = ["--session", session, "action"] + args
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try? p.run()
            p.waitUntilExit()
        }
        DispatchQueue.global().async {
            run(["write-chars", "-p", "terminal_0", text])
            if enter {
                usleep(200_000)
                run(["write", "-p", "terminal_0", "13"])
            }
        }
        print("Typed into zellij session \(session)\(enter ? " + Enter" : "")")
    }

    static func outputText(_ text: String, config: OutputConfig) {
        if let session = config.zellijTarget {
            typeIntoZellij(text, session: session, enter: config.autoEnter)
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)

        guard config.autoPaste else { return }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            simulateCmdV()

            if config.autoEnter {
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(config.enterDelayMs)) {
                    simulateReturn()
                }
            }
        }
    }

    private static func simulateCmdV() {
        let source = CGEventSource(stateID: .hidSystemState)

        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: vkV, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: vkV, keyDown: false) else { return }

        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand

        keyDown.post(tap: .cgSessionEventTap)
        Thread.sleep(forTimeInterval: 0.01)
        keyUp.post(tap: .cgSessionEventTap)
    }

    private static func simulateReturn() {
        let source = CGEventSource(stateID: .hidSystemState)

        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: vkReturn, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: vkReturn, keyDown: false) else { return }

        keyDown.post(tap: .cgSessionEventTap)
        Thread.sleep(forTimeInterval: 0.01)
        keyUp.post(tap: .cgSessionEventTap)
    }
}

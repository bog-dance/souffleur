import ApplicationServices
import CoreGraphics
import Foundation

class HotkeyListener {
    private static let keyCodes: [String: Int64] = [
        "f1": 122, "f2": 120, "f3": 99, "f4": 118,
        "f5": 96, "f6": 97, "f7": 98, "f8": 100,
        "f9": 101, "f10": 109, "f11": 103, "f12": 111,
        "f13": 105, "f14": 107, "f15": 113, "f16": 106,
        "f17": 64, "f18": 79, "f19": 80, "f20": 90,
    ]

    private static let tapThreshold: TimeInterval = 0.3

    private var keys: [Int64: HotkeyEntry] = [:]
    private var pressedEntry: HotkeyEntry?
    private var pressTime: Date?
    private var _isCancelled = false
    private var _isRecording = false
    private var isToggleMode = false
    /// Key-ups to swallow after a recording was finished by another hotkey (F3 held, F4 pressed).
    private var swallowKeyUps: Set<Int64> = []
    fileprivate var eventTap: CFMachPort?

    var onPress: ((HotkeyEntry) -> Void)?
    var onRelease: ((HotkeyEntry) -> Void)?
    var onCancel: (() -> Void)?
    /// True while a released recording is still being transcribed and not yet pasted.
    var hasPendingOutput: (() -> Bool)?
    var debug = false
    var onToggleStart: ((HotkeyEntry) -> Void)?
    var onToggleStop: ((HotkeyEntry) -> Void)?

    var isCancelled: Bool { _isCancelled }
    var isRecording: Bool { _isRecording }

    init(config: HotkeyConfig,
         onPress: @escaping (HotkeyEntry) -> Void,
         onRelease: @escaping (HotkeyEntry) -> Void,
         onCancel: @escaping () -> Void,
         onToggleStart: @escaping (HotkeyEntry) -> Void,
         onToggleStop: @escaping (HotkeyEntry) -> Void) {
        self.onPress = onPress
        self.onRelease = onRelease
        self.onCancel = onCancel
        self.onToggleStart = onToggleStart
        self.onToggleStop = onToggleStop

        for entry in config.entries {
            if let code = Self.keyCodes[entry.key.lowercased()] {
                keys[code] = entry
            }
        }
    }

    func start() {
        let eventMask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
        let refcon = Unmanaged.passUnretained(self).toOpaque()

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: CGEventMask(eventMask),
            callback: hotkeyCallback,
            userInfo: refcon
        ) else {
            print("Error: failed to create event tap. Grant Accessibility to \(Bundle.main.executablePath ?? "sofl") in System Settings.")
            waitForAccessibility()
            return
        }

        eventTap = tap
        let runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        print("Hotkeys registered: \(keys.values.map { "\($0.name)=\($0.key)" }.joined(separator: ", "))")
    }

    /// Shows the system prompt that lists this binary under Accessibility, then picks the
    /// grant up by itself, so the toggle is the only thing the user has to do.
    private func waitForAccessibility() {
        let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary)
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] timer in
            guard AXIsProcessTrusted() else { return }
            timer.invalidate()
            print("Accessibility granted.")
            self?.start()
            // A tap that still fails needs a fresh process; launchd's KeepAlive starts one.
            if self?.eventTap == nil { exit(0) }
        }
    }

    func stop() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            eventTap = nil
        }
    }

    func resetCancel() {
        _isCancelled = false
    }

    func resetToggle() {
        isToggleMode = false
        _isRecording = false
    }

    fileprivate func handleEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let keyCode = Int64(event.getIntegerValueField(.keyboardEventKeycode))
        let flags = event.flags

        if debug && (keyCode == 53 || keys[keyCode] != nil)
            && event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
            print("key \(keyCode) \(type == .keyDown ? "down" : "up") recording=\(_isRecording) held=\(pressedEntry?.name ?? "-")")
        }

        // Escape cancels while recording and also after release, until the text is pasted:
        // Karabiner can deliver the F3 keyUp before an Escape pressed while F3 is held.
        if keyCode == 53 && type == .keyDown && (_isRecording || hasPendingOutput?() == true) {
            _isCancelled = true
            _isRecording = false
            isToggleMode = false
            onCancel?()
            return nil
        }

        // Ignore if modifier keys are pressed
        let modifiers: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift]
        guard flags.intersection(modifiers).isEmpty else {
            return Unmanaged.passRetained(event)
        }

        guard let entry = keys[keyCode] else {
            return Unmanaged.passRetained(event)
        }

        if type == .keyUp && swallowKeyUps.remove(keyCode) != nil {
            return nil
        }

        // Another hotkey while one is held (F3 held, F4 pressed): stop now and output with the second key's
        // settings, e.g. paste without Enter. The held key's release is swallowed later.
        if type == .keyDown && _isRecording, let held = pressedEntry, held.name != entry.name,
           event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
            if let heldCode = keys.first(where: { $0.value.name == held.name })?.key { swallowKeyUps.insert(heldCode) }
            swallowKeyUps.insert(keyCode)
            pressedEntry = nil
            _isRecording = false
            isToggleMode = false
            onToggleStop?(entry)
            return nil
        }

        // Toggle mode: second tap stops recording
        if type == .keyDown && isToggleMode && _isRecording {
            isToggleMode = false
            _isRecording = false
            pressedEntry = nil
            onToggleStop?(entry)
            return nil
        }

        // Swallow key repeat events during recording
        if type == .keyDown && pressedEntry != nil {
            return nil
        }

        if type == .keyDown && pressedEntry == nil && !_isRecording {
            pressedEntry = entry
            pressTime = Date()
            _isRecording = true
            _isCancelled = false
            onPress?(entry)
            return nil
        } else if type == .keyUp && pressedEntry?.name == entry.name {
            let holdDuration = pressTime.map { Date().timeIntervalSince($0) } ?? 1.0
            pressedEntry = nil

            if holdDuration < Self.tapThreshold {
                isToggleMode = true
                onToggleStart?(entry)
            } else {
                _isRecording = false
                if !_isCancelled {
                    onRelease?(entry)
                }
            }
            return nil
        }

        return Unmanaged.passRetained(event)
    }
}

private func hotkeyCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    refcon: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let refcon = refcon else { return Unmanaged.passRetained(event) }

    let listener = Unmanaged<HotkeyListener>.fromOpaque(refcon).takeUnretainedValue()

    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let tap = listener.eventTap {
            CGEvent.tapEnable(tap: tap, enable: true)
        }
        return Unmanaged.passRetained(event)
    }

    return listener.handleEvent(type: type, event: event)
}

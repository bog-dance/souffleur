import AppKit
import Carbon
import Combine
import Foundation

/// Menu bar icon: the souffleur bird as a template image (monochrome, follows the menu bar).
/// Recording turns the bird red with a blinking red dot, transcription shrinks the bird inside a spinning arc,
/// and while a model loads the bird blinks.
class MenuBarController {
    private var statusItem: NSStatusItem!
    private var cancellable: AnyCancellable?
    private var timer: Timer?
    private var frame = 0
    private var state: AppState?
    private var secureTimer: Timer?
    // who holds Secure Keyboard Entry (a focused password field in Chrome, say): no event tap sees the keyboard then, so
    // the hotkeys are dead - the idle bird becomes a lock (Bobo 18.12.2026)
    private var secureHolder: String?
    private let secureItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let loadingItem = NSMenuItem(title: "Loading model - hotkeys work when the icon stops blinking", action: nil, keyEquivalent: "")

    private static let side: CGFloat = 18
    private static let birdPoints: [CGFloat] = [735, 120, 566, 317, 899, 315, 606, 438, 444, 595, 688, 982, 454, 702, 190, 435, 73, 553, 128, 355, 352, 345, 387, 163]

    private static let idleIcon = icon { bird(in: NSRect(x: 0, y: 0, width: side, height: side).insetBy(dx: 1, dy: 1)).fill() }
    private static let loadingIcons = [1.0, 0.2].map { alpha in
        icon {
            NSColor.black.withAlphaComponent(alpha).setFill()
            bird(in: NSRect(x: 0, y: 0, width: side, height: side).insetBy(dx: 1, dy: 1)).fill()
        }
    }
    private static let recordingIcons = [1.0, 0.0].map { dotAlpha in
        icon(color: .systemRed) {
            bird(in: NSRect(x: 0, y: 0, width: side, height: side).insetBy(dx: 1, dy: 1)).fill()
            let dot = NSRect(x: side - 6, y: 0.5, width: 5, height: 5)
            NSGraphicsContext.current?.compositingOperation = .clear
            NSBezierPath(ovalIn: dot.insetBy(dx: -1.2, dy: -1.2)).fill()
            NSGraphicsContext.current?.compositingOperation = .sourceOver
            NSColor.systemRed.withAlphaComponent(dotAlpha).setFill()
            NSBezierPath(ovalIn: dot).fill()
        }
    }
    private static let lockIcon: NSImage = {
        let image = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: "Secure Input")!
            .withSymbolConfiguration(.init(pointSize: 14, weight: .regular))!
        image.isTemplate = true
        return image
    }()
    private static let busyIcons = (0..<12).map { step in
        icon {
            bird(in: NSRect(x: 0, y: 0, width: side, height: side).insetBy(dx: 4, dy: 4)).fill()
            let start = 90 - CGFloat(step) * 30
            let arc = NSBezierPath()
            arc.appendArc(withCenter: NSPoint(x: side / 2, y: side / 2), radius: side / 2 - 1,
                          startAngle: start, endAngle: start - 120, clockwise: true)
            arc.lineWidth = 1.6
            arc.lineCapStyle = .round
            arc.stroke()
        }
    }

    /// Without a color the image is a template and follows the menu bar appearance.
    private static func icon(color: NSColor? = nil, _ draw: @escaping () -> Void) -> NSImage {
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { _ in
            (color ?? .black).setFill()
            (color ?? .black).setStroke()
            draw()
            return true
        }
        image.isTemplate = color == nil
        return image
    }

    /// The bird from the logo (1024-unit polygon), fitted into rect.
    private static func bird(in rect: NSRect) -> NSBezierPath {
        let minX: CGFloat = 73, maxX: CGFloat = 899, minY: CGFloat = 120, maxY: CGFloat = 982
        let s = min(rect.width / (maxX - minX), rect.height / (maxY - minY))
        let ox = rect.midX - (maxX - minX) * s / 2
        let oy = rect.midY - (maxY - minY) * s / 2
        let path = NSBezierPath()
        for i in stride(from: 0, to: birdPoints.count, by: 2) {
            let point = NSPoint(x: ox + (birdPoints[i] - minX) * s, y: oy + (maxY - birdPoints[i + 1]) * s)
            i == 0 ? path.move(to: point) : path.line(to: point)
        }
        path.close()
        return path
    }

    init(stateManager: AppStateManager, onQuit: @escaping () -> Void) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = Self.idleIcon

        let menu = NSMenu()
        menu.addItem(withTitle: "Souffleur v\(soflVersion)", action: nil, keyEquivalent: "")
        secureItem.isHidden = true
        menu.addItem(secureItem)
        loadingItem.isHidden = true
        menu.addItem(loadingItem)
        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        menu.addItem(quitItem)
        statusItem.menu = menu

        cancellable = stateManager.$state
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                self?.onStateChange(state)
            }

        secureTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.checkSecureInput() }
        checkSecureInput()
    }

    /// The app holding Secure Input, by the session's kCGSSessionSecureInputPID; nil when nobody holds it.
    static func secureInputHolder() -> String? {
        guard IsSecureEventInputEnabled() else { return nil }
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        guard let pid = (session?["kCGSSessionSecureInputPID"] as? NSNumber)?.int32Value, pid > 0 else { return "another app" }
        return NSRunningApplication(processIdentifier: pid)?.localizedName ?? "pid \(pid)"
    }

    private func checkSecureInput() {
        let holder = Self.secureInputHolder()
        guard holder != secureHolder else { return }
        secureHolder = holder
        print(holder.map { "Secure Input on: \($0) - hotkeys blocked" } ?? "Secure Input off")
        secureItem.title = holder.map { "Secure Input on: \($0) - click outside its password field" } ?? ""
        secureItem.isHidden = holder == nil
        if let state { onStateChange(state) } else if timer == nil { statusItem.button?.image = idleImage }
    }

    private var idleImage: NSImage { secureHolder == nil ? Self.idleIcon : Self.lockIcon }

    private func animate(_ frames: [NSImage], every interval: TimeInterval) {
        timer?.invalidate()
        frame = 0
        statusItem.button?.image = frames[0]
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            guard let self else { return }
            frame = (frame + 1) % frames.count
            statusItem.button?.image = frames[frame]
        }
    }

    private func onStateChange(_ state: AppState) {
        self.state = state
        loadingItem.isHidden = state != .loading
        switch state {
        case .recording:
            animate(Self.recordingIcons, every: 0.5)
        case .loading:
            animate(Self.loadingIcons, every: 0.5)
        case .processing, .postprocessing:
            animate(Self.busyIcons, every: 0.07)
        default:
            timer?.invalidate()
            timer = nil
            statusItem.button?.image = idleImage
        }
    }
}

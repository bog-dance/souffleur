import AVFoundation

/// A short sound when recording starts: a sound file from `[beep] sound` or a built-in tone.
/// Preloaded, so play() costs nothing on the hotkey path.
final class Beep {
    private let player: AVAudioPlayer?

    init(volume: Double, sound: String) {
        if let url = Self.resolve(sound), let file = try? AVAudioPlayer(contentsOf: url) {
            player = file
        } else {
            if !sound.isEmpty { print("Beep sound not found: \(sound), using the built-in tone") }
            player = try? AVAudioPlayer(data: Self.wav())
        }
        player?.volume = Float(volume)
        player?.prepareToPlay()
    }

    func play() {
        guard let player else { return }
        player.currentTime = 0
        player.play()
    }

    private static func resolve(_ sound: String) -> URL? {
        guard !sound.isEmpty else { return nil }
        let fm = FileManager.default
        if sound.contains("/") {
            let path = (sound as NSString).expandingTildeInPath
            return fm.fileExists(atPath: path) ? URL(fileURLWithPath: path) : nil
        }
        for dir in [NSHomeDirectory() + "/Library/Sounds", "/System/Library/Sounds"] {
            for ext in ["aiff", "aif", "caf", "wav", "m4a"] {
                let path = "\(dir)/\(sound).\(ext)"
                if fm.fileExists(atPath: path) { return URL(fileURLWithPath: path) }
            }
        }
        return nil
    }

    private static func wav(frequency: Double = 1800, duration: Double = 0.04, rate: Int = 44100) -> Data {
        let count = Int(duration * Double(rate))
        let fade = Int(0.005 * Double(rate))
        var samples = [Int16](repeating: 0, count: count)
        for i in 0..<count {
            let envelope = min(1, Double(min(i, count - 1 - i)) / Double(fade))
            samples[i] = Int16(sin(2 * .pi * frequency * Double(i) / Double(rate)) * envelope * 0.8 * Double(Int16.max))
        }
        var data = Data()
        func append<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        let bytes = UInt32(count * 2)
        data.append(contentsOf: Array("RIFF".utf8)); append(36 + bytes)
        data.append(contentsOf: Array("WAVEfmt ".utf8)); append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
        append(UInt32(rate)); append(UInt32(rate * 2)); append(UInt16(2)); append(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); append(bytes)
        samples.forEach { append($0) }
        return data
    }
}

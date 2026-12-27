import Foundation

/// Core ML compiles the models for the Neural Engine on first load (30-60 s) and keeps the result in
/// ~/Library/Caches/<process>/com.apple.e5rt.e5bundlecache, a path it does not let us choose. Whoever empties
/// ~/Library/Caches makes the next start compile again, so the real folder lives in Application Support and Caches
/// only holds a symlink to it. The system half of the cache (/Library/Caches/com.apple.aned) is keyed to the inodes of
/// this folder: it can be moved, but a copy of it is worthless.
enum NeuralCache {
    private static let fm = FileManager.default

    static var folder: URL {
        fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!.appendingPathComponent("souffleur/neural-cache")
    }

    static var link: URL {
        fm.urls(for: .cachesDirectory, in: .userDomainMask).first!
            .appendingPathComponent(ProcessInfo.processInfo.processName)
            .appendingPathComponent("com.apple.e5rt.e5bundlecache")
    }

    /// Puts the symlink in place, taking over a cache that Core ML already made there.
    static func pin() {
        do {
            if (try? fm.destinationOfSymbolicLink(atPath: link.path)) == folder.path {
                if !fm.fileExists(atPath: folder.path) { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
                return
            }
            try fm.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
            if (try? fm.attributesOfItem(atPath: link.path)) != nil {
                if fm.fileExists(atPath: folder.path) {
                    try fm.removeItem(at: link)
                } else {
                    try fm.moveItem(at: link, to: folder)
                }
            }
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try fm.createSymbolicLink(at: link, withDestinationURL: folder)
            print("Neural Engine cache: \(link.path) -> \(folder.path)")
        } catch {
            print("Warning: could not pin the Neural Engine cache: \(error.localizedDescription)")
        }
    }

    /// Compilations cut short (a reboot, say) leave their half-made bundle behind, up to 600 MB each.
    static func removeLeftovers() {
        guard let items = fm.enumerator(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for case let item as URL in items where item.pathExtension == "bundle" {
            items.skipDescendants()
            guard item.lastPathComponent.contains(".tmp."),
                  let modified = try? item.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  modified.timeIntervalSinceNow < -600 else { continue }
            try? fm.removeItem(at: item)
        }
    }
}

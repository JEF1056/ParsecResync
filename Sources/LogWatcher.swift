import Foundation
import CoreServices

// Follows /Users/Shared/.parsec/log.txt and log.1.txt by name.
// FSEvents gives immediacy; a 2 s poll is the safety net (missed events,
// directory appearing late, rotation races). Handles truncation/rotation by
// re-reading from 0 and deduplicating recent lines by hash.
final class LogWatcher {
    static let defaultLogDir = "/Users/Shared/.parsec"
    static let fileNames = ["log.txt", "log.1.txt"]

    // Set from config (parsec_log_dir); the host's log location depends on how
    // parsecd is launched (root runs log under /var/root/.parsec).
    var logDir = LogWatcher.defaultLogDir

    var onLines: ([String]) -> Void = { _ in }

    private struct FileState { var offset: Int = 0 }
    private var states: [String: FileState] = [:]
    private var recentHashes: [String] = []          // ring buffer of processed line hashes
    private let hashLimit = 500
    private var streamRef: FSEventStreamRef?

    deinit { stop() }

    func start() {
        // Seed offsets at EOF: history is handled by the launch replay, not here.
        for name in Self.fileNames { seed(name) }

        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            let watcher = Unmanaged<LogWatcher>.fromOpaque(info).takeUnretainedValue()
            watcher.poll()
        }
        guard let stream = FSEventStreamCreate(
                kCFAllocatorDefault, callback, &context,
                [logDir] as CFArray,
                FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                0.4, UInt32(kFSEventStreamCreateFlagNone)) else { return }
        streamRef = stream
        FSEventStreamSetDispatchQueue(stream, DispatchQueue.main)
        FSEventStreamStart(stream)
    }

    func stop() {
        if let stream = streamRef {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            streamRef = nil
        }
    }

    private func seed(_ name: String) {
        let path = "\(logDir)/\(name)"
        if let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int {
            states[name] = FileState(offset: size)
        } else {
            states[name] = nil
        }
    }

    // Reads new complete lines from both files. Safe to call repeatedly.
    func poll() {
        var fresh: [String] = []
        for name in Self.fileNames {
            let path = "\(logDir)/\(name)"
            guard let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int else {
                states[name] = nil
                continue
            }
            var offset = states[name]?.offset ?? 0
            if size < offset { offset = 0 }          // truncated or rotated
            guard size > offset else { states[name] = FileState(offset: offset); continue }

            guard let handle = FileHandle(forReadingAtPath: path) else { continue }
            defer { try? handle.close() }
            handle.seek(toFileOffset: UInt64(offset))
            guard let data = try? handle.read(upToCount: size - offset), !data.isEmpty else {
                states[name] = FileState(offset: offset)
                continue
            }
            // Only complete lines: hold back a trailing partial line.
            guard let lastNewline = data.lastIndex(of: 0x0a) else {
                states[name] = FileState(offset: offset)
                continue
            }
            let complete = data[data.startIndex...lastNewline]
            let text = String(decoding: complete, as: UTF8.self)
            for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
                let s = String(line)
                if s.isEmpty { continue }
                let hash = stableHash(s)
                if recentHashes.contains(hash) { continue }   // rotation overlap duplicate
                recentHashes.append(hash)
                if recentHashes.count > hashLimit { recentHashes.removeFirst(recentHashes.count - hashLimit) }
                fresh.append(s)
            }
            states[name] = FileState(offset: offset + complete.count)
        }
        if !fresh.isEmpty { onLines(fresh) }
    }

    // Last N lines of log.txt for the launch-time session resume (edge case 14.6).
    func recentLogLines(count: Int = 200) -> [String] {
        let path = "\(logDir)/log.txt"
        guard let handle = FileHandle(forReadingAtPath: path) else { return [] }
        defer { try? handle.close() }
        let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int ?? 0
        guard size > 0 else { return [] }
        let tailSize = min(size, 256 * 1024)
        handle.seek(toFileOffset: UInt64(size - tailSize))
        guard let data = try? handle.read(upToCount: tailSize) else { return [] }
        let text = String(decoding: data, as: UTF8.self)
        return Array(text.split(separator: "\n", omittingEmptySubsequences: true).suffix(count)).map(String.init)
    }

    private func stableHash(_ s: String) -> String {
        // FNV-1a; String.hashValue is not stable across launches but this ring
        // lives within one process, so any deterministic hash works.
        var h: UInt64 = 0xcbf29ce484222325
        for byte in s.utf8 {
            h ^= UInt64(byte)
            h = h &* 0x100000001b3
        }
        return String(h, radix: 16)
    }
}
import Foundation
import CoreServices

// Follows log.txt and log.1.txt in every watched directory.
// FSEvents gives immediacy; a 2 s poll is the safety net (missed events,
// directory appearing late, rotation races). Handles truncation/rotation by
// re-reading from 0 and deduplicating recent lines by hash.
final class LogWatcher {
    // Where parsecd writes its log depends on how it was launched and on the
    // machine. A user-run host logs under its own home; an older setup used the
    // shared path. Follow both so neither machine goes silent.
    static let defaultLogDirs = ["/Users/Shared/.parsec", NSHomeDirectory() + "/.parsec"]
    static let fileNames = ["log.txt", "log.1.txt"]

    // Config parsec_log_dir is followed first, then both defaults. Watching a
    // second copy is harmless: poll() deduplicates lines by hash.
    var logDirs = LogWatcher.defaultLogDirs

    // Config value plus the defaults, in that order, without repeats.
    static func dirs(configured: String) -> [String] {
        var dirs: [String] = []
        for candidate in [configured] + defaultLogDirs where !candidate.isEmpty {
            if !dirs.contains(candidate) { dirs.append(candidate) }
        }
        return dirs
    }

    var onLines: ([String]) -> Void = { _ in }

    private var states: [String: Int] = [:]          // file path -> read offset
    private var recentHashes: [Int] = []             // FIFO order of recentHashesSet
    private var recentHashSet: Set<Int> = []
    private let hashLimit = 500
    private var streamRef: FSEventStreamRef?

    deinit { stop() }

    func start() {
        // Seed offsets at EOF: history is handled by the launch replay, not here.
        for dir in logDirs {
            for name in Self.fileNames {
                let path = "\(dir)/\(name)"
                states[path] = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int
            }
        }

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
                logDirs as CFArray,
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

    func poll() {
        var fresh: [String] = []
        for dir in logDirs {
            for name in Self.fileNames {
                let path = "\(dir)/\(name)"
                guard let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int else {
                    states[path] = nil
                    continue
                }
                var offset = states[path] ?? 0
                if size < offset { offset = 0 }          // truncated or rotated
                guard size > offset else { states[path] = offset; continue }

                guard let handle = FileHandle(forReadingAtPath: path) else { continue }
                defer { try? handle.close() }
                handle.seek(toFileOffset: UInt64(offset))
                guard let data = try? handle.read(upToCount: size - offset), !data.isEmpty else {
                    states[path] = offset
                    continue
                }
                // Only complete lines: hold back a trailing partial line.
                guard let lastNewline = data.lastIndex(of: 0x0a) else {
                    states[path] = offset
                    continue
                }
                let complete = data[data.startIndex...lastNewline]
                let text = String(decoding: complete, as: UTF8.self)
                for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
                    let s = String(line)
                    if s.isEmpty { continue }
                    // hashValue is stable within this process, which is all the dedup needs.
                    let hash = s.hashValue
                    if recentHashSet.contains(hash) { continue }   // rotation overlap duplicate
                    recentHashSet.insert(hash)
                    recentHashes.append(hash)
                    if recentHashes.count > hashLimit { recentHashSet.remove(recentHashes.removeFirst()) }
                    fresh.append(s)
                }
                states[path] = offset + complete.count
            }
        }
        if !fresh.isEmpty { onLines(fresh) }
    }

    // Last N lines of log.txt for the launch-time session resume (edge case 14.6).
    // Uses the first watched directory that has a log.txt.
    func recentLogLines(count: Int = 200) -> [String] {
        for dir in logDirs {
            let lines = recentLogLines(dir: dir, count: count)
            if !lines.isEmpty { return lines }
        }
        return []
    }

    private func recentLogLines(dir: String, count: Int) -> [String] {
        let path = "\(dir)/log.txt"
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
}
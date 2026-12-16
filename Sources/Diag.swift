import Foundation

// Append-only evidence trail. The app had no persistent log, so scan timings
// and outcomes were unrecoverable after a session — one lost /debug round.
// Capped at 128 KB: when full, the file starts fresh rather than growing.
enum Diag {
    // Test hook: silence or capture.
    static var log: (String) -> Void = { write($0) }

    private static func write(_ msg: String) {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ParsecResync", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("parsecresync.log")
        let df = DateFormatter()
        df.dateFormat = "MM-dd HH:mm:ss.SSS"
        let line = Data("\(df.string(from: Date())) \(msg)\n".utf8)
        // Capped at 128 KB: when full, start fresh rather than grow.
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        if size > 131_072 { try? line.write(to: url); return }
        if let h = try? FileHandle(forWritingTo: url) {
            defer { h.closeFile() }
            h.seekToEndOfFile()
            try? h.write(contentsOf: line)
        } else {
            try? line.write(to: url)
        }
    }
}
import Foundation

// Persists applied-display state to ~/Library/Application Support/ParsecResync/state.json
// and manages the single-instance lock file (PLAN edge cases 14.1 and 14.5).
final class StateStore {
    struct SavedState: Codable {
        var displayUUID: String = ""
        var resW: Int = 0
        var resH: Int = 0
        var hz: Int = 0
        var normalW: Int = 0
        var normalH: Int = 0
        var normalHz: Int = 0
        var restoreCmd: String = ""
        var detectedWidth: Int? = nil
        var detectedHeight: Int? = nil
        var detectedRefresh: Int? = nil
        var sessionIds: [String] = []
        var deferredResign: Bool = false
    }

    let dir: URL
    var stateURL: URL { dir.appendingPathComponent("state.json") }
    var lockURL: URL { dir.appendingPathComponent("parsecresync.lock") }
    var configURL: URL { dir.appendingPathComponent("config.json") }

    init(dir: URL? = nil) {
        self.dir = dir ?? Resigner.appSupportDir
    }

    func ensureDir() {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    // MARK: - Lock file (edge case 14.5)

    // Returns true when this instance may run. A second instance finds a live
    // foreign PID in the lock file and quits at once.
    func acquireLock() -> Bool {
        ensureDir()
        let pid = ProcessInfo.processInfo.processIdentifier
        if let text = try? String(contentsOf: lockURL, encoding: .utf8), let other = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
            if other != pid {
                // EPERM means the PID exists but is owned by another user (e.g. launchd).
                let rc = kill(other, 0)
                if rc == 0 || (rc == -1 && errno == EPERM) { return false }   // live foreign instance
            }
        }
        try? String(String(pid)).write(to: lockURL, atomically: true, encoding: .utf8)
        return true
    }

    // MARK: - State persistence (edge case 14.1)

    func loadState() -> SavedState? {
        guard let data = try? Data(contentsOf: stateURL) else { return nil }
        return try? JSONDecoder().decode(SavedState.self, from: data)
    }

    func saveState(_ state: SavedState) {
        ensureDir()
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(state) {
            try? data.write(to: stateURL, options: .atomic)
        }
    }

    func clearState() {
        try? FileManager.default.removeItem(at: stateURL)
    }
}
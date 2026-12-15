import Foundation

// Config hot-reload logic shared by the poll timer and the "Reload config"
// menu item (edge case 14.8). Extracted from AppModel so headless tests can
// cover it — AppMain.swift is not part of the test build.
final class ConfigReloader {
    private let url: URL
    private var lastMtime: Date?
    var onReload: ((AppConfig, String?) -> Void)?

    init(url: URL) { self.url = url }

    // Poll timer: load only when the file's mtime moved past the baseline.
    func check() {
        guard let mtime = currentMtime() else { return }
        if lastMtime == nil { lastMtime = mtime; return }   // first sighting sets the baseline
        guard mtime > lastMtime! else { return }
        lastMtime = mtime
        load()
    }

    // "Reload config": always load, and re-stamp the baseline so the poll
    // timer does not reload the same file on its next tick. (Review fix:
    // nil-ing the baseline made check() re-stamp and return before loading.)
    func reloadNow() {
        lastMtime = currentMtime()
        load()
    }

    private func currentMtime() -> Date? {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return attrs?[.modificationDate] as? Date
    }

    private func load() {
        let (config, error) = AppConfig.load(from: url)
        onReload?(config, error)
    }
}
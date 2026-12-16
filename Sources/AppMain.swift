import SwiftUI
import ServiceManagement
import ApplicationServices

// Shared observable state for the menu UI. Built once on the main thread.
final class AppModel: ObservableObject {
    static let shared = AppModel()

    @Published var statusLine = "Starting…"
    @Published var statusTooltip = ""
    @Published var statusIcon = "desktopcomputer"
    @Published var sessionLines: [String] = []
    @Published var appliedLine: String?
    @Published var warnings: [String] = []
    @Published var parsecMissing = false
    @Published var launchAtLogin = false
    @Published var notes: [String] = []

    let store = StateStore()
    var env: SystemEnv!
    var machine: SessionMachine!
    var watcher: LogWatcher?
    private var configReloader: ConfigReloader!
    private var napToken: NSObjectProtocol?

    private init() {}

    func bootstrap() {
        guard env == nil else { return }
        // No App Nap: the log watcher's timer is the heartbeat of the whole app,
        // and a menu-bar-only (LSUIElement) process gets its timers throttled
        // when napped. Hold an activity token for the app's lifetime.
        napToken = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep,
            reason: "Following the Parsec log for session changes")
        // Single instance (edge case 14.5).
        guard store.acquireLock() else {
            note("Another copy of ParsecResync is already running.")
            DispatchQueue.main.async { exit(0) }
            return
        }
        env = SystemEnv(displayplacerPath: Self.displayplacerPath(), parsecdPath: "")
        let (config, configError) = AppConfig.load(from: store.configURL)
        env.parsecdPath = config.parsecdPath
        machine = SessionMachine(config: config, env: env, store: store)
        machine.onChange = { [weak self] in self?.refreshSync() }
        // Surface a bad config.json at launch, not only on a later hot reload.
        if let configError { machine.updateConfig(config, error: configError) }

        // Orphaned applied state from a crash/reboot (edge case 14.1).
        machine.recoverOnLaunch()

        // Resume a session whose connected. line scrolled past (edge case 14.6).
        resumeFromRecentLog(logDir: config.parsecLogDir)

        // Follow the log (PLAN section 3 part 1).
        let watcher = LogWatcher()
        watcher.logDirs = LogWatcher.dirs(configured: config.parsecLogDir)
        watcher.onLines = { [weak self] lines in
            for line in lines { self?.machine.feed(line) }
        }
        watcher.start()
        self.watcher = watcher

        // Safety-net poll + config hot reload (PLAN section 9).
        let reloader = ConfigReloader(url: store.configURL)
        reloader.onReload = { [weak self] config, error in
            self?.env.parsecdPath = config.parsecdPath
            self?.watcher?.logDirs = LogWatcher.dirs(configured: config.parsecLogDir)
            self?.machine.updateConfig(config, error: error)
        }
        configReloader = reloader
        let pollTimer = Timer.scheduledTimer(withTimeInterval: 0.125, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.watcher?.poll()
            self.configReloader.check()
        }
        let orphanTimer = Timer.scheduledTimer(withTimeInterval: 30.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.machine.tickOrphans()
            // Watchdog: respawn a crashed parsecd without user action.
            // ensureHostRunning skips a missing Parsec install on its own.
            self.ensureHostRunning()
        }
        RunLoop.main.add(pollTimer, forMode: .common)
        RunLoop.main.add(orphanTimer, forMode: .common)

        refreshSync()
        if !FileManager.default.fileExists(atPath: env.parsecdPath) {
            parsecMissing = true
            note("Parsec is not installed at \(env.parsecdPath). If it moved, set parsecd_path in config.json.")
        }
        // Size detection needs passwordless lldb. Say so at launch instead of
        // letting every scan fail quietly 90 s into the first session.
        if env.run("/usr/bin/sudo", ["-n", "/usr/bin/lldb", "--version"], timeout: 10).code != 0 {
            machine.addWarning("Size detection is blocked. Add the sudoers line from the install steps.")
        }

        // One-time input-privilege request: the stock user host inherits this
        // app's Accessibility grant context for injection prompts.
        let axOpts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(axOpts)

        ensureHostRunning()
    }

    // Stock Parsec runs the host as the logged-in user; this app supervises it
    // so a crashed or missing host comes back without user action.
    private func ensureHostRunning() {
        guard FileManager.default.fileExists(atPath: env.parsecdPath),
              env.parsecdPID() == nil else { return }
        // Clear strays first: two parsecds fight over input and the remote
        // cursor jams.
        _ = env.run("/usr/bin/pkill", ["-f", env.parsecdPath])
        env.spawnUserHost()
        note("Started the Parsec host.")
    }

    func restartHost() {
        note("Restarting the Parsec host.")
        // -f with the full path: -x parsecd would also kill macOS's own
        // CoreParsec daemon.
        _ = env.run("/usr/bin/pkill", ["-f", env.parsecdPath])
        // Nothing respawns parsecd for us anymore; spawn it after the old
        // instance is gone.
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) { [weak self] in
            self?.env.spawnUserHost()
        }
    }

    // MARK: - Launch resume (edge case 14.6)

    private func resumeFromRecentLog(logDir: String) {
        var active: [String: String] = [:]     // ident -> name, connect minus disconnect
        let watcher = LogWatcher()
        watcher.logDirs = LogWatcher.dirs(configured: logDir)
        for line in watcher.recentLogLines(count: 200) {
            switch LogParser.parse(line) {
            case .connect(let ident, let name): active[ident] = name
            case .disconnect(let ident): active[ident] = nil
            case .parsecRestart: break
            case nil: break
            }
        }
        let idents: [(ident: String, name: String)] = active.map { (ident: $0.key, name: $0.value) }
        if !idents.isEmpty { machine.resumeSessions(idents) }
    }

    // MARK: - Menu actions

    func resetState() { machine.resetState(); note("State reset.") }

    func toggleLaunchAtLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled { try service.unregister() } else { try service.register() }
        } catch {
            note("Launch at Login failed: \(error.localizedDescription)")
        }
        launchAtLogin = (SMAppService.mainApp.status == .enabled)
    }

    func note(_ message: String) {
        notes.append(message)
        if notes.count > 3 { notes.removeFirst(notes.count - 3) }
        refreshSync()
    }

    // MARK: - UI refresh

    private func refreshSync() {
        guard let machine else { return }
        statusLine = machine.statusLine
        statusTooltip = machine.statusTooltip
        warnings = machine.warnings
        parsecMissing = !FileManager.default.fileExists(atPath: env.parsecdPath)
        launchAtLogin = (SMAppService.mainApp.status == .enabled)

        sessionLines = machine.sessions.map(\.ident)
        if let a = machine.applied {
            if let d = a.detected {
                appliedLine = "Detected \(d.width)x\(d.height), applied \(a.resW)x\(a.resH)@\(a.hz)"
            } else {
                appliedLine = "Applied \(a.resW)x\(a.resH)@\(a.hz) from a config rule"
            }
        } else {
            appliedLine = nil
        }

        switch machine.status {
        case .idle: statusIcon = "desktopcomputer"
        case .scanning: statusIcon = "magnifyingglass"
        case .applied: statusIcon = "checkmark.circle.fill"
        case .degraded: statusIcon = "exclamationmark.triangle.fill"
        case .actionNeeded: statusIcon = "exclamationmark.circle.fill"
        }
    }

    // MARK: - Binary locations

    static func displayplacerPath() -> String {
        // Embedded copy first (PLAN section 9); Homebrew fallback for dev rigs.
        if let url = Bundle.main.url(forResource: "displayplacer", withExtension: nil),
           FileManager.default.isExecutableFile(atPath: url.path) {
            return url.path
        }
        for candidate in ["/opt/homebrew/bin/displayplacer", "/usr/local/bin/displayplacer"] {
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return "/opt/homebrew/bin/displayplacer"
    }
}

// MARK: - Menu UI

struct StatusLabelView: View {
    @ObservedObject var model = AppModel.shared
    var body: some View {
        Image(systemName: model.statusIcon)
            .help(model.statusTooltip)
    }
}

struct MenuContentView: View {
    @ObservedObject var model = AppModel.shared

    var body: some View {
        Text(model.statusLine)
        if model.parsecMissing {
            Text("Parsec not found")
                .foregroundStyle(.secondary)
        }
        ForEach(model.sessionLines, id: \.self) { line in
            Text("Session: \(line)").foregroundStyle(.secondary)
        }
        if let applied = model.appliedLine {
            Text(applied).foregroundStyle(.secondary)
        }
        ForEach(model.warnings, id: \.self) { warning in
            Label(warning, systemImage: "exclamationmark.triangle")
                .foregroundStyle(.yellow)
        }
        ForEach(model.notes, id: \.self) { note in
            Text(note).foregroundStyle(.secondary)
        }
        Divider()
        Button("Restart Parsec host") { model.restartHost() }
        Toggle("Launch at Login", isOn: Binding(
            get: { model.launchAtLogin },
            set: { _ in model.toggleLaunchAtLogin() }))
        Button("Reset state") { model.resetState() }
        Divider()
        Button("Quit ParsecResync") { NSApp.terminate(nil) }
    }
}

@main
struct ParsecResyncApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        MenuBarExtra {
            MenuContentView()
        } label: {
            StatusLabelView()
        }
        .menuBarExtraStyle(.menu)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        AppModel.shared.bootstrap()
    }
}
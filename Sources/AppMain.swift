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
    @Published var resignNeeded = false
    @Published var parsecMissing = false
    @Published var launchAtLogin = false
    @Published var notes: [String] = []

    let store = StateStore()
    var env: SystemEnv!
    var machine: SessionMachine!
    var watcher: LogWatcher?
    private var timers: [Timer] = []
    private var configReloader: ConfigReloader!
    private var configError: String?

    private init() {}

    func bootstrap() {
        guard env == nil else { return }
        // Single instance (edge case 14.5).
        guard store.acquireLock() else {
            note("Another ParsecResync instance is running. Quitting.")
            DispatchQueue.main.async { exit(0) }
            return
        }
        env = SystemEnv(displayplacerPath: Self.displayplacerPath(), parsecdPath: "")
        let (config, configError) = AppConfig.load(from: store.configURL)
        self.configError = configError
        env.parsecdPath = config.parsecdPath
        machine = SessionMachine(config: config, env: env, store: store)
        machine.onChange = { [weak self] in self?.refreshSync() }
        machine.onNeedResign = { [weak self] in self?.performResign() }

        // Orphaned applied state from a crash/reboot (edge case 14.1).
        machine.recoverOnLaunch()

        // Resume a session whose connected. line scrolled past (edge case 14.6).
        resumeFromRecentLog(logDir: config.parsecLogDir)

        // Follow the log (PLAN section 3 part 1).
        let watcher = LogWatcher()
        watcher.logDir = config.parsecLogDir
        watcher.onLines = { [weak self] lines in
            for line in lines { self?.machine.feed(line) }
        }
        watcher.start()
        self.watcher = watcher

        // Safety-net poll + config hot reload (PLAN section 9).
        let reloader = ConfigReloader(url: store.configURL)
        reloader.onReload = { [weak self] config, error in
            self?.env.parsecdPath = config.parsecdPath
            self?.watcher?.logDir = config.parsecLogDir
            self?.machine.updateConfig(config, error: error)
        }
        configReloader = reloader
        let pollTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.watcher?.poll()
            self.configReloader.check()
        }
        let orphanTimer = Timer.scheduledTimer(withTimeInterval: 30.0, repeats: true) { [weak self] _ in
            self?.machine.tickOrphans()
            // Watchdog: respawn a crashed parsecd without user action.
            if self?.env.parsecdPID() == nil { self?.ensureRootHost() }
        }
        RunLoop.main.add(pollTimer, forMode: .common)
        RunLoop.main.add(orphanTimer, forMode: .common)
        timers = [pollTimer, orphanTimer]

        refreshSync()
        firstRunSignatureCheck()

        // One-time input-privilege request: the stock user host inherits this
        // app's Accessibility grant context for injection prompts.
        let axOpts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(axOpts)

        ensureRootHost()
    }

    // Stock Parsec runs the host as the logged-in user; this app supervises it
    // so a crashed or missing host comes back without user action.
    private func ensureRootHost() {
        guard env.parsecdPID() == nil else { return }
        // Clear strays (root leftovers from the old design, duplicates) first:
        // two parsecds fight over input and the remote cursor jams.
        _ = env.run("/usr/bin/pkill", ["-f", env.parsecdPath])
        env.spawnUserHost()
        note("Started Parsec host.")
    }

    func restartHostAsRoot() {
        restartParsec()
        note("Restarting Parsec host.")
    }

    // MARK: - First run / re-sign (PLAN sections 7 and 14)

    private func firstRunSignatureCheck() {
        let state = Resigner.signatureState(at: env.parsecdPath)
        switch state {
        case .missing:
            parsecMissing = true
            note("Parsec not found at \(env.parsecdPath). Set parsecd_path in config.json if it moved.")
            refreshSync()
        case .originalSigned:
            // Stock Developer ID parsecd is fine: lldb scans run via sudo -n,
            // no re-sign needed.
            refreshSync()
        case .okAdhoc, .unknown:
            refreshSync()
        }
    }

    func performResign() {
        guard Resigner.signatureState(at: env.parsecdPath) != .missing else {
            note("Parsec not found at \(env.parsecdPath). Nothing to re-sign.")
            return
        }
        resignNeeded = false
        let path = env.parsecdPath
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let error = Resigner.resign(parsecdPath: path)
            DispatchQueue.main.async {
                guard let self else { return }
                if let error {
                    self.note("Re-sign failed: \(error)")
                    self.resignNeeded = true
                    self.machine.markDegraded("Re-sign declined or failed; config rules only.")
                } else {
                    self.note("parsecd re-signed. Restarting Parsec so the new binary takes effect.")
                    self.restartParsec()
                    self.verifyParsecStarted(attempt: 0)
                }
                self.refreshSync()
            }
        }
    }

    // PLAN section 7 steps 5-6 and its failure path: after a re-sign, parsecd
    // must come back up. If it fails to start (SIGKILL at exec), restore the
    // backup and redo from step 2 once; if that also fails, leave the working
    // original in place so Parsec keeps running.
    // shortcut: verifies process presence only; PLAN's me_rate registration log
    // line is not checked — upgrade if users report a running-but-unregistered parsecd.
    private func verifyParsecStarted(attempt: Int) {
        let path = env.parsecdPath
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let self else { return }
            guard self.env.parsecdPID() == nil else { return }   // parsecd came back; fine
            if attempt == 0 {
                self.note("parsecd did not start after re-sign; restoring the backup and redoing the re-sign.")
            }
            DispatchQueue.global(qos: .userInitiated).async {
                _ = Resigner.restoreBackup(parsecdPath: path)
                let error = attempt == 0 ? Resigner.resign(parsecdPath: path) : nil
                DispatchQueue.main.async {
                    if let error {
                        self.note("Re-sign redo failed: \(error)")
                        self.resignNeeded = true
                        self.machine.markDegraded("Re-sign declined or failed; config rules only.")
                    } else if attempt == 0 {
                        self.restartParsec()
                        self.verifyParsecStarted(attempt: 1)
                    } else {
                        self.note("parsecd still will not start after re-sign; restored the original binary.")
                        self.resignNeeded = true
                        self.machine.markDegraded("Re-sign failed twice; config rules only.")
                    }
                    self.refreshSync()
                }
            }
        }
    }

    private func restartParsec() {
        // -f with the full path: -x parsecd would also kill macOS's own
        // CoreParsec daemon.
        _ = env.run("/usr/bin/pkill", ["-f", env.parsecdPath])
        // Nothing respawns parsecd for us anymore; spawn it after the old
        // instance is gone.
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) { [weak self] in
            self?.env.spawnUserHost()
        }
    }

    // MARK: - Config hot reload (edge case 14.8)

    func reloadConfigNow() {
        configReloader.reloadNow()
        note("Config reloaded.")
    }

    // MARK: - Launch resume (edge case 14.6)

    private func resumeFromRecentLog(logDir: String) {
        var active: [String: String] = [:]     // ident -> name, connect minus disconnect
        let watcher = LogWatcher()
        watcher.logDir = logDir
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

    func resetState() { machine.resetState(); note("State reset.") ; refreshSync() }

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
        resignNeeded = machine.deferredResign || Resigner.needsResign(at: env.parsecdPath)
        parsecMissing = Resigner.signatureState(at: env.parsecdPath) == .missing
        launchAtLogin = (SMAppService.mainApp.status == .enabled)

        sessionLines = machine.sessions.map(\.ident)
        if let a = machine.applied {
            if let d = a.detected {
                appliedLine = "Detected \(d.width)x\(d.height) → applied \(a.resW)x\(a.resH)@\(a.hz)"
            } else {
                appliedLine = "Applied \(a.resW)x\(a.resH)@\(a.hz) (config rule)"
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
        Button("Reload config") { model.reloadConfigNow() }
        Button("Restart host") { model.restartHostAsRoot() }
        Button(model.resignNeeded ? "Re-sign parsecd (needed)" : "Re-sign parsecd") {
            model.performResign()
        }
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
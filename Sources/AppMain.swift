import SwiftUI
import ServiceManagement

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
    private var lastConfigMtime: Date?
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
        machine.onChange = { [weak self] in self?.refresh() }
        machine.onNeedResign = { [weak self] in self?.performResign(admin: true) }

        // Orphaned applied state from a crash/reboot (edge case 14.1).
        machine.recoverOnLaunch()

        // Resume a session whose connected. line scrolled past (edge case 14.6).
        resumeFromRecentLog()

        // Follow the log (PLAN section 3 part 1).
        let watcher = LogWatcher()
        watcher.onLines = { [weak self] lines in
            for line in lines { self?.machine.feed(line) }
        }
        watcher.start()
        self.watcher = watcher

        // Safety-net poll + config hot reload (PLAN section 9).
        let pollTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.watcher?.poll()
            self.checkConfigFile()
        }
        let orphanTimer = Timer.scheduledTimer(withTimeInterval: 30.0, repeats: true) { [weak self] _ in
            self?.machine.tickOrphans()
        }
        RunLoop.main.add(pollTimer, forMode: .common)
        RunLoop.main.add(orphanTimer, forMode: .common)
        timers = [pollTimer, orphanTimer]

        refreshSync()
        firstRunSignatureCheck()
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
            // One admin dialog covers copy + sign + move (edge case 14).
            performResign(admin: true)
        case .okAdhoc, .unknown:
            refreshSync()
        }
    }

    func performResign(admin: Bool) {
        guard Resigner.signatureState(at: env.parsecdPath) != .missing else {
            note("Parsec not found at \(env.parsecdPath). Nothing to re-sign.")
            return
        }
        resignNeeded = false
        let path = env.parsecdPath
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let error = Resigner.resign(parsecdPath: path, admin: admin)
            DispatchQueue.main.async {
                guard let self else { return }
                if let error {
                    self.note("Re-sign failed: \(error)")
                    self.resignNeeded = true
                    self.machine.markDegraded("Re-sign declined or failed; config rules only.")
                } else {
                    self.note("parsecd re-signed. Restarting Parsec so the new binary takes effect.")
                    self.restartParsec()
                }
                self.refreshSync()
            }
        }
    }

    private func restartParsec() {
        if env.parsecdPID() == nil {
            _ = env.run("/usr/bin/open", ["-a", "Parsec"])
        } else {
            // launchd respawns parsecd with the new binary (proven behavior).
            _ = env.run("/usr/bin/pkill", ["-x", "parsecd"])
        }
    }

    // MARK: - Config hot reload (edge case 14.8)

    private func checkConfigFile() {
        let url = store.configURL
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let mtime = attrs[.modificationDate] as? Date else { return }
        if lastConfigMtime == nil { lastConfigMtime = mtime; return }
        guard mtime > lastConfigMtime! else { return }
        lastConfigMtime = mtime
        let (config, error) = AppConfig.load(from: url)
        env.parsecdPath = config.parsecdPath
        machine.updateConfig(config, error: error)
    }

    func reloadConfigNow() {
        lastConfigMtime = nil
        checkConfigFile()
        if lastConfigMtime == nil {
            // File absent or unreadable: force a load anyway.
            let (config, error) = AppConfig.load(from: store.configURL)
            env.parsecdPath = config.parsecdPath
            machine.updateConfig(config, error: error)
        }
        note("Config reloaded.")
    }

    // MARK: - Launch resume (edge case 14.6)

    private func resumeFromRecentLog() {
        var active: [String: String] = [:]     // ident -> name, connect minus disconnect
        for line in LogWatcher.recentLogLines(count: 200) {
            switch LogParser.parse(line) {
            case .connect(let ident, let name): active[ident] = name
            case .disconnect(let ident, _): active[ident] = nil
            case .parsecRestart, .streamDisplay: break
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

    func refresh() { refreshSync() }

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
        Button(model.resignNeeded ? "Re-sign parsecd (needed)" : "Re-sign parsecd") {
            model.performResign(admin: true)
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
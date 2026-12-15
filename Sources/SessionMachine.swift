import Foundation

// Session state machine — PLAN sections 4 and 6, edge cases from section 14.
// All methods must be called on the main thread (log watcher and timers deliver there).
final class SessionMachine {
    struct AppliedState {
        var displayUUID: String
        var resW: Int
        var resH: Int
        var hz: Int
        var normalW: Int
        var normalH: Int
        var normalHz: Int
        var restoreCmd: String
        var detected: DetectedResolution?
    }

    struct Session {
        var ident: String
        var name: String
        var rule: DeviceRule?
        var lastActivity: Date
        var scanDone = false        // detection resolved or schedule finished
        var needsRescan = false     // set after a parsecd restart marker
    }

    private(set) var sessions: [Session] = []
    private(set) var applied: AppliedState?
    private(set) var lastStreamContextID: Int?
    private(set) var warnings: [String] = []
    private(set) var degraded = false          // conf-rules-only mode (no re-sign / scans keep failing)
    private(set) var deferredResign = false    // re-sign waits for the last disconnect (edge 14.9)

    var config: AppConfig
    let env: SystemEnv
    let store: StateStore
    var onNeedResign: (() -> Void)?
    var onChange: (() -> Void)?

    static let scanDelays: [TimeInterval] = [10, 25, 45, 75]   // high-range scans (PLAN section 6)
    static let fullScanDelay: TimeInterval = 90
    static let orphanTimeout: TimeInterval = 300               // 5 minutes without activity
    static let forceApplyDelay: TimeInterval = 2               // let Parsec log the captured display first

    init(config: AppConfig, env: SystemEnv, store: StateStore) {
        self.config = config
        self.env = env
        self.store = store
    }

    // MARK: - Log input

    func feed(_ line: String) {
        guard let event = LogParser.parse(line) else { return }
        switch event {
        case .connect(let ident, let name): handleConnect(ident: ident, name: name)
        case .disconnect(let ident, _): handleDisconnect(ident: ident)
        case .parsecRestart: handleRestart()
        case .streamDisplay(let id):
            lastStreamContextID = id
            persist()
        }
    }

    private func handleConnect(ident: String, name: String) {
        if let idx = sessions.firstIndex(where: { $0.ident == ident }) {
            // Duplicate connect line for a live session (seen in real logs): refresh only.
            sessions[idx].lastActivity = env.now()
            persist()
            return
        }
        let rule = config.rule(forDeviceName: name)
        sessions.append(Session(ident: ident, name: name, rule: rule, lastActivity: env.now()))
        if case .force = rule?.action {
            // Conf force wins over detection: apply without waiting for a scan.
            env.schedule(Self.forceApplyDelay) { [weak self] in
                self?.resolveDetection(ident: ident, detected: nil)
            }
        } else if applied == nil && needsDetection(rule) {
            startScans(ident: ident)
        }
        // keep rules and concurrent sessions (a change is already applied):
        // first wins, no new change until all clients leave (PLAN section 4).
        persist()
        onChange?()
    }

    // Detection is only worth running for rules that depend on it (cap or none).
    private func needsDetection(_ rule: DeviceRule?) -> Bool {
        switch rule?.action {
        case .keep, .force: return false
        case .cap, nil: return true
        }
    }

    private func handleDisconnect(ident: String) {
        guard let idx = sessions.firstIndex(where: { $0.ident == ident }) else { return }
        sessions.remove(at: idx)
        if sessions.isEmpty { finishLastSession() }
        persist()
        onChange?()
    }

    // `===== Parsec: Started =====` while sessions are recorded: orphan reset.
    // Re-resolve the parsecd PID (env does that per scan) and resume scanning.
    private func handleRestart() {
        guard !sessions.isEmpty else { return }
        let now = env.now()
        for idx in sessions.indices {
            sessions[idx].lastActivity = now
            sessions[idx].needsRescan = true
            if !sessions[idx].scanDone && needsDetection(sessions[idx].rule) {
                startScans(ident: sessions[idx].ident)
            }
        }
        addWarning("parsecd restarted; resuming detection for \(sessions.count) session(s).")
        persist()
        onChange?()
    }

    // MARK: - Scan schedule (PLAN section 6)

    private func startScans(ident: String) {
        guard session(indexOf: ident) != nil else { return }
        // Signature check before EVERY scan schedule (edge case 14.9).
        if env.signatureNeedsResign() {
            deferredResign = true
            degraded = true
            addWarning("Update pending — will re-sign after session.")
            persist()
            onChange?()
            return
        }
        for delay in Self.scanDelays {
            env.schedule(delay) { [weak self] in self?.attemptScan(ident: ident, fullRange: false) }
        }
        env.schedule(Self.fullScanDelay) { [weak self] in self?.attemptScan(ident: ident, fullRange: true) }
    }

    private func attemptScan(ident: String, fullRange: Bool) {
        guard let idx = sessions.firstIndex(where: { $0.ident == ident }) else { return }  // edge 14.3: fast disconnect
        guard applied == nil else { return }                                                // first change wins
        guard !sessions[idx].scanDone else { return }
        guard env.now().timeIntervalSince(sessions[idx].lastActivity) < Self.orphanTimeout else { return }

        // lldb can take up to 150 s: run it off the main thread and re-check
        // every guard when the result lands (edge 14.3: the client may have
        // left, or another scan may have applied, while this one ran).
        env.scanOnceAsync(fullRange: fullRange) { [weak self] detected in
            guard let self else { return }
            guard let idx = self.sessions.firstIndex(where: { $0.ident == ident }) else { return }
            guard self.applied == nil else { return }
            guard !self.sessions[idx].scanDone else { return }

            if let detected {
                self.resolveDetection(ident: ident, detected: detected)
                return
            }
            if fullRange {
                // No hits by t+90 s and the full scan found nothing: conf fallback + warning (PLAN section 4).
                self.sessions[idx].scanDone = true
                self.degraded = true
                self.addWarning("No resolution detected for \(self.sessions[idx].name); config rules only.")
                self.persist()
                self.onChange?()
            }
        }
    }

    // MARK: - Detection -> policy -> apply

    private func resolveDetection(ident: String, detected: DetectedResolution?) {
        guard let idx = sessions.firstIndex(where: { $0.ident == ident }) else { return }  // edge 14.3: re-check right before applying
        guard applied == nil else { return }
        sessions[idx].lastActivity = env.now()

        guard let plan = makePlan(session: sessions[idx], detected: detected) else { return }
        commitApply(plan: plan, detected: detected, ident: ident, attempt: 0)
    }

    private func makePlan(session: Session, detected: DetectedResolution?) -> ApplyPlan? {
        let displays = env.displays()
        guard !displays.isEmpty else {
            addWarning("displayplacer list returned nothing; cannot change mode.")
            return nil
        }
        guard let display = Policy.resolveDisplay(in: displays, configUUID: config.displayUUID,
                                                  contextualID: lastStreamContextID) else {
            addWarning("No target display found (check conf \"display\" or connect a display).")
            return nil
        }
        guard let plan = Policy.plan(display: display, detected: detected, rule: session.rule) else {
            if case .keep = session.rule?.action { return nil }   // keep: silent by design
            addWarning("No matching display mode for \(session.name)" +
                        (detected.map { d in " (\(d.width)x\(d.height))" } ?? "") + ".")
            return nil
        }
        return plan
    }

    private func commitApply(plan: ApplyPlan, detected: DetectedResolution?, ident: String, attempt: Int) {
        let result = env.run(env.displayplacerPath, [plan.applyArg], timeout: 20)
        if result.code == 0 {
            setApplied(from: plan, detected: detected, ident: ident)
            return
        }
        if attempt == 0 {
            // Edge case 14.10: retry once after 2 s. Edge 14.3: re-check the
            // session first — if the client left in the window, applying would
            // leave the desktop stuck at the session mode with nothing persisted.
            env.schedule(2) { [weak self] in
                guard let self, self.sessions.contains(where: { $0.ident == ident }) else { return }
                self.commitApply(plan: plan, detected: detected, ident: ident, attempt: 1)
            }
            return
        }
        addWarning("displayplacer failed to apply \(plan.resW)x\(plan.resH)@\(plan.hz). State kept; use Reset state.")
        // Keep state so "Reset state" can clean up (edge case 14.10).
        setApplied(from: plan, detected: detected, ident: ident)
    }

    private func setApplied(from plan: ApplyPlan, detected: DetectedResolution?, ident: String) {
        guard let idx = sessions.firstIndex(where: { $0.ident == ident }) else { return }
        applied = AppliedState(displayUUID: plan.displayUUID,
                               resW: plan.resW, resH: plan.resH, hz: plan.hz,
                               normalW: 0, normalH: 0, normalHz: 0,
                               restoreCmd: plan.restoreCmd,
                               detected: detected)
        if let (nw, nh, nhz) = parseRestoreTarget(plan.restoreCmd) {
            applied?.normalW = nw; applied?.normalH = nh; applied?.normalHz = nhz
        }
        sessions[idx].scanDone = true
        sessions[idx].needsRescan = false
        persist()
        onChange?()
    }

    // MARK: - Last disconnect / restore (edge cases 14.4, 14.9)

    private func finishLastSession() {
        guard let applied else {
            if deferredResign { fireDeferredResign() }
            return
        }
        let appliedSpec = "\(applied.resW)x\(applied.resH)@\(applied.hz)"
        let displays = env.displays()
        guard let display = displays.first(where: { $0.persistentID == applied.displayUUID }) else {
            addWarning("Target display no longer listed; state cleared.")
            self.applied = nil
            if deferredResign { fireDeferredResign() }
            return
        }
        if display.currentSpec != appliedSpec {
            // User changed the mode manually mid-session: keep their choice (edge 14.4).
            addWarning("Display was changed manually during the session; kept \(display.currentSpec).")
            self.applied = nil
            if deferredResign { fireDeferredResign() }
            return
        }
        restore(appliedRestoreCmd: applied.restoreCmd)
    }

    private func restore(appliedRestoreCmd: String) {
        let result = env.run(env.displayplacerPath, [appliedRestoreCmd], timeout: 20)
        if result.code == 0 {
            self.applied = nil
            if deferredResign { fireDeferredResign() }
            persist()
            onChange?()
            return
        }
        env.schedule(2) { [weak self] in
            guard let self else { return }
            let retry = self.env.run(self.env.displayplacerPath, [appliedRestoreCmd], timeout: 20)
            if retry.code == 0 {
                self.applied = nil
                if self.deferredResign { self.fireDeferredResign() }
            } else {
                addWarning("Restore failed; state kept. Use Reset state.")   // edge 14.10: keep state
            }
            self.persist()
            self.onChange?()
        }
    }

    private func fireDeferredResign() {
        deferredResign = false
        onNeedResign?()
    }

    // MARK: - Orphan timeout after parsecd restart (PLAN section 4)

    func tickOrphans() {
        let now = env.now()
        var dropped = false
        sessions.removeAll(where: { session in
            guard session.needsRescan else { return false }
            let stale = now.timeIntervalSince(session.lastActivity) >= Self.orphanTimeout
            if stale { dropped = true }
            return stale
        })
        if dropped && sessions.isEmpty { finishLastSession() }
        persist()
        onChange?()
    }

    // MARK: - Launch recovery (edge cases 14.1, 14.6)

    // Orphaned applied state: state.json says "applied" and the current mode is
    // not the saved normal mode -> restore once, clear state, note it in the menu.
    func recoverOnLaunch() {
        guard let saved = store.loadState() else { return }
        store.clearState()
        deferredResign = false
        guard saved.resW > 0, !saved.restoreCmd.isEmpty else { return }
        let displays = env.displays()
        guard let display = displays.first(where: { $0.persistentID == saved.displayUUID }) else { return }
        let normalSpec = "\(saved.normalW)x\(saved.normalH)@\(saved.normalHz)"
        if display.currentSpec != normalSpec && !normalSpec.hasPrefix("0x0") {
            let result = env.run(env.displayplacerPath, [saved.restoreCmd], timeout: 20)
            if result.code == 0 {
                addWarning("Restored your display mode after an unexpected exit.")
            } else {
                addWarning("Could not restore display mode after unexpected exit; state was cleared.")
            }
        }
        // No persist(): clearState() above already removed state.json and nothing
        // is applied yet, so re-writing a default state would resurrect the file.
        onChange?()
    }

    // Resume sessions whose `connected.` line scrolled past before the app started.
    func resumeSessions(_ idents: [(ident: String, name: String)]) {
        for entry in idents where !sessions.contains(where: { $0.ident == entry.ident }) {
            let rule = config.rule(forDeviceName: entry.name)
            sessions.append(Session(ident: entry.ident, name: entry.name, rule: rule, lastActivity: env.now()))
            if case .force = rule?.action {
                env.schedule(Self.forceApplyDelay) { [weak self] in
                    self?.resolveDetection(ident: entry.ident, detected: nil)
                }
            } else if applied == nil && needsDetection(rule) {
                startScans(ident: entry.ident)
            }
        }
        persist()
        onChange?()
    }

    // MARK: - Menu actions

    func resetState() {
        if let applied {
            _ = env.run(env.displayplacerPath, [applied.restoreCmd], timeout: 20)
        }
        self.applied = nil
        sessions.removeAll()
        warnings.removeAll()
        degraded = false
        deferredResign = false
        store.clearState()
        persist()
        onChange?()
    }

    func updateConfig(_ newConfig: AppConfig, error: String?) {
        config = newConfig
        warnings.removeAll(where: { $0.hasPrefix("Config error") })
        if let error { addWarning(error) }
        persist()
        onChange?()
    }

    func clearWarnings() {
        warnings.removeAll()
        onChange?()
    }

    // Conf-rules-only mode (PLAN "Menu states": Degraded).
    func markDegraded(_ message: String) {
        degraded = true
        addWarning(message)
        persist()
        onChange?()
    }

    // MARK: - Status for the menu (PLAN "Menu states")

    enum Status { case idle, scanning, applied, degraded, actionNeeded }

    var status: Status {
        if deferredResign || warnings.contains(where: { $0.contains("Restore failed") || $0.contains("Config error") }) {
            return .actionNeeded
        }
        if applied != nil { return .applied }
        if !sessions.isEmpty { return .scanning }
        if degraded { return .degraded }
        return .idle
    }

    var statusLine: String {
        switch status {
        case .idle:
            return "Idle — no Parsec sessions."
        case .scanning:
            let names = sessions.map(\.name).joined(separator: ", ")
            return "Scanning — waiting for client config (\(names))."
        case .applied:
            if let a = applied, let d = a.detected {
                return "Applied \(d.width)x\(d.height) → \(a.resW)x\(a.resH)@\(a.hz)."
            }
            if let a = applied {
                return "Applied \(a.resW)x\(a.resH)@\(a.hz)."
            }
            return "Applied."
        case .degraded:
            return "Degraded — config rules only (no detection)."
        case .actionNeeded:
            return "Action needed — see warnings below."
        }
    }

    var statusTooltip: String {
        switch status {
        case .idle: return "ParsecResync is watching the Parsec log. Nothing to do."
        case .scanning: return "A client connected. Scanning parsecd memory for its requested resolution (can take up to 90 s)."
        case .applied: return "The captured display is set to the session mode. It restores when the last client leaves."
        case .degraded: return "Detection unavailable. Config rules from config.json still apply."
        case .actionNeeded: return "Re-sign pending, config error, or restore failed. Open the menu for details."
        }
    }

    // MARK: - Helpers

    private func session(indexOf ident: String) -> Session? {
        sessions.first(where: { $0.ident == ident })
    }

    private func addWarning(_ message: String) {
        guard !warnings.contains(message) else { return }
        warnings.append(message)
        if warnings.count > 5 { warnings.removeFirst(warnings.count - 5) }
    }

    // "id:UUID res:2560x1440 hz:100 color_depth:8 scaling:on" -> (2560, 1440, 100)
    private func parseRestoreTarget(_ cmd: String) -> (Int, Int, Int)? {
        var w = 0, h = 0, hz = 0
        for token in cmd.split(separator: " ") {
            if token.hasPrefix("res:") {
                let parts = token.dropFirst(4).split(separator: "x")
                if parts.count == 2 { w = Int(parts[0]) ?? 0; h = Int(parts[1]) ?? 0 }
            } else if token.hasPrefix("hz:") {
                hz = Int(token.dropFirst(3)) ?? 0
            }
        }
        return (w, h, hz)
    }

    private func persist() {
        var saved = StateStore.SavedState()
        if let a = applied {
            saved.displayUUID = a.displayUUID
            saved.resW = a.resW; saved.resH = a.resH; saved.hz = a.hz
            saved.normalW = a.normalW; saved.normalH = a.normalH; saved.normalHz = a.normalHz
            saved.restoreCmd = a.restoreCmd
            if let d = a.detected {
                saved.detectedWidth = d.width; saved.detectedHeight = d.height; saved.detectedRefresh = d.refresh
            }
        }
        saved.sessionIds = sessions.map(\.ident)
        saved.deferredResign = deferredResign
        store.saveState(saved)
    }
}
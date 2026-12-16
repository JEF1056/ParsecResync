import Foundation

// Session state machine — PLAN sections 4 and 6, edge cases from section 14.
// All methods must be called on the main thread (log watcher and timers deliver there).
final class SessionMachine {
    struct AppliedState {
        var resW: Int
        var resH: Int
        var hz: Int
        var restoreCmd: String        // one displayplacer restore command per line, same order as appliedCmds
        var appliedCmds: [String]     // the apply command that put each display into session mode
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
    private(set) var warnings: [String] = []
    private(set) var degraded = false          // config-rules-only mode (scans keep failing)
    private var scanInFlight = false           // a scan takes up to 150 s; ticks that land inside it are skipped
    // persistentID -> pre-session mode, captured on the first apply of an app
    // launch and reused by every later apply. Re-capturing mid-flap (rapid
    // connect/disconnect cycles) is how a restore once locked a display into
    // 60 Hz instead of its usual 100 Hz: the capture caught the display
    // mid-transition. The era survives restores so flapping always restores
    // to the first, clean capture; only "Reset state" clears it.
    private var eraRestore: [String: String] = [:]

    var config: AppConfig
    let env: SystemEnv
    let store: StateStore
    var onChange: (() -> Void)?

    // Retries (PLAN section 6). memscan does not stop parsecd and takes ~0.25 s,
    // so ticks run every 2 s with no client-visible stall: the first tick fires
    // at t+0.1 s and catches a client whose size is already in memory (often it
    // is, from the previous session with the same client); later ticks catch a
    // size that lands in memory during the connect handshake.
    static let scanDelays: [TimeInterval] = Array(stride(from: 0.1, through: 88.0, by: 2.0))
    static let fullScanDelay: TimeInterval = 90
    static let orphanTimeout: TimeInterval = 300               // 5 minutes without activity
    // Apply ~0.05 s after the connect line is seen; the media pause runs in
    // parallel (SystemEnv.pauseMedia is async). The mode switch itself takes
    // ~0.7-0.9 s of GPU time, so it lands at ~0.9 s — just before Parsec's
    // encoder starts (~1 s after connect), which is the clean side of the
    // race. The old 1.5 s margin was lldb-era calibration; memscan does not
    // freeze parsecd. Verify with a real client session.
    static let forceApplyDelay: TimeInterval = 0.05

    init(config: AppConfig, env: SystemEnv, store: StateStore) {
        self.config = config
        self.env = env
        self.store = store
    }

    // Session-list transitions own both side effects: the wake lock while a
    // session is live, and a media pause on each transition (a client enters;
    // the last client leaves). Idempotent per transition, so the orphan-tick
    // poll changes nothing when the session set is unchanged.
    private var sessionLive = false

    @discardableResult
    private func syncSessionState() -> Bool {
        let live = !sessions.isEmpty
        guard live != sessionLive else { return false }
        sessionLive = live
        env.setSessionActive(live)
        env.pauseMedia()
        Diag.log("media paused (live=\(live))")
        return true
    }

    // MARK: - Log input

    func feed(_ line: String) {
        guard let event = LogParser.parse(line) else { return }
        switch event {
        case .connect(let ident, let name): handleConnect(ident: ident, name: name)
        case .disconnect(let ident): handleDisconnect(ident: ident)
        case .parsecRestart: handleRestart()
        }
    }

    private func handleConnect(ident: String, name: String) {
        Diag.log("connect seen \(ident)")
        if let idx = sessions.firstIndex(where: { $0.ident == ident }) {
            // Duplicate connect line for a live session (seen in real logs): refresh only.
            sessions[idx].lastActivity = env.now()
            persist()
            return
        }
        addSession(ident: ident, name: name)
        syncSessionState()
        // keep rules and concurrent sessions (a change is already applied):
        // first wins, no new change until all clients leave (PLAN section 4).
        persist()
        onChange?()
    }

    private func addSession(ident: String, name: String) {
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
        syncSessionState()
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
        addWarning("Parsec restarted. Reading the client size again.")
        persist()
        onChange?()
    }

    // MARK: - Scan schedule (PLAN section 6)

    private func startScans(ident: String) {
        guard sessions.contains(where: { $0.ident == ident }) else { return }
        for delay in Self.scanDelays {
            env.schedule(delay) { [weak self] in self?.attemptScan(ident: ident, lastAttempt: false) }
        }
        env.schedule(Self.fullScanDelay) { [weak self] in self?.attemptScan(ident: ident, lastAttempt: true) }
    }

    // `lastAttempt` marks the final tick, the one that gives up and warns.
    private func attemptScan(ident: String, lastAttempt: Bool) {
        guard let idx = sessions.firstIndex(where: { $0.ident == ident }) else { return }  // edge 14.3: fast disconnect
        guard applied == nil else { return }                                                // first change wins
        guard !sessions[idx].scanDone else { return }
        guard !scanInFlight else { return }   // one lldb attach per process at a time
        guard env.now().timeIntervalSince(sessions[idx].lastActivity) < Self.orphanTimeout else { return }

        // lldb can take up to 150 s: run it off the main thread and re-check
        // every guard when the result lands (edge 14.3: the client may have
        // left, or another scan may have applied, while this one ran).
        let t0 = env.now()
        Diag.log("scan start wide=\(lastAttempt)")
        scanInFlight = true
        env.scanOnceAsync(wide: lastAttempt) { [weak self] detected in
            guard let self else { return }
            self.scanInFlight = false
            Diag.log("scan done wide=\(lastAttempt) detected=\(detected.map { "\($0.width)x\($0.height)" } ?? "nil") after \(Int(self.env.now().timeIntervalSince(t0)))s")
            guard let idx = self.sessions.firstIndex(where: { $0.ident == ident }) else { return }
            guard self.applied == nil else { return }
            guard !self.sessions[idx].scanDone else { return }

            if let detected {
                self.resolveDetection(ident: ident, detected: detected)
                return
            }
            if lastAttempt {
                // No hits by t+90 s and the full scan found nothing: conf fallback + warning (PLAN section 4).
                self.sessions[idx].scanDone = true
                self.degraded = true
                self.addWarning("No resolution detected for \(self.sessions[idx].name). Config rules only.")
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

        let plans = makePlans(session: sessions[idx], detected: detected)
        guard !plans.isEmpty else { return }
        commitApply(plans: plans, detected: detected, ident: ident, attempt: 0)
    }

    // One plan per target display (every connected display unless conf pins
    // one); a display without a matching mode is skipped by Policy.plan.
    private func makePlans(session: Session, detected: DetectedResolution?) -> [ApplyPlan] {
        let displays = env.displays()
        guard !displays.isEmpty else {
            addWarning("No displays found. Nothing to change.")
            return []
        }
        let targets = Policy.targetDisplays(in: displays, configUUID: config.displayUUID)
        guard !targets.isEmpty else {
            addWarning("No display to change. Check the display setting in config.json.")
            return []
        }
        var plans: [ApplyPlan] = []
        for display in targets {
            guard let plan = Policy.plan(display: display, detected: detected, rule: session.rule) else { continue }
            var p = plan
            if let era = eraRestore[display.persistentID] {
                p = ApplyPlan(applyArg: plan.applyArg, resW: plan.resW, resH: plan.resH,
                              hz: plan.hz, restoreCmd: era)
            } else {
                eraRestore[display.persistentID] = plan.restoreCmd
            }
            plans.append(p)
        }
        if plans.isEmpty {
            if case .keep = session.rule?.action { return [] }   // keep: silent by design
            if let d = detected {
                addWarning("No display supports a size close to \(session.name)'s \(d.width)x\(d.height).")
            } else {
                addWarning("No display supports a size close to \(session.name)'s request.")
            }
        } else if plans.count < targets.count {
            addWarning("Skipped \(targets.count - plans.count) displays with no close size.")
        }
        return plans
    }

    private func commitApply(plans: [ApplyPlan], detected: DetectedResolution?, ident: String, attempt: Int) {
        Diag.log("apply start attempt=\(attempt)")
        // One displayplacer call carries every display's command.
        let result = env.run(env.displayplacerPath, plans.map(\.applyArg), timeout: 20)
        if result.code == 0 {
            setApplied(from: plans, detected: detected, ident: ident)
            return
        }
        if attempt == 0 {
            // Edge case 14.10: retry once after 2 s. Edge 14.3: re-check the
            // session first — if the client left in the window, applying would
            // leave the desktop stuck at the session mode with nothing persisted.
            env.schedule(2) { [weak self] in
                guard let self, self.sessions.contains(where: { $0.ident == ident }) else { return }
                self.commitApply(plans: plans, detected: detected, ident: ident, attempt: 1)
            }
            return
        }
        addWarning("Could not switch to \(plans[0].resW)x\(plans[0].resH)@\(plans[0].hz). Use Reset state.")
        // Keep state so "Reset state" can clean up (edge case 14.10).
        setApplied(from: plans, detected: detected, ident: ident)
    }

    private func setApplied(from plans: [ApplyPlan], detected: DetectedResolution?, ident: String) {
        guard let idx = sessions.firstIndex(where: { $0.ident == ident }) else { return }
        let primary = plans[0]   // the menu summary reports the first (main) display
        applied = AppliedState(resW: primary.resW, resH: primary.resH, hz: primary.hz,
                               restoreCmd: plans.map(\.restoreCmd).joined(separator: "\n"),
                               appliedCmds: plans.map(\.applyArg),
                               detected: detected)
        sessions[idx].scanDone = true
        sessions[idx].needsRescan = false
        if detected != nil { degraded = false }   // detection proved working again
        Diag.log("applied \(primary.resW)x\(primary.resH)@\(primary.hz) for \(ident)")
        // The mode change relayouts every window and YouTube Shorts autoplay
        // re-fires on relayout. Pause Chrome again once the resize has landed.
        env.schedule(0.4) { [weak self] in self?.env.pauseChrome() }
        persist()
        onChange?()
    }

    // MARK: - Last disconnect / restore (edge case 14.4)

    private func finishLastSession() {
        guard let applied else { return }
        // Per display (edge 14.4): restore every display still in its session
        // mode; a display the user changed manually keeps their choice, and a
        // display unplugged during the session has nothing to restore.
        let displays = env.displays()
        var restoreArgs: [String] = []
        var keptManual = false
        var missing = false
        for (i, line) in applied.restoreCmd.components(separatedBy: "\n").enumerated() where !line.isEmpty {
            guard let id = cmdInfo(line).id,
                  let display = displays.first(where: { $0.persistentID == id }) else {
                missing = true
                continue
            }
            if i < applied.appliedCmds.count, let spec = cmdInfo(applied.appliedCmds[i]).spec,
               display.currentSpec != spec {
                keptManual = true
                continue
            }
            restoreArgs.append(line)
        }
        if keptManual {
            addWarning("You changed a display during the session. Left it as you set it.")
        }
        if missing {
            addWarning(restoreArgs.isEmpty ? "The display is gone. Nothing to restore."
                                           : "A display was unplugged. Restored the others.")
        }
        guard !restoreArgs.isEmpty else {
            self.applied = nil
            return
        }
        restore(args: restoreArgs)
    }

    private func restore(args: [String]) {
        let result = env.run(env.displayplacerPath, args, timeout: 20)
        Diag.log("restore code=\(result.code) args=\(args)")
        if result.code == 0 {
            self.applied = nil
            env.schedule(0.4) { [weak self] in self?.env.pauseChrome() }   // restore relayouts too
            persist()
            onChange?()
            return
        }
        env.schedule(2) { [weak self] in
            guard let self else { return }
            let retry = self.env.run(self.env.displayplacerPath, args, timeout: 20)
            if retry.code == 0 {
                self.applied = nil
            } else {
                addWarning("Could not restore your display mode. Use Reset state.")   // edge 14.10: keep state
            }
            self.persist()
            self.onChange?()
        }
    }

    // MARK: - Orphan timeout after parsecd restart (PLAN section 4)

    func tickOrphans() {
        let now = env.now()
        var dropped = false
        sessions.removeAll(where: { session in
            guard session.needsRescan || !session.scanDone else { return false }
            let stale = now.timeIntervalSince(session.lastActivity) >= Self.orphanTimeout
            if stale { dropped = true }
            return stale
        })
        if dropped && sessions.isEmpty { finishLastSession() }
        let flipped = syncSessionState()
        guard dropped || flipped else { return }
        persist()
        onChange?()
    }

    // MARK: - Launch recovery (edge cases 14.1, 14.6)

    // Orphaned applied state: state.json says "applied" and the current mode is
    // not the saved normal mode -> restore once, clear state, note it in the menu.
    func recoverOnLaunch() {
        guard let saved = store.loadState() else { return }
        store.clearState()
        guard saved.resW > 0, !saved.restoreCmd.isEmpty else { return }
        // restoreCmd can hold one line per display. A display that is not at the
        // mode saved in its own line was stuck in session mode when we died.
        let displays = env.displays()
        var args: [String] = []
        for line in saved.restoreCmd.components(separatedBy: "\n") where !line.isEmpty {
            let info = cmdInfo(line)
            guard let id = info.id,
                  let display = displays.first(where: { $0.persistentID == id }),
                  let spec = info.spec, display.currentSpec != spec else { continue }
            args.append(line)
        }
        guard !args.isEmpty else {
            onChange?()
            return
        }
        let result = env.run(env.displayplacerPath, args, timeout: 20)
        if result.code == 0 {
            addWarning("Restored your display mode after the app quit unexpectedly.")
        } else {
            addWarning("Could not restore your display mode after the app quit unexpectedly.")
        }
        // No persist(): clearState() above already removed state.json and nothing
        // is applied yet, so re-writing a default state would resurrect the file.
        onChange?()
    }

    // Resume sessions whose `connected.` line scrolled past before the app started.
    func resumeSessions(_ idents: [(ident: String, name: String)]) {
        for entry in idents where !sessions.contains(where: { $0.ident == entry.ident }) {
            addSession(ident: entry.ident, name: entry.name)
        }
        syncSessionState()
        persist()
        onChange?()
    }

    // MARK: - Menu actions

    func resetState() {
        if let applied {
            let args = applied.restoreCmd.components(separatedBy: "\n").filter { !$0.isEmpty }
            if !args.isEmpty { _ = env.run(env.displayplacerPath, args, timeout: 20) }
        }
        self.applied = nil
        self.eraRestore.removeAll()
        sessions.removeAll()
        syncSessionState()
        warnings.removeAll()
        degraded = false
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

    // MARK: - Status for the menu (PLAN "Menu states")

    enum Status { case idle, scanning, applied, degraded, actionNeeded }

    var status: Status {
        if warnings.contains(where: { $0.contains("Could not restore") || $0.contains("Config error") }) {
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
            return "Idle. No client connected."
        case .scanning:
            let names = sessions.map(\.name).joined(separator: ", ")
            return "Scanning for the size \(names) asked for."
        case .applied:
            if let a = applied {
                let suffix = a.appliedCmds.count > 1 ? " on \(a.appliedCmds.count) displays" : ""
                if let d = a.detected {
                    return "Switched from \(d.width)x\(d.height) to \(a.resW)x\(a.resH)@\(a.hz)\(suffix)."
                }
                return "Applied \(a.resW)x\(a.resH)@\(a.hz)\(suffix)."
            }
            return "Applied."
        case .degraded:
            return "Detection is off. Config rules only."
        case .actionNeeded:
            return "Needs attention. Open the menu."
        }
    }

    var statusTooltip: String {
        switch status {
        case .idle: return "Watching the Parsec log. Nothing to do."
        case .scanning: return "A client connected. Reading the size it asked for. This can take up to 90 seconds."
        case .applied: return "Your displays are set for this session. They go back to normal when the last client leaves."
        case .degraded: return "Size detection is not working. Config rules from config.json still apply."
        case .actionNeeded: return "Something needs your attention. Open the menu for details."
        }
    }

    // MARK: - Helpers

    func addWarning(_ message: String) {
        guard !warnings.contains(message) else { return }
        warnings.append(message)
        if warnings.count > 5 { warnings.removeFirst(warnings.count - 5) }
    }

    // "id:UUID res:2560x1440 hz:100 color_depth:8 scaling:on" -> (id, "2560x1440@100");
    // spec is nil when the command has no usable mode.
    private func cmdInfo(_ cmd: String) -> (id: String?, spec: String?) {
        var id: String?, w = 0, h = 0, hz = 0
        for token in cmd.split(separator: " ") {
            if token.hasPrefix("id:"), id == nil {
                id = String(token.dropFirst(3))
            } else if token.hasPrefix("res:") {
                let parts = token.dropFirst(4).split(separator: "x")
                if parts.count == 2 { w = Int(parts[0]) ?? 0; h = Int(parts[1]) ?? 0 }
            } else if token.hasPrefix("hz:") {
                hz = Int(token.dropFirst(3)) ?? 0
            }
        }
        return (id, w > 0 && h > 0 && hz > 0 ? "\(w)x\(h)@\(hz)" : nil)
    }

    private func persist() {
        var saved = StateStore.SavedState()
        if let a = applied {
            saved.resW = a.resW; saved.resH = a.resH; saved.hz = a.hz
            saved.restoreCmd = a.restoreCmd
        }
        store.saveState(saved)
    }
}
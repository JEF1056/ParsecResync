import Foundation

// State-machine tests with a fake displayplacer script that records calls.
// Sequences per PLAN section 10: normal connect/disconnect, restart mid-session,
// two concurrent sessions, keep rule, cap rule — plus edge cases 14.1/14.3/14.4/14.9/14.10.

final class MachineFixture {
    let dir: URL
    let store: StateStore
    let env: SystemEnv
    var machine: SessionMachine!
    var fakeNow = Date()
    var scheduled: [(delay: TimeInterval, work: () -> Void)] = []
    var scanQueue: [DetectedResolution?] = []
    var wakeLocks: [Bool] = []
    var mediaPauses = 0

    var logURL: URL { dir.appendingPathComponent("dp.log") }
    var currentURL: URL { dir.appendingPathComponent("dp.current") }
    var listURL: URL { dir.appendingPathComponent("dp.list") }

    init(fixtureList: String, configure: ((inout AppConfig) -> Void)? = nil) {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("pr-tests-\(UUID().uuidString)")
        let listURL = dir.appendingPathComponent("dp.list")
        let currentURL = dir.appendingPathComponent("dp.current")
        let logURL = dir.appendingPathComponent("dp.log")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? fixtureList.write(to: listURL, atomically: true, encoding: .utf8)
        try? "2560x1440@100".write(to: currentURL, atomically: true, encoding: .utf8)
        FileManager.default.createFile(atPath: logURL.path, contents: nil)

        let fakeDP = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().appendingPathComponent("fake-displayplacer.sh")
        setenv("FAKE_DP_LOG", logURL.path, 1)
        setenv("FAKE_DP_LIST", listURL.path, 1)
        setenv("FAKE_DP_CURRENT", currentURL.path, 1)
        setenv("FAKE_DP_EXIT", "0", 1)

        self.dir = dir
        store = StateStore(dir: dir)
        env = SystemEnv(displayplacerPath: fakeDP.path,
                        parsecdPath: dir.appendingPathComponent("parsecd-missing").path)
        env.clock = { [weak self] in self?.fakeNow ?? Date() }
        env.scheduler = { [weak self] delay, work in self?.scheduled.append((delay, work)) }
        env.scanProvider = { [weak self] _ in
            guard let self, !self.scanQueue.isEmpty else { return nil }
            return self.scanQueue.removeFirst()
        }
        // Run scan work inline so headless tests stay synchronous and deterministic.
        env.scanExecutor = { $0() }
        env.wakeLockProvider = { [weak self] in self?.wakeLocks.append($0) }
        env.mediaPauser = { [weak self] in self?.mediaPauses += 1 }
        var cfg = AppConfig()
        configure?(&cfg)
        machine = SessionMachine(config: cfg, env: env, store: store)
    }

    // Runs every scheduled callback in delay order, including callbacks that
    // schedule more work (virtual time, fully deterministic).
    func fireAll(maxRounds: Int = 200) {
        var rounds = 0
        while !scheduled.isEmpty && rounds < maxRounds {
            rounds += 1
            scheduled.sort { $0.delay < $1.delay }
            let next = scheduled.removeFirst()
            next.work()
        }
    }

    func dpCalls() -> [String] {
        guard let text = try? String(contentsOf: logURL, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").map(String.init)
    }

    func setCalls(containing needle: String) -> [String] {
        dpCalls().filter { $0 != "list" && $0.contains(needle) }
    }

    func currentMode() -> String {
        ((try? String(contentsOf: currentURL, encoding: .utf8)) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func setCurrent(_ mode: String) {
        try? mode.write(to: currentURL, atomically: true, encoding: .utf8)
    }
}

let pixelConnect = "[I 2026-12-14 16:45:57] Pixel 10#6600252 connected."
let pixelDisconnect = "[I 2026-12-14 17:00:34] Pixel 10#6600252 disconnected."
let restartMarker = "[F 2026-12-14 19:50:48] ===== Parsec: Started ====="
let pixelDetected = DetectedResolution(width: 2156, height: 1080, refresh: 60)

func stateMachineTests(fixtureList: String) {
    runTest("SM: normal connect -> detect -> apply 720p -> disconnect restores") {
        let f = MachineFixture(fixtureList: fixtureList)
        f.machine.feed(pixelConnect)
        checkEqual(f.machine.sessions.count, 1, "session recorded")
        check(!f.scheduled.isEmpty, "scan schedule started")
        f.scanQueue = [pixelDetected]
        f.fireAll()

        let applies = f.setCalls(containing: "res:1280x720")
        checkEqual(applies.count, 2, "every display applied once: \(applies)")
        check(applies.allSatisfy { $0.contains("hz:60") }, "applied hz 60")
        check(applies.contains { $0.contains("id:B2D24922-BAFF-448C-A431-E39A2C833D02") }, "targets main display")
        check(applies.contains { $0.contains("id:A71D2F81-9D94-4CBB-899E-0C9940BEC301") }, "targets second display")
        check(f.machine.applied != nil, "applied state set")
        checkEqual(f.machine.status, SessionMachine.Status.applied, "menu status applied")
        checkEqual(f.currentMode(), "1280x720@60", "fake display now at 720p")

        f.machine.feed(pixelDisconnect)
        let restores = f.setCalls(containing: "res:2560x1440 hz:100")
        checkEqual(restores.count, 2, "both displays restored once")
        check(f.machine.applied == nil, "applied cleared")
        checkEqual(f.currentMode(), "2560x1440@100", "fake display restored")
        checkEqual(f.machine.sessions.count, 0, "sessions cleared")
    }

    runTest("SM: duplicate connect line does not double-apply") {
        let f = MachineFixture(fixtureList: fixtureList)
        f.machine.feed(pixelConnect)
        f.machine.feed(pixelConnect)          // real logs repeat the line
        checkEqual(f.machine.sessions.count, 1, "one session for duplicate line")
        f.scanQueue = [pixelDetected]
        f.fireAll()
        checkEqual(f.setCalls(containing: "res:1280x720").count, 2, "one batched apply to both displays")
    }

    runTest("SM: restart mid-session - session survives, no double apply, orphan timeout restores") {
        let f = MachineFixture(fixtureList: fixtureList)
        f.machine.feed(pixelConnect)
        f.scanQueue = [pixelDetected]
        f.fireAll()
        checkEqual(f.setCalls(containing: "res:1280x720").count, 2, "applied once per display")

        f.machine.feed(restartMarker)
        checkEqual(f.machine.sessions.count, 1, "session survives restart")
        check(f.machine.warnings.contains { $0.contains("restarted") }, "restart noted")

        // Even if a rescan happens, the applied mode is not re-applied.
        f.scanQueue = [pixelDetected]
        f.fireAll()
        checkEqual(f.setCalls(containing: "res:1280x720").count, 2, "no new apply after restart")

        // No client returns: after 5 minutes the orphan session is dropped and restored.
        f.fakeNow = f.fakeNow.addingTimeInterval(301)
        f.machine.tickOrphans()
        checkEqual(f.machine.sessions.count, 0, "orphan session dropped")
        checkEqual(f.setCalls(containing: "res:2560x1440 hz:100").count, 2, "both displays restored after orphan drop")
        check(f.machine.applied == nil, "applied cleared")
    }

    runTest("SM: two concurrent sessions - first wins, restore only after both leave") {
        let f = MachineFixture(fixtureList: fixtureList)
        f.machine.feed(pixelConnect)
        f.scanQueue = [pixelDetected]
        f.fireAll()
        checkEqual(f.setCalls(containing: "res:1280x720").count, 2, "first client applied to both displays")

        f.machine.feed("[I 2026-12-14 16:52:54] Galaxy S25#555 connected.")
        checkEqual(f.machine.sessions.count, 2, "second session recorded")
        check(f.scheduled.isEmpty, "no scans while a change is already applied")

        f.machine.feed(pixelDisconnect)       // one session left
        checkEqual(f.setCalls(containing: "res:2560x1440").count, 0, "no early restore")

        f.machine.feed("[I 2026-12-14 17:00:34] Galaxy S25#555 disconnected.")
        checkEqual(f.setCalls(containing: "res:1280x720").count, 2, "no second apply")
        checkEqual(f.setCalls(containing: "res:2560x1440 hz:100").count, 2, "both displays restored after last leave")
        checkEqual(f.currentMode(), "2560x1440@100", "display restored")
    }

    runTest("SM: display sleep blocked while a session is live; media paused on both transitions") {
        let f = MachineFixture(fixtureList: fixtureList)
        checkEqual(f.mediaPauses, 0, "no pause before any session")
        f.machine.feed(pixelConnect)
        check(f.wakeLocks.last == true, "wake lock held on connect")
        checkEqual(f.mediaPauses, 1, "media paused when the client enters")

        f.machine.feed("[I 2026-12-14 16:52:54] Galaxy S25#555 connected.")
        f.machine.feed(pixelDisconnect)       // one session left
        check(f.wakeLocks.last == true, "still held while a second session lives")
        checkEqual(f.mediaPauses, 1, "no pause mid-session")

        f.machine.feed("[I 2026-12-14 17:00:34] Galaxy S25#555 disconnected.")
        check(f.wakeLocks.last == false, "released after the last client leaves")
        checkEqual(f.mediaPauses, 2, "media paused again when the last client leaves")
    }

    runTest("SM: keep rule - session recorded, display untouched") {
        let f = MachineFixture(fixtureList: fixtureList) { cfg in
            cfg.devices.append(.init(key: "iMac", rule: DeviceRule(action: .keep)))
        }
        f.machine.feed("[I 2026-12-14 10:00:05] iMac 24#777 connected.")
        checkEqual(f.machine.sessions.count, 1, "keep session still counted")
        check(f.scheduled.isEmpty, "no scans for keep rule")
        checkEqual(f.dpCalls().count, 0, "displayplacer never called")

        f.machine.feed("[I 2026-12-14 10:06:00] iMac 24#777 disconnected.")
        checkEqual(f.machine.sessions.count, 0, "session cleared")
        checkEqual(f.dpCalls().count, 0, "still no displayplacer calls")
    }

    runTest("SM: cap rule caps a larger detection (Galaxy)") {
        let f = MachineFixture(fixtureList: fixtureList) { cfg in
            cfg.devices.append(.init(key: "Galaxy", rule: DeviceRule(action: .cap(w: 1280, h: 720))))
        }
        f.machine.feed("[I 2026-12-14 10:00:05] Galaxy S25#555 connected.")
        f.scanQueue = [DetectedResolution(width: 1920, height: 1080, refresh: 60)]
        f.fireAll()
        let applies = f.setCalls(containing: "res:")
        checkEqual(applies.count, 2, "one apply per display")
        check(applies.allSatisfy { $0.contains("res:1280x720 hz:60") }, "capped at 1280x720: \(applies)")

        f.machine.feed("[I 2026-12-14 10:06:00] Galaxy S25#555 disconnected.")
        checkEqual(f.setCalls(containing: "res:2560x1440 hz:100").count, 2, "both displays restored")
    }

    runTest("SM: unknown device, scans fail -> warning + degraded, no apply") {
        let f = MachineFixture(fixtureList: fixtureList)
        f.machine.feed("[I 2026-12-14 10:00:05] MysteryDevice#42 connected.")
        f.scanQueue = []                       // every scan returns nil
        f.fireAll()
        check(f.machine.degraded, "degraded flag set")
        check(f.machine.warnings.contains { $0.contains("No resolution detected for MysteryDevice") },
              "conf-fallback warning shown: \(f.machine.warnings)")
        checkEqual(f.setCalls(containing: "res:").count, 0, "nothing applied")

        f.machine.feed("[I 2026-12-14 10:20:00] MysteryDevice#42 disconnected.")
        checkEqual(f.machine.sessions.count, 0, "clean disconnect")
    }

    runTest("SM: fast connect/disconnect race - scan result skipped (edge 14.3)") {
        let f = MachineFixture(fixtureList: fixtureList)
        f.machine.feed(pixelConnect)
        f.scanQueue = [pixelDetected]
        f.machine.feed(pixelDisconnect)       // gone before any scan runs
        f.fireAll()
        checkEqual(f.dpCalls().count, 0, "no displayplacer calls after race")
        check(f.machine.applied == nil, "nothing applied")
    }

    // A full-range scan outlasts the tick spacing (88 s vs ticks every 2 s),
    // so ticks that land inside a running scan must be skipped: two lldb attaches
    // on one process collide.
    runTest("SM: a tick during an in-flight scan is skipped") {
        let f = MachineFixture(fixtureList: fixtureList)
        var pending: [() -> Void] = []
        f.env.scanExecutor = { pending.append($0) }     // defer instead of inline
        f.machine.feed(pixelConnect)
        checkEqual(f.scheduled.count, 45, "forty-four band scans plus the final wide attempt")

        f.scheduled.min { $0.delay < $1.delay }!.work() // t+0.1 scan starts
        checkEqual(pending.count, 1, "first scan started")
        f.scheduled.min { $0.delay < $1.delay }!.work() // t+2.1 lands mid-scan
        checkEqual(pending.count, 1, "second tick skipped while the first scan runs")

        pending.removeFirst()()
        checkEqual(pending.count, 0, "scan finished and released the guard")
    }

    runTest("SM: manual mode change mid-session keeps user's choice (edge 14.4)") {
        let f = MachineFixture(fixtureList: fixtureList)
        f.machine.feed(pixelConnect)
        f.scanQueue = [pixelDetected]
        f.fireAll()
        checkEqual(f.currentMode(), "1280x720@60", "applied 720p")

        f.setCurrent("1920x1080@60")          // user changes mode in System Settings
        f.machine.feed(pixelDisconnect)
        checkEqual(f.setCalls(containing: "res:2560x1440").count, 0, "no restore over manual choice")
        check(f.machine.warnings.contains { $0.contains("changed a display") }, "menu notes the kept choice")
        check(f.machine.applied == nil, "state cleared anyway")
        checkEqual(f.currentMode(), "1920x1080@60", "user's mode untouched")
    }

    runTest("SM: flapping keeps the first clean capture (era restore)") {
        let f = MachineFixture(fixtureList: fixtureList)
        f.machine.feed(pixelConnect)
        f.scanQueue = [pixelDetected]
        f.fireAll()
        checkEqual(f.currentMode(), "1280x720@60", "applied 720p")

        f.machine.feed(pixelDisconnect)
        checkEqual(f.currentMode(), "2560x1440@100", "first restore is clean")

        // Display left mid-transition at 60 Hz — mini's stuck state. A fresh
        // capture here would lock every later restore into hz:60.
        f.setCurrent("2560x1440@60")
        f.machine.feed(pixelConnect)
        f.scanQueue = [pixelDetected]
        f.fireAll()
        f.machine.feed(pixelDisconnect)
        checkEqual(f.setCalls(containing: "res:2560x1440 hz:100").count, 4,
                   "both restores reused the first clean capture")
        checkEqual(f.currentMode(), "2560x1440@100", "display back at 100 Hz")
    }

    runTest("SM: launch recovery restores stuck orphaned state (edge 14.1)") {
        let f = MachineFixture(fixtureList: fixtureList)
        var saved = StateStore.SavedState()
        saved.resW = 1280; saved.resH = 720; saved.hz = 60
        saved.restoreCmd = "id:B2D24922-BAFF-448C-A431-E39A2C833D02 res:2560x1440 hz:100 color_depth:8 scaling:on"
        f.store.saveState(saved)
        f.setCurrent("1280x720@60")           // stuck at the applied mode after a crash

        f.machine.recoverOnLaunch()
        checkEqual(f.setCalls(containing: "res:2560x1440 hz:100").count, 1, "restored once")
        checkEqual(f.currentMode(), "2560x1440@100", "display back to normal")
        check(f.machine.warnings.contains { $0.contains("quit unexpectedly") }, "noted in menu")
        check(f.store.loadState() == nil, "state cleared")
    }

    runTest("SM: launch recovery no-op when display already at normal mode") {
        let f = MachineFixture(fixtureList: fixtureList)
        var saved = StateStore.SavedState()
        saved.resW = 1280; saved.resH = 720; saved.hz = 60
        saved.restoreCmd = "id:B2D24922-BAFF-448C-A431-E39A2C833D02 res:2560x1440 hz:100 color_depth:8 scaling:on"
        f.store.saveState(saved)

        f.machine.recoverOnLaunch()
        checkEqual(f.setCalls(containing: "res:").count, 0, "no set calls")
        check(f.store.loadState() == nil, "state cleared")
    }

    runTest("SM: force rule applies without detection") {
        let f = MachineFixture(fixtureList: fixtureList) { cfg in
            cfg.devices.append(.init(key: "Pixel", rule: DeviceRule(action: .force(w: 1280, h: 720, hz: 60))))
        }
        f.machine.feed("[I 2026-12-14 10:00:05] Pixel 10#999 connected.")
        check(!f.scheduled.isEmpty, "force apply scheduled")
        f.fireAll()
        let applies = f.setCalls(containing: "res:1280x720 hz:60")
        checkEqual(applies.count, 2, "conf force applied to both displays without detection")
    }

    runTest("SM: displayplacer failure retries once then keeps state (edge 14.10)") {
        let f = MachineFixture(fixtureList: fixtureList)
        setenv("FAKE_DP_EXIT", "1", 1)
        f.machine.feed(pixelConnect)
        f.scanQueue = [pixelDetected]
        f.fireAll()
        checkEqual(f.setCalls(containing: "res:1280x720").count, 4, "one failed attempt plus one retry, both displays")
        check(f.machine.warnings.contains { $0.contains("Could not switch to") }, "warning shown")
        check(f.machine.applied != nil, "state kept for Reset state")

        setenv("FAKE_DP_EXIT", "0", 1)
        f.machine.resetState()
        check(f.machine.applied == nil, "reset clears applied state")
        check(f.machine.warnings.isEmpty, "reset clears warnings")
    }

    runTest("SM: resumeSessions starts scans for a replayed session (edge 14.6)") {
        let f = MachineFixture(fixtureList: fixtureList)
        f.machine.resumeSessions([(ident: "Pixel 10#6600252", name: "Pixel 10")])
        checkEqual(f.machine.sessions.count, 1, "session resumed")
        check(!f.scheduled.isEmpty, "scan schedule started for resumed session")
        f.scanQueue = [pixelDetected]
        f.fireAll()
        checkEqual(f.setCalls(containing: "res:1280x720").count, 2, "applied to both displays after resume")
    }

    runTest("SM: disconnect during the apply-retry window skips the retry (edges 14.3 + 14.10)") {
        let f = MachineFixture(fixtureList: fixtureList)
        setenv("FAKE_DP_EXIT", "1", 1)                  // first apply attempt fails
        f.machine.feed(pixelConnect)
        f.scanQueue = [pixelDetected]
        // Run only the first scan (t+0.1): apply attempt 0 fails and schedules a retry.
        f.scheduled.sort { $0.delay < $1.delay }
        f.scheduled.removeFirst().work()
        checkEqual(f.setCalls(containing: "res:1280x720").count, 2, "attempt 0 ran and failed")
        check(f.scheduled.contains { $0.delay == 2 }, "a 2 s retry is pending")

        setenv("FAKE_DP_EXIT", "0", 1)                 // transient failure cleared...
        f.machine.feed(pixelDisconnect)               // ...but the client left in the window
        f.fireAll()
        checkEqual(f.setCalls(containing: "res:1280x720").count, 2, "retry skipped after disconnect")
        checkEqual(f.currentMode(), "2560x1440@100", "desktop not stuck at 720p")
        check(f.machine.applied == nil, "nothing applied, no orphaned state")
    }

    runTest("SM: scan result discarded when the client leaves while lldb runs (edge 14.3)") {
        let f = MachineFixture(fixtureList: fixtureList)
        var inFlight: [() -> Void] = []
        f.env.scanExecutor = { inFlight.append($0) }   // park scan work like a real background queue
        f.machine.feed(pixelConnect)
        f.scanQueue = [pixelDetected]
        f.scheduled.sort { $0.delay < $1.delay }
        f.scheduled.removeFirst().work()               // first scan starts, parks in the executor
        checkEqual(inFlight.count, 1, "scan handed to the executor")
        checkEqual(f.dpCalls().count, 0, "no displayplacer calls yet")

        f.machine.feed(pixelDisconnect)               // client leaves while lldb is running
        for work in inFlight { work() }               // scan lands: result must be discarded
        checkEqual(f.setCalls(containing: "res:").count, 0, "detected resolution not applied")
        check(f.machine.applied == nil, "nothing applied")
    }

    runTest("SM: idle unapplied session dropped by orphan tick after timeout (missed disconnect)") {
        let f = MachineFixture(fixtureList: fixtureList)
        f.machine.feed(pixelConnect)                  // scans never resolve: nothing applied
        check(f.machine.applied == nil, "nothing applied yet")

        f.fakeNow = f.fakeNow.addingTimeInterval(301) // no disconnect line ever arrives
        f.machine.tickOrphans()
        checkEqual(f.machine.sessions.count, 0, "stuck session dropped after orphanTimeout")
        check(f.wakeLocks.last == false, "wake lock released")
    }

    runTest("SM: degraded clears after a later successful detection") {
        let f = MachineFixture(fixtureList: fixtureList)
        f.machine.feed("[I 2026-12-14 10:00:05] MysteryDevice#42 connected.")
        f.scanQueue = []                       // every scan returns nil
        f.fireAll()
        check(f.machine.degraded, "degraded after failed scans")

        f.machine.feed("[I 2026-12-14 10:20:00] MysteryDevice#42 disconnected.")
        f.machine.feed(pixelConnect)
        f.scanQueue = [pixelDetected]
        f.fireAll()
        check(!f.machine.degraded, "degraded cleared once detection works again")
        checkEqual(f.machine.status, SessionMachine.Status.applied, "status applied, not degraded")
    }

    runTest("SM: applied session survives orphan tick while idle") {
        let f = MachineFixture(fixtureList: fixtureList)
        f.machine.feed(pixelConnect)
        f.scanQueue = [pixelDetected]
        f.fireAll()
        check(f.machine.applied != nil, "session mode applied")

        var changes = 0
        f.machine.onChange = { changes += 1 }
        f.fakeNow = f.fakeNow.addingTimeInterval(301) // idle past orphanTimeout, no restart marker
        f.machine.tickOrphans()
        checkEqual(changes, 0, "no-op orphan tick does no persist/onChange work")
        checkEqual(f.machine.sessions.count, 1, "applied session protected from orphan drop")
        check(f.machine.applied != nil, "applied state kept until the disconnect line arrives")
    }
}
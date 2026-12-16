import Foundation
import IOKit.pwr_mgt

struct ProcResult {
    let code: Int32
    let stdout: String
    let stderr: String
}

// Everything the state machine touches outside itself goes through SystemEnv.
// Tests replace displayplacerPath with a recording fake script, and set
// scanProvider / clock / scheduler to run headless and deterministically.
final class SystemEnv {
    var displayplacerPath: String
    var parsecdPath: String
    // Test hook: when set, used instead of the real lldb scan.
    var scanProvider: ((Bool) -> DetectedResolution?)?
    // Test hooks for time and scheduling.
    var clock: () -> Date = { Date() }
    var scheduler: ((TimeInterval, @escaping () -> Void) -> Void)?

    init(displayplacerPath: String, parsecdPath: String) {
        self.displayplacerPath = displayplacerPath
        self.parsecdPath = parsecdPath
    }

    func now() -> Date { clock() }

    func schedule(_ seconds: TimeInterval, _ work: @escaping () -> Void) {
        if let scheduler {
            scheduler(seconds, work)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { work() }
        }
    }

    // MARK: - Session wake lock
    //
    // While a Parsec session is live, remote input does not count as local
    // activity: after `displaysleep` minutes macOS idle-sleeps the display and,
    // with an immediate screen lock, shows the login window mid-session. Hold a
    // power assertion for exactly that window and release it on the last leave.
    // Idempotent; the OS releases the assertion automatically if we die.

    // Test hook: when set, replaces the real IOKit assertion.
    var wakeLockProvider: ((Bool) -> Void)?
    private var wakeAssertionId: IOPMAssertionID = 0

    func setSessionActive(_ active: Bool) {
        if let wakeLockProvider { wakeLockProvider(active); return }
        if active {
            guard wakeAssertionId == 0 else { return }
            var id: IOPMAssertionID = 0
            // The documented assertion-type string; the Swift constant for it is
            // not exported by IOKit.pwr_mgt.
            if IOPMAssertionCreateWithName("PreventUserIdleDisplaySleep" as CFString,
                                           IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                           "ParsecResync session active" as CFString,
                                           &id) == kIOReturnSuccess {
                wakeAssertionId = id
            }
        } else {
            guard wakeAssertionId != 0 else { return }
            IOPMAssertionRelease(wakeAssertionId)
            wakeAssertionId = 0
        }
    }

    // MARK: - Media pause
    //
    // Pauses the system media session (query-then-pause, never a toggle).
    // Called on both session transitions: when a client enters and when the
    // last client leaves, so media is paused either way.

    // Test hook: when set, replaces the real MediaRemote pause.
    var mediaPauser: (() -> Void)?

    func pauseMedia() {
        if let mediaPauser { mediaPauser(); return }
        MediaPauser.pauseSystemSession()
        // AppleScript round-trips (Chrome has ~15 tabs, Spotify's bridge is slow):
        // keep them off the main thread and bounded by timeouts.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            _ = self.run("/usr/bin/osascript", ["-e", MediaPauser.chromePauseScript], timeout: 30)
            _ = self.run("/usr/bin/osascript", ["-e", MediaPauser.spotifyPauseScript], timeout: 8)
        }
    }

    // MARK: - Process running

    @discardableResult
    func run(_ path: String, _ args: [String], timeout: TimeInterval? = nil) -> ProcResult {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args
        let outPipe = Pipe(), errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        do { try proc.run() } catch {
            return ProcResult(code: -1, stdout: "", stderr: "spawn failed: \(error.localizedDescription)")
        }

        if let timeout {
            // Edge case 14.2: a hung lldb must not freeze parsecd forever.
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                if proc.isRunning { proc.terminate() }
            }
        }

        // Read to EOF first (EOF arrives at process exit or after the timeout kill),
        // then collect the exit status.
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        return ProcResult(code: proc.terminationStatus,
                          stdout: String(decoding: outData, as: UTF8.self),
                          stderr: String(decoding: errData, as: UTF8.self))
    }

    // Starts parsecd as the logged-in user, detached. User-mode is the stock
    // Parsec setup: TCC grants live in the user's db and survive updates.
    func spawnUserHost() {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: parsecdPath)
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try? proc.run()
    }

    // MARK: - displayplacer

    func listOutput() -> String? {
        let r = run(displayplacerPath, ["list"], timeout: 15)
        return r.stdout.isEmpty ? nil : r.stdout
    }

    func displays() -> [DPDisplay] {
        guard let text = listOutput() else { return [] }
        return DisplayplacerListParser.parse(text)
    }

    // MARK: - parsecd

    func parsecdPID() -> Int32? {
        let r = run("/usr/bin/pgrep", ["-x", "parsecd"])
        let pids = r.stdout.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !pids.isEmpty else { return nil }
        // The name "parsecd" is ambiguous: macOS has its own (CoreParsec.framework)
        // and a stray root instance can survive from the old root design. Pick the
        // Parsec.app instance (uid 0 or 501); CoreParsec never matches the path.
        let ps = run("/bin/ps", ["-o", "pid=,uid=,command=", "-p", pids.joined(separator: ",")])
        if ps.code == 0 && !ps.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return SystemEnv.selectParsecPID(psOutput: ps.stdout, parsecdPath: parsecdPath)
        }
        // ps unavailable or all candidates gone: keep the old first-match behavior.
        return Int32(pids[0])
    }

    // Pure: from `ps -o pid=,uid=,command=` output, pick the PID whose command
    // points at our parsecd (path prefix match, or any Parsec.app install).
    // uid 0 (stray root host) and 501 (stock user host) both count; CoreParsec
    // is excluded by the path match.
    static func selectParsecPID(psOutput: String, parsecdPath: String) -> Int32? {
        for line in psOutput.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard parts.count == 3, let pid = Int32(parts[0]), parts[1] == "0" || parts[1] == "501" else { continue }
            let cmd = String(parts[2])
            if cmd.hasPrefix(parsecdPath) || cmd.contains("/Parsec.app/") { return pid }
        }
        return nil
    }

    func signatureNeedsResign() -> Bool {
        if let signatureProvider { return signatureProvider() }   // test hook
        return Resigner.signatureState(at: parsecdPath) == .originalSigned
    }

    // Test hook: when set, replaces the real codesign check.
    var signatureProvider: (() -> Bool)?

    // Test hook: wraps how asynchronous scan work is executed. The default runs
    // it on a background queue so lldb (up to 150 s) never blocks the menu UI;
    // tests set this to run inline and stay deterministic.
    var scanExecutor: ((@escaping () -> Void) -> Void)?

    // MARK: - Memory scan (lldb)

    func scanOnce(fullRange: Bool) -> DetectedResolution? {
        if let scanProvider { return scanProvider(fullRange) }
        guard let pid = parsecdPID() else { return nil }
        return Scanner.scan(pid: pid, fullRange: fullRange)
    }

    // Async scan: runs off the main thread, delivers the result on the main
    // thread (SessionMachine is main-thread only).
    func scanOnceAsync(fullRange: Bool, _ completion: @escaping (DetectedResolution?) -> Void) {
        if let scanExecutor {
            scanExecutor { completion(self.scanOnce(fullRange: fullRange)) }
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let detected = self?.scanOnce(fullRange: fullRange)
            DispatchQueue.main.async { completion(detected) }
        }
    }
}

// Runs lldb batches against parsecd per PLAN sections 6 and 14.2.
// Every batch is followed by `kill -CONT <pid>` because detach can leave the
// process stopped; a hung batch is terminated at the timeout, then continued.
enum Scanner {
    static let lldbPath = "/usr/bin/lldb"
    static let highRange = "0x70000000000 0x7fffffffffff"
    static let fullRange = "0x100000000 0x7fffffffffff"
    static let highTimeout: TimeInterval = 30
    static let fullTimeout: TimeInterval = 150

    static func scan(pid: Int32, fullRange: Bool) -> DetectedResolution? {
        let range = fullRange ? Scanner.fullRange : Scanner.highRange
        let timeout = fullRange ? Scanner.fullTimeout : Scanner.highTimeout
        // Proven template (PLAN section 6); the whole memory-find command is one -o argument.
        let findCmd = "memory find -s \"resolutionX\\\":\" -c 40 \(range)"
        let r = runLldb(pid: pid, commands: [findCmd], timeout: timeout)
        cont(pid)
        let hits = hitAddresses(r.stdout)
        for addr in hits.prefix(6) {
            // Read addr-128 .. addr+384 per PLAN section 6 step 2.
            let start = max(addr - 128, 0)
            let readCmd = "memory read -f x -s1 -c 512 \(hex(start))"
            let r2 = runLldb(pid: pid, commands: [readCmd], timeout: min(timeout, 60))
            cont(pid)
            if let res = MemoryJSON.extract(from: parseHexDump(r2.stdout)) { return res }
        }
        return nil
    }

    static func runLldb(pid: Int32, commands: [String], timeout: TimeInterval) -> ProcResult {
        var args = ["-b", "-p", String(pid)]
        for c in commands { args += ["-o", c] }
        args += ["detach", "quit"]
        // Stock parsecd is Developer ID signed (no get-task-allow), so the
        // attach must run as root: sudo -n lldb.
        let env = SystemEnv(displayplacerPath: lldbPath, parsecdPath: "")
        return env.run("/usr/bin/sudo", ["-n", lldbPath] + args, timeout: timeout)
    }

    static func cont(_ pid: Int32) {
        let env = SystemEnv(displayplacerPath: "/bin/true", parsecdPath: "")
        _ = env.run("/bin/kill", ["-CONT", String(pid)])
    }

    // "data found at location: 0x10546da12" lines -> addresses.
    static func hitAddresses(_ lldbOutput: String) -> [Int] {
        var addrs: [Int] = []
        for line in lldbOutput.split(separator: "\n") {
            let s = line.trimmingCharacters(in: .whitespaces)
            guard s.hasPrefix("data found at location:") else { continue }
            let token = s.dropFirst("data found at location:".count).trimmingCharacters(in: .whitespaces)
            if token.hasPrefix("0x"), let v = Int(token.dropFirst(2), radix: 16) { addrs.append(v) }
        }
        return Array(Set(addrs)).sorted()
    }

    // `memory read -f x -s1` output: lines like "0x10546d820: 0x00 0x7b 0x22 ..."
    static func parseHexDump(_ lldbOutput: String) -> [UInt8] {
        var bytes: [UInt8] = []
        for line in lldbOutput.split(separator: "\n") {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let head = line[line.startIndex..<colon]
            guard head.trimmingCharacters(in: .whitespaces).hasPrefix("0x") else { continue }
            let tail = line[line.index(after: colon)...]
            var lineBytes: [UInt8] = []
            for token in tail.split(separator: " ") {
                let t = token.trimmingCharacters(in: .whitespaces)
                guard t.hasPrefix("0x"), t.count == 4, let v = UInt8(t.dropFirst(2), radix: 16) else {
                    lineBytes = []
                    break
                }
                lineBytes.append(v)
            }
            bytes.append(contentsOf: lineBytes)
        }
        return bytes
    }

    static func hex(_ v: Int) -> String { String(format: "0x%llx", v) }
}
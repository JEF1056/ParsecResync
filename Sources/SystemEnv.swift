import Foundation
import IOKit.pwr_mgt

struct ProcResult {
    let code: Int32
    let stdout: String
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
        pauseNowPlaying()
    }

    // After a mode change the relayout re-triggers YouTube autoplay, so pause
    // again once the resize has landed. Same system-level command as above.
    func pauseChrome() {
        pauseNowPlaying()
    }

    // Async: the apply timer must not wait on the perl round-trip. One command
    // pauses whatever owns now playing (see MediaPauser).
    private func pauseNowPlaying() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self, let args = MediaPauser.pauseArguments() else { return }
            _ = self.run("/usr/bin/perl", args, timeout: 15)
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
            return ProcResult(code: -1, stdout: "")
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
        _ = errPipe.fileHandleForReading.readDataToEndOfFile()   // drain so a chatty child cannot block
        proc.waitUntilExit()
        return ProcResult(code: proc.terminationStatus,
                          stdout: String(decoding: outData, as: UTF8.self))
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

    func displays() -> [DPDisplay] {
        let text = run(displayplacerPath, ["list"], timeout: 15).stdout
        guard !text.isEmpty else { return [] }
        return DisplayplacerListParser.parse(text)
    }

    // MARK: - parsecd

    func parsecdPID() -> Int32? {
        let r = run("/usr/bin/pgrep", ["-x", "parsecd"])
        let pids = r.stdout.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !pids.isEmpty else { return nil }
        // The name "parsecd" is ambiguous: macOS has its own (CoreParsec.framework).
        // Pick the Parsec.app instance by path; CoreParsec never matches.
        let ps = run("/bin/ps", ["-o", "pid=,uid=,command=", "-p", pids.joined(separator: ",")])
        if ps.code == 0 && !ps.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return SystemEnv.selectParsecPID(psOutput: ps.stdout, parsecdPath: parsecdPath)
        }
        // ps unavailable or all candidates gone: keep the old first-match behavior.
        return Int32(pids[0])
    }

    // Pure: from `ps -o pid=,uid=,command=` output, pick the PID whose command
    // points at our parsecd (path prefix match, or any Parsec.app install).
    // The uid does not matter: the host may run under any macOS account.
    // CoreParsec is excluded by the path match.
    static func selectParsecPID(psOutput: String, parsecdPath: String) -> Int32? {
        for line in psOutput.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard parts.count == 3, let pid = Int32(parts[0]) else { continue }
            let cmd = String(parts[2])
            if cmd.hasPrefix(parsecdPath) || cmd.contains("/Parsec.app/") { return pid }
        }
        return nil
    }

    // Test hook: wraps how asynchronous scan work is executed. The default runs
    // it on a background queue so lldb (up to 150 s) never blocks the menu UI;
    // tests set this to run inline and stay deterministic.
    var scanExecutor: ((@escaping () -> Void) -> Void)?

    // MARK: - Memory scan (lldb)

    func scanOnce(wide: Bool) -> DetectedResolution? {
        if let scanProvider { return scanProvider(wide) }
        guard let pid = parsecdPID() else { return nil }
        return Scanner.scan(pid: pid, wide: wide)
    }

    // Async scan: runs off the main thread, delivers the result on the main
    // thread (SessionMachine is main-thread only).
    func scanOnceAsync(wide: Bool, _ completion: @escaping (DetectedResolution?) -> Void) {
        if let scanExecutor {
            scanExecutor { completion(self.scanOnce(wide: wide)) }
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let detected = self?.scanOnce(wide: wide)
            DispatchQueue.main.async { completion(detected) }
        }
    }
}

// Runs lldb batches against parsecd per PLAN sections 6 and 14.2.
// Every batch is followed by `kill -CONT <pid>` because detach can leave the
// process stopped; a hung batch is terminated at the timeout, then continued.
enum Scanner {
    static let lldbPath = "/usr/bin/lldb"
    // One env for the two process calls below. displayplacerPath is unused here;
    // both calls pass an explicit binary path.
    private static let env = SystemEnv(displayplacerPath: lldbPath, parsecdPath: "")

    // Two ranges. The narrow one covers where Apple Silicon puts the malloc
    // zones, which is where Parsec's client config lives on every Mac measured
    // (0x71... to 0x76...). The wide one covers the whole heap and only runs
    // on the final attempt (~70 s of scanning).
    // MemoryJSON.extract rejects static key tables and zero templates by
    // content, so neither range needs an address filter.
    //
    // memscan reads live memory through task_for_pid + vm_read: parsecd keeps
    // running during the scan, so the client never sees a stall. The lldb path
    // below freezes parsecd for the whole scan and is only a fallback for when
    // memscan errors (exit 2: task port, missing binary).
    static func scan(pid: Int32, wide: Bool) -> DetectedResolution? {
        let start = wide ? "0x100000000" : "0x4000000000"
        let end = wide ? "0x7fffffffffff" : "0x8000000000"
        let timeout: TimeInterval = wide ? 150 : 30
        let needle = "resolutionX\":"
        let memscan = (Bundle.main.resourcePath ?? "") + "/memscan"
        let rm = env.run("/usr/bin/sudo", ["-n", memscan, String(pid), start, end, needle,
                                           wide ? "regions" : "brute"], timeout: timeout)
        if rm.code == 0 || rm.code == 1 {   // hits found / none yet: both are normal results
            return MemoryJSON.extract(from: parseHexDump(rm.stdout))
        }
        // lldb fallback. Proven template (PLAN section 6); the whole
        // memory-find command is one -o argument.
        let findCmd = "memory find -s \"resolutionX\\\":\" -c 40 \(start) \(end)"
        let r = runLldb(pid: pid, commands: [findCmd], timeout: timeout)
        cont(pid)
        let hits = hitAddresses(r.stdout)
        guard !hits.isEmpty else { return nil }
        // Read every hit in ONE lldb attach. The real config can sit behind a
        // dozen zero-template hits (ml-2: hits 1-10 are x=0 templates, the
        // config is hit 11), so capping at a few hits made scans fail.
        var readCmds: [String] = []
        for addr in hits {
            // Read addr-128 .. addr+384 per PLAN section 6 step 2.
            let readStart = max(addr - 128, 0)
            readCmds.append("memory read -f x -s1 -c 512 \(String(format: "0x%llx", readStart))")
        }
        let r2 = runLldb(pid: pid, commands: readCmds, timeout: min(timeout, 60))
        cont(pid)
        return MemoryJSON.extract(from: parseHexDump(r2.stdout))
    }

    private static func runLldb(pid: Int32, commands: [String], timeout: TimeInterval) -> ProcResult {
        var args = ["-b", "-p", String(pid)]
        for command in commands { args += ["-o", command] }
        args += ["detach", "quit"]
        // Stock parsecd is Developer ID signed (no get-task-allow), so the
        // attach must run as root: sudo -n lldb.
        return env.run("/usr/bin/sudo", ["-n", lldbPath] + args, timeout: timeout)
    }

    static func cont(_ pid: Int32) {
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
}
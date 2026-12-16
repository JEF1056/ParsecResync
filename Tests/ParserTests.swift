import Foundation

// MARK: - LogParser

func logParserTests() {
    runTest("LogParser: real connect line") {
        let ev = LogParser.parse("[I 2026-12-14 16:45:57] JEF1056#6600252 connected.")
        checkEqual(ev, .connect(ident: "JEF1056#6600252", name: "JEF1056"), "connect parsed")
    }
    runTest("LogParser: real disconnect line") {
        let ev = LogParser.parse("[I 2026-12-14 17:23:39] JEF1056#6600252 disconnected.")
        checkEqual(ev, .disconnect(ident: "JEF1056#6600252"), "disconnect parsed")
    }
    runTest("LogParser: phone-style name with space") {
        let ev = LogParser.parse("[I 2026-12-14 10:00:00] Pixel 9#123 connected.")
        checkEqual(ev, .connect(ident: "Pixel 9#123", name: "Pixel 9"), "name split at first #")
    }
    runTest("LogParser: restart marker") {
        let ev = LogParser.parse("[F 2026-12-14 19:50:48] ===== Parsec: Started =====")
        checkEqual(ev, .parsecRestart, "restart parsed")
    }
    runTest("LogParser: noise lines are ignored") {
        check(LogParser.parse("[D 2026-12-14 19:44:31] MTY_WebSocketRead_block_invoke_2: NSURLSessionWebSocketTask:receiveMessage failed: The operation couldn\u{2019}t be completed. Socket is not connected") == nil, "socket noise ignored")
        check(LogParser.parse("[I 2026-12-14 19:50:49] BG: me_rate set to 1960 seconds after successful /me") == nil, "me_rate ignored")
        check(LogParser.parse("") == nil, "empty ignored")
        check(LogParser.parse("[I ts] connected.") == nil, "no # ident rejected")
    }
}

// MARK: - LogWatcher

func logWatcherTests() {
    runTest("LogWatcher: config dir comes first, defaults follow, no repeats") {
        let dirs = LogWatcher.dirs(configured: "/custom/.parsec")
        checkEqual(dirs.first, "/custom/.parsec", "configured dir is first")
        checkEqual(dirs.count, LogWatcher.defaultLogDirs.count + 1, "defaults appended")
    }
    runTest("LogWatcher: a default equal to the config value is not duplicated") {
        let dirs = LogWatcher.dirs(configured: LogWatcher.defaultLogDirs[0])
        checkEqual(dirs.count, LogWatcher.defaultLogDirs.count, "no duplicate")
    }
    runTest("LogWatcher: empty config still yields the defaults") {
        checkEqual(LogWatcher.dirs(configured: "").count, LogWatcher.defaultLogDirs.count, "defaults only")
    }
    // The ml-2 bug: the log lives in ~/.parsec while the app defaulted to
    // /Users/Shared/.parsec. Watching both must surface the connect line.
    runTest("LogWatcher: poll finds lines in a second watched directory") {
        let fm = FileManager.default
        let dirA = NSTemporaryDirectory() + "pr-a-\(ProcessInfo.processInfo.processIdentifier)"
        let dirB = NSTemporaryDirectory() + "pr-b-\(ProcessInfo.processInfo.processIdentifier)"
        try? fm.createDirectory(atPath: dirA, withIntermediateDirectories: true)
        try? fm.createDirectory(atPath: dirB, withIntermediateDirectories: true)

        let watcher = LogWatcher()
        watcher.logDirs = [dirA, dirB]
        var got: [String] = []
        watcher.onLines = { got = $0 }
        watcher.start()
        // start() seeds offsets at EOF, so append after it — same as production.
        try? "[I 2026-12-15 17:26:07] JEF1056#6600252 connected.\n".write(toFile: "\(dirB)/log.txt", atomically: true, encoding: .utf8)
        watcher.poll()
        check(got.contains { $0.hasSuffix("connected.") }, "connect line found in the second dir")
    }
    // The rotation bug: log.1.txt is a different file after rotation. Reading
    // it from byte 0 (or a stale offset) replayed the whole old log and every
    // unpaired connect line became a phantom session.
    runTest("LogWatcher: rotation replays only the recent tail of log.1.txt") {
        let fm = FileManager.default
        let dir = NSTemporaryDirectory() + "pr-rot-\(ProcessInfo.processInfo.processIdentifier)"
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        // 8000 connect lines (~350 KB): only the last 256 KB may replay.
        var old = ""
        for i in 0..<8000 { old += "[I 2026-12-15 10:00:00] Old#\(i) connected.\n" }
        try? old.write(toFile: "\(dir)/log.txt", atomically: true, encoding: .utf8)

        let watcher = LogWatcher()
        watcher.logDirs = [dir]
        var got: [String] = []
        watcher.onLines = { got = $0 }
        watcher.start()   // seeds the offset at EOF of the old file
        // Rotation: the old log moves to log.1.txt, a fresh log.txt appears.
        try? fm.moveItem(atPath: "\(dir)/log.txt", toPath: "\(dir)/log.1.txt")
        try? "[I 2026-12-15 11:00:00] New#1 connected.\n".write(toFile: "\(dir)/log.txt", atomically: true, encoding: .utf8)
        watcher.poll()
        check(got.contains { $0.contains("New#1 connected.") }, "new log line delivered")
        check(!got.contains { $0.contains("Old#0 connected.") }, "ancient history not replayed")
        check(got.contains { $0.contains("Old#7999 connected.") }, "recent tail of the old log replayed")
    }
    runTest("LogWatcher: recentLogLines merges log.1.txt with log.txt after rotation") {
        let fm = FileManager.default
        let dir = NSTemporaryDirectory() + "pr-rot2-\(ProcessInfo.processInfo.processIdentifier)"
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? "[I 2026-12-15 10:00:00] Old#1 connected.\n".write(toFile: "\(dir)/log.1.txt", atomically: true, encoding: .utf8)
        try? "[I 2026-12-15 11:00:00] noise only\n".write(toFile: "\(dir)/log.txt", atomically: true, encoding: .utf8)
        let watcher = LogWatcher()
        watcher.logDirs = [dir]
        let lines = watcher.recentLogLines(count: 200)
        check(lines.contains { $0.contains("Old#1 connected.") }, "connect line found in log.1.txt")
        check(lines.contains { $0.contains("noise only") }, "log.txt lines kept too")
    }
}

// MARK: - MemoryJSON

func memoryJSONTests() {
    // The real captured client config (Pixel 10, PLAN section 2), embedded in
    // heap-like garbage with NUL padding.
    let realJSON = #"{"resolutionX":2156,"resolutionY":1080,"refreshRate":60,"_max_w":0,"_max_h":0}"#
    let zeroTemplate = #"{"resolutionX":0,"resolutionY":0,"refreshRate":0,"_max_w":0,"_max_h":0}"#

    func bytes(_ parts: [String]) -> [UInt8] {
        var out: [UInt8] = []
        for p in parts {
            out.append(contentsOf: Array(p.utf8))
            out.append(contentsOf: [0, 0xde, 0xad, 0, 0x41, 0])   // heap garbage between objects
        }
        return out
    }

    runTest("MemoryJSON: real captured JSON in heap garbage") {
        let buf = bytes(["some\u{0000}heap noise", realJSON, "trailing garbage"])
        let res = MemoryJSON.extract(from: buf)
        checkEqual(res, DetectedResolution(width: 2156, height: 1080, refresh: 60), "extracted real values")
    }
    runTest("MemoryJSON: zero-template entry rejected alone") {
        let res = MemoryJSON.extract(from: bytes([zeroTemplate]))
        check(res == nil, "zero template must be rejected, got \(String(describing: res))")
    }
    runTest("MemoryJSON: zero-template skipped in favor of real JSON") {
        let buf = bytes([zeroTemplate, realJSON])
        let res = MemoryJSON.extract(from: buf)
        checkEqual(res, DetectedResolution(width: 2156, height: 1080, refresh: 60), "real JSON wins after zero template")
    }
    runTest("MemoryJSON: static key-table fragment rejected") {
        // NUL-separated key table like the one found below 0x70000000000 in parsecd.
        let buf = Array("resolutionX\u{0000}resolutionY\u{0000}refreshRate\u{0000}camera\u{0000}".utf8)
        let res = MemoryJSON.extract(from: buf)
        check(res == nil, "static table rejected, got \(String(describing: res))")
    }
    runTest("MemoryJSON: bare needle without braces rejected") {
        let buf = Array("xx resolutionX\": yy".utf8)   // no enclosing object
        let res = MemoryJSON.extract(from: buf)
        check(res == nil, "fragment rejected, got \(String(describing: res))")
    }
    runTest("MemoryJSON: truncated object rejected") {
        let buf = Array(#"prefix {"resolutionX":2156,"resolutionY":1080"#.utf8)   // no closing brace
        let res = MemoryJSON.extract(from: buf)
        check(res == nil, "truncated rejected, got \(String(describing: res))")
    }
    runTest("MemoryJSON: nested object found via outer brace") {
        let buf = Array(#"{"meta":{"a":1},"resolutionX":2156,"resolutionY":1080,"refreshRate":60}"#.utf8)
        let res = MemoryJSON.extract(from: buf)
        checkEqual(res, DetectedResolution(width: 2156, height: 1080, refresh: 60), "nested object extracted")
    }
    runTest("MemoryJSON: missing refreshRate tolerated") {
        let buf = Array(#"{"resolutionX":1920,"resolutionY":1080}"#.utf8)
        let res = MemoryJSON.extract(from: buf)
        checkEqual(res, DetectedResolution(width: 1920, height: 1080, refresh: 0), "refresh defaults to 0")
    }
    runTest("MemoryJSON: empty input") {
        check(MemoryJSON.extract(from: []) == nil, "empty bytes rejected")
    }
}

// MARK: - Config

func configTests() {
    runTest("Config: CONFIG.md example parses") {
        let json = """
        {
          "parsecd_path": "/Applications/Parsec.app/Contents/MacOS/parsecd",
          "display": "",
          "devices": {
            "Pixel":  { "force": "1280x720@60" },
            "Galaxy": { "cap": "1280x720" },
            "iMac":   { "keep": true }
          }
        }
        """
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cfg-ok-\(UUID().uuidString).json")
        try? json.write(to: url, atomically: true, encoding: .utf8)
        let (cfg, err) = AppConfig.load(from: url)
        check(err == nil, "no error, got \(String(describing: err))")
        checkEqual(cfg.rule(forDeviceName: "Pixel 10"), DeviceRule(action: .force(w: 1280, h: 720, hz: 60)), "pixel force")
        checkEqual(cfg.rule(forDeviceName: "Galaxy S25"), DeviceRule(action: .cap(w: 1280, h: 720)), "galaxy cap")
        checkEqual(cfg.rule(forDeviceName: "iMac 24"), DeviceRule(action: .keep), "imac keep")
        check(cfg.rule(forDeviceName: "Unknown Device") == nil, "unknown device has no rule")
    }
    runTest("Config: parsec_log_dir overrides the default log directory") {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cfg-logdir-\(UUID().uuidString).json")
        try? #"{"parsec_log_dir": "/var/root/.parsec"}"#.write(to: url, atomically: true, encoding: .utf8)
        let (cfg, err) = AppConfig.load(from: url)
        check(err == nil, "no error")
        checkEqual(cfg.parsecLogDir, "/var/root/.parsec", "custom log dir")
        let url2 = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cfg-logdir-def-\(UUID().uuidString).json")
        try? "{}".write(to: url2, atomically: true, encoding: .utf8)
        let (cfg2, _) = AppConfig.load(from: url2)
        checkEqual(cfg2.parsecLogDir, "/Users/Shared/.parsec", "default log dir")
    }
    runTest("Config: case-insensitive substring match, first key wins") {
        let json = #"{"devices": {"pixel": {"cap": "1280x720"}, "Pixel 10 Pro": {"keep": true}}}"#
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cfg-dup-\(UUID().uuidString).json")
        try? json.write(to: url, atomically: true, encoding: .utf8)
        let (cfg, _) = AppConfig.load(from: url)
        // Keys are matched in sorted order; "pixel" sorts before "Pixel 10 Pro".
        checkEqual(cfg.rule(forDeviceName: "Pixel 10 Pro"), DeviceRule(action: .cap(w: 1280, h: 720)), "first sorted key wins")
    }
    runTest("Config: malformed JSON -> defaults + error") {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cfg-bad-\(UUID().uuidString).json")
        try? "{not json".write(to: url, atomically: true, encoding: .utf8)
        let (cfg, err) = AppConfig.load(from: url)
        check(err != nil, "error reported")
        checkEqual(cfg.devices.count, 0, "no devices kept")
        checkEqual(cfg.parsecdPath, "/Applications/Parsec.app/Contents/MacOS/parsecd", "default path kept")
    }
    runTest("Config: absent file -> defaults, no error") {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cfg-absent-\(UUID().uuidString).json")
        let (cfg, err) = AppConfig.load(from: url)
        check(err == nil, "absent file is not an error")
        checkEqual(cfg.devices.count, 0, "defaults")
    }
    runTest("Config: parseSize variants") {
        let a = AppConfig.parseSize("1280x720@60", allowHz: true)
        checkEqual(a?.0, 1280, "force with hz: width")
        checkEqual(a?.1, 720, "force with hz: height")
        checkEqual(a?.2, 60, "force with hz: hz")
        let b = AppConfig.parseSize("1280x720", allowHz: true)
        checkEqual(b?.0, 1280, "force without hz: width")
        check(b?.2 == nil, "force without hz: no hz")
        let c = AppConfig.parseSize("1280x720", allowHz: false)
        checkEqual(c?.0, 1280, "cap: width")
        check(AppConfig.parseSize("1280x720@60", allowHz: false) == nil, "cap rejects hz suffix")
        check(AppConfig.parseSize("garbage", allowHz: true) == nil, "garbage rejected")
        check(AppConfig.parseSize("0x720", allowHz: true) == nil, "zero width rejected")
    }
}

// MARK: - displayplacer list parsing

func listParserTests() {
    runTest("ListParser: real two-display fixture") {
        let displays = DisplayplacerListParser.parse(fixtureListText)
        checkEqual(displays.count, 2, "two displays parsed")
        guard displays.count == 2 else { return }
        let main = displays[0]
        checkEqual(main.persistentID, "B2D24922-BAFF-448C-A431-E39A2C833D02", "main persistent id")
        check(main.isMain, "first display is main")
        checkEqual(main.currentSpec, "2560x1440@100", "current mode")
        checkEqual(main.curDepth, 8, "color depth")
        check(main.curScaled, "scaling on")
        let second = displays[1]
        checkEqual(second.persistentID, "A71D2F81-9D94-4CBB-899E-0C9940BEC301", "second persistent id")
        check(!second.isMain, "second is not main")
        check(main.modes.count > 50, "main has many modes (\(main.modes.count))")
        check(main.modes.contains(DPMode(w: 1280, h: 720, hz: 60, depth: 8, scaled: false)), "1280x720@60 non-scaled present")
        check(main.modes.contains(DPMode(w: 1280, h: 720, hz: 60, depth: 8, scaled: true)), "1280x720@60 scaled present")
        check(main.modes.contains(DPMode(w: 2560, h: 1440, hz: 100, depth: 8, scaled: true)), "current mode line parsed despite suffix")
    }
}

// MARK: - Scanner output parsing (real lldb output shapes)

func scannerTests() {
    runTest("Scanner: hitAddresses from real lldb output") {
        let output = """
        (lldb) memory find -s "resolutionX\\":\" -c 40 0x70000000000 0x7fffffffffff
        data found at location: 0x102879a12
        0x102879a12: 72 65 73 6f 6c 75 74 69 6f 6e 58 22 3a 32 31 35  resolutionX":215
        data found at location: 0x2a8573740
        0x2a8573740: 72 65 73 6f 6c 75 74 69 6f 6e 58 00 72 65 73 6f  resolutionX.reso
        no more matches within the range.
        """
        let addrs = Scanner.hitAddresses(output)
        checkEqual(addrs, [0x102879a12, 0x2a8573740], "both hits extracted sorted")
    }
    runTest("Scanner: hitAddresses dedupes and handles empty output") {
        check(Scanner.hitAddresses("data not found within the range.").isEmpty, "no hits")
        let dup = "data found at location: 0x100\ndata found at location: 0x100\n"
        checkEqual(Scanner.hitAddresses(dup), [0x100], "duplicate hit deduped")
    }
    runTest("Scanner: parseHexDump from real lldb read output") {
        let output = """
        (lldb) memory read -f x -s1 -c 16 0x10546d810
        0x10546d810: 0x7b 0x22 0x72 0x65 0x73 0x6f 0x6c 0x75 0x74 0x69 0x6f 0x6e 0x58 0x22 0x3a 0x32
        0x10546d820: 0x31 0x35 0x36 0x2c
        error: some other line with: 0xzz junk
        """
        let bytes = Scanner.parseHexDump(output)
        checkEqual(bytes.count, 20, "all hex bytes collected")
        checkEqual(String(decoding: bytes, as: UTF8.self), #"{"resolutionX":2156,"#, "decoded matches")
    }
    runTest("Scanner: end-to-end hex dump -> MemoryJSON") {
        let json = #"{"resolutionX":2156,"resolutionY":1080,"refreshRate":60,"_max_w":0,"_max_h":0}"#
        var bytes = Array(json.utf8)
        // Pad to look like a real dump window (addr-128 start).
        bytes = [UInt8](repeating: 0, count: 40) + bytes + [UInt8](repeating: 0, count: 40)
        var dumpLines: [String] = []
        var addr = 0x10546d810
        var i = 0
        while i < bytes.count {
            let chunk = bytes[i..<min(i + 8, bytes.count)]
            let hexTokens = chunk.map { String(format: "0x%02x", $0) }.joined(separator: " ")
            dumpLines.append(String(format: "0x%llx: %@", addr, hexTokens))
            addr += chunk.count
            i += 8
        }
        let parsed = Scanner.parseHexDump(dumpLines.joined(separator: "\n"))
        checkEqual(parsed, bytes, "round-trip through hex dump format")
        let res = MemoryJSON.extract(from: parsed)
        checkEqual(res, DetectedResolution(width: 2156, height: 1080, refresh: 60), "extracted from dump")
    }
}

// MARK: - StateStore (lock file + persistence)

func stateStoreTests() {
    runTest("StateStore: lock file rejects live foreign PID") {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("store-\(UUID().uuidString)")
        let store = StateStore(dir: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? "1".write(to: store.lockURL, atomically: true, encoding: .utf8)   // launchd: always alive
        check(!store.acquireLock(), "live foreign PID blocks")
        try? String(ProcessInfo.processInfo.processIdentifier).write(to: store.lockURL, atomically: true, encoding: .utf8)
        check(store.acquireLock(), "own PID allowed")
        try? "999999".write(to: store.lockURL, atomically: true, encoding: .utf8)   // dead PID
        check(store.acquireLock(), "stale PID overwritten")
    }
    runTest("StateStore: save/load/clear round trip") {
        checkEqual(StateStore().dir.lastPathComponent, "ParsecResync", "default app support dir")
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("store2-\(UUID().uuidString)")
        let store = StateStore(dir: dir)
        var s = StateStore.SavedState()
        s.resW = 1280; s.resH = 720; s.hz = 60
        s.restoreCmd = "id:UUID-1 res:2560x1440 hz:100 color_depth:8 scaling:on"
        store.saveState(s)
        let loaded = store.loadState()
        checkEqual(loaded?.resW, 1280, "resW round trip")
        checkEqual(loaded?.restoreCmd, s.restoreCmd, "restore cmd round trip")
        store.clearState()
        check(store.loadState() == nil, "cleared")
    }
}

// MARK: - Config hot reload (review fix 1 regression)

func configReloaderTests() {
    func tempConfigURL(_ name: String) -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("\(name)-\(UUID().uuidString).json")
    }

    runTest("ConfigReloader: a config file appearing after startup loads on the next poll") {
        // Regression: the old first-sighting rule stamped the baseline and
        // skipped the load, so a config.json written while the app ran was
        // never picked up until its mtime changed again.
        let url = tempConfigURL("cfg-late")
        var loaded: [String] = []
        let reloader = ConfigReloader(url: url)
        reloader.onReload = { cfg, _ in loaded.append(cfg.parsecdPath) }

        reloader.check()
        check(loaded.isEmpty, "absent file is a no-op")

        try? #"{"parsecd_path": "/late"}"#.write(to: url, atomically: true, encoding: .utf8)
        reloader.check()
        checkEqual(loaded.count, 1, "late-appearing file loads")
        checkEqual(loaded.last ?? "", "/late", "content correct")

        reloader.check()
        checkEqual(loaded.count, 1, "no duplicate load for unchanged file")
    }

}

// MARK: - parsecd PID selection (two processes share the name "parsecd")

func parsecdPIDTests() {
    let ourPath = "/Applications/Parsec.app/Contents/MacOS/parsecd"
    runTest("parsecdPID: picks Parsec's process when CoreParsec sorts first") {
        // Regression: pgrep -x parsecd matches macOS CoreParsec too. After a
        // Parsec restart the new PID is higher, so the wrong process sorted first.
        let psOut = """
         66297 501 /System/Library/PrivateFrameworks/CoreParsec.framework/parsecd
         71001   0 /Applications/Parsec.app/Contents/MacOS/parsecd
        """
        checkEqual(SystemEnv.selectParsecPID(psOutput: psOut, parsecdPath: ourPath), 71001, "Parsec's PID wins")
    }
    runTest("parsecdPID: nil when only CoreParsec runs (Parsec not started)") {
        let psOut = " 66297 501 /System/Library/PrivateFrameworks/CoreParsec.framework/parsecd\n"
        check(SystemEnv.selectParsecPID(psOutput: psOut, parsecdPath: ourPath) == nil, "no false parsecd")
    }
    runTest("parsecdPID: user-owned Parsec.app instance is the host") {
        // v2 stock setup: the host runs as the logged-in user (uid 501).
        let psOut = " 1844 501 /Applications/Parsec.app/Contents/MacOS/parsecd\n"
        checkEqual(SystemEnv.selectParsecPID(psOutput: psOut, parsecdPath: ourPath), 1844, "user instance is the host")
    }
    runTest("parsecdPID: stray root instance also matches (pkill clears it first)") {
        let psOut = """
         1844 501 /Applications/Parsec.app/Contents/MacOS/parsecd
         2146   0 /Applications/Parsec.app/Contents/MacOS/parsecd
        """
        checkEqual(SystemEnv.selectParsecPID(psOutput: psOut, parsecdPath: ourPath), 1844, "first match wins")
    }
    runTest("parsecdPID: custom parsecd_path matches by prefix; junk lines skipped") {
        let psOut = """
         not-a-pid-line
         12345   0 /opt/custom/parsecd --flag
          999 501 /System/Library/PrivateFrameworks/CoreParsec.framework/parsecd
        """
        checkEqual(SystemEnv.selectParsecPID(psOutput: psOut, parsecdPath: "/opt/custom/parsecd"), 12345, "custom path match")
    }
}

import Foundation

enum SignatureState: Equatable {
    case okAdhoc          // re-signed by ParsecResync (flags=0x2(adhoc), no team)
    case originalSigned   // Developer ID + runtime flag; needs re-sign for lldb
    case missing          // parsecd not installed / moved
    case unknown
}

// Re-signs /Applications/Parsec.app/Contents/MacOS/parsecd so lldb can attach
// (needs get-task-allow). Recipe proven 2026-12-14; PLAN section 7.
enum Resigner {
    static let parsecIdentifier = "tv.parsec.www"

    static var appSupportDir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ParsecResync", isDirectory: true)
    }

    static var ent3URL: URL { appSupportDir.appendingPathComponent("ent3.plist") }
    static var backupURL: URL { appSupportDir.appendingPathComponent("parsecd.original") }

    // Ensures the entitlements file exists with exactly the three boolean keys
    // from PLAN section 7. No team-prefixed keys — they are kill-prone.
    static func ensureEnt3() throws -> URL {
        try FileManager.default.createDirectory(at: appSupportDir, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: ent3URL.path) { return ent3URL }
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>com.apple.security.get-task-allow</key>
            <true/>
            <key>com.apple.security.cs.allow-dyld-environment-variables</key>
            <true/>
            <key>com.apple.security.cs.disable-library-validation</key>
            <true/>
        </dict>
        </plist>
        """
        try plist.write(to: ent3URL, atomically: true, encoding: .utf8)
        return ent3URL
    }

    // Detects the need to re-sign. `codesign -dvv` writes its report to stderr.
    static func signatureState(at path: String) -> SignatureState {
        guard FileManager.default.fileExists(atPath: path) else { return .missing }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        proc.arguments = ["-dvv", path]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        do { try proc.run() } catch { return .unknown }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        let report = String(decoding: data, as: UTF8.self)

        let hasAdhocFlag = report.contains("flags=0x2(adhoc)") || report.range(of: #"flags=0x[0-9a-f]*2\(adhoc\)"#, options: .regularExpression) != nil
        let teamNotSet = report.contains("TeamIdentifier=not set")
        if hasAdhocFlag && teamNotSet { return .okAdhoc }
        if report.contains("Developer ID") || report.contains("Authority=Developer ID") { return .originalSigned }
        return .unknown
    }

    static func needsResign(at path: String) -> Bool {
        signatureState(at: path) == .originalSigned
    }

    // Copies the ORIGINAL binary to Application Support as parsecd.original.
    // Never backs up an ad-hoc binary (PLAN section 7 step 1).
    static func ensureBackup(parsecdPath: String) -> Bool {
        guard signatureState(at: parsecdPath) == .originalSigned else { return true }
        if FileManager.default.fileExists(atPath: backupURL.path) { return true }
        do {
            try FileManager.default.createDirectory(at: appSupportDir, withIntermediateDirectories: true)
            try FileManager.default.copyItem(atPath: parsecdPath, toPath: backupURL.path)
            return true
        } catch { return false }
    }

    // Builds the one-shot shell script that does: fresh copy -> sign once -> move over.
    // Repeated `codesign -f` on the same file corrupts it, hence the fresh copy (step 2).
    static func resignScript(parsecdPath: String) throws -> String {
        let ent = try ensureEnt3()
        guard ensureBackup(parsecdPath: parsecdPath) else {
            throw NSError(domain: "ParsecResync", code: 1, userInfo: [NSLocalizedDescriptionKey: "backup of original parsecd failed"])
        }
        let src = backupURL.path
        return """
        set -e
        TMP="$(mktemp /tmp/parsecresync.XXXXXX)"
        cp "\(src)" "$TMP"
        /usr/bin/codesign -f -s - --identifier \(parsecIdentifier) --entitlements "\(ent.path)" "$TMP"
        cp "$TMP" "\(parsecdPath)"
        chmod 755 "\(parsecdPath)"
        chown root:wheel "\(parsecdPath)"
        rm -f "$TMP"
        # The system TCC ScreenCapture entry pins parsecd's cdhash. Re-sign or a
        # Parsec update changes the hash, the pin goes stale, and the root host
        # loses screen capture (repeated prompts, no video). Reset forces one
        # fresh Allow click on the next session.
        tccutil reset ScreenCapture \(parsecIdentifier) || true
        """
    }

    // Runs the re-sign. `admin: true` routes through one osascript password
    // dialog (PLAN section 14: never more than one dialog during first run).
    // Returns an error message on failure, nil on success.
    @discardableResult
    static func resign(parsecdPath: String, admin: Bool) -> String? {
        let script: String
        do { script = try resignScript(parsecdPath: parsecdPath) } catch {
            return error.localizedDescription
        }
        if let err = runShell(script: script, admin: admin) { return err }
        // Verify (PLAN section 7 step 5).
        if signatureState(at: parsecdPath) == .okAdhoc { return nil }
        return "re-sign finished but signature check did not show adhoc. Restore backup if parsecd fails to start."
    }

    // If the signed binary fails to start (SIGKILL / OS_REASON_EXEC), restore
    // the backup. `cp` over an existing file keeps its owner and mode.
    static func restoreBackup(parsecdPath: String, admin: Bool) -> String? {
        guard FileManager.default.fileExists(atPath: backupURL.path) else {
            return "no backup at \(backupURL.path)"
        }
        let script = "cp '\(backupURL.path)' '\(parsecdPath)' && chmod 755 '\(parsecdPath)'"
        return runShell(script: script, admin: admin)
    }

    // Runs a shell script directly or through one osascript password dialog.
    // Returns nil on success, an error message otherwise.
    static func runShell(script: String, admin: Bool) -> String? {
        let proc = Process()
        if admin {
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            // AppleScript string literal: escape backslash, quote, then newline.
            let quoted = script
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "\n", with: "\\n")
            proc.arguments = ["-e", "do shell script \"\(quoted)\" with administrator privileges"]
        } else {
            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent("parsecresync-\(UUID().uuidString).sh")
            do { try script.write(to: tmp, atomically: true, encoding: .utf8) } catch {
                return "could not write script: \(error.localizedDescription)"
            }
            proc.executableURL = URL(fileURLWithPath: "/bin/sh")
            proc.arguments = [tmp.path]
        }
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        do { try proc.run() } catch { return "spawn failed: \(error.localizedDescription)" }
        let out = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            return "command failed (exit \(proc.terminationStatus)): " +
                String(decoding: out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }
}
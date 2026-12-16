import Foundation

enum SignatureState: Equatable {
    case okAdhoc          // ad-hoc signed (flags=0x2(adhoc), no team)
    case originalSigned   // Developer ID signed (stock parsecd)
    case missing          // parsecd not installed / moved
    case unknown
}

enum Resigner {
    static var appSupportDir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ParsecResync", isDirectory: true)
    }

    // Detects parsecd's signature. `codesign -dvv` writes its report to stderr.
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
}

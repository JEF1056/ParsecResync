import Foundation

// Parses lines from the parsecd log (see docs/PLAN.md section 8).
enum LogEvent: Equatable {
    case connect(ident: String, name: String)
    case disconnect(ident: String)
    case parsecRestart            // ===== Parsec: Started =====
}

enum LogParser {
    static func parse(_ line: String) -> LogEvent? {
        if line.contains("===== Parsec: Started =====") { return .parsecRestart }

        if let (ident, name) = sessionLine(line, suffix: " connected.") {
            return .connect(ident: ident, name: name)
        }
        if let ident = sessionIdent(line, suffix: " disconnected.") {
            return .disconnect(ident: ident)
        }
        return nil
    }

    // "[I <ts>] <Name>#<ID> connected." -> (ident, name).
    // ident is everything after the last "] ", name is up to the first "#".
    private static func sessionLine(_ line: String, suffix: String) -> (String, String)? {
        guard let ident = sessionIdent(line, suffix: suffix) else { return nil }
        let name = String(ident.prefix(upTo: ident.firstIndex(of: "#")!))
        return (ident, name)
    }

    private static func sessionIdent(_ line: String, suffix: String) -> String? {
        guard line.hasSuffix(suffix) else { return nil }
        guard let bracket = line.range(of: "] ", options: .backwards) else { return nil }
        let suffixStart = line.index(line.endIndex, offsetBy: -suffix.count)
        guard bracket.upperBound <= suffixStart else { return nil }   // "] " overlaps the suffix
        let ident = String(line[bracket.upperBound..<suffixStart])
        guard !ident.isEmpty, ident.contains("#") else { return nil }
        return ident
    }
}
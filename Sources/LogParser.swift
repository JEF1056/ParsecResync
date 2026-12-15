import Foundation

// Parses lines from /Users/Shared/.parsec/log.txt (and log.1.txt).
// Patterns are proven; see docs/PLAN.md section 8 and prototype/parsec-res.sh.
enum LogEvent: Equatable {
    case connect(ident: String, name: String)
    case disconnect(ident: String, name: String)
    case parsecRestart            // ===== Parsec: Started =====
    case streamDisplay(id: Int)   // find_stream_display[513] = N
}

enum LogParser {
    static func parse(_ line: String) -> LogEvent? {
        if line.contains("===== Parsec: Started =====") { return .parsecRestart }

        if let id = streamDisplayID(line) { return .streamDisplay(id: id) }

        if let (ident, name) = sessionLine(line, suffix: " connected.") {
            return .connect(ident: ident, name: name)
        }
        if let (ident, name) = sessionLine(line, suffix: " disconnected.") {
            return .disconnect(ident: ident, name: name)
        }
        return nil
    }

    // "find_stream_display[513] = 2" -> 2. Any index is accepted; the value is what matters.
    static func streamDisplayID(_ line: String) -> Int? {
        guard let marker = line.range(of: "find_stream_display[") else { return nil }
        guard let close = line[marker.upperBound...].firstIndex(of: "]") else { return nil }
        var rest = String(line[line.index(after: close)...])
        rest = rest.trimmingCharacters(in: CharacterSet(charactersIn: " =\t"))
        // Take only leading digits.
        var digits = ""
        for ch in rest {
            if ch.isNumber { digits.append(ch) } else { break }
        }
        return Int(digits)
    }

    // "[I <ts>] <Name>#<ID> connected." -> (ident, name).
    // Mirrors the prototype: ident is everything after the last "] ", name is up to the first "#".
    private static func sessionLine(_ line: String, suffix: String) -> (String, String)? {
        guard line.hasSuffix(suffix) else { return nil }
        guard let bracket = line.range(of: "] ", options: .backwards) else { return nil }
        let suffixStart = line.index(line.endIndex, offsetBy: -suffix.count)
        guard bracket.upperBound <= suffixStart else { return nil }   // "] " overlaps the suffix
        let ident = String(line[bracket.upperBound..<suffixStart])
        guard !ident.isEmpty, ident.contains("#") else { return nil }
        let name = String(ident.prefix(upTo: ident.firstIndex(of: "#")!))
        return (ident, name)
    }
}
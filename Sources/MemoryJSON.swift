import Foundation

struct DetectedResolution: Equatable {
    let width: Int
    let height: Int
    let refresh: Int   // 0 = unknown
}

// Extracts the Parsec client config JSON from raw parsecd memory bytes.
// The JSON carries resolutionX/resolutionY/refreshRate/_max_w/_max_h (PLAN section 2).
// Hits are filtered by content, not by address: static key tables and truncated
// fragments must be rejected; zero-template entries (resolutionX":0) must be rejected.
enum MemoryJSON {
    static let needle: [UInt8] = Array("resolutionX\":".utf8)

    static func extract(from bytes: [UInt8]) -> DetectedResolution? {
        var searchFrom = 0
        while let hit = indexOf(needle, in: bytes, from: searchFrom) {
            searchFrom = hit + 1
            if let res = extractObjectContainingHit(at: hit, in: bytes) { return res }
        }
        return nil
    }

    // The hit points at `resolutionX":`. Scan backwards for candidate '{' opens
    // (nearest first, to handle nested objects), then forward with brace counting.
    private static func extractObjectContainingHit(at hit: Int, in bytes: [UInt8]) -> DetectedResolution? {
        var candidates: [Int] = []
        var i = hit
        var scanned = 0
        while i >= 0 && scanned < 4096 && candidates.count < 16 {
            if bytes[i] == 0x7b { candidates.append(i) }   // '{'
            i -= 1
            scanned += 1
        }
        for start in candidates {
            guard let end = matchingCloseBrace(from: start, in: bytes) else { continue }
            guard end > hit else { continue }              // object must contain the hit
            let slice = bytes[start...end]
            guard let obj = (try? JSONSerialization.jsonObject(with: Data(slice))) as? [String: Any] else { continue }
            guard let x = intValue(obj["resolutionX"]), let y = intValue(obj["resolutionY"]) else { continue }
            guard x > 0, y > 0 else { continue }           // zero-template entry -> reject
            let rr = intValue(obj["refreshRate"]) ?? 0
            return DetectedResolution(width: x, height: y, refresh: max(rr, 0))
        }
        return nil
    }

    private static func matchingCloseBrace(from start: Int, in bytes: [UInt8]) -> Int? {
        var depth = 0
        var i = start
        let limit = min(bytes.count, start + 8192)
        while i < limit {
            switch bytes[i] {
            case 0x7b: depth += 1                          // '{'
            case 0x7d:                                     // '}'
                depth -= 1
                if depth == 0 { return i }
            default: break
            }
            i += 1
        }
        return nil
    }

    private static func intValue(_ any: Any?) -> Int? {
        guard let n = any as? NSNumber else { return nil }
        // Reject booleans masquerading as numbers.
        let cfID = CFGetTypeID(n)
        if cfID == CFBooleanGetTypeID() { return nil }
        return n.intValue
    }

    static func indexOf(_ needle: [UInt8], in haystack: [UInt8], from: Int) -> Int? {
        guard needle.count > 0, haystack.count >= needle.count else { return nil }
        var i = max(from, 0)
        let last = haystack.count - needle.count
        while i <= last {
            if haystack[i] == needle[0] && Array(haystack[i..<(i + needle.count)]) == needle {
                return i
            }
            i += 1
        }
        return nil
    }

    // Lossy UTF-8 decode helper for lldb hex-dump output.
    static func string(from bytes: [UInt8]) -> String {
        String(decoding: bytes, as: UTF8.self)
    }
}
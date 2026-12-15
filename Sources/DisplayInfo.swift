import Foundation

// One mode line from `displayplacer list`, e.g.
//   mode 21: res:1280x720 hz:60 color_depth:8
struct DPMode: Equatable {
    let w: Int
    let h: Int
    let hz: Int
    let depth: Int
    let scaled: Bool
}

// One display block from `displayplacer list` output.
struct DPDisplay {
    var persistentID = ""
    var contextualID: Int?
    var curW = 0
    var curH = 0
    var curHz = 0
    var curDepth = 8
    var curScaled = false
    var isMain = false
    var modes: [DPMode] = []

    var currentSpec: String { "\(curW)x\(curH)@\(curHz)" }
}

enum DisplayplacerListParser {
    // Parses the full `displayplacer list` output (possibly several displays).
    static func parse(_ text: String) -> [DPDisplay] {
        var displays: [DPDisplay] = []
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            if line.hasPrefix("Persistent screen id:") {
                var d = DPDisplay()
                d.persistentID = afterColon(line).trimmingCharacters(in: .whitespaces)
                displays.append(d)
                continue
            }
            guard let cur = displays.lastIndex(where: { !$0.persistentID.isEmpty }) else { continue }
            if line.hasPrefix("Contextual screen id:") {
                displays[cur].contextualID = Int(afterColon(line).trimmingCharacters(in: .whitespaces))
            } else if line.hasPrefix("Resolution:") {
                if let (w, h) = firstSize(afterColon(line)) {
                    displays[cur].curW = w
                    displays[cur].curH = h
                }
            } else if line.hasPrefix("Hertz:") {
                displays[cur].curHz = Int(afterColon(line).trimmingCharacters(in: .whitespaces)) ?? 0
            } else if line.hasPrefix("Color Depth:") {
                displays[cur].curDepth = Int(afterColon(line).trimmingCharacters(in: .whitespaces)) ?? 8
            } else if line.hasPrefix("Scaling:") {
                displays[cur].curScaled = afterColon(line).trimmingCharacters(in: .whitespaces).lowercased() == "on"
            } else if line.contains("main display") {
                // "Origin: (0,0) - main display" or "Main display: yes"
                displays[cur].isMain = true
            } else if let mode = parseModeLine(line) {
                displays[cur].modes.append(mode)
            }
        }
        return displays.filter { !$0.persistentID.isEmpty }
    }

    // Accepts "mode 21: res:1280x720 hz:60 color_depth:8 [scaling:on]"
    // and the legacy "  1280x720 (1280x720) 60 Hz" form.
    static func parseModeLine(_ line: String) -> DPMode? {
        if let resRange = line.range(of: "res:") {
            let rest = line[resRange.upperBound...]
            let nums = rest.split(separator: " ").map(String.init)
            guard nums.count >= 2 else { return nil }
            let sizeParts = nums[0].split(separator: "x")
            guard sizeParts.count == 2, let w = Int(sizeParts[0]), let h = Int(sizeParts[1]) else { return nil }
            var hz = 0
            var depth = 8
            var scaled = false
            for token in nums.dropFirst() {
                if token.hasPrefix("hz:") { hz = Int(token.dropFirst(3)) ?? 0 }
                else if token.hasPrefix("color_depth:") { depth = Int(token.dropFirst(12)) ?? 8 }
                else if token == "scaling:on" { scaled = true }
            }
            guard w > 0, h > 0, hz > 0 else { return nil }
            return DPMode(w: w, h: h, hz: hz, depth: depth, scaled: scaled)
        }
        // Legacy form: leading whitespace, "WxH (WxH) NN Hz"
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        let cols = trimmed.split(separator: " ")
        guard cols.count >= 3, cols[0].contains("x"), !cols[0].hasPrefix("(") else { return nil }
        let sizeParts = cols[0].split(separator: "x")
        guard sizeParts.count == 2, let w = Int(sizeParts[0]), let h = Int(sizeParts[1]) else { return nil }
        guard let hz = Int(cols[2]), hz > 0 else { return nil }
        return DPMode(w: w, h: h, hz: hz, depth: 8, scaled: false)
    }

    private static func afterColon(_ line: String) -> Substring {
        guard let colon = line.firstIndex(of: ":") else { return "" }
        return line[line.index(after: colon)...]
    }

    private static func firstSize(_ s: Substring) -> (Int, Int)? {
        for token in s.split(separator: " ") {
            let parts = token.split(separator: "x")
            if parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]), w > 0, h > 0 {
                return (w, h)
            }
        }
        return nil
    }
}

struct ApplyPlan {
    let displayUUID: String
    let applyArg: String      // single argument for displayplacer, e.g. "id:X res:1280x720 hz:60 color_depth:8"
    let resW: Int
    let resH: Int
    let hz: Int
    let restoreCmd: String    // command that puts the display back to its pre-session mode
}

// Policy layer — PLAN section 5.
enum Policy {
    static let mobileShortSideLimit = 1200
    static let mobileCap = (w: 1280, h: 720)

    // Which display to control: conf override UUID, else the captured display
    // from the find_stream_display log line, else the main display.
    static func resolveDisplay(in displays: [DPDisplay], configUUID: String, contextualID: Int?) -> DPDisplay? {
        if !configUUID.isEmpty, let d = displays.first(where: { $0.persistentID == configUUID }) {
            return d
        }
        if let ctx = contextualID, let d = displays.first(where: { $0.contextualID == ctx }) {
            return d
        }
        return displays.first(where: { $0.isMain })
    }

    // Returns nil when the display should not be touched (keep rule, no data, no match).
    static func plan(display: DPDisplay, detected: DetectedResolution?, rule: DeviceRule?) -> ApplyPlan? {
        if case .keep = rule?.action { return nil }

        var targetW: Int, targetH: Int, capW: Int, capH: Int, hzHint: Int?
        switch rule?.action {
        case .force(let w, let h, let hz):
            (targetW, targetH) = normalize(w, h)
            capW = targetW; capH = targetH
            hzHint = hz ?? (detected.flatMap { $0.refresh > 0 ? $0.refresh : nil }) ?? 60
        case .cap(let w, let h):
            guard let det = detected else { return nil }
            (targetW, targetH) = normalize(det.width, det.height)
            capW = max(w, 1); capH = max(h, 1)
            hzHint = det.refresh > 0 ? det.refresh : nil
        case .keep, nil:
            guard let det = detected else { return nil }
            (targetW, targetH) = normalize(det.width, det.height)
            if min(targetW, targetH) <= mobileShortSideLimit {
                // Mobile class heuristic (PLAN section 5 step 3).
                capW = mobileCap.w; capH = mobileCap.h
            } else {
                capW = targetW; capH = targetH   // desktop: detected size, no artificial cap
            }
            hzHint = det.refresh > 0 ? det.refresh : nil
        }

        // Candidates: supported landscape modes that fit inside the cap.
        let candidates = display.modes.filter { $0.w >= $0.h && $0.w <= capW && $0.h <= capH }
        guard !candidates.isEmpty else { return nil }

        let targetAR = Double(targetW) / Double(targetH)
        // Exact match against the CAP dimensions: for mobile class that is 1280x720,
        // for desktop/force it equals the requested size. PLAN section 5 worked examples.
        let exactPool = candidates.filter { $0.w == capW && $0.h == capH }
        let mode: DPMode
        if !exactPool.isEmpty {
            // Exact cap-size match: rank by hz preference, then scaled.
            mode = rankedBest(exactPool, hzHint: hzHint, preferScaled: true)
        } else {
            // Nearest aspect ratio at size <= cap; ties toward the smaller size; then scaled preference.
            mode = candidates.min(by: { a, b in
                let da = (abs(Double(a.w) / Double(a.h) - targetAR) * 1000).rounded()
                let db = (abs(Double(b.w) / Double(b.h) - targetAR) * 1000).rounded()
                if da != db { return da < db }
                let areaA = a.w * a.h, areaB = b.w * b.h
                if areaA != areaB { return areaA < areaB }
                return a.scaled && !b.scaled
            })!
        }

        var arg = "id:\(display.persistentID) res:\(mode.w)x\(mode.h) hz:\(mode.hz) color_depth:\(mode.depth)"
        if mode.scaled { arg += " scaling:on" }

        var restore = "id:\(display.persistentID) res:\(display.curW)x\(display.curH) hz:\(display.curHz) color_depth:\(display.curDepth)"
        if display.curScaled { restore += " scaling:on" }

        return ApplyPlan(displayUUID: display.persistentID, applyArg: arg,
                         resW: mode.w, resH: mode.h, hz: mode.hz, restoreCmd: restore)
    }

    // Ranks modes of one exact size: preferred hz first (detected refresh, then 60, then highest),
    // scaled variant preferred on equal hz.
    private static func rankedBest(_ pool: [DPMode], hzHint: Int?, preferScaled: Bool) -> DPMode {
        func hzRank(_ m: DPMode) -> Int {
            if let hint = hzHint, m.hz == hint { return 0 }
            if m.hz == 60 { return 1 }
            return 2
        }
        return pool.min(by: { a, b in
            let ra = hzRank(a), rb = hzRank(b)
            if ra != rb { return ra < rb }
            if preferScaled && a.scaled != b.scaled { return a.scaled }
            return a.hz > b.hz   // deterministic: higher hz last-resort preference
        })!
    }

    static func normalize(_ w: Int, _ h: Int) -> (Int, Int) {
        h > w ? (h, w) : (w, h)
    }
}
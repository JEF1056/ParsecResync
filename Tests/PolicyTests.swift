import Foundation

// Policy layer tests — PLAN section 5 worked examples and rules.
func policyTests(fixtureList: String) {
    let displays = DisplayplacerListParser.parse(fixtureList)
    guard let main = displays.first(where: { $0.isMain }), let second = displays.first(where: { !$0.isMain }) else {
        check(false, "fixture has main + second display")
        return
    }

    runTest("Policy: Pixel 10 worked example -> 1280x720@60") {
        let detected = DetectedResolution(width: 2156, height: 1080, refresh: 60)
        let plan = Policy.plan(display: main, detected: detected, rule: nil)
        check(plan != nil, "plan produced")
        guard let plan else { return }
        checkEqual(plan.resW, 1280, "width")
        checkEqual(plan.resH, 720, "height")
        checkEqual(plan.hz, 60, "hz = detected refresh")
        check(plan.restoreCmd.contains("res:2560x1440 hz:100"), "restore cmd keeps current mode: \(plan.restoreCmd)")
    }
    runTest("Policy: portrait geometry normalized") {
        let detected = DetectedResolution(width: 1080, height: 2156, refresh: 60)
        let plan = Policy.plan(display: main, detected: detected, rule: nil)
        check(plan != nil, "plan produced")
        guard let plan else { return }
        checkEqual([plan.resW, plan.resH], [1280, 720], "portrait normalized to same landscape result")
    }
    runTest("Policy: mobile boundary short side 1200 is mobile class") {
        let detected = DetectedResolution(width: 1600, height: 1200, refresh: 60)
        let plan = Policy.plan(display: main, detected: detected, rule: nil)
        guard let plan else { check(false, "plan produced"); return }
        // Mobile class -> cap 1280x720 even though 1600x1200 is itself supported.
        checkEqual([plan.resW, plan.resH], [1280, 720], "capped at mobile cap")
    }
    runTest("Policy: desktop client gets nearest supported mode <= detected") {
        // 3024x1964 (MacBook scaled): AR 1.5397. Fixture has no exact match;
        // 720x480 (AR 1.5, distance 0.0397) beats 1680x1050 (AR 1.6, distance 0.0603).
        let detected = DetectedResolution(width: 3024, height: 1964, refresh: 60)
        let plan = Policy.plan(display: main, detected: detected, rule: nil)
        guard let plan else { check(false, "plan produced"); return }
        checkEqual([plan.resW, plan.resH], [720, 480], "nearest aspect ratio mode")
    }
    runTest("Policy: exact detected size applied when supported") {
        let detected = DetectedResolution(width: 2560, height: 1440, refresh: 60)
        let plan = Policy.plan(display: main, detected: detected, rule: nil)
        guard let plan else { check(false, "plan produced"); return }
        checkEqual([plan.resW, plan.resH], [2560, 1440], "exact mode")
        checkEqual(plan.hz, 60, "hz hint honored")
    }
    runTest("Policy: keep rule -> nil") {
        let detected = DetectedResolution(width: 2156, height: 1080, refresh: 60)
        let plan = Policy.plan(display: main, detected: detected, rule: DeviceRule(action: .keep))
        check(plan == nil, "keep never touches display")
    }
    runTest("Policy: cap rule caps a larger detection") {
        let detected = DetectedResolution(width: 1920, height: 1080, refresh: 60)
        let plan = Policy.plan(display: main, detected: detected, rule: DeviceRule(action: .cap(w: 1280, h: 720)))
        guard let plan else { check(false, "plan produced"); return }
        checkEqual([plan.resW, plan.resH], [1280, 720], "capped")
        checkEqual(plan.hz, 60, "hz from detection")
    }
    runTest("Policy: cap rule without detection -> nil") {
        let plan = Policy.plan(display: main, detected: nil, rule: DeviceRule(action: .cap(w: 1280, h: 720)))
        check(plan == nil, "cap needs geometry")
    }
    runTest("Policy: force rule applies without detection, default hz 60") {
        let plan = Policy.plan(display: main, detected: nil, rule: DeviceRule(action: .force(w: 1920, h: 1080, hz: nil)))
        guard let plan else { check(false, "plan produced"); return }
        checkEqual([plan.resW, plan.resH, plan.hz], [1920, 1080, 60], "forced mode at default hz")
    }
    runTest("Policy: force rule hz defaults to detected refresh when omitted") {
        let detected = DetectedResolution(width: 2156, height: 1080, refresh: 50)
        let plan = Policy.plan(display: main, detected: detected, rule: DeviceRule(action: .force(w: 1920, h: 1080, hz: nil)))
        guard let plan else { check(false, "plan produced"); return }
        checkEqual(plan.hz, 50, "hz = detected refresh (1920x1080@50 exists in fixture)")
    }
    runTest("Policy: force rule explicit hz wins") {
        let detected = DetectedResolution(width: 2156, height: 1080, refresh: 50)
        let plan = Policy.plan(display: main, detected: detected, rule: DeviceRule(action: .force(w: 1920, h: 1080, hz: 100)))
        guard let plan else { check(false, "plan produced"); return }
        checkEqual(plan.hz, 100, "explicit hz")
    }
    runTest("Policy: force rule with no matching mode -> nil (keep current)") {
        let plan = Policy.plan(display: main, detected: nil, rule: DeviceRule(action: .force(w: 320, h: 240, hz: nil)))
        check(plan == nil, "320x240 below every fixture mode (smallest is 400x300)")
    }
    runTest("Policy: aspect tie breaks toward the largest size") {
        // Cap 1100x800 excludes an exact match; 640x360 and 1024x576 both have
        // AR 1.778 vs target 1.996 -> equal distance -> largest area wins.
        let detected = DetectedResolution(width: 2156, height: 1080, refresh: 60)
        let plan = Policy.plan(display: main, detected: detected, rule: DeviceRule(action: .cap(w: 1100, h: 800)))
        guard let plan else { check(false, "plan produced"); return }
        checkEqual([plan.resW, plan.resH], [1024, 576], "larger mode wins the tie")
    }
    runTest("Policy: Retina 5K backing (5120x2880) halves to the client's logical 2560x1440") {
        // Parsec reports backing pixels. 5120x2880 exceeds the display's largest
        // mode width (3840), so it is HiDPI backing: halve to 2560x1440, a real
        // mode here, instead of grabbing the biggest mode under the oversized ask.
        let detected = DetectedResolution(width: 5120, height: 2880, refresh: 60)
        let plan = Policy.plan(display: main, detected: detected, rule: nil)
        guard let plan else { check(false, "plan produced"); return }
        checkEqual([plan.resW, plan.resH], [2560, 1440], "logical size, not 3840x2160")
    }
    runTest("Policy: detection within native width is not halved") {
        // 3840x2160 equals the largest mode width, so it is already a native ask.
        let detected = DetectedResolution(width: 3840, height: 2160, refresh: 60)
        let plan = Policy.plan(display: main, detected: detected, rule: nil)
        guard let plan else { check(false, "plan produced"); return }
        checkEqual([plan.resW, plan.resH], [3840, 2160], "kept at native size")
    }
    runTest("Policy: targetDisplays conf pin vs every display") {
        checkEqual(Policy.targetDisplays(in: displays, configUUID: second.persistentID).map(\.persistentID),
                   [second.persistentID], "conf UUID pins one display")
        checkEqual(Policy.targetDisplays(in: displays, configUUID: "").count,
                   displays.count, "empty conf targets every connected display")
        checkEqual(Policy.targetDisplays(in: displays, configUUID: "NOPE").count, 0, "unknown UUID targets none")
    }
}

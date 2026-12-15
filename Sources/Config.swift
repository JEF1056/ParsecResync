import Foundation

// Config schema v1 — docs/CONFIG.md.
struct DeviceRule: Equatable {
    enum Action: Equatable {
        case force(w: Int, h: Int, hz: Int?)   // hz nil = use detected refresh, else 60
        case cap(w: Int, h: Int)
        case keep
    }
    let action: Action
}

struct AppConfig {
    struct DeviceEntry {
        let key: String
        let rule: DeviceRule
    }

    var parsecdPath = "/Applications/Parsec.app/Contents/MacOS/parsecd"
    // Where parsecd writes its log. Root-run hosts log under /var/root/.parsec
    // (Parsec uses the effective uid's home), so this must follow however the
    // host is launched.
    var parsecLogDir = "/Users/Shared/.parsec"
    var displayUUID = ""
    // Ordered list; first key that is a case-insensitive substring of the device
    // name wins. JSONSerialization does not preserve file order, so keys are
    // sorted case-insensitively for determinism ("pixel" before "Pixel 10 Pro").
    // shortcut: match order is alphabetical, not file order; upgrade to a manual
    // ordered JSON scan if users report order-sensitive configs.
    var devices: [DeviceEntry] = []

    func rule(forDeviceName name: String) -> DeviceRule? {
        let lower = name.lowercased()
        return devices.first { lower.contains($0.key.lowercased()) }?.rule
    }

    // Returns (config, errorString). Malformed JSON or bad values -> defaults + message.
    static func load(from url: URL) -> (AppConfig, String?) {
        var cfg = AppConfig()
        guard let data = try? Data(contentsOf: url) else { return (cfg, nil) } // absent file is fine
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return (cfg, "Config error: not a JSON object. Using defaults.")
        }
        var problems: [String] = []
        if let p = root["parsecd_path"] as? String, !p.isEmpty { cfg.parsecdPath = p }
        if let d = root["parsec_log_dir"] as? String, !d.isEmpty { cfg.parsecLogDir = d }
        if let d = root["display"] as? String { cfg.displayUUID = d }
        if let devs = root["devices"] as? [String: Any] {
            for key in devs.keys.sorted(by: { $0.lowercased() < $1.lowercased() }) {
                guard let value = devs[key] as? [String: Any] else {
                    problems.append("device \"\(key)\": not an object")
                    continue
                }
                if let rule = parseRule(key: key, value: value) {
                    cfg.devices.append(DeviceEntry(key: key, rule: rule))
                } else {
                    problems.append("device \"\(key)\": expected one of force/cap/keep")
                }
            }
        }
        let err = problems.isEmpty ? nil : "Config error: " + problems.joined(separator: "; ") + ". Problem rules ignored."
        return (cfg, err)
    }

    private static func parseRule(key: String, value: [String: Any]) -> DeviceRule? {
        if value["keep"] as? Bool == true { return DeviceRule(action: .keep) }
        if let force = value["force"] as? String, let (w, h, hz) = parseSize(force, allowHz: true) {
            return DeviceRule(action: .force(w: w, h: h, hz: hz))
        }
        if let cap = value["cap"] as? String, let (w, h, _) = parseSize(cap, allowHz: false) {
            return DeviceRule(action: .cap(w: w, h: h))
        }
        return nil
    }

    // "1280x720" or "1280x720@60". Returns nil when malformed.
    static func parseSize(_ s: String, allowHz: Bool) -> (Int, Int, Int?)? {
        var sizePart = s
        var hz: Int? = nil
        if let at = s.firstIndex(of: "@") {
            guard allowHz else { return nil }
            sizePart = String(s[s.startIndex..<at])
            hz = Int(s[s.index(after: at)...])
            if hz == nil || hz! <= 0 { return nil }
        }
        let parts = sizePart.lowercased().split(separator: "x")
        guard parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]), w > 0, h > 0 else { return nil }
        return (w, h, hz)
    }
}
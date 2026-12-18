// ABOUTME: Reads typed settings from UserDefaults so launch arguments work: `-ttsEnabled NO` arrives in the argument
// ABOUTME: domain as the *string* "NO", which `as? Bool` silently drops. Unset or unparseable values give the default.

import Foundation

public enum DefaultsValue {
    /// Bool from a stored Bool/NSNumber or a string ("YES"/"NO", "true"/"false", "1"/"0", case-insensitive).
    public static func bool(_ raw: Any?, default fallback: Bool) -> Bool {
        switch raw {
        case let n as NSNumber: return n.boolValue
        case let s as String:
            switch s.trimmingCharacters(in: .whitespaces).lowercased() {
            case "yes", "true", "1", "on": return true
            case "no", "false", "0", "off": return false
            default: return fallback
            }
        default: return fallback
        }
    }

    /// Double from a stored number or a numeric string ("5", "2.5").
    public static func double(_ raw: Any?, default fallback: Double) -> Double {
        switch raw {
        case let n as NSNumber: return n.doubleValue
        case let s as String: return Double(s.trimmingCharacters(in: .whitespaces)) ?? fallback
        default: return fallback
        }
    }

    public static func bool(_ defaults: UserDefaults, _ key: String, default fallback: Bool) -> Bool {
        bool(defaults.object(forKey: key), default: fallback)
    }

    public static func double(_ defaults: UserDefaults, _ key: String, default fallback: Double) -> Double {
        double(defaults.object(forKey: key), default: fallback)
    }
}

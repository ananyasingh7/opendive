// ABOUTME: Resolves a spoken/model-supplied app name ("Calendar", "calendar app", "Apple Notes", "System Preferences",
// ABOUTME: a bundle id) to an .app bundle URL by scanning macOS app folders case-insensitively. Pure; listing is injectable.

import Foundation

public enum AppNameResolver {
    /// Search order. Built-in apps (Calendar, Notes, Reminders, Messages…) live in /System/Applications, Safari in the
    /// Cryptex (firmlinked into /Applications), Finder in CoreServices.
    public static let searchDirectories: [String] = [
        "/Applications",
        "/System/Applications",
        "/System/Applications/Utilities",
        "/Applications/Utilities",
        NSHomeDirectory() + "/Applications",
        "/System/Cryptexes/App/System/Applications",
        "/System/Library/CoreServices",
        "/System/Library/CoreServices/Applications",
    ]

    /// Renamed or commonly-misspoken apps → current bundle names.
    static let aliases: [String: String] = [
        "system preferences": "system settings",
        "preferences": "system settings",
        "settings": "system settings",
        "ical": "calendar",
        "itunes": "music",
        "address book": "contacts",
        "imessage": "messages",
        "quicktime": "quicktime player",
        "vscode": "visual studio code",
        "vs code": "visual studio code",
        "chrome": "google chrome",
        "word": "microsoft word",
        "excel": "microsoft excel",
        "powerpoint": "microsoft powerpoint",
        "outlook": "microsoft outlook",
        "teams": "microsoft teams",
    ]

    /// Lower-cased candidate names, most specific first.
    /// "Apple Calendar.app" → ["apple calendar", "calendar"]; "the notes app" → ["the notes app", "notes app", "notes"].
    public static func candidateNames(for raw: String) -> [String] {
        var base = raw.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'`.")))
            .lowercased()
        if base.hasSuffix(".app") { base = String(base.dropLast(4)) }
        base = base.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !base.isEmpty else { return [] }

        var names: [String] = [base]
        func add(_ name: String) {
            let trimmed = name.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty, !names.contains(trimmed) { names.append(trimmed) }
        }
        var stripped = base
        for prefix in ["the ", "apple ", "macos ", "mac "] where stripped.hasPrefix(prefix) {
            stripped = String(stripped.dropFirst(prefix.count))
            add(stripped)
        }
        for suffix in [" app", " application"] where stripped.hasSuffix(suffix) {
            stripped = String(stripped.dropLast(suffix.count))
            add(stripped)
        }
        for name in names {
            if let alias = aliases[name] { add(alias) }
        }
        return names
    }

    /// True for reverse-DNS bundle identifiers like "com.apple.iCal".
    public static func looksLikeBundleIdentifier(_ raw: String) -> Bool {
        let parts = raw.split(separator: ".")
        return parts.count >= 3 && !raw.contains(" ") && !raw.lowercased().hasSuffix(".app")
    }

    /// Scans `directories` (via `listing`, which returns entry names or nil when unreadable) for `<candidate>.app`,
    /// case-insensitively, trying every candidate in every directory before loosening to the next candidate.
    public static func resolve(_ raw: String, directories: [String] = searchDirectories,
                               listing: (String) -> [String]? = { try? FileManager.default.contentsOfDirectory(atPath: $0) }) -> URL? {
        let candidates = candidateNames(for: raw)
        guard !candidates.isEmpty else { return nil }
        let listings = directories.map { ($0, listing($0) ?? []) }
        for candidate in candidates {
            let wanted = candidate + ".app"
            for (dir, entries) in listings {
                if let match = entries.first(where: { $0.lowercased() == wanted }) {
                    return URL(fileURLWithPath: dir).appendingPathComponent(match)
                }
            }
        }
        return nil
    }

    /// Whether a running app's name or bundle id matches any candidate (used before launching a second copy).
    public static func matches(localizedName: String?, bundleIdentifier: String?, query raw: String) -> Bool {
        let candidates = Set(candidateNames(for: raw))
        if let name = localizedName?.lowercased(), candidates.contains(name) { return true }
        if let id = bundleIdentifier?.lowercased(), id == raw.trimmingCharacters(in: .whitespaces).lowercased() { return true }
        return false
    }
}

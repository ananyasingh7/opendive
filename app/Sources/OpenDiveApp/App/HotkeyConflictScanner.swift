// ABOUTME: Reads other apps' global-shortcut preferences (ChatGPT, Claude, Raycast, Alfred, macOS symbolic hotkeys) once,
// ABOUTME: off any input path, and reports which ones match OpenDive's hotkey. Parsing lives in OpenDiveCore.HotkeyConflicts.

import Foundation
import OpenDiveCore

enum HotkeyConflictScanner {
    /// All clashes for `spec` on this Mac. ~1–3 ms (a few cfprefsd reads and small files); call at launch / Settings.
    static func conflicts(for spec: HotkeySpec) -> [HotkeyConflict] {
        HotkeyConflicts.find(spec, in: knownShortcuts())
    }

    static func knownShortcuts() -> [HotkeyConflict] {
        var found: [HotkeyConflict] = []
        // sindresorhus/KeyboardShortcuts stores `KeyboardShortcuts_<name>` = JSON in the app's defaults.
        for (domain, app) in [("com.openai.chat", "ChatGPT"), ("com.anthropic.claudefordesktop", "Claude")] {
            for (key, value) in preferences(domain) where key.hasPrefix("KeyboardShortcuts_") {
                guard let json = value as? String, let spec = HotkeyConflicts.parseKeyboardShortcutsJSON(json) else { continue }
                found.append(HotkeyConflict(appName: app, action: actionName(key.dropFirst("KeyboardShortcuts_".count)), spec: spec))
            }
        }
        if let raycast = preferences("com.raycast.macos")["raycastGlobalHotkey"] as? String,
           let spec = HotkeyConflicts.parseRaycast(raycast) {
            found.append(HotkeyConflict(appName: "Raycast", action: "launcher", spec: spec))
        }
        found += alfredHotkeys()
        found += claudeAccelerators()
        if let symbolic = preferences("com.apple.symbolichotkeys")["AppleSymbolicHotKeys"] as? [String: Any] {
            found += HotkeyConflicts.parseSymbolicHotkeys(symbolic)
        }
        return found
    }

    private static func preferences(_ domain: String) -> [String: Any] {
        CFPreferencesCopyMultiple(nil, domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? [String: Any] ?? [:]
    }

    /// "toggleAttachedLauncher" → "attached launcher".
    static func actionName<S: StringProtocol>(_ raw: S) -> String {
        var words: [String] = []
        var current = ""
        for ch in raw {
            if ch.isUppercase, !current.isEmpty { words.append(current); current = "" }
            current.append(Character(ch.lowercased()))
        }
        if !current.isEmpty { words.append(current) }
        if words.first == "toggle" { words.removeFirst() }
        return words.isEmpty ? String(raw) : words.joined(separator: " ")
    }

    private static var home: URL { FileManager.default.homeDirectoryForCurrentUser }

    /// Alfred 4/5: `Alfred.alfredpreferences/preferences/local/<machine>/hotkey/prefs.plist` → key + mod.
    private static func alfredHotkeys() -> [HotkeyConflict] {
        let local = home.appendingPathComponent("Library/Application Support/Alfred/Alfred.alfredpreferences/preferences/local")
        guard let machines = try? FileManager.default.contentsOfDirectory(at: local, includingPropertiesForKeys: nil) else { return [] }
        return machines.compactMap { machine in
            let url = machine.appendingPathComponent("hotkey/prefs.plist")
            guard let data = try? Data(contentsOf: url),
                  let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  let key = (plist["key"] as? NSNumber)?.intValue, let mod = (plist["mod"] as? NSNumber)?.intValue,
                  let spec = HotkeyConflicts.parseAlfred(key: key, mod: mod) else { return nil }
            return HotkeyConflict(appName: "Alfred", action: "search", spec: spec)
        }
    }

    /// Claude desktop (Electron): any `*shortcut*` / `*accelerator*` / `*hotkey*` string in its JSON config.
    private static func claudeAccelerators() -> [HotkeyConflict] {
        let dir = home.appendingPathComponent("Library/Application Support/Claude")
        var found: [HotkeyConflict] = []
        for name in ["config.json", "claude_desktop_config.json"] {
            guard let data = try? Data(contentsOf: dir.appendingPathComponent(name)), data.count < 2_000_000,
                  let json = try? JSONSerialization.jsonObject(with: data) else { continue }
            collectAccelerators(json, into: &found)
        }
        return found
    }

    private static func collectAccelerators(_ node: Any, into found: inout [HotkeyConflict]) {
        if let dict = node as? [String: Any] {
            for (key, value) in dict {
                let lower = key.lowercased()
                if let text = value as? String, ["shortcut", "accelerator", "hotkey"].contains(where: lower.contains),
                   let spec = HotkeyConflicts.parseAccelerator(text) {
                    found.append(HotkeyConflict(appName: "Claude", action: actionName(key), spec: spec))
                } else {
                    collectAccelerators(value, into: &found)
                }
            }
        } else if let array = node as? [Any] {
            array.forEach { collectAccelerators($0, into: &found) }
        }
    }
}

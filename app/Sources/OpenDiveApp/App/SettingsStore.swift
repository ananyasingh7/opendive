// ABOUTME: UserDefaults-backed user preferences (SPEC §12 defaults) observed by the UI and the coordinator.
// ABOUTME: Secrets are NOT stored here — the API key lives in KeychainStore.

import Combine
import Foundation
import OpenDiveCore

@MainActor
final class SettingsStore: ObservableObject {
    static let defaultModel = "deepseek/deepseek-v4.1-flash-1214"
    static let voices = ["af_heart", "af_bella", "af_nicole", "af_sky", "am_adam", "am_michael", "bf_emma", "bm_george"]

    private let defaults: UserDefaults

    @Published var model: String { didSet { defaults.set(model, forKey: Keys.model) } }
    @Published var sortLatency: Bool { didSet { defaults.set(sortLatency, forKey: Keys.sortLatency) } }
    @Published var zdrOnly: Bool { didSet { defaults.set(zdrOnly, forKey: Keys.zdrOnly) } }
    /// nil = disabled.
    @Published var spendCapUsd: Double? { didSet { defaults.set(spendCapUsd ?? -1, forKey: Keys.spendCap) } }
    @Published var voice: String { didSet { defaults.set(voice, forKey: Keys.voice) } }
    @Published var aecEnabled: Bool { didSet { defaults.set(aecEnabled, forKey: Keys.aec) } }
    @Published var pttEnabled: Bool { didSet { defaults.set(pttEnabled, forKey: Keys.ptt) } }
    @Published var localTextLog: Bool { didSet { defaults.set(localTextLog, forKey: Keys.localTextLog) } }
    @Published var maskSecureFields: Bool { didSet { defaults.set(maskSecureFields, forKey: Keys.maskSecure) } }
    @Published var blocklist: [String] { didSet { defaults.set(blocklist, forKey: Keys.blocklist) } }
    @Published var hotkey: HotkeySpec {
        didSet { defaults.set(try? JSONEncoder().encode(hotkey), forKey: Keys.hotkey) }
    }
    @Published var onboardingCompleted: Bool { didSet { defaults.set(onboardingCompleted, forKey: Keys.onboarded) } }
    /// Explicit daemon project dir override (else auto-discovered).
    @Published var daemonDirectory: String { didSet { defaults.set(daemonDirectory, forKey: Keys.daemonDir) } }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        model = defaults.string(forKey: Keys.model) ?? Self.defaultModel
        sortLatency = defaults.object(forKey: Keys.sortLatency) as? Bool ?? true
        zdrOnly = defaults.object(forKey: Keys.zdrOnly) as? Bool ?? false
        let cap = defaults.object(forKey: Keys.spendCap) as? Double ?? -1
        spendCapUsd = cap > 0 ? cap : nil
        voice = defaults.string(forKey: Keys.voice) ?? "af_heart"
        aecEnabled = defaults.object(forKey: Keys.aec) as? Bool ?? true
        pttEnabled = defaults.object(forKey: Keys.ptt) as? Bool ?? false
        localTextLog = defaults.object(forKey: Keys.localTextLog) as? Bool ?? false
        maskSecureFields = defaults.object(forKey: Keys.maskSecure) as? Bool ?? true
        blocklist = defaults.stringArray(forKey: Keys.blocklist) ?? SensitiveAppBlocklist.defaultNames
        if let data = defaults.data(forKey: Keys.hotkey), let spec = try? JSONDecoder().decode(HotkeySpec.self, from: data), spec.isValid {
            hotkey = spec
        } else {
            hotkey = .default
        }
        onboardingCompleted = defaults.bool(forKey: Keys.onboarded)
        daemonDirectory = defaults.string(forKey: Keys.daemonDir) ?? ""
    }

    var sensitiveBlocklist: SensitiveAppBlocklist { SensitiveAppBlocklist(names: blocklist) }

    /// Full config snapshot for `session.config_update`.
    func configPayload(apiKey: String? = nil) -> SessionConfigUpdatePayload {
        SessionConfigUpdatePayload(
            model: model, openrouterApiKey: apiKey, zdrOnly: zdrOnly, sortLatency: sortLatency,
            spendCapUsd: spendCapUsd, voice: voice, pttEnabled: pttEnabled, localTextLog: localTextLog)
    }

    private enum Keys {
        static let model = "model"
        static let sortLatency = "sortLatency"
        static let zdrOnly = "zdrOnly"
        static let spendCap = "spendCapUsd"
        static let voice = "voice"
        static let aec = "aecEnabled"
        static let ptt = "pttEnabled"
        static let localTextLog = "localTextLog"
        static let maskSecure = "maskSecureFields"
        static let blocklist = "privacyBlocklist"
        static let hotkey = "globalHotkey"
        static let onboarded = "onboardingCompleted"
        static let daemonDir = "daemonDirectory"
    }
}

// ABOUTME: UserDefaults-backed user preferences (SPEC §12 defaults) observed by the UI and the coordinator.
// ABOUTME: Secrets are NOT stored here — the API key lives in KeychainStore.

import Combine
import Foundation
import OpenDiveCore

@MainActor
final class SettingsStore: ObservableObject {
    static let defaultModel = "deepseek/deepseek-v4.1-flash-1214"
    /// OpenRouter Decisions routing models offered in Settings (free text is not offered: the router validates these).
    static let decisionModels = ["typesafe/jev-1.16", "nvidia/nemotron-3.5-decision-8b", "google/gemini-decision-1"]
    static let voices = ["af_heart", "af_bella", "af_nicole", "af_sky", "am_adam", "am_michael", "bf_emma", "bm_george"]

    private let defaults: UserDefaults

    @Published var model: String { didSet { defaults.set(model, forKey: Keys.model); Self.recordChange(Keys.model, model) } }
    @Published var sortLatency: Bool { didSet { defaults.set(sortLatency, forKey: Keys.sortLatency); Self.recordChange(Keys.sortLatency, sortLatency) } }
    @Published var zdrOnly: Bool { didSet { defaults.set(zdrOnly, forKey: Keys.zdrOnly); Self.recordChange(Keys.zdrOnly, zdrOnly) } }
    /// nil = disabled.
    @Published var spendCapUsd: Double? { didSet { defaults.set(spendCapUsd ?? -1, forKey: Keys.spendCap); Self.recordChange(Keys.spendCap, spendCapUsd) } }
    @Published var voice: String { didSet { defaults.set(voice, forKey: Keys.voice); Self.recordChange(Keys.voice, voice) } }
    @Published var aecEnabled: Bool { didSet { defaults.set(aecEnabled, forKey: Keys.aec); Self.recordChange(Keys.aec, aecEnabled) } }
    @Published var pttEnabled: Bool { didSet { defaults.set(pttEnabled, forKey: Keys.ptt); Self.recordChange(Keys.ptt, pttEnabled) } }
    /// Spoken (TTS) responses. Default on; v1.1 `tts_enabled`.
    @Published var ttsEnabled: Bool { didSet { defaults.set(ttsEnabled, forKey: Keys.tts); Self.recordChange(Keys.tts, ttsEnabled) } }
    /// Talking over OpenDive interrupts its speech even without echo cancellation (adaptive local barge-in).
    @Published var voiceBargeIn: Bool { didSet { defaults.set(voiceBargeIn, forKey: Keys.voiceBargeIn); Self.recordChange(Keys.voiceBargeIn, voiceBargeIn) } }
    /// Keep the orb on screen between sessions (standby). Off: it appears only while a session runs.
    @Published var showOrbWhenIdle: Bool { didSet { defaults.set(showOrbWhenIdle, forKey: Keys.showOrbIdle); Self.recordChange(Keys.showOrbIdle, showOrbWhenIdle) } }
    /// "Full local debug logging": the app flight recorder (this process) and the daemon's (`local_text_log`).
    /// Default ON; stored under a fresh key so existing installs (old `localTextLog` default off) turn it on.
    @Published var localTextLog: Bool {
        didSet {
            defaults.set(localTextLog, forKey: Keys.fullLocalLogging)
            if localTextLog { FlightRecorder.app.isEnabled = true }
            Self.recordChange(Keys.fullLocalLogging, localTextLog)
            if !localTextLog { FlightRecorder.app.isEnabled = false }
        }
    }
    @Published var maskSecureFields: Bool { didSet { defaults.set(maskSecureFields, forKey: Keys.maskSecure); Self.recordChange(Keys.maskSecure, maskSecureFields) } }
    @Published var blocklist: [String] { didSet { defaults.set(blocklist, forKey: Keys.blocklist); Self.recordChange(Keys.blocklist, blocklist) } }
    @Published var hotkey: HotkeySpec {
        didSet {
            defaults.set(try? JSONEncoder().encode(hotkey), forKey: Keys.hotkey)
            Self.recordChange(Keys.hotkey, hotkey)
        }
    }
    @Published var onboardingCompleted: Bool { didSet { defaults.set(onboardingCompleted, forKey: Keys.onboarded); Self.recordChange(Keys.onboarded, onboardingCompleted) } }
    /// Explicit daemon project dir override (else auto-discovered).
    @Published var daemonDirectory: String { didSet { defaults.set(daemonDirectory, forKey: Keys.daemonDir); Self.recordChange(Keys.daemonDir, daemonDirectory) } }

    // v1.4 Hermes bridge + presence (sent in `session.start` to a daemon that negotiated `hermes_bridge`).
    /// Background Hermes jobs via the local gateway.
    @Published var hermesEnabled: Bool { didSet { defaults.set(hermesEnabled, forKey: Keys.hermesEnabled); Self.recordChange(Keys.hermesEnabled, hermesEnabled) } }
    /// Local Hermes Runs API base URL (loopback).
    @Published var hermesURL: String { didSet { defaults.set(hermesURL, forKey: Keys.hermesURL); Self.recordChange(Keys.hermesURL, hermesURL) } }
    /// OpenRouter Decisions turn routing (instant / screen / Hermes / hybrid).
    @Published var decisionEnabled: Bool { didSet { defaults.set(decisionEnabled, forKey: Keys.decisionEnabled); Self.recordChange(Keys.decisionEnabled, decisionEnabled) } }
    @Published var decisionModel: String { didSet { defaults.set(decisionModel, forKey: Keys.decisionModel); Self.recordChange(Keys.decisionModel, decisionModel) } }
    /// Ambient speech gate: directedness check in the daemon + local presence gates and listening window in the app.
    @Published var ambientGateEnabled: Bool { didSet { defaults.set(ambientGateEnabled, forKey: Keys.ambientGate); Self.recordChange(Keys.ambientGate, ambientGateEnabled) } }
    /// Hands-free listening window: 15 / 45 / 120 s, 0 = Off.
    @Published var listeningWindowSeconds: Int { didSet { defaults.set(listeningWindowSeconds, forKey: Keys.listeningWindow); Self.recordChange(Keys.listeningWindow, listeningWindowSeconds) } }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        model = defaults.string(forKey: Keys.model) ?? Self.defaultModel
        sortLatency = DefaultsValue.bool(defaults, Keys.sortLatency, default: true)
        zdrOnly = DefaultsValue.bool(defaults, Keys.zdrOnly, default: false)
        let cap = DefaultsValue.double(defaults, Keys.spendCap, default: -1)
        spendCapUsd = cap > 0 ? cap : nil
        voice = defaults.string(forKey: Keys.voice) ?? "af_heart"
        aecEnabled = DefaultsValue.bool(defaults, Keys.aec, default: true)
        pttEnabled = DefaultsValue.bool(defaults, Keys.ptt, default: false)
        ttsEnabled = DefaultsValue.bool(defaults, Keys.tts, default: true)
        voiceBargeIn = DefaultsValue.bool(defaults, Keys.voiceBargeIn, default: true)
        showOrbWhenIdle = DefaultsValue.bool(defaults, Keys.showOrbIdle, default: true)
        let fullLogging = DefaultsValue.bool(defaults, Keys.fullLocalLogging, default: true)
        localTextLog = fullLogging
        FlightRecorder.app.isEnabled = fullLogging
        maskSecureFields = DefaultsValue.bool(defaults, Keys.maskSecure, default: true)
        blocklist = defaults.stringArray(forKey: Keys.blocklist) ?? SensitiveAppBlocklist.defaultNames
        if let data = defaults.data(forKey: Keys.hotkey), let spec = try? JSONDecoder().decode(HotkeySpec.self, from: data), spec.isValid {
            hotkey = spec
        } else {
            hotkey = .default
        }
        onboardingCompleted = DefaultsValue.bool(defaults, Keys.onboarded, default: false)
        daemonDirectory = defaults.string(forKey: Keys.daemonDir) ?? ""
        hermesEnabled = DefaultsValue.bool(defaults, Keys.hermesEnabled, default: true)
        hermesURL = HermesSessionOptions.loopbackURL(defaults.string(forKey: Keys.hermesURL)) ?? HermesSessionOptions.defaultURL
        decisionEnabled = DefaultsValue.bool(defaults, Keys.decisionEnabled, default: true)
        let decision = defaults.string(forKey: Keys.decisionModel)?.trimmingCharacters(in: .whitespaces) ?? ""
        decisionModel = decision.isEmpty ? HermesSessionOptions.defaultDecisionModel : decision
        ambientGateEnabled = DefaultsValue.bool(defaults, Keys.ambientGate, default: true)
        listeningWindowSeconds = PresenceGatePolicy.snapWindow(DefaultsValue.double(defaults, Keys.listeningWindow,
                                                                        default: Double(PresenceGatePolicy.defaultWindowS)))
    }

    /// v1.4 `session.start` options.
    var hermesSessionOptions: HermesSessionOptions {
        HermesSessionOptions(hermesEnabled: hermesEnabled, hermesUrl: hermesURL, decisionEnabled: decisionEnabled,
                             decisionModel: decisionModel, ambientGateEnabled: ambientGateEnabled,
                             listeningWindowS: listeningWindowSeconds)
    }

    private static func recordChange<T>(_ key: String, _ value: T) {
        Flight.rec("settings", "changed", ["key": .string(key), "value": .string(String(describing: value))])
    }

    var sensitiveBlocklist: SensitiveAppBlocklist { SensitiveAppBlocklist(names: blocklist) }

    /// Full config snapshot for `session.config_update`.
    func configPayload(apiKey: String? = nil) -> SessionConfigUpdatePayload {
        SessionConfigUpdatePayload(
            model: model, openrouterApiKey: apiKey, zdrOnly: zdrOnly, sortLatency: sortLatency,
            spendCapUsd: spendCapUsd, voice: voice, pttEnabled: pttEnabled, ttsEnabled: ttsEnabled, localTextLog: localTextLog)
    }

    private enum Keys {
        static let model = "model"
        static let sortLatency = "sortLatency"
        static let zdrOnly = "zdrOnly"
        static let spendCap = "spendCapUsd"
        static let voice = "voice"
        static let aec = "aecEnabled"
        static let ptt = "pttEnabled"
        static let tts = "ttsEnabled"
        static let voiceBargeIn = "voiceBargeIn"
        static let showOrbIdle = "showOrbWhenIdle"
        static let fullLocalLogging = "fullLocalLogging.v1"
        static let maskSecure = "maskSecureFields"
        static let blocklist = "privacyBlocklist"
        static let hotkey = "globalHotkey"
        static let onboarded = "onboardingCompleted"
        static let daemonDir = "daemonDirectory"
        static let hermesEnabled = "hermesEnabled"
        static let hermesURL = "hermesURL"
        static let decisionEnabled = "decisionEnabled"
        static let decisionModel = "decisionModel"
        static let ambientGate = "ambientGateEnabled"
        static let listeningWindow = "listeningWindowSeconds"
    }
}

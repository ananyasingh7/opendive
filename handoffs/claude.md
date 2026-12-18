# Claude Code Handoff (`handoffs/claude.md`)

> **Agent:** Claude Code (`Opus 5.5`)
> **Owned Scope:** `app/**` and `handoffs/claude.md` ONLY. Do NOT edit `daemon/`, `SPEC.md`, `docs/IPC_CONTRACT.md`, or `mockups/`.
> **References:** Read `SPEC.md`, `docs/IPC_CONTRACT.md`, and inspect `mockups/index.html` (visual aesthetic & layout reference) before writing code.

---

## Mission Checklist
- [x] Scaffold `app/` as a native macOS SwiftPM project (`Package.swift`, macOS 14+ deployment target, bundle helper script to produce `OpenDive.app` with proper `Info.plist` usage descriptions for Screen Recording, Accessibility, Microphone)
- [x] Implement `AppDelegate`, Menu Bar status item + popover, Dock icon behavior, customizable global hotkey (`⌥ ⇧ + Space` default since 2026-12-15; was `⌥ + Space`), Keychain OpenRouter API key store (`com.opendive.openrouter`), and `DaemonSupervisor` (spawns `uv run --project ../daemon opendive-daemon --port 0 --token-stdin`, parses `OPENDIVE_READY`, maintains authenticated loopback WS + 2s heartbeat)
- [x] Implement WebSocket client & big-endian binary codec matching `docs/IPC_CONTRACT.md` 100% (`0x01` mic PCM, `0x02` TTS PCM, `0x03` screen frame)
- [x] Implement Guided Permission Onboarding SwiftUI sheet (Screen Recording, Accessibility, Microphone, Keychain API key test, MLX voice model status/download trigger)
- [x] Implement Perception Engine:
  - `ScreenCaptureKit` continuous display stream (`SCContentFilter` excluding all `OpenDive.app` windows), multi-monitor display picker, perceptual diffing
  - `AXUIElement` interactive element tree extractor (≤25 ms budget, capped 120 elements, normalized `0..1000` bounds)
  - Sensitive-app pixel blackout (`1Password`, `Bitwarden`, `Keychain Access`, `Apple Passwords`, `KeePassXC`, `LastPass`, `Dashlane`) + `AXSecureTextField` masking (in-memory only, zero disk writes)
- [x] Implement Action Executor & Takeover Guard:
  - Magic-tagged `CGEvent` executor (`eventSourceUserData = 0x4F50454E44495645`) supporting `mouse_click`, `mouse_move`, `mouse_drag`, `scroll`, `type_text`, `key_press`, `focus_app`, `wait`, `batch_actions`
  - Hard `Guide`-mode input lock refusing all pointer/keyboard mutations
  - Global `CGEventTap` filtering out synthetic magic-tag events for instant (<5 ms) physical mouse takeover (>12 pt move or physical click) and `Esc`+`Esc` (400 ms) emergency kill
- [x] Implement `AVAudioEngine` with `VoiceProcessingIO` hardware AEC (capturing 16 kHz 16-bit LE mono PCM → `0x01`, playing 24 kHz float32 LE mono PCM ← `0x02`, instant <25 ms flush on `audio.stop_playback`, plus optional PTT)
- [x] Implement full transparent click-through `OverlayWindow` (`ignoresMouseEvents = true`, `sharingType = .none`): screen-edge active glow, animated AI cursor + click ripples, highlights/spotlight, directional arrows, callouts, structured diagrams (`annotate_diagram`), freehand sketches (`annotate_draw`) with TTL fade, ~~Medium 3s countdown HUD, High-risk confirmation modal~~ (removed 2026-12-14 by product decision), and the takeover chip ("Paused — speak a command or click Resume")
- [x] Implement Floating Control Pill (anchored bottom-center; drag only via grip, matte graphite aesthetic matching `mockups/index.html`, live waveform, text input, Act/Guide toggle, Normal/Fastest toggle, mic mute, drawer toggle, pause/stop), Expandable Transcript Drawer (with live token/cost footer), and Native Settings Window
- [x] Verify clean `swift build` and pass `swift test` (coordinate normalization, binary codec, redaction masking, magic-tag filter, double-Esc timing)

---

## Status Updates (Append Here As You Work)
- **Status (v0.0.3 Batch 2 — standby link + Hermes key, 2026-12-18):** standby WebSocket serves MCP observe / annotate / run_goal from IDLE (short-lived capture, never the mic); optional Keychain `hermes_api_key` in the launch line; offline uv / HF flags only when everything is cached. **392/392** tests (379 + 13 new), 0 warnings (clean debug + release), signed release bundle verified. See "v0.0.3 Batch 2" at the end.
- **Status (v0.0.3 Batch 1 — IPC v1.4 app side, 2026-12-18):** `hermes_bridge` / `mcp_broker` negotiated; background Hermes jobs drawer (steer / cancel / artifacts) + emerald/gold orb job ring; source pill and amber notices; autonomous MCP / cron wake with full takeover arming and the 8 s lockout; presence gates and 45 s listening window; macOS 27.3 permission copy; Hermes & presence Settings pane. **379/379** tests (338 existing + 41 new), 0 warnings (clean debug + release builds), signed release bundle verified. See "v0.0.3 Batch 1 — IPC v1.4" at the end.
- **Status (v0.0.2, 2026-12-15):** floating pill replaced by the animated 3D wireframe orb; orb snap-back permanently fixed; voice responses (TTS) toggle + instant interrupt (click / Esc / toggle-off / voice barge-in) with v1.1 `tts_enabled` + `audio.interrupt`. 0 warnings (clean rebuild), **277/277** tests, signed release bundle. See "v0.0.2 — Orb, Snap-Back Fix, Voice Interrupt", "v0.0.2 Wave 2 — R3 Pre-Click Occlusion Guard" and "v0.0.2 Hotfix — A1 Off-Target Guard, A3 Wording" at the end.
- **Status (v0.0.1):** `M1–M6 APP SIDE CODE-COMPLETE` + live-test UX/audio fixes + AirPods restart-loop fix + safety-gate removal / takeover fixes + focus_app/action-execution fixes + multi-monitor/ultrawide capture, AirPods echo gating and working-status UI (see below) — compiles with 0 warnings (clean rebuild), 240/240 unit tests pass (Final Live Verification, 2026-12-15), signed release bundle passes `--v11-integration` 23/23 against the real daemon, `--live-selftest` 30/30 and the full `--perf-bench` incl. all 5 reactive modes at 100 % (see the Final Live Verification Scoreboard at the end). IPC verified end-to-end against a contract stand-in daemon. Not yet run against the real `daemon/` (it did not exist at time of writing), and on-device TCC-gated paths still need a manual pass (see "Not yet verified on-device").
- **Last Verified Command (2026-12-14, inside `app/`):**
  ```text
  $ swift build                      → Build complete!  (0 warnings, 0 errors)
  $ swift test                       → Executed 203 tests, with 0 failures (0 unexpected)
  $ ./scripts/bundle.sh release      → build/OpenDive.app assembled; signed with "Terminal Local Signing"; codesign --verify --strict OK
  $ swift format lint (4-space cfg)  → 0 import-order / naming / force-try findings (formatting-only rules not enforced; no repo lint config exists)
  $ open -n -W build/OpenDive.app --args --live-selftest <report>   → RESULT: all checks passed (see live-test section below)
  ```
  Test suites: `BinaryFrameTests` (9), `EnvelopeAndHandshakeTests` (11), `CoordinateMapperTests` (10), `RedactionPlannerTests` (6), `TakeoverDetectorTests` (17, incl. magic tag + double-Esc timing), `OwnUITakeoverTests` (3), `PCMTests` (4), `PerceptualDiffTests` (3), `AnnotationStoreTests` (5), `InputPolicyTests` (5), `HotkeyAndTelemetryTests` (3), `MicResamplerTests` (7), `MeterLevelTests` (2), `VoiceCaptionTrackerTests` (8), `AudioLifecyclePolicyTests` (5), `ActionExecuteDecodingTests` (12), `KeyComboTests` (1), `AppNameResolverTests` (6, incl. real `/System/Applications/Calendar.app` lookup on this Mac), `ActionLogFormatterTests` (1), `MultiMonitorMappingTests` (4, the user's real 4-display layout incl. negative Y), `CaptureViewportTests` (6), `TTSEchoGateTests` (4), `WorkingStatusTests` (3).


- **Live test 17:45–17:47 on 4 displays + AirPods: TTS loop, no "working" feedback, no event created (2026-12-14):**
  - *Evidence gathered on this Mac:* `log show` for 17:45–17:48, a CGWindowList probe, and the daemon's `state.py`/`voice.py` (read-only).
    - Displays (Quartz): id 2 `(0,0 1920x1080)` main, id 3 `(3443,-1629 2560x1440)`, id 4 `(7040,-872 1440x2560)`, id 5 `(1920,-189 5120x1440)` ultrawide.
    - Calendar's window is `(2625,116 1217x768)`, on the **ultrawide**. The pill and the cursor were on the ultrawide too.
    - Mic: `aec=false device=ananya airpods 4 bluetooth=true`. The output route earlier in the day was the Echo Studio speaker.
  - **Bug 1 — "kept on saying Calendar app opened" (root cause: TTS echo into an ungated mic).**
    - With `aec=false` the app streamed raw mic PCM to the daemon *while its own TTS played*. `voice.py` `Endpoint.feed` treats 192 ms of Silero speech as a trigger, and `state.barge()` interrupts THINKING/ACTING on any trigger.
    - So the assistant heard itself. Its sentence was transcribed as a new user utterance (loop: "Calendar app opened" → reply → heard again), and the same echo barge-in fired at `17:46:27.197`, **6 ms** after `mouse_click(e4)` started. That is the `ACTING → LISTENING` and `aborted` result.
    - Playback itself is clean: one `scheduleBuffer` per 0x02 chunk, no loop/repeat options, and `stopPlayback` = `stop()` + `play()`. Nothing re-plays buffers.
    - *Fix:* new `TTSEchoGate` (Core, tested).
      - When AEC is not active, mic samples are replaced by **zeros**, which keeps the 16 kHz cadence so daemon endpointing still closes the utterance. The gate runs from the first scheduled TTS buffer until the last buffer is **actually rendered** (`scheduleBuffer(…, completionCallbackType: .dataPlayedBack)`) plus a 300 ms tail.
      - Stale callbacks after `stop()` are ignored via an epoch. If callbacks are lost, the gate opens 1.5 s after the expected end.
      - Holding PTT is never gated. With AEC (`aec=true`) nothing is gated, so voice barge-in stays full duplex. Click / Esc×2 / pill Stop interrupts are unaffected.
      - The local meter reads 0 while gated, so captions and auto-resume never treat our own voice as the user.
      - Persisted log: `mic echo gate closed (TTS audible, no AEC)` / `released`.
      - *Trade-off:* on Bluetooth you cannot interrupt the assistant **by voice** while it is speaking. Clicks, Esc×2 and Stop still work.
  - **Bug 3 — "didn't even create an event" (root cause: unreadable ultrawide frames + capture fixed at launch display).**
    - Capture was the whole selected display, downscaled to `max_edge` 1440. On the 32:9 ultrawide that is a **1440×405** frame, where Calendar's 1217×768 window becomes ~342×216 px and its text is ~3 px tall.
    - The model was guessing. Its `mouse_click((176,274), clicks=2)` maps to global `(2821,205)`, the top strip of Calendar's window, not a day cell. The AX snapshot only yields ~9 Calendar elements (toolbar buttons) inside the 25 ms budget, so `e4`/`e7` were toolbar controls, not the 16th.
    - The capture display was also chosen once, at app launch, as the display under the mouse, and never followed the frontmost window to another monitor.
    - Coordinate math was **correct**, including negative origins: verified live on all 4 displays (below).
    - *Fixes:*
      - **Ultrawide viewport** (`CaptureViewport`, Core, tested): displays with aspect > 2.1 are captured as a full-height **16:9 viewport (2560×1440) around the frontmost window**, clamped to the display and sticky while the window stays inside. Calendar now goes out as **1440×810** instead of 1440×405. Normal displays are captured whole as before.
      - The frame, AX bounds, redaction rects, click mapping and overlay drawing all use the **same region**. `AppModel.frameGeometry` stores the region of the last frame sent, and `action.execute` maps with it, so the model's `0..1000` always refers to the pixels it saw.
      - `CoordinateMapper` gained `surfaceBounds` so overlay views (full-display windows) offset viewport-local drawing correctly. The click ripple uses `surfaceLocal`.
      - **Display follow:** at session start the capture display is the one holding most of the frontmost window, unless the user picked a display in the picker (pinned).
        - Between turns (LISTENING, TTS silent, stable for 0.6 s) capture follows the frontmost window to another display via `selectDisplay(byUser: false)`.
        - Not mid-turn: the daemon interrupts on any display change (proposal #13).
      - **Clicks:** a 30 ms hover settle, a 25 ms button hold and 60 ms between multi-clicks. Previously down/up pairs had no gap at all.
      - **Logs** (persisted `.notice`):
        - Per batch: `display_id`, `display_bounds`, `capture_region`, `frame_size`, and the frontmost app and window bounds.
        - Per pointer action: the normalized input or element id + live AX frame, the capture region, the resolved global `(x,y)`, and the window **under** that point.
        - Per frame: the region whenever it changes. Per session start and display switch: the display.
  - **Bug 2 — "didn't understand that it was working".** 9 s of THINKING showed only the small "Thinking" label. Echo transcripts also overwrote the caption ("user is saying create an event").
    - *Fix:* new caption state `VoiceCaption.working(status:heard:)`. During THINKING/ACTING the chip shows a spinner + live status + the recognized command, e.g. `Thinking…  “create an event on the 16th”` → `Opening Calendar…` → `Double-clicking…` → `Typing…` → `Pressing ⌘N…`. While TTS plays it shows `Speaking…`.
    - Labels come from `WorkingStatus.label(for:)` via a new executor hook, `actionStarted`.
    - The pill shows a spinner next to the state label while THINKING/ACTING, and "Speaking" during TTS.
    - The user's own partial transcript still wins (barge-in with AEC). Preview: `voice-captions.png`.
  - **Daemon log forwarding:** every daemon stderr line except DEBUG is now persisted (`com.opendive.app:daemon`, `.notice`). That includes `turn.interrupt reason=…` and `speech.public`, so the next echo/barge-in can be read straight from `log show`.
  - **Live verification on this Mac** (`open -n -W app/build/OpenDive.app --args --live-selftest <report>`). This runs inside the signed app because the terminal has no Accessibility/PostEvent permission, and it drives the real `ActionExecutor`/`AXSnapshotter`:
    ```text
    PASS mouse_move display 2 (500,500) expected=(960,540) actual=(960,540)        (+ (100,900))
    PASS mouse_move display 3 (500,500) expected=(4723,-909) actual=(4723,-909)    (+ (100,900) → (3699,-333))
    PASS mouse_move display 4 (500,500) expected=(7760,408) actual=(7760,408)      (+ (100,900) → (7184,1432))
    PASS mouse_move display 5 (500,500) expected=(4480,531) actual=(4480,531)      (+ (100,900) → (2432,1107))
    PASS focus_app Calendar status=ok frontmost=com.apple.iCal 39ms
    Calendar window=(2625,116 1217x768) on display 5; capture region=(1954,-189 2560x1440) → frame 1440x810 (whole display would be 1440x405)
    PASS AX round trip: 9 elements hit-test back into Calendar at their mapped centre, 0 misses (of 9)
    PASS ⌘N → keyCode 45 + command; Calendar menu item for ⌘N: New Event or Reminder
    ```
  - **Incident during live testing (needs the user's attention).**
    - A first version of the self-test also ran `⌘N → type_text("OpenDive selftest NNNN") → Return` in Calendar. `⌘N` returned ok, but the typed title never appeared in Calendar's AX tree.
    - Its cleanup then pressed Delete and, while the AX count of "New Event" nodes stayed above baseline, `⌘Z` twice.
    - Afterwards Calendar's undo stack was empty and its Edit menu showed **"Redo Create “New Event”"**. One "New Event" node that had been visible before the test (very likely the untitled event created by the 17:46 live-session double-click) was gone.
    - **If that event was wanted:** Calendar → Edit → Redo restores it (while Calendar keeps its undo history).
    - No "OpenDive selftest" event is visible in Calendar's AX tree.
    - The Calendar database is TCC-protected and was not read.
    - The mutating step and its undo fallback were **removed** from the self-test; it is now read-only for Calendar data. `--ax-dump <report>` is a read-only Calendar AX/undo-menu dump.
    - Also of note: on this macOS, ⌘N in Calendar is **"New Event or Reminder"**, which may open an entry UI rather than an inline-titled event. The model should verify with a fresh frame after ⌘N.

- **ACTING→LISTENING in 25–39 ms, Calendar never opens (2026-12-14, live logs 17:32–17:34):**
  - *What the timing means:* in `daemon/…/state.py` `execute()`, an `action.result` with `status != "ok"` makes the daemon write a safety entry "Action <status>" and `Halt`, which returns it to LISTENING. `ok` goes to THINKING instead. So ACTING→LISTENING in 25 ms means the app answered **non-ok almost immediately**.
    - Ruled out: an undecodable payload or a missing result would have made the daemon wait the full 60 s `wait_for` timeout.
  - *Root cause (confirmed by code path plus the observed preconditions):* `ActionExecutor.focusApp` checked running apps first. For an already-running app it returned `NSRunningApplication.activate(options:)` and threw `appNotFound` when that returned `false`.
    - Since macOS 14's cooperative activation, `activate` called from a **background** app (which OpenDive always is while acting) is refused and returns `false`.
    - Calendar had been running (pid 63538) since the first successful open. Every later `focus_app("Calendar")` therefore hopped to the main actor, got `false`, and returned `status:"error", error:"app not found: Calendar"`. That matches the 25–39 ms.
    - The very first ask worked only because Calendar was not yet running, so the `openApplication` path was taken.
  - *Why there were no executor logs:* the executor logged only guide refusals and `stop_on_ui_change`, and not at a persisted level. Daemon stderr, which includes its `action.result … status=error` WARNING, was forwarded at `.info`, which macOS keeps in memory only.
  - *Other defects found and fixed during the audit:*
    - `KeyMap.chord(["cmd+space"])` threw `unknownKey`. Models often send `+`-joined combos. These are now split, `"+"`/`"plus"` map to the `=`/+ key, and `cmd++` means zoom-in.
    - `execute()` silently returned **without** any `action.result` when no display was selected (a 60 s daemon stall). It now sends `status:"error", error:"no display available"`.
    - An `action.execute` that fails to decode (for example a tool this build doesn't know) was logged and dropped (another 60 s stall). It now answers an error result built from the recovered `batch_id` / `action_id`.
    - App-name matching did not handle "calendar app", "Apple Notes", "System Preferences", bundle ids, Safari in the Cryptex, Finder in CoreServices, or apps outside the standard folders.
  - *Arg audit:* the daemon's `args.model_dump(exclude_none=True, exclude={"reason","risk_level"})` keys match `ActionArgs` exactly for all 8 tools. That covers `app_name`, `x`/`y`/`element_id`, `button`/`clicks`/`modifiers`, `from_*`/`to_*`/`duration_ms`, `dx`/`dy`, `text`/`submit`/`clear_first`, `keys`/`repeat` and `ms`.
    - `batch_actions` never reaches the app: the daemon flattens it into one `action.execute`.
    - All four daemon modifier literals (`cmd`, `shift`, `opt`, `ctrl`) map.
    - The `action.result` keys match `protocol.py`.
  - *Fixes:*
    - **`focus_app`** now runs resolve → `NSWorkspace.openApplication(at:)` (LaunchServices, like `open -a`, which launches *or* activates whoever is frontmost) → waits up to 5 s for the app's **bundle id** to become frontmost.
      - It errors only when no app can be found or LaunchServices returns an error. A slow cold launch that is not yet frontmost after 5 s logs a warning and returns `ok`, because the app is opening.
      - Resolution order:
        1. A running regular app whose name or bundle id matches.
        2. A bundle id via LaunchServices.
        3. `OpenDiveCore/Input/AppNameResolver` scanning `/Applications`, `/System/Applications`, `…/Utilities`, `~/Applications`, the Safari Cryptex and CoreServices, case-insensitively. It handles "the X app", "Apple X", `.app` and aliases (System Preferences → System Settings, iCal → Calendar, iTunes → Music, chrome, word…).
        4. Spotlight (`mdfind`, bounded to 1.5 s).
    - **Logging** (persisted `.notice` / `.error`, `privacy: .public`):
      - In `AppModel`: every incoming `action.execute` (batch, mode, tools and key args; typed text is shown **by length only**), and every outgoing `action.result` (status, completed/total, elapsed, error).
      - In `ActionExecutor`: per-action failures and aborts, plus every `focus_app` resolution, the route it took (running app / bundle id / app folders / spotlight), and the outcome.
      - Daemon stderr WARNING/ERROR/Traceback lines are now `.notice`.
  - *Verification:*
    - 118/118 tests. Real daemon-shaped envelopes decode for every desktop tool, including pydantic defaults and a flattened 4-action batch.
    - The resolver is tested against fake folders and against **this Mac's filesystem**: `focus_app("Calendar")` → `/System/Applications/Calendar.app`, and "calendar app", Notes, System Preferences, Terminal and Safari also resolve.
    - Not exercised live: I did not activate apps on the user's desktop from this session. Expect `focus_app "Calendar" → /System/Applications/Calendar.app via running app` then `focus_app "Calendar": frontmost` and `action.result … status=ok` in `log show --info --predicate 'subsystem == "com.opendive.app"' --last 10m`.

- **Safety gates removed; takeover fixed (2026-12-14, live test: Calendar event prompt vanished, then "nothing worked"):**
  - *Product decision (user):* Act mode runs autonomously. There is no Medium countdown HUD and no High-risk confirmation modal. The brakes are physical mouse takeover, Esc+Esc kill, the Guide-mode CGEvent lock, and sensitive-app redaction, all unchanged.
  - *Root causes found in the app:*
    1. **The prompt dismissed itself as the user reached for it.** Mouse takeover was armed in `COUNTDOWN_BUFFER`, so moving the mouse more than 12 pt toward the HUD button fired `user.override` → `PAUSED_USER_TAKEOVER`. `applyLocalState` then dismissed any HUD whose state was not countdown/confirm.
       - The same thing happened to any click on OpenDive's own pill or drawer during ACTING/THINKING, because the tap had no own-UI exclusion.
    2. **"Nothing worked" afterwards.** Takeover was also armed in `THINKING`, so simply moving the mouse while the model was planning paused the session.
       - Mic audio (`0x01`) and capture **did** keep running while paused: only the IDLE path tears them down, and the mic gate is mute/PTT only.
       - But the app never sent `session.resume` unless Resume was clicked, so the daemon stayed paused. New voice or typed commands went nowhere.
    3. **The 17:21:47 `audio stopped`:** no persisted OpenDive log entries for that window were readable from this session, so I cannot attribute it with certainty.
       - In the current code `audio stopped` is logged only by `AudioEngine.stop()`, and that is called only on the transition to IDLE: daemon `state.changed IDLE`, Esc+Esc, Stop, the hotkey, "End" on the chip, or app quit.
       - The build running at that time may have been the pre-rewrite one. Its config-change restart also logged `audio stopped` (fixed in the restart-loop work below).
       - New `.notice` logs now record every state transition (`state A → B`), every `session stop requested: reason=… from state=…`, and every resume reason, so this is attributable next time.
  - *Fixes:*
    - **Safety HUD removed.** `Overlay/SafetyHUD.swift` was deleted and replaced by `Overlay/TakeoverChip.swift`, which holds only `HUDPanel`, `TakeoverChipView` and `TakeoverChipController`.
      - If a daemon still sends `safety.prompt`, the app immediately answers `user.confirmation_response` (`approve` for high risk, `execute_now` for medium), so the daemon never blocks.
      - No HUD or safety highlight is drawn. The `COUNTDOWN_BUFFER` / `AWAITING_CONFIRMATION` enum cases remain for contract compatibility.
    - **Mouse takeover is armed only in ACTING**, when OpenDive is actually driving input (`SessionState.armsMouseTakeover`). Esc+Esc stays armed in every active state.
    - **Own-UI exclusion.** About every 0.2 s while a session is active (and on every state change), `AppModel.updateOwnUIRects()` pushes the frames of OpenDive's visible, clickable windows (pill, drawer, chip, caption) to the tap in Quartz global coordinates. The click-through overlay is excluded because it ignores mouse events.
      - The detector ignores moves and clicks inside those rects, and re-anchors at the exit point so leaving the pill is measured from there.
      - Esc+Esc still works over OpenDive's UI.
    - **Voice auto-resume.** While paused, a new utterance resumes immediately with `session.resume {reason:"voice_command"}`. "New utterance" means the daemon VAD says `is_speaking`, or the local level stays at or above −39 dBFS for ≥0.35 s, so typing clacks don't resume it. Because the resume fires at speech start, the daemon is live before the final transcript.
      - A typed command while paused also resumes first, with `reason:"text_command"`.
      - The mic is never gated by the paused state.
    - The chip now reads **"Paused — speak a command or click Resume"** (checked in the `takeover-chip.png` preview).
  - *Contract notes for the orchestrator / Codex:*
    - The `session.resume` reasons `voice_command` and `text_command` are new values; please accept any reason string.
    - The daemon should keep STT running while paused, so the utterance that triggered the resume is still processed.
    - Mouse takeover is no longer armed in THINKING (it was in SPEC §8's diagram). *Proposal:* update the spec to "ACTING only".
  - *Not verified live:* the app was not relaunched in this pass. To confirm on device:
    - Clicking or typing in the pill during ACTING does not pause.
    - Moving the mouse during THINKING does not pause.
    - Speaking while paused shows `resuming session: reason=voice_command` in `log show --info --predicate 'subsystem == "com.opendive.app"' --last 10m`.

- **AirPods restart loop fix (2026-12-14, from live logs on "ananya airpods 4"):**
  - *Symptom:* every ~9 s the log showed VP start failed (-10875) → about 8 s later `audio started aec=false … tap=48000Hz/1ch` → 120 ms later `configuration changed — restarting` → `audio stopped` → VP failed again, forever. The main thread was blocked for each cycle and voice capture never stayed up.
  - *Root causes:*
    - Every start, including restarts, tried VoiceProcessingIO again. On Bluetooth, VP's aggregate device fails with -10875. The teardown plus the standard-I/O start that follows forces an A2DP↔HFP renegotiation, and that start alone took about 8 s.
    - The fallback start's own Bluetooth settling fires a trailing `AVAudioEngineConfigurationChange` about 120 ms later. It was handled as a real change, which restarted the engine and tried VP yet again, so the loop never ended.
    - All of this ran on the main thread, because the observer queue was `.main` and `start()` was called from `AppModel`.
  - *Fixes* (`Audio/AudioEngine.swift`, `Audio/AudioDevices.swift`, and the pure, tested `OpenDiveCore/Audio/AudioLifecyclePolicy.swift`):
    1. **Never attempt VP on Bluetooth.** `AudioDevices.currentRoute()` reads the default input **and** output devices' `kAudioDevicePropertyTransportType`. If either is `kAudioDeviceTransportTypeBluetooth` (`'blue'`, which covers A2DP and HFP) or `kAudioDeviceTransportTypeBluetoothLE` (`'blea'`), the app goes straight to standard I/O. The output is checked as well because VP binds both into one aggregate.
       - The SDK has no `…BluetoothHandsFree` transport constant: HFP reports `'blue'`.
    2. **Remember devices where VP failed.** When VP fails, or the silence watchdog fires, the input and output UIDs are recorded in memory for the rest of the app run. They are never retried with AEC, even when they are not Bluetooth.
    3. **Debounce configuration changes.** Notifications are now handled 500 ms after the last one in a burst. A burst is ignored when the engine is still running on the same device UIDs: it is reported as `ignoreSettling` if the first notification came within 1.5 s of the start, and `ignoreUnchanged` otherwise.
       - A genuine change (devices changed, or the engine stopped itself) rebuilds the graph using the policy's **effective** AEC decision, never a blind `aec=true`.
    4. **Restart circuit breaker.** At most 3 restarts in 30 s; after that the breaker **latches** open. A sliding window alone would still allow a 9 s loop to run forever. The mic is then stopped and the caption chip reads "Mic unavailable — audio route unstable — toggle the mic to retry".
       - An explicit user start (session start, or unmuting while audio is down) resets the breaker. Remembered AEC failures persist.
    5. **Off the main thread.** All AVAudioEngine creation, start, stop, teardown, config-change handling and the VP silence watchdog run on the serial `com.opendive.audio.lifecycle` queue. `start(aec:)` and `stop()` are now asynchronous, non-throwing and return immediately; results arrive via `onStatus`.
       - `.running` now carries `aecUnavailableReason`, and `AppModel` flashes the fallback reason once per session.
       - `enqueueTTS` and `stopPlayback` take a lock-guarded snapshot of the player and never wait on the lifecycle queue, so the <25 ms barge-in flush is unaffected.
       - The VP mute flag is applied on the lifecycle queue; the tap gate takes effect immediately.
       - Tap callbacks from a stale graph are dropped by a generation token. This also keeps level and caption updates from a dead graph out of the UI.
  - *Verification:*
    - `AudioLifecyclePolicyTests` cover:
      - The logged AirPods sequence: a +120 ms trailing change while running on the same route → `ignoreSettling`.
      - BT output with a wired input → `skipBluetooth`.
      - A failed UID is never retried, including after an explicit restart.
      - A real route change, and an engine that stopped itself, both → `restart`.
      - A simulated 9 s loop gives `restart` ×3, then `circuitOpen` latched.
    - Live CoreAudio probe on this Mac (a scratch build of `AudioDevices` + policy): the input was the eMeet webcam (`bt: false`) and the output was the Bluetooth Echo Studio (`bt: true`), giving `aec decision: skipBluetooth`. The webcam-mic + BT-speaker case would also have thrashed before.
    - The AirPods were not connected during this pass. To confirm on device, expect `skipping VoiceProcessingIO (skipBluetooth) on ananya airpods 4`, then `audio started aec=false … bluetooth=true`. Any trailing `audio configuration change → ignoreSettling` should appear at most once per start, with no repeating `audio stopped`:
      `log show --info --predicate 'subsystem == "com.opendive.app" AND category == "audio"' --last 10m`

- **Live-test fixes (2026-12-14, after first user run):**
  1. **Pill slid around when clicked/typed in.**
     - *Root cause:* `PillPanel.isMovableByWindowBackground = true`, so any mouse-down on the pill background (or near a control) started a window drag. `windowDidMove` then also re-saved the anchor after our own `setFrame` calls, so accidental moves stuck.
     - *Fix:* `isMovableByWindowBackground = false` and `isMovable = false`. A small 2×3-dot **grip** at the pill's leading edge (`PillGripHandle`) is now the only drag source; it runs `performDrag` and saves the anchor on mouse-up. Double-clicking the grip snaps back to bottom-center.
     - The anchor key was bumped to `pillAnchor.v2` and the old `pillAnchor` key is deleted, so pills that had been dragged by accident return to bottom-center.
  2. **No clear confirmation of what the voice input heard.**
     - *Root cause:* interim STT text only replaced the text-field placeholder (faint and easy to miss). Final text cleared it immediately.
     - *Fix:* a new `VoiceCaptionChip` above the pill, driven by the pure, unit-tested `OpenDiveCore/Audio/VoiceCaptionTracker`. In priority order it shows:
       - **Mic unavailable** when the mic failed or permission is missing.
       - **Mic muted.** A recent *Heard* caption still shows while muted.
       - **Transcribing** followed by the partial text, while non-final `audio.stt_transcript` is arriving.
       - **Listening…** with a live level meter, while speech is detected. Daemon `audio.level.is_speaking` (VAD) is authoritative while fresh (≤1 s); otherwise it falls back to the local level ≥ −39 dBFS, with a 0.6 s hangover.
       - **Transcribing…** after a ≥0.3 s utterance ends, until the final text arrives (6 s timeout).
       - **Heard "<text>"**, held for 4 s or while THINKING/ACTING.
       - **Voice models downloading · N%** or **not installed** (from `models.status`).
       - **No mic signal**, when the input has been all-zero for >3 s.
     - The panel refits only when the chip appears or disappears. The old placeholder hijack was removed.
  3. **AirPods mic verification.** Code inspection found these causes and fixes:
     - **Waveform froze once connected.** `onLocalLevel` was ignored whenever the daemon was connected, so a daemon `audio.level` of 0 (models loading, VAD gated, silent route) flattened the waveform. The pill now shows `max(local meter, daemon rms if <0.5 s old)`.
     - **Level looked like silence on Bluetooth.** The meter was linear `rms×4`, so AirPods HFP speech at about −40 dBFS (rms 0.01) read as 0.04. It now uses a dB meter (`PCMCodec.meterLevel`, −60…−10 dBFS → 0…1), so the same speech reads about 0.4.
     - **Multichannel mic input was refused.** `AVAudioFormat(channels: ≥3)` returns nil without a channel layout, so VP aggregates and USB mic arrays failed. The new `OpenDiveCore/Audio/MicResampler` builds formats with layouts, normalises int16/interleaved input to float, and mixes to mono explicitly (stereo is averaged, ≥3 channels use channel 0). It no longer relies on `AVAudioConverter.downmix`. A stateful SRC (`.noDataNow`) then converts to 16 kHz. Unit-tested at 16 kHz mono, 24 kHz mono, 44.1 kHz mono, 48 kHz stereo, 48 kHz 3-channel and 48 kHz int16 interleaved: output length is within 3% of expected and a 0.5-amplitude sine keeps RMS 0.354 ± 0.02 (not dropped or zeroed). 24 kHz input yields full 512-sample `0x01` chunks.
     - **Race between teardown and the audio thread.** The converter used to be read from a property that teardown nils on main. It is now captured by the tap closure, and a generation token discards callbacks from stale graphs.
     - **VP can start but deliver only zeros on Bluetooth HFP.** A 2.5 s watchdog restarts once on standard I/O if VP produced no non-zero samples (skipped while muted).
     - **Route changes could kill the mic silently.** A route change (A2DP→HFP when the AirPods mic opens) fires `AVAudioEngineConfigurationChange`. The restart used to be `try? start()`, which failed silently if the input briefly reported 0 Hz. It now retries at 0, 0.3 and 1.0 s and keeps the AEC fallback. *(Superseded by the restart-loop fix above: debounced, policy-gated, circuit-broken, and off the main thread.)*
     - **Failures are now visible.** `AudioEngine.onStatus` (`running` / `stopped` / `failed`) feeds the caption chip.
     - **Diagnostics are now persisted.** The chosen device name, tap format, AEC on/off and the first `0x01` chunk are logged at `.notice` level. To inspect them: `log show --info --predicate 'subsystem == "com.opendive.app" AND category == "audio"' --last 1h`.
  - **Not verified on AirPods hardware:** no AirPods were connected during this pass (`system_profiler` showed only the eMeet webcam mic as default input), and the unified log had no prior OpenDive audio entries. The resampler paths covering the AirPods formats are unit-tested. A live AirPods run should confirm that `audio started … device=AirPods… tap=…Hz` and `mic streaming: first 0x01 chunk sent` both appear.
  - Previews: `--render-previews` now also writes `voice-captions.png` with every caption state; it and the pill with its grip were checked visually.

  **IPC integration check:** the real `OpenDive.app` binary was run against a throwaway Python stand-in daemon (in the session scratchpad, not in the repo) that enforces contract §1–§3. Observed:
  - stdin line `{"openrouter_api_key","token"}` with a 64-hex token.
  - An unrelated stdout line is ignored; `OPENDIVE_READY {...}` is parsed.
  - Upgrade sends `Authorization: Bearer <token>` and **no** `Origin` header.
  - Ping every 2 s with an envelope of exactly `{id,payload,ts,type}`; pong is consumed.
  - `models.status_request` is sent on connect.
  - A `0x02` TTS frame and `audio.stop_playback` are accepted.
  - `action.execute` (wait 120 ms) → `action.result {status: ok, completed_count: 1, elapsed_ms: 120, error: null}`.
  - After the app is SIGKILLed/SIGTERMed, the daemon sees stdin EOF and exits.

- **Live runs 18:17 (Calendar popover) and 20:03–20:04 (Calendar + iMessage): viewport thrash, dropped typing, malformed key_press (2026-12-14):**
  - **Viewport ping-pong onto Rex (root cause: popover taken as the "frontmost window").**
    - `frontmostWindow()` returned the first layer-0 window ≥120×80 of the frontmost app. That was Calendar's 323×570 event popover, so the ultrawide viewport re-centred on it, 556 px right, cutting Calendar off and exposing Rex. Clicks then landed on Rex, and the viewport bounced 7 times.
    - *Fix:* `CaptureViewport.anchorWindows` anchors on the **largest** standard window on the frontmost window's display and *attaches* small windows within 240 pt of it (popovers and sheets).
    - `region(display:anchor:attached:previous:)` follows three rules, in order:
      1. Keep `previous` if it already holds the main window plus its attached windows (no pan).
      2. If `previous` overlaps the main window, pan the **minimum** distance needed to include them.
      3. Otherwise centre on them. The main window always wins when a popover does not fit.
    - The `capture region` log now also lists the `attached=` rects.
  - **`type_text` dropped by Calendar and Messages (root cause: chunked unicode with ~0 ms gaps).**
    - `typeUnicode` sent up to 16 UTF-16 units per key event (`virtualKey 0`) with a 1–4 ms gap per chunk. That is why 27 characters took 10 ms and 2 characters took 5 ms. AppKit/Catalyst fields keep only the first character of such an event, or none.
    - *Fix:* `KeyTyping` (Core) sends **one keystroke per character**:
      - US-ANSI key code plus Shift for printable ASCII; unicode-only for other characters (é, emoji).
      - The character is always attached as the unicode string, so the result does not depend on the keyboard layout.
      - Flags are set explicitly on every event (only Shift), so a preceding ⌘ shortcut cannot leak.
    - *Timing:* 10/5 ms key-down hold and 13/7 ms gap (normal/fastest). Return for `submit` comes after a 40 ms pause. `clear_first` waits between ⌘A and Delete. Chords now hold the key down for 8 ms.
    - *Live (in-app NSTextField):* 78 characters, including shifted punctuation, é and 🙂, typed exactly at both speeds and submitted with Return, with ⌘A sent right before. That took 2016 ms at normal speed and 1116 ms at fastest. `clear_first` also passed.
    - Text over 80 characters still uses ⌘V paste. That path was not live-tested because the scratch app has no Edit menu.
  - **`key_press(right+right+right+right+down+down+down)` returned ok.**
    - `KeyMap.chord` silently kept the last key.
    - It now throws `multipleKeys`, and the action result says: `Multiple non-modifier keys in one key_press (…); send one key chord per action or use repeat`.
  - **AX snapshot coverage.**
    - Budget raised from 25 to **45 ms**; this deviates from SPEC §4.3 (proposal 15).
    - Traversal covers the focused window first, then the app's other AX windows (popovers and sheets). Each element gets its own messaging timeout, so one hung element cannot empty the snapshot. Subtrees entirely outside the captured region are skipped.
    - Candidates are ranked: text inputs first, then controls, then text and cells; within each tier, elements inside an AXPopover, AXSheet or dialog come first. Element ids keep traversal order.
    - New roles: AXDateField, AXTimeField, AXIncrementor, AXSwitch, AXToggle. The placeholder is used as a fallback label.
    - When a snapshot comes back empty, the app logs the reason at notice level.
    - *Live survey (read-only):*
      - Calendar: 59 elements in 27 ms, including **"Add Event"** (+) and Search.
      - Messages: 27 elements in 31 ms, including **"To:"**, **"Search"** and **"Message"** text fields plus Add Contact.
      - Not yet seen live with an event popover open.
  - *Tests:* `LiveRoundTwoTests` adds 15 tests: popover anchoring and no-pan, minimal shift, `pixelCrop` plus the CIImage Y-flip on negative-Y displays at scale 1 and 2 with an exact normalized round trip, multi-key rejection, the ASCII key-code/Shift table, and pacing.
  - *Self-test:* `--live-selftest` now also covers `type_text` into OpenDive's own scratch `NSTextField`, the `key_press` rejection, and the Calendar/Messages AX survey. The survey only reports input and button labels, never message text. Result: **all checks passed**.

- **Local flight recorder (2026-12-14, user request: "log everything").**
  - **Recorder.** `OpenDiveCore/Logging/FlightRecorder` writes JSONL lines `{ts, uptime_s, seq, cat, event, data}`.
    - *Location:* `~/.local/share/opendive/logs/app/<YYYYMMDD_HHMMSS>_pid<pid>.jsonl` (`OPENDIVE_LOG_DIR` overrides the root). Directories are 0700, files 0600. The relative symlink `latest-app.jsonl → app/<file>` is updated on each launch.
    - *Pruning:* when a log is opened, only the newest 25 app logs are kept.
    - *Non-blocking:* callers do one lock plus one async hop; redaction, encoding and the write happen on a utility serial queue. Past 20 000 queued events new events are dropped, counted, and reported as `dropped_before` on the next line.
    - *Redaction:* values under `openrouter_api_key`, `token`, `api_key`, `authorization`, `bearer` and `password` are replaced with `<redacted>` at any depth before writing. The IPC token and the stdin handshake line are never passed to the recorder.
  - **Setting.** `SettingsStore.localTextLog` is now stored under `fullLocalLogging.v1`, default **true** (existing installs turn on). It drives `FlightRecorder.app.isEnabled` and is still sent as `local_text_log` in `session.config_update`.
    - Settings → Privacy: the toggle is now "Full local debug logging (actions, frames, audio, LLM)". New **Open Logs Folder** and **Clear Logs** buttons (with confirmation); the folder size refreshes every 5 s.
    - *Clear Logs* deletes everything under the logs root, including the daemon's files. A file the daemon still has open keeps receiving writes on its unlinked inode until the daemon reopens it.
  - **What is recorded (`cat/event`):**
    - *Lifecycle:* `app/launch|quit`, `permissions/snapshot` (on change), `daemon/spawned|ready|phase|exited|restart.*|stderr|stdout|failed`.
    - *IPC:* `ipc/ws.*` and every envelope `ipc/send|recv`, except ping, pong and `audio.level`. 0x01/0x02 chunks are logged as milestones (the first, then every 250th); every 0x03 frame is logged.
    - *Display and capture:* `display/catalog|select|follow` (follow records every decision with its inputs); `capture/viewport` for every request (front app, main window, attached popovers/sheets, previous and chosen region); `capture/frame.sent|frame.dropped` (frame_id, trigger, bytes, pixel_crop, capture/compose ms, redaction rects).
    - *AX:* `ax/snapshot` with timing, visited/queued counts, budget exhausted, role counts and the element list (id, role, label, bounds).
    - *Actions:* `action/batch.execute` (full payload, so the full `type_text` text), `start`, `pointer` (norm or element frame → region → global point, plus the window under it), `ok|failed|aborted`, `focus_app.*`, `batch.result`.
    - *Takeover tap:* `tap/physical_click` (own-UI decision), `decision`, `reenabled`, `ptt`. Which key the user pressed is never recorded.
    - *Audio:* `audio/started` (device names, UIDs, transport, rates, AEC decision), `route.change`, `echo_gate.closed|released` (held_s), `mic.first_chunk`, `tts.flushed`, `mic.muted`.
    - *UI, state, overlay, settings:* `state/transition`, `ui/caption`, `overlay/command|reset_all`, `settings/changed`.
  - **Not covered:** LLM requests and responses are the daemon's flight recorder (`daemon.jsonl`); on the app side they appear as `ipc/recv` envelopes (transcripts, telemetry).
  - **Privacy:** these logs hold full typed text and AX labels (e.g. visible Messages text). Everything stays local and 0600; the toggle turns recording off.
  - *Tests:* `FlightRecorderTests`: 8 tests covering JSONL lines, the symlink and permissions; redaction; prune to 25; disabled means no writes; full action payload; clear; the non-blocking burst.
  - *Live:* `open -n -W --env OPENDIVE_LOG_DIR=<tmp> build/OpenDive.app --args --live-selftest <report>` passes the new flight-recorder check (77 lines with batch, pointer, focus_app and AX events; secret probe redacted; typed text present; symlink and permissions correct).

- **Contract Proposals / Blockers for Orchestrator:** no blockers. These are clarifications where the contract is ambiguous; the app's current behavior is stated so `daemon/` can match or the contract can be tightened:
  1. **`0x03` vs `perception.frame_meta` ordering.** The app sends the binary frame first, then the JSON `frame_meta` immediately after on the same socket. *Proposal:* the contract states "binary first, then meta" explicitly, or the daemon pairs by `frame_id` in either order.
  2. **`action.result` granularity.** The app sends **one result per `action.execute` batch**:
     - `action_id` is the last attempted action (the failing/aborted one, or the final one on success).
     - `completed_count` is the number of actions finished.
     - When `stop_on_ui_change` halts a batch early, `status: "ok"` is sent with `error: "stopped_on_ui_change"` and `completed_count < actions.length`.
     - *Proposal:* add a `stopped_on_ui_change` status or a `stop_reason` field.
  3. **`scroll` units.** Undefined in the contract. The app treats `|dx|,|dy| ≤ 25` as **lines** and larger values as **pixels**; positive `dy` scrolls content down. *Proposal:* add `unit: "line" | "pixel"`.
  4. **Guide lock scope.** Per SPEC §5.2A ("Desktop Action Tools — Blocked in Guide Mode"), the app refuses **every** `action.execute` tool in Guide mode, including `wait` and `focus_app`, with `status: "blocked_guide_mode"`. The mode is read on the Swift side when the message arrives. Switching to Guide aborts any in-flight batch immediately.
  5. **Takeover / stop messaging.** (Mouse takeover is now armed only in ACTING, and is ignored over OpenDive's own windows.)
     - Physical move/click → `user.override {mouse_move|mouse_click, aborted_batch_id?, last_completed_index?}`, then a local `PAUSED_USER_TAKEOVER`. The app does **not** also send `session.pause`.
     - Esc+Esc → `user.override {esc_esc}` followed by `session.stop {reason:"esc_esc"}`.
     - Stop button → `user.override {stop_button}` (only when a batch was in flight), then `session.stop`.
     - Pill pause → `session.pause`; Resume → `session.resume`.
     - `last_completed_index` is zero-based and omitted when nothing completed.
  6. **Telemetry semantics.** `transcript.*.telemetry` token counts are displayed as **running session totals**, and partial objects are merged field by field. If the daemon sends per-turn counts, please switch to cumulative values or add a flag.
  7. **Transcript.** `transcript.delta` appends `text` to the existing `entry_id`; `transcript.append` creates the entry, or replaces its text if the id exists. Non-final `audio.stt_transcript` text is shown only in the voice caption chip above the pill, and is not added to the drawer, so the daemon should emit a `transcript.append {role:"user"}` for the final utterance.
  8. **Unsolicited `diff` frames.** In `LISTENING`/`GUIDING`, the app sends `trigger: "diff"` frames once the screen settles after a perceptual change. Settle time is 150 ms in Normal and 50 ms in Fastest, with at most one frame per second. The daemon may drop them.
  9. **PTT.** Hold **Fn**. On press/release the app sends `session.config_update {ptt_active: true|false}`; on release it flushes the remaining mic samples (zero-padded to 512) with flag `0x01`. Mic chunks are not sent while PTT is enabled and not held.
  10. **Safety HUD.** *(Removed 2026-12-14: the app now auto-answers any `safety.prompt` with approve/execute_now and shows no HUD. Historical note follows.)* The countdown is display-only; the daemon owns execution timing. The app sends `cancel_countdown` / `execute_now` / `approve` / `deny`, and draws its own `safety-<request_id>` highlight around `anchor_bounds`. Esc on the focused high-risk HUD sends `deny`.
  11. **Overlay ops.** `op: "update"` is accepted as an alias of `"add"` (upsert by id). `ttl_ms` of 0 or null means persistent until `clear`.
  12. **Image format.** ImageIO on this macOS **cannot encode WebP** (`CGImageDestinationCopyTypeIdentifiers` has no `org.webmproject.webp`). Frames therefore go out as **JPEG** with `mime_type: "image/jpeg"`, at the same quality/max-edge (Normal 1440/q80, Fastest 1024/q70, or `perception.request_frame` overrides). WebP is used automatically if the OS ever supports encoding it. The contract already allows JPEG; SPEC §3.2's "WebP" is aspirational here.
  13. **[App side done 2026-12-14]** Unless the user pinned a display, capture now follows the frontmost window mid-turn, at two points. First, right after a successful `focus_app` batch: before sending `action.result`, the app sends the display-only `session.config_update`. Second, before any `post_action` frame. In both cases it restarts capture and the overlay, waits for the restart, then takes a frame newer than the restart (`DisplayFollowPolicy`, 3 new tests, 138/138).
      This relies on Codex's `state.py` change so that a display-only update does not interrupt. Without it, the daemon would still interrupt with `configuration_changed`. Original proposal:
      **Mid-turn display switch (for `daemon/`).** `state.py` `session.config_update` interrupts the turn (`configuration_changed`) whenever `display` changes, and `pair()` drops frames whose `display_id` ≠ `cfg.display.id`. So the app can only move capture to another monitor between turns. When `focus_app` brings up an app on another display mid-turn, the rest of that turn still sees the old display.
      - *Proposal:* a display-only `config_update` during THINKING/ACTING should **not** interrupt. Update `cfg.display`, drop the stale frame, and request a fresh one. The app would then follow right after `focus_app`, and it already logs when it defers.
      - Related: the app now sends a **16:9 viewport** of ultrawide displays. `0..1000` is relative to the region in the frame sent, which equals the display for normal monitors. The wire format is unchanged and the daemon only uses `display_id`. *Proposal:* contract §5 should say "relative to the captured frame's region of the active display".
  14. **Echo / barge-in without AEC.** The app now zeroes mic PCM while its TTS is audible and AEC is off (Bluetooth). Daemon-side hardening would still help, as defence in depth against residual echo:
      - ignore VAD triggers whose transcript closely matches recent `speech.public` text;
      - require a longer trigger (e.g. ≥400 ms) for barge-in during ACTING.
  15. **SPEC §4.3 AX budget.** The app now uses 45 ms (was 25 ms), ranks inputs first, and includes popover and sheet windows. Without this, Calendar popover fields and Messages' compose field were cut off. *Proposal:* update SPEC §4.3 to "≤50 ms" (the cap stays at 120 elements). `daemon/` and the wire format are unaffected.
  16. **Performance hill-climb proposals P-A…P-E** (post-action frame piggyback, `include_ax`/ROI zoom, reactive reflex engine messages, settle de-duplication): see `## Performance Hill-Climb Baseline & Plan` → "IPC contract proposals" at the end of this file.
  17. **IPC v1.1 app-side interpretations (Phase 2, implemented):** see `## Phase 2 Hill-Climb (IPC v1.1) — Before/After` → "Contract notes" at the end of this file (displayTime semantics, quiet-window definition, ROI AX bounds, `include_ax:false` masking, reactive reason mapping, SPEC §5 pacing change).
  18. **[Phase 4] `reactive.ended` reason on session stop.** The contract's JSON enum for `reactive.ended.reason` does **not** list `session_stop`. However, its prose ("unless `reason` is `session_stop` …"), `daemon/` (`ReactiveEnded.reason` accepts it) and the daemon's `reactive.cancel` reasons all do. The app follows the JSON enum byte-for-byte: on session stop it sends `reason: "cancelled", error: "session_stop"` and no verification frame. The daemon handles `session.stop` separately, so nothing breaks. *Proposal:* add `session_stop` to the `reactive.ended` enum in `docs/IPC_CONTRACT.md`; the app would then send it (one-line change in `AppModel.stopSession`). **RESOLVED (2026-12-15):** the Orchestrator added it to the contract; the app now has `ReactiveEndReason.sessionStop` and `stopSession` sends `reason: "session_stop"` (no `error`, no verification frame). `ReactiveWireDaemonTests` round-trip it through the daemon's strict `protocol.parse`.

- **Notes for Next Session / Integrator:**
  - **Layout.**
    - `app/Sources/OpenDiveCore` holds pure logic with no AppKit: codec, envelope, messages, handshake, coordinate mapper, redaction planner, takeover/double-Esc detector, perceptual diff, PCM, annotations + Catmull-Rom, key map, input policy, hotkey spec, telemetry.
    - `app/Sources/OpenDiveApp/{App,IPC,Permissions,Capture,Input,Audio,Overlay,UI}` matches SPEC §11.1.
    - `AppModel` is the single coordinator.
  - **Run.**
    - `cd app && ./scripts/bundle.sh release && open build/OpenDive.app`.
    - The daemon dir is auto-discovered by walking up from the bundle to `<repo>/daemon/pyproject.toml`. Override with `OPENDIVE_DAEMON_DIR=…`, or Settings → Shortcuts & display → Daemon project folder.
    - `uv` is looked up via `OPENDIVE_UV`, then `~/.local/bin`, `~/.cargo/bin`, Homebrew, and PATH.
    - The daemon gets up to 240 s to print READY on first launch, to allow for `uv sync`. Crashes are restarted with exponential backoff (max 5 attempts). Quit closes stdin, then SIGTERM after 2.5 s, then SIGKILL.
    - `OPENROUTER_API_KEY` is stripped from the child's environment; the key travels only on the stdin line and in `session.config_update`.
  - **Visual check without permissions.** Debug builds support `./.build/debug/OpenDive --render-previews <dir>`, which writes PNGs of the pill+drawer, voice captions, onboarding, settings, menu popover, the takeover chip, and an overlay with every annotation kind. These were checked against `mockups/index.html`.
  - **Not yet verified on-device** (each needs TCC grants on the signed bundle and a human at the keyboard):
    - Real ScreenCaptureKit frames and own-window exclusion.
    - AX extraction timing on heavy apps.
    - Physical takeover latency (<5 ms target). The abort flag is set synchronously on the tap thread, but this hasn't been measured.
    - Esc+Esc against real input.
    - VoiceProcessingIO echo cancellation quality and the <25 ms flush.
    - Clipboard-paste restore for `type_text` over 80 characters.
    - `focus_app` launch-by-name.
  - **TCC caveat.** `bundle.sh` now automatically uses the first valid local code-signing identity ("Terminal Local Signing" on this machine), so grants survive rebuilds. It falls back to ad-hoc `-` only when no identity exists, in which case macOS re-asks after every build. `CODESIGN_IDENTITY` still overrides this. Hardened runtime is enabled only for Developer ID / Apple Development identities. A mic that TCC has silently denied delivers all-zero buffers; the caption chip now reports this as "No mic signal".
  - **Known limitations.**
    - AX snapshot and secure-field masking cover the **frontmost** app only. Blocklisted apps are blacked out on any visible window regardless of z-order, including when partly occluded, which over-masks on purpose.
    - The Dock/Finder icon before launch is the generic one; the runtime icon is drawn in code. An `.icns` can be added to `bundle.sh` later.
    - The capture stream runs at logical resolution (not Retina pixels), since every frame is downscaled to ≤1440 px anyway.


## Performance Hill-Climb Baseline & Plan

*Phase 1, 2026-12-14. Baseline only: no production behaviour changed except two opt-in parameters (`ScreenCaptureEngine.start(fps:includeOwnWindows:)`, `FrameComposer.compose(codec:)`), both defaulting to the shipped values.*

### How to reproduce
- `cd app && ./scripts/bundle.sh release && open -n -W --env OPENDIVE_LOG_DIR=<tmp> build/OpenDive.app --args --perf-bench <out>.json [--perf-only capture,encode,ax,pipeline,actions,detect,ipc,recorder,audio,arena] [--perf-iterations 100]`
- Writes `<out>.json` (machine-readable: env, every row with n/mean/p50/p95/min/max, the encode matrix, arena results) and `<out>.txt` (scoreboard table). About 130 s for everything.
- The signed app is required (AX + Screen Recording TCC). The bench clicks and types **only into its own window** (1100×700 on the primary display, floating). It aborts on Esc or if the physical mouse moves. AX timings activate Calendar/Finder/Messages read-only, then restore the previous app and cursor.
- Code: `OpenDiveApp/App/PerfBench.swift` (runner, bench window, direct clicker, loopback WebSocket); `OpenDiveCore/Perf/{PerfStats,ColorBlobFinder}.swift` (unit-tested in `PerfBenchTests`, 5 tests → **165/165**).
- Machine: M4 Max (14 cores), 36 GB, macOS 27.2. Four displays, **all scale 1** (no Retina). Work display = ultrawide id 5 (5120×1440); frontmost Rex window → anchored viewport 2589×1440. Timing uses `DispatchTime.uptimeNanoseconds` (mach_absolute_time).

### Baseline (p50 / p95, ms unless noted)

**Capture (production stream: SCStream, 30 fps cap, BGRA, logical resolution)**

| metric | p50 | p95 | note |
|---|---|---|---|
| hot ring grab `latestFrame` | <0.001 | <0.001 | already a hot SCStream ring (2 frames), no per-request spin-up |
| stream start → first frame | 70.7 | 121 | only on display switch |
| diff thumbnail 64×36 per stream frame | 0.04 | 0.06 | negligible |
| one-shot `SCScreenshotManager` (not used) | 26.6 | 35.0 | why the hot stream matters |
| bytes per stream frame | — | — | **29.5 MB** (5120×1440 BGRA) although only 2589×1440 is ever used |

**Resize + encode (real ultrawide frame, 2589×1440 viewport of a text-dense terminal; ImageIO has no WebP encoder here, so production is JPEG)**

| current path (CI crop → CGImage → CGContext .high draw → ImageIO JPEG) | q80 | q65 | q55 |
|---|---|---|---|
| 1440×801 | 13.8 ms / 346 KB | 13.3 / 276 KB | 13.0 / 226 KB |
| 1024×570 | 11.0 / 188 KB | 11.0 / 149 KB | 10.6 / 121 KB |
| 896×498 | 9.4 / 149 KB | 9.1 / 117 KB | 8.7 / 94 KB |
| 768×427 | 8.4 / 107 KB | 8.3 / 84 KB | 8.2 / 67 KB |

- Stage split at 1024/q65: CI crop→CGImage **2.2**, CGContext high-quality resize **5.6**, JPEG encode **2.2**. The resize is half the cost.
- Candidates at q65 (p50):

  | edge | CI GPU (Lanczos + `jpegRepresentation`) | vImage scale + ImageIO JPEG |
  |---|---|---|
  | 1440 | 2.9 ms / 313 KB | 5.7 ms / 272 KB |
  | 1024 | 2.8 / 175 KB | **3.5 / 145 KB** (scale 1.5) |
  | 896 | 2.7 / 140 KB | 3.1 / 114 KB |
  | 768 | 2.5 / 104 KB | 2.4 / 81 KB |

  CI GPU is fastest but its bytes are 18–20 % larger at the same quality setting; vImage gives the smallest files.
- Daemon profiles today: normal 1280/q75 → **265 KB**, fastest 1024/q70 → **165 KB** per frame (before base64 to OpenRouter, +33 %).

**AX snapshot (`AXSnapshotter`, already batched with `AXUIElementCopyMultipleAttributeValues`, 9 attributes per node, 45 ms budget)**

| app (state at bench time) | p50 | p95 | elements |
|---|---|---|---|
| Rex (frontmost terminal) | 9.6 | 14.6 | 39 |
| ChatGPT (Electron) | 1.1 | 8.0 | **3** (Chromium tree not enabled) |
| Calendar / Messages with **no open window** | 14.4 / 16.3 | 17.9 / 19.6 | 0 after walking 244/269 menu-bar nodes (36–41 ms in the logged runs) |
| earlier self-test with windows: Calendar / Messages | 27 / 31 (single) | — | 59 / 27 |

- `frame_meta` JSON: 5.2 KB for 39 elements, 0.10 ms to encode.
- Other per-frame / per-action costs: `WindowInventory.onScreenWindows` 0.6–0.7 (max 4.7); `DisplayCatalog.frontmostWindow` 0.23–0.30 (p95 up to 2.2); `ActionExecutor.windowOwner` (logged on every pointer action) 0.23–0.30 (max 3.1).

**Frame pipeline (capture already in RAM)**

| | normal 1280/q75 | fastest 1024/q70 |
|---|---|---|
| sequential as shipped (frontmostWindow + AX + windows + compose + meta) | 16.5 / 19.5 | 16.5 / 18.5 |
| AX ∥ windows ∥ compose | 12.4 / 14.1 | 10.5 / 10.9 |

**Post-action change detection**

| metric | 30 fps (shipped) | 60 fps | 120 fps |
|---|---|---|---|
| UI commit → stream frame containing the change | 37.7 / 39.9 | **4.6 / 21.1** | 17.5 / 22.7 |
| synthetic click post → frame with change | 37.1 / 40.4 | 21.4 / 38.1 | 20.2 / 27.1 |

The primary panel is 60 Hz, so the 120 cap buys nothing.

- **Shipped post-action path** (daemon `asyncio.sleep(settle)` → `request_frame` → app waits for a frame captured after request − 50 ms, timeout settle + 250 ms):
  - **normal:** UI change → frame picked **160 p50 / 579 p95**. 2/10 waits hit the full **425 ms** timeout: the change frame arrived about 37 ms after the action, the daemon slept 150 ms, so the 50 ms look-back excluded it and a static screen never produced another frame.
  - **fastest:** 52 / 53 ms. Its 50 ms settle happens to equal the look-back.

**Actions (`ActionExecutor` → bench window)**

| metric | normal | fastest |
|---|---|---|
| mouse_move execute | 208 / 218 | 53 / 58 |
| mouse_click execute | 269 / 277 | 115 / 121 |
| mouse_click start → mouseDown in app | 241 / 248 | **87 / 92** |
| key_press execute | 29.6 / 30.4 | 29.7 / 30.2 |
| key_press start → keyDown | 4.7 / 12.6 | 5.4 / 13.3 |
| type_text 25 chars | 597 ms (23.9 ms/char) | 319 ms (12.8 ms/char), 25/25 delivered |
| raw CGEvent click post → mouseDown | 16.3 / 16.6 | (OS floor in that context) |

- Fixed sleeps account for most of this. Fastest click: glide 45 + pre-click hover 30 + hold 25 (plus up). key_press: hold 8 + a trailing **20 ms** that also runs after a single press.
- *Something strange is afoot:* a raw click is 16.3 ms to mouseDown in the actions section but **1.0 ms** in the arena with the same code. That looks like a one-vsync event coalescing/delivery effect depending on run-loop state. To investigate in Phase 2.

**IPC / overhead**
- Loopback WebSocket (URLSessionWebSocketTask ↔ NWListener) RTT: tiny 0.10, 45 KB 0.17, 120 KB 0.22, 300 KB 0.42 ms. The socket is not a bottleneck; bytes matter for the OpenRouter upload, not for local IPC.
- FlightRecorder: 22.8 µs p50 per `record` call when enabled (5000 lines drain in 0.3 ms), 0.12 µs when disabled. About 15 events per action ⇒ ≤0.4 ms per action.
- Audio static device latency: input 13.8 ms, output 12.9 ms (48 kHz, 512-frame buffers). Mic tap 32 ms, mic chunk 32 ms.

**Reaction arena (own window, 60 Hz primary display, stream at 120 fps cap incl. own windows; reaction = CA commit of target → mouseDown received)**

| driver / mode | reaction p50 / p95 | detect (shown→frame) | act (frame→mouseDown) | hit % | clicks/min |
|---|---|---|---|---|---|
| executor_fastest / single 60 px | 102 / 108 | 15.8 | 84.6 | 100 | 585 bound |
| executor_fastest / rapid sequential | 94.5 / 106 | 7.3 | 85.6 | 100 | **489 observed** |
| executor_fastest / color-cued (4 distractors) | 106 / 116 | 19.7 | 87.6 | 100 | 558 bound |
| executor_fastest / small 16 px | 103 / 111 | 18.2 | 86.8 | 100 | 577 bound |
| reflex_direct / single | 21.9 / 27.3 | 20.0 | 1.0 | 100 | 2840 bound |
| reflex_direct / rapid sequential | 22.9 / 29.3 | 16.6 | 5.1 | 98 | **2433 observed** |
| reflex_direct / color-cued | 20.3 / 27.3 | 19.3 | 1.0 | 100 | 2879 bound |
| reflex_direct / small 16 px | 15.3 / 26.9 | 14.3 | 1.0 | 100 | 3236 bound |

- `reflex_direct` is a prototype of the native reflex path: colour-blob detection on the hot stream, then one immediate mouseMoved/down/up with no glide or holds.
- The first arena run found **stale frames**: a frame captured just after a commit can still show the *previous* target (compositor lag). Reflex rapid-mode accuracy was 20 % until stale signatures were rejected; 17 stale frames were rejected in 40 trials. The reactive engine must check freshness, using `SCStreamFrameInfo.displayTime` and/or signature change.
- *Comparison caveat:* these arena numbers are **local only (no LLM)**. Skydive's 276/178 ms include their model loop.
  - Today, with the LLM in the loop, each model-driven click costs at least: post-action frame (fastest ≈ 52 + 16.5 pipeline; normal 160–579) + LLM latency (unmeasured here; daemon side) + execute (87 to mouseDown in fastest).
  - **≤150 ms average / 350+ clicks/min is not reachable with one LLM call per click.** It is reachable, measured, with a native reflex engine that the LLM configures once: 15–23 ms p50, 98–100 % hits, 2400–3200 clicks/min.

### Redesign plan (Phase 2, ordered by measured gain ÷ risk; re-run `--perf-bench` after each)

1. **Change-triggered post-action frame (app only).**
   - Replace "frame captured after request − 50 ms, else timeout" with "first frame after the batch's last event, or immediately if the screen has been quiet for one frame interval since then". Stamp `actionCompletedAt` in the executor.
   - Expected: normal p95 **579 → ≤60 ms**, and no 425 ms timeouts.
2. **One-pass encoder.**
   - vImage scale straight from the locked `CVPixelBuffer` crop, then ImageIO JPEG: 1024 at **11.0 → 3.5 ms**, and the smallest bytes.
   - Redaction is painted into the vImage buffer: solid fills, plus labels from a cached CGImage.
   - Keep the CI GPU path as an option for 1440. Consider VideoToolbox hardware JPEG (`kCMVideoCodecType_JPEG`) for a further encode drop.
3. **Parallel AX ∥ compose ∥ window inventory** in `dispatchFrame`: **16.5 → ~10.5 ms** now, ≈ AX-bound (~4–10 ms) after step 2.
   - Redaction needs the AX secure rects. Encode first, then re-encode only when a secure field or blocklisted window intersects (rare).
4. **Stream:**
   - `minimumFrameInterval` 1/60: change visible in 4.6 p50 / 21 p95 ms instead of 37.7 / 39.9.
   - `sourceRect` = viewport via `updateConfiguration`: 29.5 → 14.9 MB per frame, half the memory bandwidth and diff cost.
   - Carry `SCStreamFrameInfo.displayTime` on `CapturedFrame` for freshness checks.
5. **Executor Fastest:**
   - Warp plus one mouseMoved instead of a 45 ms glide; hover 30 → 0–5 ms; hold 25 → 5–8 ms; no trailing 20 ms after a single key_press.
   - Expected click → mouseDown **87 → ~8–12 ms**, key_press 30 → 9 ms.
   - Normal keeps human-like timing. Must be re-verified live on Calendar/Catalyst, where zero-gap down/up was dropped before.
   - Move `windowOwner` diagnostics off the hot path (after the click, async).
   - Run the executor on a dedicated `.userInteractive` thread. It is already off the MainActor; no MainActor hops in the click path.
6. **AX:**
   - Don't walk the menu bar when an app has 0 windows: 36–41 ms → ~1 ms.
   - Set `AXManualAccessibility` / `AXEnhancedUserInterface` on Electron/Chromium apps. ChatGPT exposed 3 elements; this is the biggest *intelligence* gap for browsers and Electron.
   - Live element-ID re-resolution at click time already exists (`liveFrame`); add a cheap position re-read for moved elements.
7. **Frame bytes:** recommend daemon profiles fastest **896/q60 (~105 KB)** and normal **1024/q65 (~149 KB)** instead of 1024/q70 (165 KB) and 1280/q75 (265 KB). Add ROI zoom (P-B) for dense UIs.
8. **`ReactiveTargetEngine` (native reflex):**
   - Hot 60 fps stream, ROI-restricted detectors: `diff_centroid`, `color_blob` (done: `ColorBlobFinder`), `template_match` (vImage/Metal), `text_match` (Vision, async), `ax_appear`.
   - Stale-frame rejection; direct click path; rate/total caps.
   - `HumanOverrideTap` stays armed: physical mouse or Esc×2 aborts within one event.
   - Needs P-C.

### IPC contract proposals (for Orchestrator → `docs/IPC_CONTRACT.md`, Codex → `daemon/`)

- **P-A Post-action frame piggyback.**
  - `action.execute` gains optional `capture_after: {max_edge, quality, include_ax, settle_ms_max}`.
  - The app pushes `0x03` + `perception.frame_meta {trigger:"post_action", batch_id, settle_ms, settled}` as soon as the UI settles after the batch (change-triggered, capped at `settle_ms_max`), immediately **before** `action.result`.
  - The daemon then skips its `asyncio.sleep(settle)` and the `request_frame` round trip.
  - Saves 50–150 ms of daemon settle, the 425 ms timeout tail, and one RTT per step. Back-compatible: without `capture_after`, today's flow is unchanged.
- **P-B `include_ax` and ROI zoom on `perception.request_frame`** (and on P-A's `capture_after`).
  - `include_ax: false` skips the AX walk and sends `ax_elements: []` (pure visual/reactive steps).
  - `roi: [x1,y1,x2,y2]` in 0..1000 of the current viewport returns a high-res crop at `max_edge`. `frame_meta.roi` echoes it, so the daemon maps 0..1000 inside the crop back to the viewport: `x = roi.x1 + nx·(roi.x2−roi.x1)/1000`.
  - Lets default frames shrink to ~70–105 KB without losing dense-UI legibility.
- **P-C Reactive engine messages.**
  - `reactive.start {reactive_id, roi, mode: diff_centroid|color_blob|template_match|text_match|ax_appear, signature{…}, action{tool: mouse_click|key_press, button?, keys?, offset?}, max_actions, max_cpm, timeout_ms, stop_on{signature_absent_ms?, ax_appear?, count?}}`.
  - App → `reactive.event {reactive_id, actions, last_reaction_ms}` at ≤4 Hz, and `reactive.ended {reactive_id, reason: done|timeout|user_override|esc_esc|cancelled|error, actions, reaction_p50_ms, reaction_p95_ms}`.
  - `reactive.cancel {reactive_id}`.
  - **ACT mode only** (refused in Guide like any input). The takeover tap stays armed. Hard caps on the app side: ≤60 s per run, configurable clicks/min.
- **P-D Settle de-duplication.** Settle exists twice today: daemon `PROFILES.settle` 0.15/0.05 plus the app-side wait. Once P-A lands, daemon settle → 0.
- **P-E `frame_meta` timing fields** (observability, optional):
  - `captured_at_ms` (display time), `compose_ms`, `ax_ms`, `bytes`.
  - Lets `daemon.jsonl` attribute every step's latency end to end (frame age when the LLM saw it, LLM TTFT, execution).

### Metrics to track every iteration
- Post-action frame-ready p50/p95 (normal, fastest).
- Pipeline ms (sequential and parallel) and bytes at each profile.
- Encode ms/bytes for 1024/q65 and 896/q60.
- AX ms and element counts (Rex, Calendar with window, Messages with window, ChatGPT/Chrome).
- click/key/type execute and → event-received.
- Arena reaction p50/p95, hit %, clicks/min for both drivers.
- Stale-frame count.


## Phase 2 Hill-Climb (IPC v1.1) — Before/After

*2026-12-14. All 8 improvements are implemented in `app/**` against `docs/IPC_CONTRACT.md` v1.1 (§1, §6.1–6.3), and the app stays fully v1-compatible (the daemon had no v1.1 code yet when this was written).*

- `swift build`: 0 warnings. `swift test`: **197/197** (+32 new in `PhaseTwoTests`).
- `./scripts/bundle.sh release`: signed with *Terminal Local Signing*.
- `--live-selftest`: **all checks passed**, including new NSButton / double-click / key_press-repeat checks at both speeds.
- `--perf-bench`: run in full; actions/detect/arena were re-run after a human-input interruption and after the `displayTime` fix below.
- Not live-verified: anything that needs the real v1.1 daemon (wire round trips are unit-tested only).

### Scoreboard: Phase 1 baseline → Phase 2 (p50 / p95, same machine, ultrawide viewport 2560–2589×1440)

| Metric | Phase 1 | Phase 2 | Change |
|---|---|---|---|
| Resize + JPEG 1024 q65 (encoder alone) | 11.0 / 12.2 ms | **2.83 / 3.10 ms** | −74 % |
| Resize + JPEG 1440 q80 | 13.8 / 14.9 ms | **4.58 / 5.02 ms** | −67 % |
| Resize + JPEG 768 q55 | 8.2 / 8.5 ms | **2.21 / 2.43 ms** | −73 % |
| Encode with 2 redaction blocks + labels (1024 q65) | n/a | 2.77 / 3.06 ms | painted before encode, no re-encode |
| ROI crop: centre half → 1024 q65 | n/a | 1.45 ms / 65.9 KB | |
| ROI crop: small button | n/a | 0.08 ms / 2.9 KB (native res) | |
| Full frame pipeline, normal 1280/q75 | 16.5 / 19.5 ms | **4.78 / 9.12 ms** | −71 % |
| Full frame pipeline, fastest 1024/q70 | 16.5 / 18.5 ms | **3.82 / 9.63 ms** | −77 % |
| Full frame pipeline, proposed 896/q60 | n/a | 3.37 / 7.02 ms, 67.7 KB | |
| Stream buffer per frame (ultrawide) | 29.5 MB (5120×1440) | **14.2 MB** (2589×1440 `sourceRect`) | −49 % |
| `sourceRect` update → frame of the new geometry | n/a | 19.1 / 31.9 ms (works on a static screen) | |
| Stream cap | 30 fps | 60 fps | |
| UI commit → stream frame containing it | 37.7 / 39.9 ms | 6.3–17.8 / 32 ms (noisy) | ≈ −1 frame |
| Post-action frame, normal (UI reacts) | 160 / **579 ms** (daemon 150 ms sleep + 425 ms timeouts) | **46–51 / 120 ms** (`post_action_push`; p95 = `settle_ms_max` cap while the screen still animates) | p95 −79 % |
| Post-action frame, screen does not react | ≤579 ms | **35.0 / 35.6–77 ms** (quiet window) | |
| Post-action frame, fastest (UI reacts) | 52 / 53 ms (incl. 50 ms blind sleep) | 57 / 70–105 ms (no blind sleep, no `request_frame` RTT; settles on evidence) | |
| v1 daemon fallback: app wait after the daemon's sleep | up to 425 ms | normal 0.05 / 36 ms, fastest 19.6 / 56.7 ms; 0/10 unsettled | no blind timeout |
| `mouse_click` Fastest execute | 115 / 121 ms | **9.8 / 10.4 ms** | −91 % |
| `mouse_click` Fastest, frame → mouseDown (arena) | 86–89 ms | **7.4–11.6 ms** | target ≤12 ✓ |
| `mouse_click` Normal execute | 269 / 277 ms | 173 / 181 ms | −36 % |
| `key_press` execute (fastest / normal) | 29.7 / 29.6 ms | **6.6 / 8.8 ms** | target ≤10 ✓ |
| `mouse_move` Fastest | 53 ms | 0.83 ms (warp, waits for arrival) | |
| `type_text` 25 chars (normal / fastest) | 597 / 319 ms | 599 / 325 ms, 25/25 delivered | unchanged by design |
| AX, app with **no windows** (Calendar/Messages/Safari windowless) | 36–41 ms walk for 0 elements | **0.2–1.4 ms** fast path | −97 % |
| AX Spotify (CEF) | 3 elements | **120 elements** (`AXManualAccessibility`) | intelligence ↑ |
| AX Chrome | 69 | 69 (Chrome already exposed its tree) | |
| AX ChatGPT (`com.openai.chat`) | 3 | 3: native app, not Chromium (only Sparkle + "Codex Framework"); the attribute can't help | open gap |
| AX Calendar (with window) | 27 ms / 59 elements | 24 / 31 ms, 59 elements; self-test round trip 59/59, 0 misses | |
| Raw CGEvent → app mouseDown | 16.3 ms vs 1.0 ms (mystery) | **solved:** 16.2 ms with no capture stream; 0.88 / 2.4 ms with the 60/120 fps stream running | |
| Reactive arena: production `ReactiveTargetEngine`, single / colour-cued / 16 px | n/a (prototype 15–23 ms) | **18.9–19.5 / 27–28 ms**, 100 % hits, 3030–3163 clicks/min bound | |
| Reactive arena: production engine, rapid sequential (40 targets) | n/a | **20.2 / 29.6 ms**, 100 % (40/40), **2405 clicks/min observed**; 20 stale frames rejected | goal ≤150 ms / 350+ cpm ✓✓ |
| Reactive engine internal: frame content → input posted | n/a | 1.2–1.5 ms p50 | |
| `executor_fastest` arena reaction (detect on stream + executor click) | 102 / 108 ms, 489 cpm | **28 / 34 ms**, 2125 cpm | −73 % |

Notes on the table:
- *Encode bytes:* vImage output equals the legacy path's at the same quality (±1 %); CI-GPU was 11 % larger. Phase 1 bytes (149 KB at 1024 q65) came from a denser Rex terminal frame; this run's content was Messages (95 KB). Compare bytes within one run only.
- *Audio:* the static device latency changed between runs (24 kHz input / 171 ms output: Bluetooth headset connected). That's environment, not code.

### What changed (by improvement)

1. **Stream.**
   - `ScreenCaptureEngine` runs at 60 fps (queueDepth 5).
   - `setCoverage(_:)` applies the viewport as `sourceRect` via `updateConfiguration` on ultrawide displays, and the whole display elsewhere.
   - `CapturedFrame` carries `displayNs` (`SCStreamFrameInfo.displayTime`), `receivedNs`, `coveredRect` and `seq`. Coverage tagging uses display time plus an exact buffer-size check; buffers of unknown geometry are dropped and logged (`capture/buffer.unknown_geometry`; none seen live).
   - Frame listeners feed the reactive engine.
   - *Live finding:* `displayTime` is the **scheduled presentation vsync**, not the composition time. It lands 6–15 ms *after* delivery at 60/120 fps. Freshness therefore uses `contentNs = min(displayTime, receive time)`. Without this, pre-input frames counted as post-input changes and engine reaction times came out negative.
2. **Encoder.**
   - `FrameComposer.prepare` does a vImage crop + scale straight from the locked `CVPixelBuffer` (`OpenDiveCore/Capture/VImageComposer`).
   - `finish` paints vImage redaction fills plus cached label CGImages, then a zero-copy CGImage → ImageIO JPEG.
   - The Phase 1 path is kept as `composeLegacy` for the bench only.
3. **Parallel pipeline.**
   - `dispatchFrame` runs AX ∥ `WindowInventory` ∥ vImage `prepare`; redaction planning, painting and the **single** encode follow.
   - Unredacted pixels are never encoded, so no re-encode path is needed.
4. **`post_action_push`.**
   - `action.result` is sent the moment the executor returns; `elapsed_ms` is pure execution time.
   - Then, for `status: ok` + `capture_after`, `ScreenCaptureEngine.settledFrame(afterInputNs:cap:)` (Core `SettleTracker`) waits from `ActionExecutor.lastInputNs`:
     - push after **2 frame intervals of quiet** (33 ms at 60 fps) when nothing changes;
     - otherwise keep absorbing an animation until it is quiet;
     - never later than `settle_ms_max`.
   - Then `0x03` + `frame_meta {trigger: post_action, batch_id, observation_id, settle_ms, settled, timing}`.
   - Core `PostActionPush.plan` encodes the ordering and is unit-tested.
   - v1 daemons, which still send `request_frame{reason:post_action}`, get the same evidence-based settle instead of the 425 ms blind timeout.
5. **Executor** (`ExecutionPacing` gained `clickHover`, `clickHold`, `multiClickGap`, `chordHold` and `keyRepeatGap`):
   - **Fastest** warps with one real `mouseMoved` (and a bare `mouse_move` waits ≤10 ms for the cursor to arrive). Then hover 2 ms, hold 6 ms; key chords hold 5 ms; gaps run only *between* repeats.
   - **Normal** glides 180 → 120 ms, hover 30 → 15, hold 25 → 18, inter-action delay 60 → 40.
   - **Live proof:** NSButton 15/15 presses, double-click 5/5 recognised (`clickCount == 2`), and 20× key_press repeat exact into an NSTextField, at both speeds. type_text is unchanged and still exact.
   - **Other:**
     - `windowOwner` diagnostics run on a utility queue.
     - The batch task runs at `.high` priority.
     - For `element_id` clicks, the element is re-read live after the glide; if it moved by more than 2 px, the pointer lands on its new centre.
6. **AX.**
   - **0-window fast path.**
   - **`AXManualAccessibility` (fallback `AXEnhancedUserInterface`) once per pid** for Chromium browsers, PWA shims (`<browser>.app.<hash>`) and Electron/CEF apps. Electron/CEF is detected by bundle-id list or by a `Contents/Frameworks` scan (`OpenDiveCore/Capture/ChromiumAccessibility`).
   - **Pushback (implemented as a fallback only):** you asked for both attributes. `AXEnhancedUserInterface` makes Chromium animate window frames, which window managers (and our own viewport anchoring) see as lagging bounds, so it is set only if `AXManualAccessibility` is refused.
   - **Live re-read and secure rects:** `liveFrame` re-reads position/size at click time. `recentSecureRects(maxAge:)` serves `include_ax: false` frames.
   - **`findElement(role:label:in:)`** is used by `ax_appear`.
7. **`ReactiveTargetEngine`** (`OpenDiveApp/Input/ReactiveTargetEngine.swift`, pure logic in Core `Reactive/`).
   - **Detectors**, run on the hot stream (latest-frame-wins hand-off to a `.userInteractive` queue): `color_blob` (with area bounds), `diff_centroid` (re-baselined after each action), `template_match` (coarse SAD with early exit, template from `template_roi` at start), `text_match` (Vision `.fast`, ≤15 Hz) and `ax_appear` (20 Hz AX poll).
   - **Safety:**
     - ACT only; Guide → `reactive.ended{blocked_guide_mode}`.
     - Hard caps: `max_actions ≤ 300` and `timeout_ms ≤ 60 000`, plus `cooldown_ms`/`max_cpm`.
     - Takeover armed for the whole run (`reactiveArmed`, independent of daemon state). The tap's takeover/Esc×2 callbacks abort the engine synchronously on the tap thread.
     - Ends with `window_changed` on a frontmost-app, display or coverage change, and `redacted` when a blocklisted window or a secure field intersects the ROI (checked every 250 ms).
   - **Stale frames:** a match at the spot just clicked is rejected for 6 frame intervals; key actions reject for the whole window. A static screen is re-examined after the window, because SCStream sends nothing new.
   - **Messages:**
     - `reactive.event` at ≤4 Hz.
     - `reactive.ended` once, followed by a `reactive_end` verification frame unless the end was `user_override`/`esc_esc` or a session stop.
     - `reactive.cancel` is handled on the IPC queue.
8. **IPC v1.1 types (Core):**
   - `session.start.capabilities` = all four.
   - `ReadyInfo.capabilities`.
   - `request_frame {request_id, include_ax, roi, basis_frame_id}`.
   - `frame_meta {batch_id, observation_id, roi, basis_frame_id, settle_ms, settled, timing}`, omitted when nil.
   - Triggers `roi` and `reactive_end`.
   - `action.execute.capture_after`.
   - `reactive.start/cancel/event/ended`, with `ended.error` always on the wire.
   - `NormalizedROI` with the contract's mapping-back formula.

### Contract notes (app-side interpretations; for Orchestrator/Codex)

- **`timing.captured_at_ms` / `frame_age_ms`.** These use `min(displayTime, receive time)` on the host monotonic clock in ms. `displayTime` alone can be in the future (scheduled vsync).
- **"Quiet for one frame interval".** Implemented as 2 intervals after the last input or last change: one to render, one for the compositor/stream to deliver. That is 33 ms at 60 fps. A single interval pushed before slow-ish apps repaint.
- **`settled`.**
  - `true` means quiet was observed.
  - `false` means `settle_ms_max` was reached while the screen was still changing, which is what bounds p95 at the cap.
  - The debug log also records whether any change happened after the input.
- **ROI frames.**
  - They are cut from the viewport of the last full frame and never replace the app's action-mapping geometry; the daemon maps ROI coordinates back to the viewport.
  - `ax_elements` bounds in an ROI frame are relative to the ROI crop, like the image.
  - ROI crops are never upscaled: a crop smaller than `max_edge` is sent at native resolution.
- **`include_ax: false`.**
  - Secure fields are still masked, using secure rects from a snapshot of the same frontmost app ≤1 s old.
  - Failing that, a secure-only snapshot runs that keeps the previous `element_id` handles, so ids the daemon holds stay valid.
- **Reactive mapping.**
  - `done` = `max_actions` reached; `count_reached` = `stop_on.count`.
  - A refused `reactive.start` gets an immediate `reactive.ended` (reason + error) and no verification frame.
  - `offset_x/offset_y` are in points (Quartz global).
  - `reaction_*_ms` = frame content time → input posted, so it excludes display and HID delivery. The arena's end-to-end reaction is ~19–20 ms.
- **Unsolicited (`diff`) frames** now default to 1280/q70 (normal) and 1024/q65 (fastest). Daemon-requested frames use the daemon's `max_edge`/`quality` as before.
- **SPEC §5 pacing.** The SPEC's 180/45 ms glide is superseded (Normal 120 ms, Fastest warp); proposal: update the SPEC table.
- **Daemon recommendations.**
  - Use `capture_after {max_edge: 896, quality: 60, settle_ms_max: 80–120}`: pipeline 3.4 ms, ~68 KB per frame.
  - Use `include_ax: false` for pure visual or reactive steps.
  - Use ROI frames for dense UIs.

### Still open / not verified
- End-to-end with the real daemon: no v1.1 daemon code existed at the time of writing, so the round trips are unit-tested only.
- Reactive engine against third-party apps (arena only). `text_match`, `template_match` and `ax_appear` are unit-tested or partially exercised, not arena-measured.
- ChatGPT desktop's tiny AX tree (native app; not fixable via Chromium attributes).
- Display 4 (portrait DELL) dropped out of the display list during the session (environment), so its two `mouse_move` checks were not generated in the final self-test.

## Phase 3 Hill-Climb — Phase 2 → Phase 3 Scoreboard

*2026-12-15. The user approved the Phase 2 decisions (`AXManualAccessibility` with `AXEnhancedUserInterface` fallback, the 2-frame quiet settle, the faster glide).*

**Status at hand-off:**
- `swift build`: 0 warnings. `swift test`: **203/203**.
- `--v11-integration` against the **real** Python daemon: **all checks passed**.
- **Live input tests (`--live-selftest`, the input/arena parts of `--perf-bench`) are PAUSED at the user's request.** See "Incident" below.
- The release bundle has **not** been re-signed since the incident. Run `./scripts/bundle.sh release` before the paused live runs.

### Incident (must read)
- During the first Phase 3 `--live-selftest`, a macOS authentication dialog (**`com.apple.SecurityAgent`**) appeared and took focus. It came after the `mouse_move` checks and before the typing checks; its requester is unknown.
- The self-test's synthetic keystrokes (sample sentences, ⌘A, Return) most likely went into that dialog, which may have registered wrong-password submissions. Every input check failed, and `focus_app` reported SecurityAgent frontmost. The user was told and asked to handle the dialog.
- **Fix (production):** `ActionExecutor` now refuses any batch, and any action mid-batch, while a protected system UI is frontmost. `InputPolicy.protectedFrontmostBundles`: SecurityAgent, loginwindow, coreautha, LocalAuthentication UI agent, ScreenSaverEngine. Unit-tested.
- **TODO before resuming:** make `--live-selftest` and `--perf-bench` check this before every step too, beyond the executor's own refusal.

### 1. Live Swift ↔ real Python daemon v1.1 integration (`--v11-integration <report>`)

**How it works**
- **Real daemon process:** spawns `uv run --project <daemon> python <launcher>`. The launcher (written at runtime, kept in the report's work dir) runs the **unmodified** `opendive_daemon.main`; it only sets `harness.API` (the OpenRouter base URL) to a local HTTP stand-in (`FakeOpenRouter`). The stand-in streams scripted SSE tool calls `inspect_region(250,250,750,750)` → `wait(150)` → `task_complete`. No network, no real key.
- **Production app code:** the app side runs `DaemonClient` and the new **`FramePipeline`**, extracted from `AppModel` so AppModel and the harness share one code path for frames and `executeAndPush`.
- **Checks:** both sides' flight recorders, the daemon's stderr, and the stand-in's request bodies.
- **Cleanup:** the work dir (frames and AX of the user's screen) is deleted afterwards.

**Result: all 15 checks pass.**
- `OPENDIVE_READY` capabilities parsed: `["post_action_push","roi_capture","frame_timing"]`.
- `session.start` with all 4 app capabilities accepted by the strict Pydantic validator (state.changed → LISTENING/session_started).
- turn_start full frame, then `request_frame{reason: roi, roi:[250,250,750,750], include_ax:false, request_id, basis_frame_id}`. The ROI frame (103 KB, compose 2.8 ms, 0 AX) was **correlated by the daemon** (`frame.received reason=roi`).
- `action.execute` carried `capture_after{max_edge 768, q 65, include_ax true, settle_ms_max 70}`.
- `action.result` went out **before** the pushed frame (app flight-log seq 31 < 36). The daemon accepted the **pushed** post_action frame **without fallback**, with `settle_ms`, `settled` and `timing {captured_at_ms, frame_age_ms 6.2, compose_ms 5.4, ax_ms 2.8, bytes}`.
- 0 `ipc.error` / `frame.timeout` / invalid tool args; no 1007 close; no tracebacks.
- 3 LLM rounds, and the ROI crop and the pushed frame both reached the LLM request bodies.

**Wire bugs found and fixed**
- **`settle_ms` for input-less batches.** A `wait`-only batch posts no input, so `settle_ms` was measured from `lastInputNs = 0` and came out as **648,890,919 ms**, with `settled:false`. It now uses the batch end when the batch posted no input.
- **Harness (not product):** the stand-in answered the daemon's httpx `HEAD /models` preconnect with a body, which desynced keep-alive (`RemoteProtocolError`).

**Observations**
- The daemon's `mono_ms` and the app's `timing.captured_at_ms` are on the **same monotonic clock**, so frame age can be computed across the two processes.
- The pushed frame hit the 70 ms Fastest cap with `settled:false`, because the Claude Code spinner was animating in the viewport. That's correct behaviour.

### 2. Pacing (implemented and unit-tested; **live verification pending**, see Incident)

| | Phase 2 | Phase 3 |
|---|---|---|
| Normal click | glide 120 + hover 15 + hold 18 (173 ms execute) | **55 + 8 + 12** (target ~75–85 ms), inter-action 40 → 20 ms |
| Normal type_text | 13 + 10 ms/char (≈24 ms/char measured) | **3.5 + 2.5** (≈7 ms/char) |
| Fastest type_text | 7 + 5 ms/char (≈13 ms/char measured) | **1.5 + 1.2** (≈4 ms/char) |
| preSubmit (normal / fastest) | 40 / 40 ms | 30 / 20 ms |

- **Paste policy** (`InputPolicy.shouldPaste`):
  - any text over 80 chars (as before);
  - **Fastest: printable-ASCII text of ≥40 chars.** Paste is a fixed ~130 ms (⌘V + 120 ms for the app to read the clipboard) against ~4 ms/char, so the requested ≥24 would be *slower* than typing.
  - Non-ASCII text and newlines are always typed.
- **The live self-test will verify:**
  - NSButton 15/15, double-click 5/5 and key repeat 20/20 at both speeds;
  - 25- and 78-char exact ×3 into an NSTextField at both speeds;
  - paste exact with the **clipboard restored** (string and types);
  - **type_text into Calendar's search field** (harmless, cleared afterwards), 25-char Normal/Fastest and 74-char Fastest, read back through AX.
- **`--perf-bench` actions** adds the 45-char crossover row (typed vs pasted).

### 3. VideoToolbox JPEG vs vImage + ImageIO (offline, release build, synthetic text-dense 2589×1440 frame; encode only, after a shared vImage scale)

| Size / quality | ImageIO | VideoToolbox | Bytes (IO vs VT) |
|---|---|---|---|
| 1024 / q65 | 1.74 / 1.84 ms | **1.01 / 1.12 ms** | 171.0 vs 171.8 KB (+0.5 %) |
| 896 / q60 | 1.22 / 1.35 ms | 0.87 / 0.92 ms | 116.6 vs **128.1 KB (+10 %)** |
| 768 / q65 | 0.91 / 0.98 ms | **0.77 / 0.81 ms** | 92.4 vs 93.0 KB (+0.7 %) |

- **Quality sweep:** VideoToolbox's JPEG `Quality` is **two-level** on this machine. Below 0.60 the output is ~70 % of the ImageIO-q65 bytes; at 0.60 or above it is pinned at ImageIO-q65-equivalent output for every value. It cannot honour q55, q75 or q80.
- **Decision:** `JPEGEncoderChoice.prefersVideoToolbox` = **q63–67 only**, which is strictly faster at ±1 % bytes. ImageIO handles every other quality.
- **Where it applies:** today's daemon profiles (turn_start / capture_after q65) take the VideoToolbox path; ROI q75 stays on ImageIO.
- **Code:** `OpenDiveCore/Capture/HardwareJPEGEncoder` (cached session per size). Its output is checked to decode as `public.jpeg` at the right size. It does not report whether the media engine was used (`hw=?`).
- **Pending:** the live `--perf-bench` `encode.jpeg_engine` rows on real frames.

### 4. Reactive detectors (offline, release build, full 2589×1440 viewport)

| Mode | Phase 2 | Phase 3 |
|---|---|---|
| `color_blob` | — | 1.72 / 1.81 ms |
| `diff_centroid` | — | 1.00 / 1.01 ms (+0.68 ms per baseline grid) |
| `template_match` | 0.19 ms but **~20 px off** (14×4-sample coarse grid) | **1.39 / 1.40 ms, ≤6 px** (3-level pyramid, see below) |
| `text_match` (Vision `.fast`, 1280×720 ROI) | cold first call 214 ms | **12.8 ms p50**; cold start paid by a warm-up at run start; `recognitionLanguages = en-US` |
| `ax_appear` | 20 Hz poll (≤50 ms + walk) | **event-driven:** AXObserver (created / window created / layout / focus / value / title) triggers an immediate lookup; reaction measured from the notification; the 50 ms poll stays as a fallback |

- **Template-match pyramid:** a scout pass keeps the top 8 candidates with non-maximum suppression, then coarse refinement (short side ≥8 samples), then fine refinement, each within ±2 steps.
- **5-mode live arena** (`arena.modes`, ready to run): diff_centroid (white square), template_match (pattern captured from a basis shown at start), text_match ("CLICK ME" label), ax_appear (a real `NSButton` "Allow" appearing), each 12 trials. color_blob keeps its 4 arena variants. **Pending live run.**

### Phase 2 → Phase 3 summary

| Metric | Phase 2 | Phase 3 |
|---|---|---|
| v1.1 against the real daemon | unit tests only | **15/15 live checks; 2 wire bugs fixed** (settle_ms; harness keep-alive) |
| JPEG encode, 1024 / q65 | 1.7 ms (ImageIO) | **1.0 ms (VideoToolbox)**, same bytes |
| template_match, full viewport | 0.19 ms, wrong by ~20 px | 1.39 ms, ≤6 px |
| text_match cold start | 214 ms | warmed before the first target |
| ax_appear | 50 ms poll | AX notifications |
| Normal click / type_text | 173 ms / 24 ms per char | 55 + 8 + 12 / ≈7 ms per char (**live check pending**) |
| Fastest type_text | 13 ms per char | ≈4 ms/char; 45+-char ASCII pasted (**live check pending**) |
| Input into system auth dialogs | possible | **refused** |

## Phase 4 — Code-Only & Offline Performance Polish (no live input, no signing)

Constraints honoured: no `bundle.sh`, no `--live-selftest`, no live-input `--perf-bench`, no screen input. SecurityAgent was still frontmost throughout. Everything below was measured with `swift build`, `swift test`, or offline `swift test -c release -Xswiftc -enable-testing --filter <Bench>` on a synthetic, text-dense 2589×1440 frame.
- `swift build`: **0 warnings**.
- `swift test`: **236/236** (+33 vs Phase 3), about 19 s in debug. Bench iterations drop to smoke size in debug.

### 1. Hot-path allocations: before → after (release, 300 iterations; audio 2000; p50 / p95 / p99 ms)

| Path | Before (Phase 3 code) | After (Phase 4) | Change |
|---|---|---|---|
| scale 2589×1440 → 1024 + VideoToolbox q65 (production push path) | 2.13 / 2.51 / 2.66 | **1.71–1.73 / 1.93–2.00 / 2.07–2.10** | −19 % p50, −21 % p99 |
| scale → 768 + VideoToolbox q65 | 1.76 / 2.06 / 2.16 | **1.41–1.44 / 1.71–1.76 / 1.83–1.89** | −19 % p50, −14 % p99 |
| scale → 1024 + ImageIO q75 (ROI path) | 3.05 / 3.36 / 3.42 | 2.91–2.94 / 3.29–3.31 / 3.39–3.44 | −4 % (noise level) |
| scale → 1024 only | 0.97 / 1.19 / 1.26 | 0.97 / 1.22–1.23 / 1.33–1.34 | **flat** (see the pool note) |
| `color_blob`, full viewport | 1.77 / 1.86 / 1.96 | **0.75–0.77 / 0.82–0.84 / 0.88–0.90** | **−57 %** |
| `template_match`, full viewport | 1.41 / 1.62 / 1.76 | 1.33–1.47 / 1.54–1.58 / 1.69–1.73 | ≈ −3 % (alloc-free; compute-bound) |
| `diff_centroid`, full viewport | 0.94 / 1.00 / 1.05 | 0.89–0.90 / 0.94–1.00 / 0.97–1.07 | ≈ −4 % (already alloc-free) |
| luminance thumbnail 64×36 (every captured frame) | 0.038 / 0.044 / 0.046 | **0.028 / 0.031–0.033 / 0.035–0.036** | −26 % |
| diff gate MSE ×60 | 0.084 / 0.097 / 0.100 | **0.041 / 0.045 / 0.048–0.051** | −51 % |
| mic tap 32 ms, 48 kHz stereo → 16 kHz (per buffer) | 0.0106–0.0118 / 0.013 / 0.014–0.015 | **0.0016–0.0017 / 0.0020 / 0.0021** | **−85 %** |
| TTS 200 ms chunk decode → AVAudioPCMBuffer | 0.0033–0.0038 / 0.0046–0.0053 / 0.0065–0.0067 | **0.0019–0.0020 / 0.0025–0.0039 / 0.0044–0.0054** | −45 % |
| mic chunker, 512 samples | 0.0006–0.0007 | 0.0006 | flat |

The "before" hot-path numbers come from the same bench run on the Phase 3 code before any edit (`p4_before.txt`). The audio "before" numbers come from reference re-implementations of the pre-Phase-4 code that live in the test file and run in the same process.

**What changed:**
- **`BufferPool` (new, `OpenDiveCore/Capture`)**
  - Lock-protected (`OSAllocatedUnfairLock`) free lists, recycled by exact size and bounded (2 per size, 16 MB total).
  - `ScaledBitmap` storage comes from the pool and returns to it in `deinit`.
  - vImage's scale temp buffer, which `vImageScale_ARGB8888(nil)` otherwise mallocs and frees on every call, is also pooled.
  - Pooled storage holds stale pixels, so `VImageComposer.scale` must overwrite every pixel. A test feeds a red frame, then a blue frame, and asserts no red pixel survives in the reused buffer.
  - Steady state: 89 % hits; the 314 misses come from 6 distinct bench sizes against the 2-per-size cap.
- **Honest pool result:** a same-run A/B (`[unpooled]` rows) shows the pool is neutral offline. macOS malloc already recycles freed large blocks in a tight loop. The VideoToolbox gain comes from the encoder-side changes:
  - the quality property is set only when it changes, instead of an `NSNumber` + `VTSessionSetProperty` every frame;
  - the pixel-buffer attributes dictionary is static;
  - the session key is an integer instead of a `String`.

  The pool stays as jitter insurance: in the real app, AX, JSON and WebSocket allocations interleave with frames. I can't prove its value offline; a live `--perf-bench` p99 will tell.
- **`DetectorScratch` (template_match):** the search grid and candidate lists are reused (`ReactiveTargetEngine` owns one). There are no per-frame allocations, and results are identical to a fresh run (test).
- **`color_blob`:** `abs()` per channel is replaced by one unsigned range compare per channel. An exhaustive test over 0…255 × targets × tolerances matches `abs`.
- **Thumbnail / diff gate:**
  - sample x-offsets are precomputed on the stack;
  - samples are written in place into uninitialised storage;
  - MSE and changed-fraction accumulate in `Int`.
  - A **bit-exact** check against the old algorithm passes.
- **ScreenCaptureEngine:** the frame-listener array is snapshotted when listeners change, not rebuilt 60× per second.

### 2. `reactive_reflex` end to end

**Headless wire test (`ReactiveWireDaemonTests`, runs in `swift test`, no TCC or screen; skips if `uv` or `daemon/` is missing; about 0.2 s each):**
- **Swift → daemon:** Swift-encoded payloads go through the real `opendive_daemon.protocol.parse` (strict Pydantic, `extra=forbid`). All pass:
  - `reactive.event` (with and without `last_reaction_ms`);
  - `reactive.ended` for all 11 reasons, with whole-number doubles such as `elapsed_ms: 1500` (strict `float` accepts JSON ints, verified);
  - a `trigger: "reactive_end"` `frame_meta` with `timing`.
- **Negative controls:** a bogus reason and an extra field are both rejected, which proves strict validation is active.
- **Daemon → Swift:** `reactive.start` for all **5 modes**, built exactly as `state.reactive_click` builds it, plus `reactive.cancel` for all 4 reasons, all decode in Swift. `ReactiveLimits.validate` accepts every start.
- `Capability.all` equals the daemon's `CAPABILITIES`.

**Field-by-field check against `daemon/src/opendive_daemon/protocol.py` (read-only):**
- `ReactiveStart`, `ReactiveEvent`, `ReactiveEnded` and `ReactiveCancel` all match.
- Swift decodes the daemon's int `offset_x`/`offset_y` into `Double`, and `keys: null` and `button` defaults are handled.
- `ReactiveEndReason` is a strict subset of the daemon's enum. The only gap is `session_stop`: see Contract Proposal 18.

**`--v11-integration`, extended (code-complete; needs the re-signed bundle to run):**
- **Turn 2 script:** `reactive_click` (`color_blob`, magenta, 3 actions max, 1.5 s timeout) → `task_complete`.
- **Harness flow:**
  - routes `reactive.start` → `ReactiveLimits` → the real `ReactiveTargetEngine` on the live 60 fps stream, with **`dryRun: true`**;
  - `reactive.event` / `reactive.ended` are sent, followed by the `reactive_end` verification frame;
  - `reactive.cancel` is honoured.
- **Dry-run guarantee:** detections count as actions, but the executor is never called. The check asserts `executor.lastInputNs` is unchanged.
- **9 new checks:**
  - start fields (mode, basis, display, ROI, max_actions);
  - the app accepted the start;
  - `reactive.ended` sent, with a non-error reason;
  - zero CGEvents posted;
  - the `reactive_end` frame was sent;
  - the daemon recorded `reactive.ended` with `matched:true`;
  - the daemon logged `frame.received reason=reactive_end`;
  - the daemon recorded `reactive.start`;
  - the next LLM round carries the verification image.
- READY now requires all 4 capabilities.

**Safety gap closed:** `ActionExecutor.reflexClick`/`reflexKey` bypassed the batch-level protected-UI guard. They now throw `ExecutorError.protectedUI`, which ends the reflex with `reason: error`.

### 3. SecurityAgent pre-flight guard (`LiveInputGate`, `OpenDiveCore/Input`)

- **Latching:** once a protected bundle is frontmost, the gate stays tripped for the rest of the run. A disappearing dialog does not resume input.
- **Explicit message:** "ABORTED before <step>: a system authentication dialog is frontmost (…); no further input will be posted. Dismiss it and rerun."
- **`--live-selftest`:**
  - a pre-flight check runs before anything else;
  - a gate check runs before each of steps 1, 1b, 1c, 2, 3, 3b and 5;
  - the shared `run()` batch helper checks the gate on **every** batch of every sub-check; a refused batch returns `error` without calling the executor.
- **`--perf-bench`:**
  - pre-flight checks run before capture, before the ipc/recorder/audio sections, and before the bench-window sections;
  - `BenchWindow.userInterrupted()`, which guards every bench loop, now also trips on the gate (3 unguarded key/typing loops got the guard);
  - `DirectClicker.click` (raw CGEvents that bypass the executor) refuses when the gate is tripped;
  - a tripped run writes the reason into `board.notes` and returns false.
- **Tests:** 5 (every protected bundle, case-insensitive; latch until reset; nil frontmost; concurrency).

### 4. Audio / voice latency audit

**Mic tap:**
- **Sizing:** 32 ms requested (`max(256, rate × 0.032)`). That matches the 512-sample (32 ms) wire chunk, so the requested size is right. macOS may deliver larger buffers, so `mic.first_chunk` now records `tap_frames`/`tap_ms`, and the `audio.started` flight-recorder event records `tap_requested_frames`.
- **Pending:** measure the actual delivered size on the next live run.

**`MicResampler`:**
- 3–5 allocations per tap buffer before (mono `[Float]`, SRC input and output `AVAudioPCMBuffer`s, normaliser buffer, result array). Now **0 on the audio thread**: `withConverted` hands reused storage to the engine, and 16 kHz mono is passed through with no copy.
- The SRC input is **double-buffered**: Core Audio requires input to stay valid until the converter's next input-block call.
- **Bit-identical** to the old allocating implementation across 7 tap formats with varying and growing block sizes (AirPods 24 k/16 k, 48 k stereo, 44.1 k, VP 3-ch, int16 interleaved, 16 k stereo).

**Chunker:**
- encodes straight from pending storage;
- `appendSilence` replaces the zero arrays for echo-gated blocks;
- `reset` keeps capacity (it runs on every muted or PTT-gated buffer).

**TTS:**
- wire bytes are copied once into the player buffer (`copyFloat32LE`), instead of Data → `[Float]` → buffer;
- first-chunk scheduling was already immediate (the player is kept in `.play()`), so it is unchanged.

**`TTSEchoGate` tail:**
- `.dataPlayedBack` fires at *render* time, but Bluetooth output adds about 150–250 ms before the sound is heard, which the fixed 0.3 s tail under-covered.
- New: `effectiveTail = max(0.3 s, outputLatency + 0.15 s)`, where `outputLatency = engine.outputNode.presentationLatency` (logged as `output_latency_ms` / `echo_tail_ms`).
- **Never shorter than before:** zero regression for AirPods, longer only on high-latency routes; garbage latency is ignored and capped at 1 s.
- **Not shortened:** cutting the post-TTS barge-in dead zone needs live AirPods latency numbers first.
- All original `TTSEchoGateTests` pass unchanged; there are 4 new tail tests.

### Phase 3 → Phase 4 summary

| Metric | Phase 3 | Phase 4 |
|---|---|---|
| Push frame (scale + VT q65, 1024) p50 / p99 | 2.13 / 2.66 ms | **1.72 / 2.09 ms** |
| `color_blob` full viewport | 1.77 ms | **0.76 ms** |
| Per-frame thumbnail + diff gate | 0.038 + 0.0014 ms | 0.028 + 0.0007 ms |
| template_match per-frame allocations | grid + ~10 arrays | **0** (scratch reuse) |
| Mic tap processing per 32 ms buffer | 11 µs, 3–5 allocations | **1.7 µs, 0 allocations** |
| TTS chunk decode | 2 copies | 1 copy |
| reactive_reflex vs real daemon | daemon unit tests only | **cross-language wire test in `swift test`** + dry-run live harness (pending run) |
| Auth-dialog safety | executor batches only | + reflex primitives, + both harnesses (latching pre-flight gate) |
| Tests | 203 | **236** |

### Pending: needs the user at the Mac (SecurityAgent dismissed)
1. `./scripts/bundle.sh release` (Terminal Local Signing).
2. `--v11-integration`: now 23 checks (correction: the earlier "24" was a miscount; 9 of the 23 are new), including the dry-run reactive turn.
3. `--live-selftest`: Phase 3 pacing and typing verification, now gated.
4. `--perf-bench`: live `encode.jpeg_engine`; pool p99 on real frames; 5-mode arena.
5. Read `output_latency_ms` and `tap_frames` from the audio flight-recorder events on AirPods to decide whether the echo tail or tap size can safely shrink.

---

## Final Live Verification Scoreboard (2026-12-15, signed release bundle, SecurityAgent gone)

Signed with **Terminal Local Signing**; `codesign --verify --strict build/OpenDive.app` OK after every rebuild. `swift build` 0 warnings, `swift test` **240/240** (+4 vs Phase 4). Every live run used an isolated `OPENDIVE_LOG_DIR` in the scratchpad (deleted afterwards). The user was actively using the Mac during part of the runs; failures caused by that are called out below, not hidden.

### Suites on the final bundle
| Suite | Result |
|---|---|
| `--v11-integration` vs real unmodified `opendive-daemon` | **23/23 PASS**: all 4 capabilities in READY and `session.start`; ROI frame correlated; pushed `post_action` frame accepted (settle 70.8 ms); Turn 2 `reactive_click` dry run: `reactive.start` color_blob accepted, `reactive.ended` timeout after 1502 ms with **0 CGEvents**, `reactive_end` verification frame (91 KB, compose 7.2 ms) accepted, daemon matched the run, tool result plus image reached the next LLM round |
| `--live-selftest` | **30/30** (repeat run 29/30; see "Intermittent" below) |
| `--perf-bench` (full, 190 s) | complete; numbers below; **0 keyboard actions while a foreign app was frontmost** (flight-log audit) |

### Pacing and actions (live, p50 / p95 / p99 ms)
| Row | Value |
|---|---|
| Normal click, start→mouseDown in app | **81.7 / 88.2 / 91.7** (target ~75–85 ✓) |
| Normal click, execute | 89.6 / 91.6 / 92.4 |
| Fastest click, start→mouseDown | 16.1 / 16.6 / 16.6 (OS floor: raw CGEvent 16.0) |
| Normal / Fastest key_press, start→keyDown | 15.7 / 15.9 |
| type_text Normal 25 chars | 174 ms (7.0 ms/char), 25/25 delivered |
| type_text Fastest 25 chars | 81 ms (3.2 ms/char), 25/25 delivered |
| 45 chars: Normal typed / Fastest **pasted** | 318 / **131** ms (paste crossover confirmed) |
| Self-test type_text Normal / Fastest, 25 and 78 chars ×3 | 247–253 / 129–131 ms; 620–633 / 302–304 ms; all exact |
| Paste 45-char Fastest / 120-char Normal | 130 / 130 ms, exact, **clipboard restored** |
| Calendar search (third-party field, read back via AX) | typed 25 Normal 232 ms, typed 25 Fastest 127 ms, **pasted 70 Fastest 170 ms**, all exact; cleared afterwards |
| AX round trip in Calendar | 60/60 hit-test back, 0 misses |

### VideoToolbox / encode (live 2560×1440 frames, n=100, p50 / p95 / p99 ms, bytes)
| Row | Value | BufferPool (these 100 frames) |
|---|---|---|
| VT 1024 q65 (scale+encode) | **2.30 / 2.53 / 2.65**, 88.3 KB | **200 hits / 0 misses** |
| ImageIO 1024 q65 | 2.89 / 3.19 / 3.28, 87.7 KB | 199 / 1 |
| VT 896 q60 | 2.16 / 2.40 / 2.43, 71.6 KB | 200 / 0 |
| VT 768 q65 | 2.00 / 2.17 / 2.20, 56.0 KB | 200 / 0 |
| ROI centre-half 1024 / small button 768 | 1.08 / 0.28 ms, 56.2 / 4.5 KB | |
| Production parallel pipeline Fastest 1024 q70 | 3.56 / 5.73 / 6.73 ms (legacy sequential 13.7) | |
| Retained pool memory | 14.4–15.8 MB (cap 16 MB) | |

### Reactive arena (all hit 100 %, p50 / p95 ms)
| Driver / mode | Hits | Reaction | Clicks/min |
|---|---|---|---|
| reactive_engine color_blob single / color_cued / small 16 px | 20/20 each | 17.1 / 26.7; 17.9 / 32.2; 20.5 / 27.4 | 3293 / 3046 / 3102 bound |
| reactive_engine color_blob rapid_sequential | 40/40 | 22.1 / 29.0 | **2413 observed** |
| reflex_direct rapid_sequential | 40/40 | 19.2 / 29.8 | 2416 observed |
| executor_fastest rapid_sequential | 40/40 | 32.1 / 32.9 | 1804 observed |
| **diff_centroid** | **12/12** | 20.1 / 28.4 | 2830 bound |
| **template_match** | **12/12** | 22.3 / 33.4 | 2610 bound |
| **text_match (Vision)** | **12/12** | 29.2 / 91.9 | 1656 bound |
| **ax_appear** | **12/12** | 18.0 / 45.0 | 3772 bound |
Extra clicks per target: **0 on-target, 0 off-target** in every mode. Stability across repeats on the final engine: 144/144 over 3 arena-only runs, text_match max ≤ 95 ms.

### Audio (static, this Mac)
Input 48 kHz, 13.75 ms total; output 44.1 kHz, **137.7 ms** output latency → `TTSEchoGate.effectiveTail` = max(0.3, 0.138 + 0.15) = 0.30 s (unchanged). Mic tap and chunk are both 32 ms.

### Real issues found live, and fixed (each re-tested and re-signed)
1. **Reactive double-click on a lingering target (template_match 6/12, ax_appear 9/12).** The stale-frame window was 6 frame intervals, only 50 ms at the arena's 120 fps, so a target still visible 60 ms after the click got clicked again. Fix: `StaleFrameFilter.minimumWindowNs` = 100 ms wall-clock floor (60 fps behaviour unchanged). Test: `testStaleWindowHasWallClockFloorAtHighFrameRates`.
2. **diff_centroid clicked where a target had just disappeared (6/12).** After a click it re-baselined on a frame that still showed the target, so the disappearance read as a new change. Fix: keep the pre-click reference; a change that only reverts to it (`DiffCentroidDetector.reverts`) is absorbed into the baseline, while a new target at the same spot still fires. Flight event `reactive/diff.reverted`. Test: `testDiffReversionToPreActionReference`.
3. **diff_centroid missed by 73 px when two changes happened at once (11/12).** The global centroid fell in empty space. Fix: sparse changes are split into 8-connected clusters (bridging 1-sample gaps) and the largest wins; a dense single change keeps the old alloc-free path (offline full-frame 0.94 ms p50, noise-level vs 0.89). Test: `testDiffCentroidPicksLargestChangeNotTheMidpoint`.
4. **text_match occasional ~1 s reactions (3 of 5 runs).** `offer()` is latest-frame-wins and drops frames during a ~12 ms Vision scan; on a then-static screen the target frame waited for an unrelated repaint. A frame arriving inside the 15 Hz throttle was likewise never read. Fix: `tick()` processes a newer undelivered frame, and re-scans a throttled frame once allowed. Counters are seeded at start, so only frames after start are examined (as before; otherwise template_match clicked its own basis). Slow Vision scans (> 150 ms) are flight-recorded as `reactive/text.scan_slow`; none occurred.
5. **BufferPool missed 200/200 at a new frame size live.** Stale 1440/1024 buffers filled the 16 MB cap. Fix: LRU eviction of other sizes when a returned buffer does not fit (buffers larger than the cap are still never kept). Live: 199–200/200 hits per size. Tests: `testNewSizeEvictsLeastRecentlyUsedSizes`, updated `testBoundsPerSizeAndTotal`.
6. **SAFETY: the self-test typed into the user's Chrome once.** In the first trial, ⌘A + "the quick brown fox jumps" + Return went to Google Chrome at 09:46:06 local, 2026-12-15, because a fixed 400 ms activation wait was not enough under cooperative activation. Fix: new `KeyboardFocusGuard` (`Sources/OpenDiveApp/App/KeyboardFocusGuard.swift`) re-requests activation every 250 ms for up to 3 s and requires the system-frontmost pid = OpenDive and our window key. Every keyboard step in `--live-selftest` and `--perf-bench` (key/typing/paste loops, re-checked per iteration) skips input otherwise; Calendar steps require Calendar frontmost. Refusals are flight-recorded (`selftest/keyboard_focus.refused`). After the fix the guard twice refused while Messages was frontmost and correctly skipped the input. **User: please check Chrome for stray input at that time. An earlier self-test run at about 08:57 local had a Normal-78 failure that also fits leaked keystrokes; its log was overwritten, so it cannot be audited.**

### Test-harness fixes (no product change)
- Calendar now hides search behind a toolbar "Search" button; the self-test expands it.
- AX round trip separates mapping misses from elements **occluded** by another app's window (a floating Siri AI panel covered Calendar's toolbar).
- `mouse_move` check polls up to 250 ms for WindowServer to apply the move (under load it read the previous position).
- Modes arena: bench window must be frontmost per mode; template basis hidden 30 ms after start; per-trial `reaction_ms_by_trial`, `miss_dx_dy_w_h`, extra-click counts in the JSON.
- `PerfStats.p99` added (JSON + notes); VT/ImageIO rows report live pool hits/misses.
- Contract alignment: `ReactiveEndReason.sessionStop` (Proposal 18 resolved).

### Intermittent, not fixed
- **Calendar search paste (Fastest 70 chars): 1 failure in 9 runs.** All input went to Calendar while it was frontmost and the executor reported `ok`, but the field was empty and the search field had collapsed. Likely Calendar collapses an empty search field between ⌘A/Delete and the slightly later ⌘V. The typed rows start about 7 ms after Delete and never hit this. This is Calendar-specific; the paste path is otherwise verified (scratch field and 8 of 9 Calendar runs).
- Runs taken while the user was interacting (HID idle 1–11 s) produced `user_override` / focus refusals in the arena and self-test. That is the intended behaviour of the guards.

---

## v0.0.2 — Orb, Snap-Back Fix, Voice Interrupt (2026-12-15)

Scope: `app/**` + this file only. No daemon / contract / spec / mockup edits. Implements the orchestrator's backward-compatible v1.1 additions (`tts_enabled`, `audio.interrupt`) exactly as written in `docs/IPC_CONTRACT.md`. The daemon schema (`daemon/src/opendive_daemon/protocol.py`, read-only check) already accepts both.

### What the latest user run showed (`latest-app.jsonl`, 19:55–19:57 UTC)
- **Audio route:** Yeti USB mic in, **Bluetooth output** (AirPods). `aec.decision = skipBluetooth` (`route.involvesBluetooth` covers the output side too), so `aec=false` and `echo_tail_ms=300`.
- **Why the user could not barge in:** one reply played for **18.8 s** (`echo_gate.closed` 19:55:59.341 → `echo_gate.released held_s=18.796`). For that whole time, `TTSEchoGate` made `gateAndChunk` replace every mic block with `chunker.appendSilence(...)`. The daemon received only zeros, so its VAD could never detect the user and never sent `audio.stop_playback{barge_in}`. The `barge_in` stops in the log all come *after* playback had ended (next utterances). It was a hard mute by design (the AirPods echo-loop fix), with no escape hatch.
- **Window behaviour:**
  - No `setFrame` logs exist. Code audit:
    - `PillPanelController.fit()` re-centred one panel around the anchor on every `drawerOpen` / `notice` / `displays` / `voiceCaption.isVisible` change, then **clamped the whole panel to `visibleFrame`**.
    - Actions show the wide "working" caption (up to 560 pt + padding).
    - With the bar parked near a screen edge, the clamp shifted the entire panel, and the bar with it, toward the centre: the reported "moved back".

### 1. The orb (replaces the pill)
- **New files:**
  - `UI/OrbView.swift`: renderer.
  - `UI/OrbPanelController.swift`: panels and interaction.
  - `UI/OrbControls.swift`: controls popover and whisper caption.
  - Core: `Overlay/OrbBehavior.swift` (mood mapping and click policy).
- **Removed:** `UI/PillPanelController.swift`.
- **Renamed:** `UI/PillViews.swift` → `UI/HUDComponents.swift`. It keeps `SegmentedPair`, `PillIconButton`, `VoiceCaptionChip` and `TranscriptRow`; the pill, waveform and old drawer are deleted.
- **Rendering:** SwiftUI `Canvas` inside a `TimelineView`.
  - Frame rate: 60 fps when active, 30 fps in idle/paused, and paused entirely while hidden.
  - Geometry: 12 latitude ribbons × 72 segments on a deforming sphere. Each ribbon has 3 travelling harmonics plus an audio harmonic, vertical "lift", helical twist and a tilt toward the viewer, with perspective projection.
  - Layers: back halves are drawn dim, front halves bright with an additive (`plusLighter`) blurred bloom layer plus a crisp stroke. There is a dark translucent glass disc with rim and specular highlight, and a palette-tinted aura.
  - `OrbAnimator` integrates the phases (no `t*speed`), so mood changes never jump. Colours and motion cross-fade with a ~200 ms time constant.
  - The orb reads `model.orbMood`, `orbAudioLevel()` and `orbPulse` through a closure each frame. Nothing is `@ObservedObject`, so the rest of the UI never re-renders at 60 Hz.
  - Capture, VideoToolbox and reactive code are untouched.
- **Palettes (`OrbStyle.of`), per orb1/orb2:**

  | Mood | Colours | Motion |
  |---|---|---|
  | idle | blue ↔ soft magenta | slow breathing |
  | listening | cyan ↔ magenta | mic RMS drives undulation and radial swell |
  | thinking | electric blue ↔ neon coral | fast helix and ripple |
  | acting | emerald ↔ amber | fast flowing deformation; a crisp pulse ring on every executed action and reactive event (`orbPulse`) |
  | speaking | warm yellow ↔ lavender | driven by the TTS loudness envelope |
  | paused | dim slate | — |
  | alert (countdown/confirm) | coral ↔ amber | — |

- **TTS loudness envelope:** `AudioEngine.ttsLevel` reads a fixed 64-entry (start, end, rms) ring, filled when each chunk is scheduled. It costs one vDSP RMS per chunk and no allocation.
- **Mood resolution:** `OrbMood.resolve(state:speaking:reflexActive:)`. Priority: alert > idle > speaking > reflex > state.
- **Preview:** `--render-previews <dir>` now writes `orb-moods.png` (every mood at 3×, low and high audio level) and `orb-controls.png`.
- **Interaction (`OrbHitView`):**
  - The hit area is circular.
  - **Press while speaking** interrupts at mouse-*down*: `interruptSpeech(.userClick)` is a local flush plus `audio.interrupt`.
  - **Click** otherwise toggles the controls.
  - **Drag** anywhere (3 pt threshold) moves the orb live.
  - **Right-click or ctrl-click** toggles the controls.
  - **Hover for 0.7 s** opens them; hover-opened controls auto-close 0.9 s after the pointer leaves the orb and the controls. A click or focus pins them.
- **Controls popover** (own key-capable non-activating panel):
  - header showing state/activity, transcript toggle and Settings;
  - command field (Return sends);
  - Act/Guide and Normal/Fastest;
  - **voice on/off** (speaker icon), mic mute, **Interrupt** (speech plus pause of the current action), pause/resume, display picker, Start/End session;
  - the transcript expands inside the popover.
  - It closes on Esc and on a click in another app.
- **Whisper caption:** its own click-through panel, shown only while the voice caption is active or a brief notice is up.
- **Visibility:** the orb stays in standby between sessions (Settings → Shortcuts & display → "Show orb between sessions", default on).
- **Main menu → Session:** "Orb controls" (⌘K), "Stop speaking" (⌘.).

### 2. Snap-back fix (permanent)
- **Panel audit:** every `setFrame`, `setFrameOrigin`, `center()` and `setContentSize` was checked.

  | Window | Status |
  |---|---|
  | `OverlayWindow` | full-screen annotation layer |
  | `TakeoverChip` | its own chip |
  | `AppDelegate`/`LiveSelfTest` `center()` | their own windows |
  | Old `PillPanelController.fit()` | the culprit; deleted |

- **New invariant:** the orb panel is a fixed 108 × 108 pt. `orbPanel` frame writes happen only in:
  - `init` (restore);
  - `moveOrb(to:)`, called only from a user drag, Settings "Reset position", or `screensChanged()` when the orb is **off every screen**.
- **Child panels:** the caption and controls are separate panels positioned by the pure `OrbGeometry.layout(center:caption:popover:screens:)`. The orb frame there depends only on the center.
  - The popover auto-flips above → below → right → left and slides along its edge to stay on screen.
  - The caption takes the opposite vertical side, or stacks beyond the popover in corners.
- **AppKit nudging blocked:** `OrbPanel.constrainFrameRect` returns the frame unchanged, `isMovable = false` and `animationBehavior = .none`.
- **Persistence (`Core/Overlay/OrbPlacement.swift`):**
  - `OrbAnchorBook` stores per-display anchors keyed by the CoreGraphics display UUID: the global center plus the relative position, and the last display.
  - It is saved as JSON in `UserDefaults` under `orb.anchors.v1`, written **only on drag end**.
  - `resolveCenter` restores the exact point while it is on a connected display. A re-arranged monitor maps to the same relative spot. An unplugged monitor falls back to the user's spot on another display; only a point off every screen is clamped.
  - A runtime display loss moves the orb but is not persisted, so when the display returns, the orb returns to it.
  - The v0.0.1 `pillAnchor.v2` is migrated once.
- **Tests (`OrbPlacementTests`, 12):**
  - exact restore;
  - default;
  - per-display undock/redock;
  - clamping only when off-screen;
  - re-arranged display;
  - runtime screen change leaves an on-screen orb alone;
  - **zero snap-back:** 4 parked edge/corner spots × every `SessionState` × speaking × 3 caption sizes × 3 popover sizes all keep an identical orb frame;
  - a full session timeline (start → actions → speaking → popover → pause → stop → restart) always restores the user's spot;
  - popover flips;
  - attachments stay on screen, off the sphere and off each other;
  - mood mapping;
  - click/drag policy.

### 3. Voice responses toggle + instant interrupt / barge-in
- **Wire (Core):**
  - `SessionStartPayload.ttsEnabled` and `SessionConfigUpdatePayload.ttsEnabled` (`"tts_enabled"`, omitted when nil).
  - `MessageType.audioInterrupt = "audio.interrupt"`.
  - `AudioInterruptPayload { reason: user_click | user_hotkey | tts_muted | user_barge_in }`.
  - `session.start` always sends the setting; `settings.configPayload` includes it too.
- **Setting:** `SettingsStore.ttsEnabled`, `UserDefaults` key `ttsEnabled`, default `true`. It appears in:
  - Settings → Local voice;
  - the menu bar ("Voice responses On/Off", plus "Stop speaking" while talking);
  - the orb controls.
- **Toggling** sends `session.config_update {tts_enabled}` immediately. Turning it off also flushes playback locally and sends `audio.interrupt {tts_muted}`.
- **`AppModel.interruptSpeech(reason:)`** runs `AudioEngine.interruptPlayback`:
  - `player.stop()` with the measured `flush_ms` recorded in Flight `audio/tts.interrupted` (synchronous; well under 5 ms);
  - `TTSEchoGate.interrupted()`, which is a flush **without the decay tail**, so the user's next syllable is not zeroed;
  - `TTSInterruptLatch`, which drops chunks of the interrupted reply still in flight until the stream has been quiet for 350 ms. A new reply only starts after STT + LLM.

  Then it sends `audio.interrupt`.
- **Triggers:**
  - orb press (`user_click`);
  - popover Interrupt (`user_click`);
  - **single physical Esc** via `HumanOverrideTap.onEscape`, non-synthetic and non-repeat, only while TTS is audible (`user_hotkey`). Esc × 2 still ends the session.
  - menu "Stop speaking";
  - TTS toggle off (`tts_muted`);
  - voice barge-in (`user_barge_in`).
- **Defensive local drops:** `enqueueTTS` drops frames while TTS is disabled or the interrupt latch is active, so an older daemon that keeps streaming cannot restart speech.
- **Voice barge-in design (`Core/Audio/BargeInDetector.swift`):**
  - While the echo gate holds the mic (no AEC), each tap block's RMS feeds an adaptive detector:
    - it learns the speaker-bleed level, with capped learning during a 250 ms warm-up;
    - the threshold is `max(0.035, 3.5 × bleed)`, and the learned bleed is capped at 0.06, so close-mic speech can always win;
    - it fires once when speech stays above the threshold for **280 ms**, tolerating 90 ms syllable dips.
  - On firing, the gate opens and the **pre-roll** is forwarded instead of zeros. The pre-roll is `PreRollRing`: the last 0.5 s of real 16 kHz audio, allocated once, with no hot-path allocation. The daemon's VAD/STT therefore hears the start of the sentence.
  - Then playback is flushed and `audio.interrupt {user_barge_in}` is sent.
  - Bleed (AirPods into a desk mic, ~0.002–0.02) never fires, so the AirPods echo-loop fix holds.
  - Setting: "Interrupt by talking" (`voiceBargeIn`, default on). Click and Esc interrupts work regardless.
- **Tests (`TTSInterruptTests` 10 + `PreRollRingTests` 1):**
  - wire fields (`tts_enabled` on/off/omitted, a minimal config update, the `audio.interrupt` envelope and reason values);
  - the interrupt opens the mic with no tail and ignores late callbacks;
  - 20 s of fluctuating bleed never fires;
  - loud bleed raises the threshold adaptively but speech still wins;
  - sustained speech fires once within 0.5 s and re-arms per reply;
  - a 150 ms cough does not fire;
  - warm-up blocks an instant fire;
  - the latch drops in-flight chunks and resumes on quiet;
  - pre-roll ordering across wraparound.
- **Existing audio tests:** `PhaseFourAudioTests` and the other existing tests are unchanged and green.

### Hot paths
- **`SCStream`, VideoToolbox, `FramePipeline`, `ReactiveTargetEngine`:** untouched. AppModel only increments `orbPulse` inside its existing `reactive.onEvent` closure.
- **AudioEngine tap path:** additions are an RMS comparison, a memcpy into the preallocated ring, and an integer clock read. The only allocations are the existing outgoing 1024-byte chunks.

### Verification (inside `app/`)
```text
$ swift package clean && swift build   → Build complete! 0 warnings, 0 errors
$ swift test                           → Executed 263 tests, with 0 failures (240 existing + 23 new)
$ ./scripts/bundle.sh release          → signed with "Terminal Local Signing"; codesign --verify --strict OK
$ .build/debug/OpenDive --render-previews <scratch>  → orb-moods.png / orb-controls.png checked against orb1/orb2
$ swift format lint (new files)        → no findings beyond formatting-only rules
```
- **Not run this pass:** live harnesses (`--v11-integration`, `--live-selftest`, `--perf-bench`) and on-device orb interaction.
- **Why:** the user's own OpenDive instance (pid 11450, launched from `app/build/`) was running, and its bundle was replaced on disk. **Relaunch to get v0.0.2.**

### Manual checks to do on-device
1. **Drag and persistence:** drag the orb to a screen edge, trigger actions, start and stop sessions, then quit and relaunch. The orb must not move.
2. **Interrupt and barge-in on AirPods output:**
   - Click the orb while it speaks; press Esc while it speaks; talk over it. Each should cut speech instantly.
   - Check Flight `audio/tts.interrupted flush_ms` and `audio/barge_in {rms, threshold, bleed, pre_roll_ms}` to tune `bleedRatio` / `absoluteFloor` if needed.
3. **Voice off:** toggle voice off mid-reply. Speech should stop, and the daemon log should show `audio.interrupt{tts_muted}` and `tts_enabled=false`.

### Proposals (not implemented; contract/daemon owners)
- **19.** `audio.stop_playback` / binary `0x02` frames carry no reply or utterance id, so the app uses the 350 ms quiet-gap latch to drop in-flight chunks after a user interrupt. A `reply_id` on TTS frames, or an `audio.tts_begin{reply_id}` marker, would make this exact.
- **20.** Optional `audio.interrupt.at_ms` (playback position) would let the daemon know how much of a reply the user actually heard, for conversational context.

---

## v0.0.2 Wave 2 — R3 Pre-Click Occlusion Guard (2026-12-15)

**Goal:** stop wrong-app clicks when another app's window has popped over the target point between observation and click (Rex over Calendar). Spec: `handoffs/research_projects.md` §R3.

### Design change from the R3 sketch (decided with the user)
- **Measurement first:** in the user's latest run (`latest-app.jsonl`, 25 actions), the newest frame was **372–1,170 ms old** at every `action.start`, because each action follows model inference. **0/25 were under the 250 ms gate.**
- **Why the cached list fails:** a guard fed only by `FramePipeline`'s cached `WindowInventory` would never run. A list taken at observation time also cannot contain a window that appeared *after* the screenshot, which is exactly the incident.
- **Chosen design: parallel prefetch.**
  - Every non-reflex pointer action starts `WindowStackPrefetch.start()` first: one `CGWindowList` read on a dedicated background queue.
  - The read overlaps target resolution, the cursor glide and the hover settle.
  - Just before mouse-down the executor checks the list **only if it is already there** (`ready` is a lock read and never waits).
  - The click path gains no waiting and no `CGWindowList` call; the list is at most one glide old (≪ 250 ms).
- **Measured on this Mac** (200 reads, `-O`, scratch harness since deleted):

  | p50 | p95 | p99 | max |
  |---|---|---|---|
  | 0.68 ms | 0.96 ms | 3.72 ms | 3.88 ms |

  - **Normal:** mouse-down comes ≥63 ms after start (55 ms glide + 8 ms hover), so the check always runs.
  - **Fastest:** warp + 2 ms hover, so the check runs ~95–98 % of the time; the slow tail is skipped and logged as `action/occlusion.skipped {no_inventory}`.
  - **Fastest `mouse_drag`:** there is no hover before button-down, so the check is usually skipped. This is accepted rather than adding a wait.

### Code
- **`OpenDiveCore/Safety/OcclusionGuard.swift`** (pure):
  - Types: `StackWindow` (pid, bundle, owner, bounds, layer, alpha), `WindowStackSnapshot` (front-to-back + `capturedAtNs`), `OcclusionGuard.check(...)`.
  - Verdict order:
    1. no list → skip;
    2. age ≥ 250 ms → skip;
    3. no observed app → skip;
    4. filter out OpenDive's pid, alpha ≤ 0.01, layer < 0 or ≥ 1000, and degenerate sizes;
    5. observed app has no window → skip;
    6. topmost window at the point is the observed app (bundle, case-insensitive, or same pid) → clear;
    7. another app on top, and the point is inside an observed-app window *or* came from an `element_id` → **occluded**;
    8. otherwise → clear (an intentional cross-window, desktop or Dock click).
  - Exception to rule 7: a non-normal-layer window (`layer > 0`) that fully contains the covered target window is treated as a click-through overlay (screen recorders, annotation tools) and logged as `overlayIgnored`.
- **Refusal string:** `OcclusionGuard.refusal = "occluded: point covered by another app's window; re-observe"`. It never names the other app. The executor throws `ExecutorError.occluded`, so the batch returns `status=error` with that string, nothing is posted, and the daemon re-observes.
- **`Capture/FrameComposer.swift`:** `WindowInventory.stack()` does the same single walk as `onScreenWindows()` plus pid, layer and alpha.
- **`Input/ActionExecutor.swift`:**
  - `WindowStackPrefetch`.
  - `guardOcclusion(at:viaElement:windows:action:)`, called from `click(beforeDown:)`.
    - It runs after the hover settle and before the first button-down; the overlay ripple now fires after the check.
    - It also runs after the glide and before `mouse_drag`'s button-down.
  - Covers `mouse_click` (left, right, middle, double and triple) and `mouse_drag`.
  - **Not** applied to `mouse_move`, `scroll`, keyboard, `focus_app`, or any reflex path (`reflexClick`/`reflexKey` and `ReactiveTargetEngine` are untouched).
- **Expected app:**
  - `FramePipeline.produce(onFrontmost:)` reports each sent frame's `frontmost_app`; AppModel forwards it to `executor.noteObservedFrontmost`.
  - The batch snapshots it into `RunState.expectedBundleId`.
  - A `focus_app` that reaches frontmost replaces it, so "focus Calendar, then click" protects Calendar.
  - Harnesses that never call `noteObservedFrontmost` (v11 integration, self-test, perf bench) get `noExpectedApp`, which means no check and no behaviour change.
- **Flight events:**
  - `action/occluded`: tool, point, expected bundle, `via_element`, and the occluder's name, bundle, layer and bounds. Local only.
  - `action/occlusion.skipped {no_inventory|stale}`.
  - `action/occlusion.overlay_ignored`.

### Tests (`OcclusionGuardTests`, 8)
- An unobstructed click is allowed.
- Rex above Calendar at the point is **refused**, and the refusal does not contain the app name.
- An `element_id` target outside Calendar's listed windows: refused when covered, allowed for plain coordinates.
- OpenDive's orb (layer 25), overlay (layer 101) and an alpha-0 full-screen window are ignored.
- A full-cover layer-27 recorder overlay is `overlayIgnored`, but a full-cover *normal* window is occluded.
- Stale lists (250 ms, 1,170 ms) are skipped, 249 ms is checked, and a missing list or no expected app is skipped.
- A side-by-side Safari click outside Calendar is allowed whichever window is on top, as is a desktop click.
- Calendar quit → skipped; Calendar's own popover (same pid) above its main window → clear; bundle ids match case-insensitively.

### Verification (inside `app/`)
```text
$ swift package clean && swift build   → 0 warnings, 0 errors
$ swift test                           → Executed 271 tests, with 0 failures (263 + 8 OcclusionGuardTests)
$ ./scripts/bundle.sh release          → signed "Terminal Local Signing"; codesign --verify --strict OK
```
- **Not run:** `--perf-bench`, `--live-selftest`, `--v11-integration`. They post real input, and the user's own OpenDive (pid 11450) is running. They don't send observed-app updates, so the guard is skipped there, but the parallel `CGWindowList` read still happens, which is what the latency gate should measure.
- **Gate to run on a quiet desktop:** `--perf-bench` Normal and Fastest click rows (81.7 ms and 16.1 ms baselines) and the arena must not move beyond noise.

### Housekeeping note
- My two `--render-previews` runs in the previous wave wrote flight logs into the real `~/.local/share/opendive/logs/app/` (pids 11893 and 65621, display/permission and overlay-preview events only) and repointed `latest-app.jsonl`.
- Both files were deleted and the symlink restored to the user's session log (`20261215_103412_pid11450.jsonl`).
- Future preview renders must set `OPENDIVE_LOG_DIR` to a scratch directory.

### Proposals (daemon/contract owners)
- **21.** The daemon could treat `error` beginning with `"occluded:"` as a re-observe signal: immediately request a fresh `include_ax` frame and retry, instead of counting it toward the "three rejected desktop requests" stop.

## v0.0.2 Hotfix — A1 Off-Target Guard, A3 Wording (2026-12-15)

Source: `/tmp/freeform-globe-forensics.md` §§4, 8, 9 (globe-in-Freeform run: 5 raw clicks with pixel-space y=94..95 landed on Rex / Chrome, incl. Chrome's "Try ChatGPT").

**A1 (P0) — `OcclusionGuard` off-target mode.**
- New verdict `.offTarget(window:)`. Refused before any `CGEvent` when all hold: raw `(x, y)` (not `element_id`); point outside every window of the observed app X; topmost window is another app's **layer-0** window; not a system surface (Dock, SystemUIServer, Control Center, Notification Center, Window Server, Wallpaper, WindowManager); no `focus_app` earlier in the batch; X known and on screen.
- Error (names no app): `off_target: click landed outside the active app's window; check 0..1000 normalized coordinates or call focus_app first`.
- Flight `action/off_target`: tool, action_id, global point, norm, expected bundle, `via_element` / `raw`, window owner/bundle/bounds (local only), stack age.
- Applies to `mouse_click` (incl. `clicks: 2`, `button: right`) and the `mouse_drag` start. Same parallel `WindowStackPrefetch` as R3: never waits; if not ready / ≥ 250 ms old the check is skipped (`occlusion.skipped`).
- Unchanged: R3 occlusion (point inside X's window covered by Y, or `element_id` → `occluded:`), X's popovers/sheets (same pid), menu bar / menu extras / Dock (layer > 0), desktop (no window), `reflexClick` / `reflexKey` / reactive engine (not routed through the guard), `mouse_move`, scroll, keys. No new work on the click path.
- `ActionExecutor.RunState.focusedInBatch` is set when a `focus_app` action starts.

**A3 (P2).** `AECDecision.userFacingReason(route:)`: wired/USB mic + Bluetooth output → `echo cancellation skipped: Bluetooth output`; BT input keeps "…unavailable on Bluetooth headsets". `aec.decision` Flight now also records `output_bluetooth`.

**Tests (+6 → 277/277).** `OcclusionGuardTests` uses the exact forensics geometry (Freeform `(3980,19,1000×700)`, Rex `(4531,-159,2509×1410)`, Chrome `(2947,-159,1583×1410)`, library popover `(4417,63,326×531)`):
- `(4429,-54)` → off_target (Chrome); `(5161,139)` and `y=-52` clicks → off_target (Rex); error names no app.
- `(4580,230)`, New Board `(4977,28)`, Freeform popover → clear; menu bar, menu extra, Dock, desktop, layer-0 Notification Center widget → clear.
- `focus_app` earlier in batch → clear; no observed app → skipped; stale → skipped; `element_id` onto Rex → `occluded` (unchanged).
- Two R3 expectations changed by design: raw side-by-side Safari click and raw point on Rex outside Calendar are now `offTarget` (clear only after `focus_app`).
- `AudioLifecyclePolicyTests.testBluetoothReasonNamesOutputWhenMicIsWired`.

**Verification.** `swift package clean && swift build`: 0 warnings. `swift test`: 277/277. `./scripts/bundle.sh release`: signed Terminal Local Signing, `codesign --verify --strict` OK. Live `--perf-bench` / `--live-selftest` not run (they post real input; user's OpenDive must be relaunched on the new bundle first).

### Proposals (daemon/contract owners)
- **22.** Treat `error` beginning with `"off_target:"` like D2: feed it back verbatim to the model (it already says "0..1000" and "focus_app"), and count it toward D3's repeated-focus-loss escalation rather than as a generic rejection.

## v0.0.2 Batch 1 — Never Stop Silently, Hotkey Hygiene, Tight Ultrawide Framing (2026-12-15)

Audit: `/tmp/opus-app-audit.md`. No wire change: `state.changed` `message` / `needs_input` are decoded when present (already in the contract) and otherwise ignored; session-stop reasons are unchanged.

**Issue 1 — ChatGPT ⌥Space clash.**
- Default hotkey is now `⌥ ⇧ + Space`. On this Mac it is free:
  - macOS: Space is used only by ids 60 and 61, and both are disabled.
  - ChatGPT: ⌥Space launcher and ⌥⇧1 attached launcher.
  - Raycast and Alfred are not installed; Claude desktop stores no global shortcut.
- Users with no saved hotkey move to the new default automatically (this user had none saved).
- `HotkeyConflictScanner` (App) and `HotkeyConflicts` parsers (Core) read ChatGPT/Claude `KeyboardShortcuts_*`, Raycast, Alfred, Claude JSON accelerators and enabled `com.apple.symbolichotkeys`.
  - The scan runs at launch, on Settings open and on hotkey change, never on input.
  - A clash shows a non-blocking banner in Settings and in the orb popover, with a one-click switch to ⌥⇧Space when the default itself is free.
- New flight events:
  - `hotkey/register` records the Carbon status, including -9878.
  - `hotkey/conflicts` lists the clashes.
  - `session/start` gains `trigger` (hotkey|menu|orb|dock|text).

**Issue 2 — never stop silently.**
- `TurnEndNotice` (Core) maps every THINKING/ACTING → LISTENING reason (TTS on or muted) to a caption:
  - `.needsYou(text)`: a question; stays until the user's words, a typed command, Esc or ×.
  - `.stopped(reason, text, hint)`:
    - `action_limit`, `off_target_limit` and unknown reasons hold 12 s;
    - errors (`unexpected/network/model/request`) hold 12 s and use the daemon `message` or a synthesized text, never stale reply text;
    - `barge_in` shows "Stopped — go ahead" for 6 s or until the user's words.
  - A finished reply is shown only when TTS is off.
- Stop and error notices are pinned at the top of the drawer until the next user turn.
- Orb cues:
  - `needsYou`: amber with a breathing beacon ring;
  - `stopped`: cool slate;
  - `error`: red, with a flash pulse and a steady ring;
  - speaker-slash badge whenever TTS is off.
- New flight events: `turn/end` (reason, severity, text, synthesized) and `turn/notice.dismissed`.
- Not wired yet: `turn.outcome` codes beyond the reason list (`no_progress`, `loop_detected`, …) fall back to "Stopped (no progress)…". Wiring `turn.outcome` itself is Batch 2.

**A6 — tight ultrawide framing.**
- `CaptureViewport.Framing.tight`: focus window plus 32 pt margin, at least 960×600, aspect between 3:4 and 16:9, sticky up to 1.6× the ideal area, minimal pan.
  - Production, PerfBench and LiveSelfTest use `.tight`.
  - `.fullHeight` (the old behaviour and its tests) is unchanged.
- Freeform 1000×700 → 1064×764 viewport, about 1.04 pt per frame pixel (was 2.5).
- Trade-off: the menu bar strip is no longer in ultrawide frames; menus need ⌘-shortcuts until Batch 2's `menu_select`.

**Pointer diagnostics.** `action/pointer` gains `ax_role`, `ax_subrole`, `ax_label` and `ax_app_pid`.
- The AX hit test (50 ms timeout) runs on the existing diagnostics queue after input, adding 0 ms to the click.
- The label is withheld for secure fields and sensitive (blocklisted) apps.

**Results.**
- 304 tests, 303 pass at the end of Batch 1. The one failure was the daemon/app capability cross-check (the daemon already advertised the v1.3 capabilities); Batch 2 below fixed it.
- 0 build warnings; signed release bundle (Terminal Local Signing, `--verify --strict` OK).
- Previews rendered with a scratch `OPENDIVE_LOG_DIR`.
- Live `--perf-bench` / `--live-selftest` not run.

## v0.0.2 Batch 2 — IPC v1.3: `turn_outcomes`, `app_introspection`, `native_commands` (2026-12-15)

`Capability.all` now advertises all three. The field shapes are taken from `daemon/src/opendive_daemon/protocol.py` / `tools.py` / `discovery.py`.

**turn.outcome.**
- `TurnOutcomePayload` decodes leniently: an unknown status still decodes, and missing fields get defaults.
- The outcome arrives before the `state.changed` that ends the turn. It is kept and used at that transition; if it arrives late (≤2 s), it replaces the explanation already shown.
- `TurnEndNotice.make(outcome:)`:
  - the daemon message always wins over synthesized text;
  - `completed` is shown only when TTS is off, and the orb gives a "done" pulse;
  - `partial` adds "Done: … · Left: …" plus "Say “continue” to finish." when retryable;
  - `failed`/`blocked` add a next step;
  - `interrupted`/`cancelled` hold 6 s.
- Chip titles, icons and tints differ for each of the 7 statuses. The drawer pin uses the same style.
- New codes get their own texts: `no_progress`, `loop_detected`, `action_timeout`, `missing_frame`, `user_override`, `spend_cap`.

**Backend disconnect.** While a session is active and the WebSocket is not connected, the caption shows `backendDown`: "OpenDive backend disconnected — reconnecting…", with an error-red orb.
- It outranks everything except a mic failure and cannot be dismissed.
- On reconnect it shows "Backend reconnected".
- Flight events: `ipc/backend.lost` and `ipc/backend.restored`.

**app_introspection.** `IntrospectionService` runs on its own `com.opendive.introspect` queue (QoS userInitiated), never on the AX snapshot queue or the executor task.
- `FramePipeline` keeps a reference to the last full-viewport **redacted** JPEG: one lock and one retain, no copy, no work on the frame path.
- Every result names that frame's `frontmost_app`, as `discovery.py` requires. A request is refused when:
  - the frontmost app changed since the last frame;
  - the app is blocklisted;
  - AX is not trusted.
- Budgets (`status: partial`, `complete: false` when hit):

  | Kind | Budget |
  |---|---|
  | `menu_bar` | 250 ms |
  | `ax_subtree` | 150 ms |
  | `visual_ocr` | 400 ms |

- `menu_bar`: walks `AXMenuBar` of the frontmost pid (works with zero windows) and skips the Apple menu.
  - The walk is pruned by `path_prefix`; `query` matches any path segment or the joined path.
  - Leaf items only, depth ≤ 4, `max_items` default 40 (cap 200).
  - Each item: `{id: mN, path, enabled, marked, shortcut}`, with the shortcut taken from AXMenuItemCmdChar, Modifiers, VirtualKey and Glyph, e.g. ⌃⌥⇧⌘.
- `ax_subtree`: the root is `element_id` (`eN` via `AXSnapshotter.handle(for:)`, `xN` via the scoped table), else the focused window plus other windows, filtered by `roi`.
  - `all_roles` includes containers.
  - Each item: `{id: xN, role, role_description, label, help, value (string/number/bool only), enabled, selected, bounds 0..1000, actions}`.
  - Secure fields are never read or listed; items over redacted regions are dropped.
- `visual_ocr`: decodes the redacted frame, crops to `roi`, and runs `VNRecognizeTextRequest`. Recognition is accurate for an ROI ≤ 25% of the frame, fast otherwise.
  - Boxes are converted from bottom-left to top-left viewport 0..1000.
  - Text inside redacted regions (the redaction labels) is dropped.
- Scoped `mN`/`xN` ids belong to one pid and generation. A new app or window title, or a new request of the same kind, invalidates them.
- `mouse_click(element_id: "xN")` resolves through the same table.

**native_commands** (ACT only; Guide-mode refusal is unchanged):
- `menu_select`:
  - takes `menu_id` (the latest menu_bar result, same pid) or `path` (a pruned live walk, matched case- and `…`-insensitively);
  - checks `AXEnabled`, then sends AXPress with a 0.5 s messaging timeout;
  - errors are clear and actionable; a "did not confirm within 0.5 s (it may be showing a dialog)" is reported as an error, never a hang;
  - no pointer movement, so it does not go through the occlusion guard.
- `ax_action`:
  - re-checks pid and secure role, then sends press/show_menu/confirm/increment/decrement only if the element lists that action (the error names the actions it does support);
  - `set_value` requires `AXUIElementIsAttributeSettable` and writes a number when the current value is numeric.
- `mouse_path`:
  - 2…512 points (the daemon's limit; the requested 64 would reject valid daemon calls);
  - `duration_ms` default 350, clamped to 40…4000;
  - modifiers cmd/shift/opt/ctrl;
  - the occlusion/off-target guard checks the start point;
  - samples run at a constant ~120 Hz, hit every vertex, and check for takeover/cancel before each step.
  - `MousePathDriver` (Core) releases the button and every pressed modifier, in reverse order, on every abort or failure path.
  - Unit tests caught and fixed a flag leak: a modifier whose key-down failed used to stay in the release flags.

**Results.**
- `swift test`: **325/325**, including two real-daemon strict-validation suites:
  - app `introspect.result` ok/partial/error items pass pydantic;
  - daemon-encoded `turn.outcome`, `introspect.request` and native `action.execute` (`wire_args()`) decode in Swift;
  - the capability cross-check passes again.
- Clean build: 0 warnings. `./scripts/bundle.sh release` succeeded; `codesign --verify --strict` OK (Terminal Local Signing).
- `--v11-integration /tmp/opendive-v13-v11.txt`, real daemon, frontmost app Google Chrome: **all checks passed**. The new turn 3:

  | Kind | Status | Result | Time |
  |---|---|---|---|
  | `menu_bar` "window" | `partial` (more than 40 matches, capped) | 40 items | 119.7 ms |
  | `visual_ocr` | `ok` | 4 lines | 274.5 ms |
  | `ax_subtree` | `ok` | 13 items | 10.1 ms |

  - The daemon fed every result to the model.
  - `turn.outcome` arrived for all 3 turns (`completed/ok`).
  - The dry-run reflex still posted 0 CGEvents.
  - The real log directory was untouched.
- Native commands are covered by unit and wire tests, not by the live harness, which would press real menus.
- Not run: `--perf-bench` / `--live-selftest`, which post real input; relaunch the new bundle first.
  - The hot path is unchanged in code: one reference store per full frame. The `xN` lookup only happens for `x`-prefixed ids.

## Round 2 hill-climb — Freeform drags, launch-arg settings (2026-12-15)

**Freeform drag forensics** (`/tmp/opendive-bench-runs/run-hivx33az`). Frames are 1024×730 px of a 1113×793 pt tight viewport.

The root cause is **coordinates, not drag mechanics**: the model sent the frame's *pixel* y as the normalized y. Because 1024 px ≈ 1000, x happens to come out right; y does not (730 px ≠ 1000).

| Case | Handle (pixel → correct normalized) | What the model sent | Effect |
|---|---|---|---|
| blue-rectangle drags 1–3 | right-middle at px (585, 403) → norm (571, 552) | from (571, 403/404) = px y ≈ 295 | started ~118 pt above the handle on empty canvas (rubber-band select). The other "handle" actions were clicks. |
| blue-rectangle drag 4 | top-right corner, px y 333 | from (571, 445) = px y 325 | started ~9 pt above the corner handle |
| diagonal-line drag 1 | endpoint px (585, 335) → norm (571, 459) | from (570, 458) → (570, 640): correct normalized coordinates | **moved the endpoint exactly to the target** (frame 6), with the old mechanics. The model's own target made the line horizontal. |
| diagonal-line drags 2–3 | endpoint now at px y 467 = norm 640 | from (570, 471) ≈ pixel y | empty canvas |

Freeform's Line shape is already diagonal when inserted.

**App-side changes.**
- `mouse_drag` and `mouse_path` now share `MousePathDriver` with `DragTiming.handle`, at +145 ms per drag:
  1. `mouseMoved` at the start, then 40 ms hover;
  2. `leftMouseDown` (clickState 1), then 70 ms hold;
  3. `leftMouseDragged` at ~120 Hz, constant speed, carrying integer `mouseEventDeltaX/Y` with no drift;
  4. 35 ms settle, then `leftMouseUp`.

  Takeover is checked before every step, and the button and modifiers are always released. `mouse_click` is unchanged. `mouse_drag` now also honours `modifiers`.
- `action/pointer` now logs drags too: `norm` = start, `to_norm` = end, `path_points`, plus the AX role/label at the start point. Before this, drags were invisible in the flight log.
- `SettingsStore` reads every Bool and Double through `DefaultsValue`. `-ttsEnabled NO` / `-pttEnabled YES` arrive as strings in the argument domain and were dropped by `as? Bool`; they are now honoured. Unparseable values keep the default.

**Results.** 331/331 tests, including the exact hover → hold → dragged-with-deltas → settle → up sequence, abort during hold, the deltas sum, and a string "NO" in a real UserDefaults suite. 0 warnings; signed bundle, `--verify --strict` OK.

**Proposal 27 (daemon / prompt — the actual Freeform fix; P23–P26 are the audit's v1.3 proposals).** Tell the model that x and y are 0..1000 of the image's width and height *independently*, and print the frame size, e.g. "image is 1024×730; y=500 is the middle row". Or switch to pixel coordinates with the daemon converting, since it knows `width` and `height` from `frame_meta`.
- A handle drag whose start lands on empty canvas is a cheap, detectable symptom, from `ax_role` / `window_under` in `action/pointer`.
- For resize, prefer `inspect_ui` plus `ax_action set_value` on the Arrange inspector's Size fields.

## Round 3 — self-focus, real triggers, takeover forensics (2026-12-15)

Source: `/tmp/round2-freeform-forensics.md`.

**Self-focus.** `focus_app("OpenDive")` is now refused with `Refused: cannot focus OpenDive itself; focus the target app instead` (`SelfFocusPolicy`).
- Checked twice: by name before resolution (OpenDive / opendive.app / com.opendive.app / the running bundle's name or id), and by resolved bundle id or path before `openApplication`.
- `openApplication` is never called on our own bundle. Flight: `action/focus_app.self_refused`.
- Second safeguard: `applicationShouldHandleReopen` reads the reopen Apple event's sender pid (`ReopenPolicy`).
  - Sender is OpenDive → ignored, no toggle.
  - Dock → trigger `dock`. Any other app → `reopen`. Unknown sender → `dock`.
  - Flight: `app/reopen` (sender pid, sender bundle, decision).

**Triggers.** `session/stop` now logs `trigger` (hotkey|menu|orb|dock|text|reopen), as `session/start` already did. The wire `session.stop.reason` stays `user_hotkey` for toggles (contract unchanged).

**Takeover forensics.** `tap/decision` (written only on takeover / Esc×2, so there is no per-event cost) now adds:
- `magic_tag`, `user_data` (hex), `event_source_state`, `source_pid`, `source_is_self`;
- `delta`, `anchor`, `distance_from_anchor`, `ms_since_synthetic`;
- `active_synthetic_path {from, to, age_ms}` and `distance_from_path`.

The executor publishes each glide or drag segment through `ExecutorHooks.syntheticPath`. Detection thresholds and Esc×2 are unchanged (tested).

**Results.** `swift test` 338/338; clean build 0 warnings. After the all-clear: `./scripts/bundle.sh release` OK, `codesign --verify --strict` OK, Authority=Terminal Local Signing (build 22:57).


---

## v0.0.3 Batch 1 — IPC v1.4 (Hermes bridge, autonomous runs, presence) — 2026-12-18

### Verification
```text
$ swift test                                   → Executed 379 tests, with 0 failures (338 existing + 41 new in V14HermesTests.swift)
$ swift build --build-tests (clean scratch)    → Build complete, 0 warnings;  swift build -c release (clean) → 0 warnings
$ ./scripts/bundle.sh release                  → build/OpenDive.app signed with "Terminal Local Signing"
$ codesign --verify --strict build/OpenDive.app → valid on disk; satisfies its Designated Requirement
```
- `V14WireDaemonTests` ran against the **real in-progress v1.4 daemon**: `protocol.parse` (strict, `extra="forbid"`) accepted the app's `session.start` with every v1.4 field, `job.cancel`, `job.steer` and two `presence.update` shapes. Daemon-encoded `job.update` / `hermes.status` decode in Swift. The test skips itself on a pre-v1.4 daemon.
- Previews (`--render-previews`) now include `hermes-orb`, `hermes-accents`, `hermes-jobs-drawer` and `hermes-settings`. I checked them visually.
- **Not yet verified on-device:**
  - a live autonomous MCP / cron run end to end;
  - the screen-lock / display-sleep notifications;
  - CoreAudio other-mic detection during a real call (Zoom / FaceTime);
  - the earcons through real speakers.

### What changed (all inside `app/`)
**Core: pure, tested**
- `IPC/MessagesV14.swift`:
  - message types `job.update`, `job.cancel`, `job.steer`, `hermes.status`, `presence.update`;
  - `Capability.hermesBridge` / `.mcpBroker`, `.core` (v1.1–v1.3), `.v14`; `all` is `core + v14`;
  - enums `TaskSource`, `JobSource`, `JobStatus`, `TurnRoute`;
  - payloads `JobUpdatePayload`, `JobCancelPayload`, `JobSteerPayload`, `HermesStatusPayload`, `PresenceUpdatePayload`, plus `…Message` typealiases using the brief's names;
  - `HermesSessionOptions` (schema defaults, loopback-only URL validation) and `SessionStartPayload.make(...)`.
  - Enum-valued wire fields stay raw strings with `…Value` accessors, so a future status or source still decodes.
- `Messages.swift` / `MessagesV13.swift`: optional v1.4 fields on `SessionStartPayload` (6), `StateChangedPayload` (`source`, `active_job_id`, `lockout_until_ms`) and `TurnOutcomePayload` (`route`, `job_id`, `source`). Nil values are omitted on encode; legacy payloads still decode.
- `Session/BackgroundJobStore.swift`:
  - job lifecycle (queued → running/progress → steering → completed/failed/cancelled), keyed by `job_id` and independent of foreground state;
  - out-of-order (`ts_ms`) and resurrect guards;
  - cancel-requested stays "Cancelling…" until the terminal update;
  - steer bookkeeping, `canSteer` / `canCancel`, 8 recent jobs kept, aggregate progress, one-line summary;
  - `HermesHealthState`, and an optimistic or daemon-supplied 8 s lockout countdown.
- `Audio/PresenceGatePolicy.swift`:
  - listening window (15 / 45 / 120 s / Off), frozen while busy and reset on every accepted command;
  - hard gates: screen locked, display asleep, other mic active;
  - effects: `closeMic` / `reopenMic` / `report(presence.update)`.
  - Only the call gate lifts by itself. Lock, sleep and window expiry wait for a wake: hotkey, hold Fn, orb click, typed command or unmute.
  - Push-to-talk bypasses the window, and ambient gate off disables everything (classic always-on listening).
- `Permissions/PermissionCopy.swift`: `ControlPermissionCopy`. On macOS ≥ 27.3 every surface names "Accessibility + System & App Protection Override".
- `Overlay/OrbBehavior.swift`:
  - `OrbSourceBadge`: "Hermes Task" / "Hermes Cron · Autonomous";
  - `OrbAccents`: chips for taken-over (red), on a call, Hermes offline, OpenRouter busy, plus job ring data;
  - `AutonomousRunPolicy`: wake from idle, running, orb visibility;
  - `TakeoverArming`: during autonomous runs mouse, keyboard and kill are all armed in every state and mode; otherwise the v0.0.2 rules are unchanged.
- `Safety/TakeoverDetector.swift`: new `keyboardTakeoverArmed`. A physical non-Esc, non-repeat keystroke outside OpenDive's own UI takes over, and Esc × 2 is still the kill.
- `Audio/VoiceCaptionTracker.swift`: new `VoiceCaption.micPaused`, e.g. "Mic paused · ⌥⇧Space or hold Fn to talk" / "On a call — mic paused".

**App**
- `AppModel.swift`:
  - stores the daemon's READY capabilities and sends v1.4 fields and messages **only when `hermes_bridge` was negotiated**;
  - routes `job.update` / `hermes.status`;
  - `cancelJob`, `steerJob`, `revealArtifact` (Finder reveal only: absolute existing paths, never opened or run), `clearCompletedJobs`;
  - completion notice (soft chime, orb pulse, "Hermes finished · …");
  - autonomous wake;
  - lockout on any human stop of an autonomous run;
  - presence wiring and periodic `hid_idle_s` (on each accepted command and every 10 s while listening);
  - a `ControlPermissionCopy` hint at session start when Accessibility is missing.
- `App/PresenceMonitor.swift`:
  - `com.apple.screenIsLocked` / `…Unlocked` distributed notifications and `NSWorkspace.screensDidSleep` / `…Wake`;
  - CoreAudio `kAudioHardwarePropertyProcessObjectList` + `kAudioProcessPropertyIsRunningInput`, polled every 2 s only while a hands-free session runs; excludes our PID and the Siri / dictation / Voice Control daemons;
  - `CGEventSource.secondsSinceLastEventType(.combinedSessionState, kCGAnyInputEventType)`.
- `Audio/Earcons.swift`: synthesized falling (mic paused), rising (resumed) and done-chime WAVs, played quietly through NSSound. No bundled audio.
- **Orb:**
  - `OrbView` draws the emerald → gold job ring: determinate arc or sweeping quarter arc, plus a count dot for 2+ jobs;
  - a red takeover flash and faint red rim during the lockout;
  - `OrbControls` adds an accent row (source pill + up to 2 chips) above captions and the Activity & Jobs toggle with a count badge;
  - new `UI/JobsDrawer.swift`: rows with status, live progress bar, detail, "Steered …", inline Steer field, Cancel / "Cancelling…", artifact chips, Clear.
- `OrbPanelController`:
  - visibility now also covers autonomous runs and the lockout, so the orb shows even with the standby orb off;
  - **still never calls `setFrame` on the orb panel outside drag / restore / lost-display rescue**, so wake and job updates cannot move it (tested via `OrbGeometry`).
- **Settings:**
  - `SettingsStore` adds `hermesEnabled`, `hermesURL` (loopback-validated), `decisionEnabled`, `decisionModel` (3 offered models), `ambientGateEnabled` and `listeningWindowSeconds` (snapped to 15 / 45 / 120 / 0), all read through `DefaultsValue` so CLI `-key value` overrides work;
  - new **"Hermes & presence"** pane with live badges: Hermes Gateway (Online / rate-limited / Offline / Needs v1.4 daemon), opendive-mcp (from `hermes.status.mcp_active`, else a stat of the `0600` socket path; never opened), Single Input Lease = OpenDive only, `max_hops = 1`.
- Menu bar: a Hermes jobs status row that opens the drawer, and a Permissions row tooltip with the OS-aware path.
- `V11Integration` checks / advertises `Capability.core`.
- One existing test (`IPCv11Tests.testSessionStartAdvertisesAllCapabilities`) now expects `all` to include the two v1.4 capabilities. This is intended: `session.start` still only carries them after negotiation.

### Behaviour notes
- **Autonomous wake from idle:**
  - when `state.changed` arrives with `source ∈ {hermes_cli, hermes_webui, hermes_cron, mcp}` and no local session, the app shows the orb where the user left it, starts capture on the selected display, sends `config_update {display}` and flashes "<badge> · move the mouse or press Esc twice to take over";
  - the **mic is never opened**;
  - when the run ends (IDLE, or LISTENING with no source) the app returns to standby and shows the outcome message;
  - starting a session by hand during the run adds the mic on top.
- **Human always wins:**
  - takeover / Esc × 2 / hotkey / Stop during an autonomous run sends the usual `user.override` / `session.stop`;
  - the app shows "Taken over — returned to you" at once (local 8 s), and `lockout_until_ms` from the daemon replaces it.
- **Listening window:** expiry stops capture (the orange dot goes away), plays the falling earcon and sends `presence.update {listening_window_expired: true}`. While the mic is paused, the hotkey wakes it instead of ending the session.

### Proposals for the daemon / contract owners (not implemented outside `app/`)
1. **`user.override.kind` has no keyboard value.** Keyboard takeover during autonomous runs is reported as `mouse_click` for now. Proposal: add `"keyboard"` to the enum.
2. **`session.config_update` has no v1.4 fields**, so Settings changes to Hermes, Decisions, ambient gate or window apply at the next `session.start`, and the UI says so. Proposal: add the six optional keys to `Settings`.
3. **End of an MCP goal that woke an idle app:** please send `state.changed → IDLE` with `source` set. The app also handles LISTENING with `source: null` as "run over".
4. **`hid_idle_s` timing:** the app reports on each accepted command and every 10 s. If the ambient gate needs it at utterance *onset*, consider letting the daemon request a `presence.update`, or accept that it may be up to 10 s stale.


---

## v0.0.3 Batch 2 — Standby link for autonomous MCP + optional Hermes key — 2026-12-18

### Verification
```text
$ swift test                                    → Executed 392 tests, with 0 failures (379 + 13 new in V14HermesTests.swift)
$ clean swift build --build-tests / -c release  → 0 warnings / 0 warnings
$ ./scripts/bundle.sh release                   → signed with "Terminal Local Signing"
$ codesign --verify --strict build/OpenDive.app → valid on disk; satisfies its Designated Requirement
```
- **Live probe against the current daemon** (a scratch script, since deleted, standing in for the app's WebSocket):
  - right after the socket connects in IDLE, `desktop_status` returns `connected: true, state: IDLE, lockout_active: false`;
  - a standby `desktop_observe` makes the daemon send `introspect.request` + `perception.request_frame`.
- `V14WireDaemonTests` now also runs `Launch.model_validate_json(...)` with `hermes_api_key`, and the daemon accepts it.

### Finding: the brief's `hello` / `hello.ack` is not a wire message
- Neither the schema nor the daemon has one, and an unknown message type closes the socket with 1007.
- The current daemon instead registers the app with its MCP broker **when the socket opens** (`Session.open()`: standby capabilities `mcp_broker, app_introspection, turn_outcomes, hermes_bridge`).
- The app already opened the WebSocket at `OPENDIVE_READY`, and stopping a session never closed it. So the "`connected: false` until ⌥⇧Space" symptom came from the daemon side, which Codex has since fixed.
- I first built an app-side `session.start` → `session.stop` handshake, then **removed it**. On this daemon it is unnecessary, and its stop arms the 8 s v1.4 lockout, so every launch would have refused Hermes for 8 s.
- **The real app-side gap was frames:** a standby observe asked for a frame while capture was off, the frame was dropped, and the request timed out. That is fixed below.

### What changed (all inside `app/`)
- `OpenDiveCore/Session/StandbyLink.swift` (pure, tested):
  - link phases: disconnected / ready / unsupported (pre-v1.4);
  - a **standby capture lease** for read-only observes: starts on `perception.request_frame` in IDLE and stops after 6 s without requests;
  - autonomous **wake** from IDLE (`wakeOrb(source)`) and **settle** back (IDLE, or LISTENING without an autonomous source), with the link kept alive.
  - `StandbyEffect` has no microphone case at all.
- `OpenDiveCore/Session/StandbyLink.swift` also holds `DaemonLaunchEnvironment`:
  - `HF_HUB_OFFLINE=1` only when Whisper and Kokoro have non-empty `snapshots/` in the HF cache (`HF_HUB_CACHE` / `HF_HOME` honoured);
  - `UV_OFFLINE=1` only when `daemon/.venv/pyvenv.cfg` and `uv.lock` exist;
  - values the user set are never overridden.
  - `DaemonSupervisor`: if an offline-flagged launch exits before READY (missing cache or new deps), it immediately retries **online**.
- `Handshake.stdinLine(token:openRouterAPIKey:hermesAPIKey:)`: adds `hermes_api_key` **only when non-empty**, so the line stays byte-identical for daemons whose `Launch` predates the field (`extra="forbid"`).
- `KeychainStore`: Hermes key item (service `com.opendive.hermes`, account `api_key`, `AfterFirstUnlockThisDeviceOnly`); `loadHermesAPIKey()` falls back to `OPENDIVE_HERMES_API_KEY`.
  - The key is never logged, never stored in UserDefaults, and `OPENDIVE_HERMES_API_KEY` is removed from the daemon's environment (stdin only).
- `AppModel`:
  - standby phase is published;
  - `perception.request_frame` in IDLE starts the standby capture lease;
  - `standby.stateChanged` drives the Batch 1 autonomous wake;
  - `hermesKeyChanged()` restarts the daemon when idle (the key travels in the launch line), otherwise defers with a notice.
- Settings › Hermes & presence:
  - **"Local Hermes API Key (optional)"** masked field with Save / Clear; status shows "Saved in Keychain" / "From OPENDIVE_HERMES_API_KEY" / "Not set", never the key;
  - a new **Standby link** badge (Connected / Disconnected / Needs v1.4 daemon).

### Notes and proposals
1. In standby the daemon's capabilities are deliberately narrow (no `native_commands` / `post_action_push` / `roi_capture`) until the person's `session.start`. A `desktop_run_goal` from standby therefore runs with the basic tool set. If wider tools are wanted, the daemon could adopt the READY-advertised set on open.
2. The Hermes key is a launch-time secret, so changing it restarts the daemon when idle. A `session.config_update`-style live update would avoid the restart if Codex wants it.
3. **Not yet verified on-device:** a real Hermes CLI → `opendive-mcp` → standby app run (observe, then run_goal) with the signed bundle.

# Claude Code Handoff (`handoffs/claude.md`)

> **Agent:** Claude Code (`Opus 5.5`)
> **Owned Scope:** `app/**` and `handoffs/claude.md` ONLY. Do NOT edit `daemon/`, `SPEC.md`, `docs/IPC_CONTRACT.md`, or `mockups/`.
> **References:** Read `SPEC.md`, `docs/IPC_CONTRACT.md`, and inspect `mockups/index.html` (visual aesthetic & layout reference) before writing code.

---

## Mission Checklist
- [x] Scaffold `app/` as a native macOS SwiftPM project (`Package.swift`, macOS 14+ deployment target, bundle helper script to produce `OpenDive.app` with proper `Info.plist` usage descriptions for Screen Recording, Accessibility, Microphone)
- [x] Implement `AppDelegate`, Menu Bar status item + popover, Dock icon behavior, customizable global hotkey (`⌥ + Space` default), Keychain OpenRouter API key store (`com.opendive.openrouter`), and `DaemonSupervisor` (spawns `uv run --project ../daemon opendive-daemon --port 0 --token-stdin`, parses `OPENDIVE_READY`, maintains authenticated loopback WS + 2s heartbeat)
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
- **Status:** `M1–M6 APP SIDE CODE-COMPLETE` + live-test UX/audio fixes + AirPods restart-loop fix + safety-gate removal / takeover fixes + focus_app/action-execution fixes + multi-monitor/ultrawide capture, AirPods echo gating and working-status UI (see below) — compiles with 0 warnings (clean rebuild), 160/160 unit tests pass, live self-test on this 4-display Mac passes (incl. type_text into a native field). IPC verified end-to-end against a contract stand-in daemon. Not yet run against the real `daemon/` (it did not exist at time of writing), and on-device TCC-gated paths still need a manual pass (see "Not yet verified on-device").
- **Last Verified Command (2026-12-14, inside `app/`):**
  ```text
  $ swift build                      → Build complete!  (0 warnings, 0 errors)
  $ swift test                       → Executed 160 tests, with 0 failures (0 unexpected)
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

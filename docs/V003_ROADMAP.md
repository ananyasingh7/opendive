# OpenDive v0.0.3 Roadmap & Deferred Exploration Backlog

> **Status:** Active planning (2026-12-17).
> **Current Priority:** **Hermes Agent ↔ OpenDive Integration** (being designed & built first).
> **Deferred to Subsequent v0.0.3 Waves:** All items below, grounded in [v003_research_claude.md](../handoffs/v003_research_claude.md) and [v003_research_codex.md](../handoffs/v003_research_codex.md).

---

## Wave 0 (Active Focus): Hermes Agent ↔ OpenDive Integration
- Designing bidirectional integration between OpenDive (fast local voice + live visual desktop hands) and local Hermes Agent (`v1.0.3`, persistent memory, skills, cron, terminal/coding/research, messaging gateways).
- See active interview & spec in progress before implementation.

---

## Wave 1 (P0): Ambient Room Defense, OpenRouter Decisions & macOS 27.3 Readiness

### 1.1 Ambient Room Speech & False Activation Defense
- **Listening Window (App):** Hands-free auto-closes after **45 s** with no accepted command (falling earcon + HUD caption; configurable 15 s – 5 min or off).
- **Hard Presence Gates (App, 0 ms):**
  - Auto-close on screen lock / display sleep (`com.apple.screenIsLocked`, `screensDidSleepNotification`).
  - Auto-mute when another app is capturing mic audio (`kAudioProcessPropertyIsRunningInput`, catches Zoom/FaceTime/Meet calls) with `"On a call — mic paused"` HUD chip.
  - Soft HID-idle tightening (`CGEventSource.secondsSinceLastEventType`) when away from desk.
- **OpenRouter Decisions Directedness Gate (Daemon):**
  - Uses OpenRouter's `POST /api/v1/decisions` (**NVIDIA Nemotron 3.5 Decision 8B** or **TypeSafe Jev**, `$0.042/M` in, `$0` out) + deterministic screen-relevance overlap (current app/window/AX labels) **fail-closed** before starting or interrupting a task.
  - Uncertain utterances show a dim `"Run?"` chip instead of acting; stop words always bypass.
  - Only directed finals or stop words may `interrupt()` an in-flight task.
- **Audio & Hygiene Improvements:**
  - Hands-free Silero onset `0.30 → 0.50` (keep `0.30` under PTT); −55 dBFS heard-speech gate; noise-tag cleaner (`[BLANK_AUDIO]`, `(coughing)`, `♪`).
  - Trailing-word end-of-turn pause extension (+600 ms when interim ends in *"and / um / the"* — Altitude pattern).
  - Speaker-locked loudness feature for near-field filtering (CloudGlide pattern).
  - Guarded `VoiceProcessingIO` trial on Yeti-in + AirPods-out behind existing circuit breaker (enables macOS Voice Isolation).
  - Onboarding `"Shared room?"` toggle → PTT default + Yeti cardioid/gain tip.

### 1.2 macOS 27.3 Permission Compatibility (Urgent Before OS Update)
- Update permission copy, diagnostics, and Settings deep links for macOS 27.3's move of input-control permission from Accessibility to **"System & App Protection Override"** (spotted in Freefall `ControlPermission.swift`).

### 1.3 Safety & Control-Loop Hardening (From 7-Repo Clean-Room Study)
- **8-second post-stop action lockout** after user says "stop" / presses Esc+Esc (Mercury pattern — eliminates queued-click races).
- **Voice approvals strictly from user's own words after the question** (Mercury pattern).
- **Fail-closed frame hold** when AX cannot verify password/secure fields (Freefall pattern).
- **Pre-click perceptual-hash revalidation** to abort stale clicks if the screen changed mid-flight (CloudGlide pattern).
- **Injected-input +0.3 s grace window** on top of `CGEvent` userData tagging (Freefall pattern).
- **Click-effect distinction:** separate *"local area unchanged"* from *"whole screen unchanged"* (Opensky pattern — menus opening elsewhere count as success).

---

## Wave 2 (P1): Evidence-Backed Verification & Offline App Capability Compiler

### 2.1 Evidence-Backed Completion Verification (Fixes Round 3 Benchmark Gaps)
- Require task-specific observed evidence before `task_complete` (never trust raw action receipts alone):
  - **Calculator (`calc-recover`):** Read back AX display against expression result before pressing `=`/Return again.
  - **TextEdit (`textedit-save-copy`):** Verify destination path, exact content, and preserved original file bytes; strengthen `⌘⇧G` folder verification.
  - **Freeform:** Verify post-action contrast, bounds, common hub, and hand angles for clocks; add `⌘D` duplicate workflow + Size inspector preference for repeated-shape layouts.
- Fix `runner.py` TextEdit wait-for-exit launch race (`open error -600`) and declare `jsonschema` explicitly in `daemon/pyproject.toml` dev group.

### 2.2 Offline App Capability Compiler (Tier-1 Native + Optional Tier-2 REA)
- **Tier 1 (Default, ~100 ms full scan across all installed apps, zero external dependencies):**
  - Native Swift scanner indexing `Info.plist`, `.sdef` AppleScript dictionaries (25 scriptable apps measured on this Mac), `Metadata.appintents` (239 actions across 29 apps, incl. Freeform's 24 intents & Notes's 51 intents), URL schemes (77 apps), `NSUserKeyEquivalents`, and cached live v1.3 `menu_bar` trees.
  - Writes compact `≤2 KB` capability summaries to `~/Library/Application Support/OpenDive/app_profiles/<bundle_id>@<version>.json` and injects the active app's card into planner context.
  - Spoken-name app resolver (*"VS Code"* → `Visual Studio Code.app`, CloudGlide pattern).
- **Tier 2 (Opt-in, Offline Only — REA `rea.tools`):**
  - Run offline via Claude Code + REA skill for 3–6 daily **Electron apps** (Discord, Linear, Obsidian, VS Code, Slack, Notion) to compile human-reviewed **Skill Cards** (command-palette IDs, shortcuts, deep-link URLs, AX quirks), hash-keyed to app/ASAR version.
  - Optional **AgentEnv** bundles for deterministic web evaluation sandboxes.
  - Never run REA at runtime or on Apple native system binaries.

### 2.3 OpenRouter Decisions Router & AX Candidate Selector
- Evaluate OpenRouter Decisions (`POST /api/v1/decisions` — Nemotron 3.5 Decision 8B / Jev) in shadow mode for:
  1. Fast Tier-0 routing (instant local command vs AX reflex vs Hermes background job vs DeepSeek VLM).
  2. Ambiguous AX candidate selection (30–60 similar buttons like repeated *"Edit"*).
  3. Optional experimental Jev image `box` test on sanitized UI crops.
- Promote from shadow only if measured coverage & accuracy improve end-to-end latency with zero regression on `36/36` cross-app, `20/20` reactive, and 35-task outcomes suites.

---

## Wave 3 (P2 / Optional Research): Opt-In Voice Layers & Motor Experiments
- **Opt-in "Only my voice" (Speaker Verification):** Local **CAM++** (`sherpa-onnx`) or **ECAPA-TDNN** (`torch`, already in daemon), per-device enrollment (Yeti vs AirPods), runs in parallel with Whisper (~0 ms added latency), uncertain band shows `"Run?"` chip.
- **Opt-in "Hey Dive" Wake Word:** `sherpa-onnx` KWS prototype → self-trained `openWakeWord` model, 15 s follow-up window.
- **Live Barge-In Tuning:** Calibrate `BargeInDetector` thresholds live on physical Yeti + AirPods setup.
- **Optional No-Key CLI Providers:** Warm `claude -p --tools ""` or ACP stdio provider (Altitude / CloudGlide pattern).
- **`SteelmanLabs/Dexter-1-0.8B` Research Spike (Conditional):** Prediction-only replay on hard Freeform handle-drag frames first; only consider native motor trial if M4 Max timing drops well below current 700+ ms MLX cadence and beats existing `1.4–2.5 pt` precision ROI + `mouse_path` with zero unreleased buttons.
- **Local `Qwen3.5-0.8B / 2B` MLX Decision Backup:** Optional fully offline fallback if user ever wants zero cloud calls for directedness/routing.
- **Sync `SPEC.md`** with shipped v0.0.2 / v1.3 / v0.0.3 behavior.

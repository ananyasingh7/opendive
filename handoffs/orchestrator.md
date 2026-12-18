# Orchestrator Handoff (`handoffs/orchestrator.md`)

> **Role:** Supervising Architect & Integrator (Antigravity)
> **Owns:** `SPEC.md`, `docs/IPC_CONTRACT.md`, `mockups/index.html`, `Makefile`, `handoffs/orchestrator.md`, and cross-agent integration/verification.
> **Workers:**
> - **Codex (`GPT-6.3-Astra high`)** → owns `daemon/` and `handoffs/codex.md`
> - **Claude Code (`Opus 5.5`)** → owns `app/` and `handoffs/claude.md`

---

## Current Phase
- [x] Finalized technical specification (`SPEC.md`)
- [x] Built & validated interactive HTML prototype (`mockups/index.html`)
- [x] Froze shared loopback IPC & wire contract (`docs/IPC_CONTRACT.md`)
- [x] Initialized per-agent handoff logs (`handoffs/orchestrator.md`, `handoffs/codex.md`, `handoffs/claude.md`)
- [x] Codex completes `daemon/` (Python `uv` backend, OpenRouter harness, safety classifier, MLX voice stack, pytest suite)
- [x] Claude Code completes `app/` (Swift/SwiftUI `OpenDive.app`, ScreenCaptureKit + AX + Redactor, magic-tagged CGEvent + takeover EventTap, VoiceProcessingIO AEC, OverlayWindow, Floating Pill/Drawer/Onboarding/Settings)
- [x] Orchestrator reconciles any contract proposals, writes root `Makefile`, runs end-to-end integration test between `OpenDive.app` and `opendive-daemon`

## File Ownership Boundaries (Zero-Conflict Rule)
| Path | Owner |
|---|---|
| `SPEC.md`, `docs/IPC_CONTRACT.md`, `mockups/`, `Makefile`, `handoffs/orchestrator.md` | Orchestrator |
| `daemon/**`, `handoffs/codex.md` | Codex |
| `app/**`, `handoffs/claude.md` | Claude Code |

## Integration Watchlist
- Verify `OPENDIVE_READY {"host":"127.0.0.1","port":...,"protocol_version":1}` stdout parsing matches identically in Swift `DaemonSupervisor` and Python `main.py`.
- Verify big-endian 4-byte binary header `[channel: uint8, flags: uint8, seq: uint16 BE]` + channel `0x03` `[frame_id_len: uint8][frame_id_utf8][image_bytes]` matches byte-for-byte.
- Verify `0x4F50454E44495645` synthetic `CGEvent` user-data tagging prevents false mouse-takeover pauses.
- Verify `Guide` mode hard-blocks all `CGEvent` actions in BOTH daemon safety router AND Swift input executor.
- Verify OpenRouter `deepseek/deepseek-v4.1-flash-1214` streaming tool execution + `provider: { sort: "latency", require_parameters: true }` + pinned `<session_state>` tail block.

## Orchestration Log
- **2026-12-14 15:36:** Created frozen `docs/IPC_CONTRACT.md` and initialized all three `handoffs/*.md` files. Ready to dispatch Codex and Claude Code and supervise their Rex panes.
- **2026-12-14 15:39:** Attached via `rex` to session `session:01a23ef3-6e59-7d81-acd7-b95b71722a2d` (`opendive-macos-app`), active window `window:01a27616-08d9-74fd-a202-e60a249e6271`:
  - Codex pane: `block:01a27620-f881-760e-9334-6534576c11cb` (actively scaffolding `daemon/`)
  - Claude Code pane: `block:01a27621-031c-7591-a538-62bbd154015d` (actively scaffolding `app/`)
- **2026-12-14 15:40:** First supervision check:
  - Codex: `uv sync` passed on Python 3.12.14, MLX & Silero import OK, protocol + binary codec + launch server done; wiring state machine & risk gates. Logged 3 non-breaking contract conventions (all compatible with `IPC_CONTRACT.md` v1):
    1. Diagram origin defaults from first node; Swift lays out `nodes`/`edges`.
    2. Spend cap pause transitions to `PAUSED_USER_TAKEOVER` + `safety` transcript entry; resume via `session.config_update` (`spend_cap_usd`) + `session.resume`.
    3. Swift dismisses any active safety HUD on leaving `COUNTDOWN_BUFFER` / `AWAITING_CONFIRMATION`; `action.result` sends per-action or cumulative `completed_count`.
  - Claude Code: Actively writing Swift files (13.5k tokens generated so far). Note: non-blocking `swift-lsp` plugin prompt visible in TUI; will leave untouched while Claude is generating.
- **2026-12-14 16:05:** Integration & Verification COMPLETE:
  - **Codex (`daemon/`):** 9/9 items done. `uv run --project daemon pytest -q` → **70/70 passed** (5.89s). `ruff format --check`, `ruff check`, `uv lock --check` all passed.
  - **Claude Code (`app/`):** 10/10 items done. `cd app && swift test` → **73/73 passed** (0.069s). Release bundle `app/build/OpenDive.app` built & ad-hoc signed with 0 compiler warnings; SwiftUI visual previews rendered & inspected against `mockups/index.html`.
  - **Cross-Boundary Seam Audit (all 6 seams verified compatible with zero code conflicts):**
    1. Telemetry totals: daemon sends cumulative `self.totals`, matching app's `telemetry.merge()`.
    2. User transcripts: daemon emits `transcript.append {role: "user"}` on final STT utterances, matching app drawer behavior.
    3. Safety HUD dismissal: app dismisses active HUD + clears `safety-*` annotations whenever leaving `COUNTDOWN_BUFFER`/`AWAITING_CONFIRMATION`.
    4. Action batch results: daemon accepts both per-action and single-result-per-batch `completed_count`.
    5. PTT: daemon handles `ptt_active` transitions (`True` → barge-in, `False` → voice flush) + `0x01` flag flush.
    6. Frame pairing & format: daemon pairs binary `0x03` + `perception.frame_meta` in arrival order; JPEG fallback (`image/jpeg`) when macOS ImageIO lacks WebP encoding is fully accepted by contract and OpenRouter.
  - **Live End-to-End Smoke Test:** Launched real `app/build/OpenDive.app` against real `daemon/` → spawned `uv run --project daemon opendive-daemon --port 0 --token-stdin`, completed `OPENDIVE_READY` + authenticated WebSocket + 3.5s heartbeat window cleanly, terminated with zero stray processes on SIGTERM.
  - **Root `Makefile` created:** `make setup`, `make build-app`, `make run`, `make test`, `make lint`, `make previews`.
  - **Remaining manual on-device checks (requires macOS TCC grants):** Grant Screen Recording, Accessibility, and Microphone in OpenDive's onboarding sheet, save your OpenRouter API key to Keychain, download MLX voice weights (`whisper-large-v3-turbo` + `Kokoro-82M`), and test live Act/Guide sessions, hardware AEC barge-in, physical mouse takeover, and `Esc`+`Esc` kill.

- **2026-12-14 18:12 — AirPods TTS Loop, Latency/Reasoning Leak & 4-Monitor Ultrawide Calendar Fix:**
  - Root-caused and fixed all three failures across `daemon/` (Codex) and `app/` (Claude Code), plus cross-monitor seam alignment (Proposal #13):
    1. **Voice loop & 6 ms action aborts:** Removed raw-content speech leak & infinite `speak`-only observe loop in `daemon/`; added double-layer echo protection (`TTSEchoGate` in `app/` zeroing mic PCM during `.dataPlayedBack` + 300 ms tail when `aec=false`, plus `daemon/` 24 kHz playback duration + 450 ms tail + 3 s speech-onset replay similarity guard).
    2. **8–15 s lag & *"user is saying create an event"*:** Disabled `reasoning` in both OpenRouter profiles (live benchmark: `4.55 s / 369 reasoning tokens` → `0.82–1.06 s / 0 tokens`), blocked raw `content`/`reasoning`/`reasoning_details` from TTS/drawer, added `VoiceCaption.working(status:heard:)` + pill spinner + live action labels, and persisted daemon `INFO` logs to OSLog `com.opendive.app:daemon`.
    3. **4-monitor / `5120×1440` ultrawide Calendar failure:** Added 16:9 `2560×1440` frontmost-window viewport capture (`1440×810` instead of unreadable `1440×405`), realistic click timing, Calendar shortcut/fresh-frame guidance, and non-interrupting mid-turn display follow (`Proposal #13`) across both `daemon/` and `app/`.
  - **Verification:** `daemon` **124/124** pytest + live OpenRouter/Silero/Whisper/Kokoro Calendar runs (1.14–2.35 s/req, 495–584 ms Whisper, echoes suppressed); `app` **138/138** Swift tests (0 warnings) + signed `"Terminal Local Signing"` bundle + signed in-app `--live-selftest` passing across all 4 displays (`KA242Y`, `XV271U M3`, `DELL U2520DR`, `Odyssey G91SD`), `focus_app Calendar` (36 ms), `1440×810` viewport, 9/9 AX round-trip, and `⌘N`. Relaunched `OpenDive.app` (`PID 85748`) + `opendive-daemon` (`PID 85753`).

- **2026-12-14 21:50 — Round 2 Live Fixes (Minimize-All Guard, Viewport Popover Stability, Per-Keystroke `type_text`, Richer AX, Voice Pauses, Step Budget & Calendar/Messages Planning):**
  - Root-caused all 4 issues from live OSLog telemetry (`PID 85748` & `PID 63740`) and fixed across `daemon/` (Codex) and `app/` (Claude Code):
    1. **Minimizing every window (`cmd+option+m`):** Blocked unrequested window shortcuts (`cmd+option+m`, `cmd+m`, `cmd+h`, `cmd+option+h`, `cmd+q`, `cmd+option+w`) in `daemon/` unless explicitly asked, plus explicit prompt guardrails; rejected malformed multi-key sequences (`right+right+down`) in both `daemon/` and `app/`.
    2. **Clicking outside Calendar/Messages & losing context:** Fixed `WindowLookup` & `CaptureViewport` in `app/` to anchor to the main window (plus minimal shift for popovers/sheets) instead of jumping 556 px onto a `323×570` popover; verified `pixelCrop` CIImage Y-flip on negative-Y displays; added focus-loss & stuck-loop recovery hints + hard 18-action per-turn cap in `daemon/`.
    3. **Calendar wrong date & Messages typing failure:** Fixed `typeUnicode` in `app/` (was packing 16 chars/event with 0 ms delay) to real per-character US-ANSI keycodes + Shift + explicit modifier clearing + pacing; expanded `AXSnapshotter` budget to 45 ms with input-first ranking and popover/sheet coverage (live: 59 Calendar elements incl. `"Add Event"`, 27 Messages elements incl. `"To:"`, `"Search"`, `"Message"`); updated Calendar/Messages prompt workflows and enabled selective `reasoning: minimal` for Calendar grid steps (4/4 vs 2/4 accuracy in 24-trial OpenRouter benchmark).
    4. **Voice cutting off slow/fast speech:** Restored 950–1250 ms Normal / 750 ms Fastest silence endpointing, 1.2 s pre-roll, early-turn continuation merging, 352 ms sustained-speech barge-in threshold, and Whisper macOS command vocabulary prompt (verified live with 850 ms pause).
  - **Verification:** `daemon` **156/156** pytest + ruff + live OpenRouter/Whisper Calendar & Messages runs; `app` **152/152** Swift tests (0 warnings) + signed `"Terminal Local Signing"` + live `--live-selftest` passing (all 4 displays, 78-char `type_text` normal/fastest/clear_first exact match, `right+right+down` error rejection, 56/56 Calendar AX round-trip, Calendar & Messages AX surveys). Relaunched `OpenDive.app` (`PID 36127`) + `opendive-daemon` (`PID 36133`).

- **2026-12-14 22:29 — Full Local Flight Recorder (`~/.local/share/opendive/logs/`):**
  - Defaulted `local_text_log` / Full Local Debug Logging to **ON** across both `daemon/` (Codex) and `app/` (Claude Code), writing owner-only (`0700`/`0600`) non-blocking local logs with 25-session pruning and strict redaction of API keys & IPC Bearer tokens:
    - **Daemon (`daemon/src/opendive_daemon/recorder.py`):** Per-session folder `<timestamp>_<session_id>/` (+ `latest-daemon` symlink) with `daemon.jsonl` (full WS envelopes, VAD/echo-gate/barge-in/continuation, full Whisper transcripts, full OpenRouter requests/responses/reasoning/tool args/usage/cost, guards & recovery hints), `frames/` (exact JPEG/WebP images + full `*.meta.json` with complete AX tree), and `audio/` (playable 16 kHz user & 24 kHz TTS `.wav` clips). **167/167** pytest + ruff passed.
    - **App (`app/Sources/OpenDiveCore/Logging/FlightRecorder.swift`):** `app/<timestamp>_pid<pid>.jsonl` (+ `latest-app.jsonl` symlink) capturing lifecycle, daemon stderr, IPC, display catalog, `CaptureViewport`, `ScreenCapture`, full `AXSnapshotter` trees, full `action.execute` payloads (incl. typed text, chords, global coords, window under cursor, `focus_app`), `CGEventTap` takeovers, `AudioEngine`/`TTSEchoGate`, and Settings UI **Open Logs Folder** / **Clear Logs** / disk size. **160/160** Swift tests + live self-test passed; signed `"Terminal Local Signing"`.
  - Relaunched `OpenDive.app` (`PID 88779`) + `opendive-daemon` (`PID 88783`) and verified live `latest-app.jsonl` creation.

- **2026-12-14 23:53 — Performance & Intelligence Hill-Climb (Phase 1 Baseline + IPC v1.1 + Phase 2 Redesign):**
  - Locked backward-compatible IPC v1.1 in `docs/IPC_CONTRACT.md` (`capabilities` negotiation on `OPENDIVE_READY` & `session.start`: `post_action_push`, `roi_capture`, `frame_timing`, `reactive_reflex`).
  - **Codex (`daemon/`, Items 1–3 complete, cleanly paused at 4% 5h limit until 2:39 AM ET reset for Item 4 `reactive_click`):**
    - Fixed HTTP/1.1 keep-alive connection leak (bounded SSE tail drain + 30 s reuse + background HEAD warmup) → **8/8 (100%) TCP/TLS reuse** (vs 0/6 baseline; **−107 ms** median tool latency in 8-trial transport sweep); added `orjson`.
    - Implemented v1.1 `post_action_push` + `roi_capture` (`inspect_region` tool) + `frame_timing` telemetry; tuned defaults to Normal `1024/Q65` & Fastest `768/Q65` → Normal payload `131 KB / 7,202 tok → 89.9 KB / 6,351 tok` (**−31.4% B**), Fastest `97.3 KB / 6,992 tok → 66.0 KB / 6,207 tok` (**−32.2% B**), AX text `2,703 → 1,013 B` (**−62.5%**), Guide turn-20 `509 KB → 163.6 KB` (**−67.9%**), simulated ACK→frame `155.1 → 0.77 ms` (Normal) / `53.1 → 0.90 ms` (Fastest).
    - **178/178** pytest + Ruff clean. Advertises `["post_action_push", "roi_capture", "frame_timing"]` until `reactive_reflex` lands post-reset.
  - **Claude Code (`app/`, all 8 Phase 2 items complete):**
    - 60 fps `SCStream` + viewport `sourceRect` (**−49%** stream buffer `29.5 → 14.2 MB`) + `min(displayTime, receivedNs)` freshness clock.
    - One-pass `vImage` crop+scale+redaction+JPEG (`11.0 → 2.83 ms`, **−74%**) + parallel `AX ∥ windows ∥ encode` (`16.5 → 3.82–4.78 ms`, **−71–77%**).
    - Change-triggered `post_action_push` (`160/579 ms → 46–51/120 ms`, static screen `35.0/35.6 ms`, zero 425 ms timeouts).
    - Zero-fat `ActionExecutor`: Fastest `mouse_click` `115 → 9.8 ms` (**−91%**), `key_press` `29.7 → 6.6 ms`, `mouse_move` `53 → 0.83 ms`, Normal `mouse_click` `269 → 173 ms`; live 15/15 `NSButton` + 5/5 double-click + 20/20 key repeat verified.
    - AX upgrades: 0-window fast path (`36–41 ms → 0.2–1.4 ms`, **−97%**), `AXManualAccessibility` on Chromium/Electron/CEF (**Spotify `3 → 120` elements!**).
    - Production `ReactiveTargetEngine` (`color_blob`, `diff_centroid`, `template_match`, Vision `text_match`, `ax_appear`, `HumanOverrideTap` armed, Guide blocked, hard caps): measured live arena **`18.9–20.2 ms` p50 / `27–29.6 ms` p95, `100%` hits (40/40), `2,405` clicks/min observed (`3,030–3,163` cpm bound)** — crushing Skydive Fastest (`178 ms / 322 cpm`) and the `≤150 ms / 350+ cpm` target!
    - **197/197** Swift tests (0 warnings) + signed `"Terminal Local Signing"` release bundle + `--live-selftest` passing.
  - **Next:** Phase 3 (`app/` further hill-climb on Normal click / `type_text` / hardware JPEG / all-5 reactive modes arena / live Swift↔Python v1.1 wire integration test with Claude Code), then Codex post-2:39 AM ET reset for Item 4 (`reactive_click` daemon tool) + live DeepSeek-orchestrated reactive & arbitrary-app benchmark suite!

- **2026-12-15 00:17 — Phase 3 `app/` Code-Only Hill-Climb + Live Swift↔Python v1.1 Integration (`Claude Code`):**
  - **15/15 live `--v11-integration` checks PASSED** against the real unmodified Python `opendive-daemon` (using a local scripted OpenRouter stand-in): verified `OPENDIVE_READY` capability negotiation, `session.start` strict Pydantic validation, full frame + `roi` (`include_ax: false`) correlation, and `post_action_push` (`action.result` before pushed frame, zero fallback, `timing` + `settle_ms` + `settled`). Caught and fixed a real `wait`-only batch `settle_ms` bug (`lastInputNs = 0`).
  - **VideoToolbox hardware JPEG (`HardwareJPEGEncoder`):** `1024/Q65` encode `1.74 → 1.01 ms` (**−42%**, same bytes), `768/Q65` `0.91 → 0.77 ms`; automatically engaged for `q63–67` (covers both Normal & Fastest defaults), ImageIO elsewhere.
  - **All 5 reactive detectors optimized (offline release benchmarks, full `2589×1440` viewport):** `diff_centroid` **1.00 ms**, `template_match` 3-level pyramid **1.39 ms** (≤6 px accuracy), `color_blob` **1.72 ms**, `text_match` Apple Vision `.fast` **12.8 ms p50** (214 ms cold start removed via startup warmup), `ax_appear` upgraded to **event-driven `AXObserver`** (50 ms poll fallback).
  - **Pacing tightened (pending live verification):** Normal click `55 + 8 + 12 ms` (target `~75–85 ms`), Normal `type_text` `~7 ms/char`, Fastest `type_text` `~4 ms/char` with ≥40-char ASCII clipboard-paste crossover.
  - **SecurityAgent Safety Guard (production fix):** Added `InputPolicy.protectedFrontmostBundles` (`SecurityAgent`, `loginwindow`, `coreautha`, `LocalAuthentication`, `ScreenSaverEngine`) so `ActionExecutor` refuses all synthetic input whenever a system auth dialog is frontmost.
  - **Status:** **203/203** Swift tests (0 warnings) + **178/178** daemon tests = **381/381 passing**. Paused live `--live-selftest`, `--perf-bench` (5-mode arena + live VT/pacing), and `./scripts/bundle.sh release` signing until the user handles the `SecurityAgent` Keychain prompt on screen; **Codex** paused until **2:39 AM ET** reset (auto-wakeup scheduled at 2:42 AM ET for Item 4 `reactive_click` + end-to-end DeepSeek benchmarks).

- **2026-12-15 02:49 — Daemon Phase 2 Final (`reactive_click` + Full IPC v1.1 + Goal-Matched AX, `Codex`):**
  - Resumed automatically after 2:39 AM ET reset and completed Priorities 4 & 5:
    - Implemented `reactive_click` tool (ACT mode only, all 5 reflex modes validated, 300 actions / 60 s caps, stale focus/secure/destructive-chord rejection, barge-in/override/stop cancel, `reactive.event` + `reactive.ended` + `reactive_end` verification frame). Advertises all 4 v1.1 capabilities (`post_action_push`, `roi_capture`, `frame_timing`, `reactive_reflex`).
    - Compiled actual Swift `Messages.swift` + `MessagesV11.swift` in daemon tests to prove exact wire round-trip across legacy actions, `capture_after`, `roi`, `reactive.start`, and `reactive.cancel`.
    - Compact grouped AX + goal-matched unique-control pinning shrank AX text **2,703 → 618 B** (`1,191 → 301` tokens, **3.96× smaller**); 15/17 exact Calendar target hits with AX (0/3 without); **49/49 (100%) live TCP/TLS reuse** across all Phase 2 OpenRouter calls; simulated ACK→frame **0.80 ms** Normal / **0.68 ms** Fastest.
    - **Key Phase 3 finding:** Tool schemas now dominate **~5,787 of 7,362 input tokens (78% of prompt!)**, including `+1,155` tokens added by verbose `inspect_region` + `reactive_click` schemas.
  - **Status:** **206/206** daemon tests + Ruff clean + **203/203** Swift tests = **409/409 passing**.

- **2026-12-15 03:10 — Phase 3 (`daemon/` Token Diet + 8-Paradigm Cross-App Intelligence + Voice Hill-Climb) & Phase 4 (`app/` Zero-Alloc Hot Paths + Cross-Language Wire Test + Audio Polish):**
  - **Codex (`daemon/` Phase 3 — 219/219 pytest + Ruff clean, 45% 5h limit remaining):**
    - **Tool-schema token diet:** Removed all 6 Guide overlay tools from Act mode and removed 8× inner schema duplication from `batch_actions`, cutting Act tool tokens **`5,789 → 1,719` (−70.3%!)** (`batch_actions` `1,690 → 139`, `reactive_click` `1,002 → 450`). Calendar input tokens dropped **`7,362 → 3,212` (−56.4%)**; cross-app median input tokens **`7,148 → 2,980.5` (−58.3%)** and median body bytes **`48.3 → 36.9 KB` (−23.7%)**.
    - **8-paradigm cross-app accuracy (`daemon/benchmarks/cross_app.py`, 36 shuffled pairs):** Jumped from **`24/36` (66.7%) → `35/36` (97.2%!!)** with zero task regressions (`allow`, `batch`, `scroll`, `send` all `0/2 → 2/2`); median TTFT **`439.2 → 386.3 ms` (−53 ms)**, median complete tool **`556.3 → 513.7 ms` (−42.6 ms)**.
    - **Voice pipeline replay (real local Apple Silicon MLX workers):** Silent worker warmup cut first Silero packet **`18.4 → 0.50 ms` (36× faster)**; speculative Whisper during trailing silence cut post-endpoint STT wait from **`519 → 0.05 ms` (Normal)** and **`517 → 131 ms` (Fastest)** with unfinished-phrase grace hold preserving 6/6 commands including the 850 ms pause; streaming clause Kokoro TTS cut two-clause time-to-first-audio **`150 → 51 ms` (−66%)**.
  - **Claude Code (`app/` Phase 4 code-only — 236/236 Swift tests, 0 warnings; zero live input / zero signing while `SecurityAgent` waits):**
    - **Hot-path optimization (300-iter release bench):** `2589×1440 → 1024` + VideoToolbox Q65 **`2.13/2.66 → 1.72/2.09 ms`** (p50/p99, **6.4× faster than Phase 1's 11.0 ms!**); `768` + VT Q65 **`1.41 ms`**; `color_blob` full viewport **`1.77 → 0.76 ms` (−57%)**; `diff_centroid` **`0.89 ms`**, `template_match` **`1.33 ms`** (0 allocs via `DetectorScratch`); thumbnail **`0.028 ms`**, diff gate MSE **`0.041 ms` (−51%)**; `BufferPool` (`OSAllocatedUnfairLock`, 16 MB cap).
    - **Audio/TTS hot path:** `MicResampler` **`11 µs, 3–5 allocs → 1.7 µs, 0 allocs` (−85%)** bit-identical across 7 tap formats; single-copy TTS decode **`−45%`**; Bluetooth latency-aware `TTSEchoGate` tail (`max(0.3s, presentationLatency + 0.15s)`).
    - **Headless cross-language wire test (`ReactiveWireDaemonTests`)** in `swift test` validates Swift payloads against real Python `opendive_daemon.protocol.parse` (all 5 modes, all 11 end reasons, `reactive.cancel`, `reactive_end`, negative controls). Reconciled Proposal #18 (`session_stop` added to `docs/IPC_CONTRACT.md` `reactive.ended.reason`).
    - **SecurityAgent hardening:** Closed `reflexClick`/`reflexKey` gap + added latching `LiveInputGate` across all `--live-selftest` / `--perf-bench` steps and `DirectClicker`.
  - **Status:** **455/455 tests passing** (**219** daemon + **236** Swift). Ready for user to dismiss `SecurityAgent` Keychain dialog so Claude Code can re-sign `OpenDive.app` (`./scripts/bundle.sh release`) and run final live `--v11-integration` (all 4 capabilities incl. `reactive_reflex`), `--live-selftest`, and `--perf-bench` (5-mode reactive arena + live VT/pacing/paste crossover).

- **2026-12-15 10:34 — Final Live Verification, 100% Cross-App & 100% 5-Mode Reactive Arena (`Claude Code` + `Codex`):**
  - **Codex (`daemon/` Phase 4 — 235/235 pytest + Ruff clean across 41 files):**
    - Closed the final Finder rename miss and verified Guide annotations + all 5 `reactive_click` planning modes + static one-shot controls (`daemon/benchmarks/reactive_plan.py`): **36/36 (100%)** cross-app first-turn decisions (median 2,950 input tokens) and **20/20 (100%)** reactive (10/10) + Guide (4/4) + static controls (4/4) + Finder (2/2). Total Phase 4 OpenRouter spend `$0.01839`.
  - **Claude Code (`app/` Final Live Verification — 240/240 Swift tests, 0 warnings, signed `Terminal Local Signing`):**
    - **`--v11-integration` (real unmodified Python `opendive-daemon`):** **23/23 PASS** across all 4 capabilities (`post_action_push`, `roi_capture`, `frame_timing`, `reactive_reflex` dry-run + `reactive_end` verification frame).
    - **`--live-selftest`:** **30/30 PASS** (60/60 Calendar AX round-trip, 0 misses; added `KeyboardFocusGuard` so test harnesses never leak keystrokes to background apps).
    - **Live `--perf-bench` (real M4 Max frames & native arena):**
      - VideoToolbox `1024 Q65`: **2.30 / 2.53 / 2.65 ms** (p50/p95/p99), 88.3 KB, **200/200 `BufferPool` hits** (after LRU eviction fix); `VT 768 Q65`: **2.00 / 2.17 / 2.20 ms**, 56.0 KB, **200/200 hits**; parallel pipeline **3.56 ms** p50 (vs 13.7 ms sequential).
      - Live pacing: Normal click **81.7 / 88.2 / 91.7 ms** (down from 241 ms); Fastest click **16.1 ms** (at raw 16.0 ms OS floor); `type_text` 25 chars Normal **174 ms** (7.0 ms/char) / Fastest **81 ms** (3.2 ms/char); 45-char Fastest **pasted 131 ms** (clipboard restored).
      - **All 5 `ReactiveTargetEngine` modes live (100% hits, 0 extra clicks, 0 off-target, 144/144 over 3 consecutive runs):** `color_blob` rapid **22.1 / 29.0 ms (2,413 cpm observed)**, single/cued/16px **17.1–20.5 ms**; `ax_appear` **18.0 / 45.0 ms (3,772 cpm bound)**; `diff_centroid` **20.1 / 28.4 ms (2,830 cpm bound)**; `template_match` **22.3 / 33.4 ms (2,610 cpm bound)**; Vision `text_match` **29.2 / 91.9 ms (max ≤95 ms, 1,656 cpm bound)**.
    - Fixed 5 real bugs uncovered live: 100 ms wall-clock stale floor at 120 fps, `diff_centroid` background-reversion filter & connected-component clustering, `text_match` static-screen tick rescan, `BufferPool` LRU eviction, and `KeyboardFocusGuard` + Proposal #18 `ReactiveEndReason.sessionStop`.
  - **Status:** **475/475 tests green** (`235` daemon + `240` Swift), signed release `OpenDive.app` verified & relaunched.

- **2026-12-15 18:50 — v1.3 General App Understanding, ChatGPT Collision Fix, Zero-Silent-Stop HUD & Aggressive Outcomes Benchmarks (Checkpoint Before Post-Reset Round 2 Daemon Polish):**
  - **IPC Contract v1.3 locked (`docs/IPC_CONTRACT.md` + `docs/ipc-schema.v1.json`):** Added backward-compatible capabilities `turn_outcomes`, `app_introspection` (`menu_bar`, `ax_subtree`, `visual_ocr`), and `native_commands` (`menu_select`, `ax_action`, `mouse_path`) with 0 ms / 0 B added to ordinary clicks/frames.
  - **Root Causes Diagnosed & Fixed:**
    1. **ChatGPT picking up speech:** Confirmed `com.openai.chat` claims `⌥Space` (`KeyboardShortcuts_toggleLauncher`) — identical to OpenDive's old default. Moved default shortcut to `⌥⇧Space` (0 conflicts verified live), added startup/Settings conflict detector (ChatGPT, Raycast, Alfred, Claude, macOS symbolic hotkeys), JSONL hotkey registration logging, and `session/start` trigger logging.
    2. **Silent stops with no explanation:** Fixed `AppModel` discarding `state.changed.reason` and `VoiceCaptionTracker` hiding muted replies/questions (`needsYou`, `stopped`, distinct Orb pulses/alerts); added universal daemon `outcomes.py` + `turn.outcome`; caught/retried `ssl.SSLError`/`OSError` (action-safe retry); added Whisper low-RMS phantom-turn gate (`-47 dBFS` clip blocked, 0/8 false blocks on real speech).
    3. **General App Understanding & Discovery:** Added isolated on-demand Swift introspection (`menu_bar` 119.7 ms, `ax_subtree` 10.1 ms, Apple Vision `visual_ocr` 274.5 ms) + native execution (`menu_select`, `ax_action`, `mouse_path`); tightened ultrawide target-window viewport framing; upgraded `mouse_drag`/`mouse_path` with AppKit handle-drag timing (`hover → hold → delta-tagged drags → settle → up`); fixed `SettingsStore` CLI bool launch-arg parsing.
  - **Aggressive Outcomes Benchmark Suite (`daemon/benchmarks/outcomes/`, 35 tasks: 15 Freeform + 20 Multi-App, deterministic CV clock/geometry/diagram graders + app state graders):**
    - Automated gates: **`936 / 936`** tests (`605/605` daemon `pytest`, `ruff` clean across 71 files; `331/331` Swift `OpenDiveCoreTests`, 0 warnings; `34/34` live v1.3 Swift↔Python integration; `36/36` cross-app & `20/20` reactive preserved; signed `Terminal Local Signing`).
    - **Round 1 Live Results (`--no-skills`, 18 live tasks, `$0.206` total, `/tmp/live-bench-round1.md`):** Finder `3/4` (`nested`/`rename`/`move` ✅, `sort` 0.83), Calculator `2/2` runnable ✅, Freeform Basic `2/5` (`circle` ✅, `centered-text` ✅, `blue-rectangle` 0.87, `diagonal-line` 0.83, `aligned-shapes` 0.20), Freeform Clocks `0/2` (`0.23`/`0.19`, both honestly reported incomplete), TextEdit `0/4`.
  - **Queued for Post-Reset Round 2 Daemon Hill-Climb (Claude resets 10:20 PM ET; Codex resets 10:29 PM ET):**
    1. **Opus Proposal 23 (dominant Freeform coordinate bug):** Round 1 drag forensics proved DeepSeek sent pixel `y` (`403` on a `1024×730` image) as normalized `y` (missing handles by ~118 pt!). Explicitly give per-frame aspect/axis reminder (`image W×H; x=0..1000 left→right, y=0..1000 top→bottom with y=500 exact vertical center`) or convert pixel coords in daemon; prefer `inspect_ui` + `ax_action(set_value)` on Arrange Size fields for resizing.
    2. **Recoverable streaming batch `ValueError`:** Sonnet reproduced live (`1/8` replays hit `ValueError: Duplicate batch field`, killing `textedit-replace`/`bullets`). Catch & recover instead of fatal `model_error`.
    3. **Exclude read-only discovery from `no_progress`:** Fixes `textedit-save-copy` aborting after 6 read-only inspections.
    4. **Fix 54-action progress-gated budget checkpoints** on complex multi-part creative tasks (`freeform-clock`, `freeform-clock-time`).
    5. **General macOS prompt discipline:** `⌘⇧G` in Save sheets, checking active Drawing vs Selection tool before canvas drags, dismissing "What's New" popovers, visual verification before `task_complete`.
    6. **Rerun Live Benchmark Round 2** (Freeform Basic + Clocks + TextEdit + Finder + Calculator) and push `v0.0.3` once targets pass!


---

## v0.0.3 — Unified OpenDive ↔ Hermes Architecture Build (2026-12-18)

- **Baseline checkpoint commit:** `cc13976` (verified IPC v1.3 + v0.0.3 docs & interactive mockups `mockups/hermes-v003.html`, `mockups/architecture-v003.html`).
- **3-Agent Parallel Build (zero file overlap):**
  - **Gemini Helium (`docs/`, `mcp_server.py`, `scripts/setup_hermes_bridge.py`, `handoffs/helium.md`):**
    - Locked backward-compatible **IPC v1.4** (`hermes_bridge`, `mcp_broker`, `job.update`/`job.cancel`/`job.steer`/`hermes.status`/`presence.update`, `0600` Unix socket NDJSON contract).
    - Built zero-dependency stdio MCP server `opendive-mcp` (`desktop_observe`, `desktop_annotate`, `desktop_run_goal`, `desktop_status`, `desktop_cancel`) + secret-free `scripts/setup_hermes_bridge.py` (`--status`, `--dry-run`, `--apply`) + E2E MCP/contract tests (`39/39` passing).
  - **Codex Astra (`daemon/`, `handoffs/codex.md`):**
    - Implemented `decisions.py` (OpenRouter `POST /api/v1/decisions` single-call router + ambient fail-closed gate, 400 ms timeout, deterministic fallback), `hermes_client.py` (Hermes Runs API + SSE + idempotency + 429 live-click priority + `/v1/toolsets` safety profile check), `mcp_broker.py` + `server.py` (`0600` Unix socket, single input lease, `max_hops=1`, 8 s lockout, takeover propagation), hybrid screen→Hermes→insert flow, mid-task `delegate_to_hermes`, ambient voice hygiene, and fresh Calculator/Save-As evidence checks.
    - Verified `778 passed, 2 skipped`, `ruff check` + `ruff format` clean (88 files), `36/36` cross-app, `20/20` reactive, **0 B** added to first-turn requests when delegation unavailable, `instant.parse` 3.38 µs median.
  - **Claude Opus (`app/`, `handoffs/claude.md`):**
    - Implemented `MessagesV14.swift`, `BackgroundJobStore`, `PresenceGatePolicy` (45 s hands-free listening window, screen lock/sleep close, CoreAudio call-in-use auto-mute, HID idle), `ControlPermissionCopy` (macOS 27.3 `"System & App Protection Override"`), floating orb background-job states & expandable Steer/Cancel/artifact drawer (visually checked via rendered PNG previews), autonomous MCP wake + physical typing/mouse/`Esc+Esc` takeover, and unified Settings UI.
    - Verified `379/379` `OpenDiveCoreTests`, 0 warnings in clean debug & release builds, signed `app/build/OpenDive.app` (`codesign --verify --strict` valid).
- **Live Verification & Remaining User Steps:**
  - Verified live packaged `opendive-daemon` (`OPENDIVE_READY` advertising v1.4 capabilities + `0600` `~/Library/Application Support/OpenDive/mcp-broker.sock`) ↔ real `opendive-mcp` stdio binary round-trip (`desktop_status` OK, socket cleaned on EOF).
  - Newly signed `OpenDive.app` (PID 82556) launched; awaiting user click on macOS Keychain **"Always Allow"** prompt (`SecurityAgent`) and user confirmation to apply `scripts/setup_hermes_bridge.py --apply` + configure `API_SERVER_KEY` in `~/.hermes/.env` + keep `computer_use`/`opendive` out of Hermes's delegated API server profile.

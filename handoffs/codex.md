# Codex Handoff (`handoffs/codex.md`)

> **Agent:** OpenAI Codex (`GPT-6.3-Astra high`)
> **Owned Scope:** `daemon/**` and `handoffs/codex.md` ONLY. Do NOT edit `app/`, `SPEC.md`, `docs/IPC_CONTRACT.md`, or `mockups/`.
> **References:** Read `SPEC.md` and `docs/IPC_CONTRACT.md` before writing code.

---

## Mission Checklist
- [x] v0.0.2 Wave 2 R1 instant commands, R2 per-app notes and R6 incremental action dispatch
- [x] v0.0.2 P0 duplicate navigation, input races, brief replies, mute, interruption and hands-free barge-in
- [x] Phase 4 Finder rename, synthetic reactive and Guide planning trials, static-click controls and headless verification
- [x] Phase 3 mode-specific slim tool schemas, paired eight-paradigm benchmark, voice warmup, speculative decoding and streaming Kokoro
- [x] Phase 2 transport, negotiated IPC v1.1, grouped AX, ROI zoom, reactive loop delegation and before/after measurements
- [x] Scaffold `daemon/` as a `uv`-managed Python 3.12+ package (`pyproject.toml`, `opendive-daemon` CLI entrypoint)
- [x] Implement authenticated loopback WebSocket server (`--port 0 --token-stdin`, `OPENDIVE_READY` stdout handshake, `Origin` rejection, 2s ping/pong + stdin EOF clean exit)
- [x] Implement Pydantic message schemas & big-endian binary codec matching `docs/IPC_CONTRACT.md` 100% (`0x01` mic PCM, `0x02` TTS PCM, `0x03` screen frame)
- [x] Implement active session states (`IDLE`, `LISTENING`, `THINKING`, `ACTING`, `GUIDING`, `PAUSED_USER_TAKEOVER`) + instant barge-in coordinator. Legacy approval states remain wire-compatible only.
- [x] Implement OpenRouter `deepseek/deepseek-v4.1-flash-1214` streaming harness:
  - `provider: { sort: "latency", require_parameters: true }` + optional `zdr: true`
  - `Normal` vs `Fastest` profiles (minimal reasoning for likely Calendar grids in Normal, otherwise off, frame resolution/quality, action batching)
  - Streaming tool-call execution (dispatch each tool call as soon as its JSON finishes streaming)
  - Latest-only image and grouped AX context in both modes, bounded text history and pinned `<session_state>` tail block
  - Live token/cost accounting + optional per-session spend cap
- [x] Implement complete tool catalog & router (desktop actions, `batch_actions`, `annotate_highlight`, `annotate_arrow`, `annotate_callout`, `annotate_diagram`, `annotate_draw`, `clear_annotations`, `speak`, `task_complete`) + `Guide` mode enforcement
- [x] Implement autonomous Act dispatch without countdowns or approvals, retaining takeover and emergency stop per the latest product decision.
- [x] Implement 100% local Apple Silicon voice pipeline (`silero-vad` streaming barge-in + RMS level telemetry, `mlx-whisper` `whisper-large-v3-turbo` STT, `mlx-audio` `Kokoro-82M` `af_heart` sentence-chunked 24 kHz TTS) with lazy model loading, `models.status` / `models.download_request` progress reporting, and clean mockable interfaces for tests
- [x] Write & pass comprehensive `pytest` suite (`uv run pytest`) covering protocol framing, state transitions, barge-in, autonomous dispatch and recovery, context pruning, and mocked OpenRouter streaming tool calls
- [x] Require a fresh post-action observation before completion, return Swift errors to the model and drawer, and verify recovery across consecutive voice commands and Swift action payloads
- [x] Guard playback against microphone feedback, isolate public speech, measure real OpenRouter and MLX latency, and verify the Calendar workflow with fresh simulated screens
- [x] Block unrequested window shortcuts and malformed key sequences, preserve voice continuations, cap turn actions, add recovery hints and benchmark Calendar and Messages planning
- [x] Implement and verify the default-on Local Flight Recorder for IPC, voice, model streams, desktop actions, frame metadata and playable media, with bounded asynchronous writes, credential redaction, retention and live opt-out

---

## Status Updates (Append Here As You Work)
- **Wave 2 complete.** See [Wave 2 verification](#wave-2-verification). Headless only. No paid calls.
- **v0.0.2 P0 daemon complete.** See [P0 findings and verification](#v002-p0-findings-and-verification). Swift playback and hardware mic testing remain outside this headless run.
- **Phase 4 daemon complete.** See [Phase 4 Final Scoreboard](#phase-4-final-scoreboard). Headless planning only. Claude owns the live arena.
- **Status:** `IMPLEMENTED_AND_TESTED`
- **Last verified** in daemon/ with `uv run pytest` (404 passed in 15.39 s, Python 3.12.14), `uv run ruff check .` and `uv run ruff format --check .` (51 files).

## Contract Proposals / Blockers for Orchestrator

- Phase 2 implements the four locked extensions by mutual capability negotiation. AX grouping is local to the prompt. For future consideration, echo the reactive ID on verification frames to distinguish late frames from a previous loop. v1.1 supplies no such field, so the daemon requires matching reactive.ended followed by a fresh reactive_end frame from the selected display. No contract edits.

- The user's flight recorder request supersedes the opt-in, text-only logging policy in SPEC and the previous example default in IPC v1. Keep the existing `local_text_log` boolean. Swift should describe the full screen, audio and model data it controls and send an explicit false before session start when disabled. The daemon owns `latest-daemon` and folders with a `daemon.jsonl` marker. No IPC schema change. Neither reference file was edited.

- V1 has no AEC flag, playback progress/end acknowledgment or incoming user.barge_in. The daemon currently estimates buffered speech from 24 kHz Float32 PCM and gates hands-free audio on all devices. PTT and physical controls remain available. Consider a future app playback acknowledgment for more precise timing. Please tag solicited post-action captures as post_action or on_demand, since diff frames may be in flight from before the action.

- Diagram tools accept SPEC node coordinates. IPC v1 has one diagram position, so the first node supplies the default origin and Swift owns node layout.
- Spend cap pauses use PAUSED_USER_TAKEOVER and a safety transcript. Send session.config_update with the increased limit, then session.resume. Consider a dedicated cap state if the UI needs to distinguish this programmatically.
- Current product behavior supersedes the approval sections of SPEC. IPC v1 still defines the two confirmation states, safety.prompt and user.confirmation_response. The daemon no longer sends prompts or enters either legacy state and ignores stale responses. No wire change required. Treat action.result as per-action, or send cumulative completed_count for a batch.

## Implementation verification (historical milestones)

- Server, session controller, OpenRouter harness, safety gates, tools and voice workers wired. Initial environment setup via `cd daemon && uv sync` succeeded.
- `cd daemon && uv run opendive-daemon --port 0 --token-stdin <<<'{"token":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","openrouter_api_key":""}'` printed one compact v1 handshake on 127.0.0.1 and exited on EOF.
- `cd daemon && uv run ruff format src` formatted sources. An initial `uv run ruff check --fix src` reported style diagnostics to review.
- Voice warmup uses the bundled VAD and local cache only. models.download_request enables fetching model assets. Readiness progress is per model. Speech, recognition and VAD use separate processes to keep blocking work off the IPC loop.

- `cd daemon && uv run pytest -q` initially exposed test header reuse, an invalid file opener for logging, and a VAD endpointing error. After fixes, `cd daemon && uv run pytest -q --tb=short` passed 64 tests. Replaced pytest-asyncio with the AnyIO plugin and ran `cd daemon && uv sync` to remove its stale warning.
- `export PYTEST_ADDOPTS='-o cache_dir=daemon/.pytest_cache'; uv run --project daemon pytest` passed 65 tests in 5.73s, including a real child process, Origin rejection, heartbeat expiry with accelerated watchdog, and stdin EOF. Cache path keeps all project writes inside daemon/.
- Smoke-tested local Silero via Worker.start, Worker.infer(b"") to reset, then Worker.infer(bytes(1024)). Returned speech probability 0.01082. The worker reserves a separate error sentinel so empty recognition results and resets remain valid.
- Final `cd daemon && uv lock --check && uv run ruff format --check src tests && uv run ruff check src tests` passed, 16 Python files formatted. From the repository root with `PYTEST_ADDOPTS='-o cache_dir=daemon/.pytest_cache'` exported, `uv run --project daemon pytest` passed all 70 tests in 5.80s with no warnings.
- Timed an additional launch using `uv run --project daemon python -` with a subprocess running `opendive-daemon --port 0 --token-stdin`. One v1 ready line, stdout otherwise empty, no stderr, exit 0 after 8.22 seconds without pings and with stdin held open.

## Notes for Next Session / Integrator

- No contract files changed. Send JSON pings every 2s, including while paused. The 8s watchdog starts at readiness. The connection is single-client.
- SSE reading continues while actions await the app. Tools execute in order, with limits of 3 and 8 actions per model response. Guide removes desktop tools and rejects direct or batched desktop requests.
- A spoken speed switch updates daemon behavior and subsequent capture and action payloads. There is no v1 daemon-to-app settings update to synchronize the pill. Consider adding one.
- Session spend is based on returned usage or generation lookup. A capped session pauses if final usage lacks a recoverable cost. A request interrupted before usage arrives may incur charges absent from the displayed total. Context compaction uses a local extractive summary.
- Dependency sync includes the English spaCy package for Kokoro. Tests use mock OpenRouter, STT and TTS adapters without downloading Whisper or Kokoro weights. No live paid requests, real desktop actions, audio-device latency tests or full Swift integration were run. Verify on-device capture/redaction, AEC and playback timing with the app.

## Earlier live testing — Calendar risk and voice input (gate behavior superseded below)

**Status** — Fixed and regression-tested in the daemon. No wire format or Swift changes. Preserved the orchestrator's nullable app metadata handling and WebSocket logger.

**Calendar.** The old classifier promoted every click or key in a terminal context, even if only the window title matched. It also searched full AX text-area values, incidental mentions of Terminal in reasons, and reused the same pre-launch AX snapshot across Spotlight steps. A model-supplied high tag could independently promote focus_app or a whole launch batch. These paths reproduce false positives. The original live tool payload was unavailable, so the specific trigger is uncertain.

- Plain app activations, ordinary navigation and Dock clicks no longer inherit risk from the surrounding window or its document text. Spotlight tracks Cmd-Space, an app query and Return in one batch or across successful calls within the same response. New frames invalidate that inferred context. The harness now prefers focus_app. Explicit request_confirmation remains a separate tool.
- Terminal/Rex input, destructive command text, secure fields, sensitive hit regions, and consequential targets including Send, Delete and Checkout retain gates. Covered mixed batches and risk after Spotlight exits.

**Voice.** The old listener consumed mic chunks as probability zero during VAD startup and discarded completed audio while STT was unavailable. Startup ran serially, worker failures collapsed into generic status, and empty recognition gave no feedback. Six consecutive probabilities above the old threshold were required. Silero also retained state across utterances. With cached workers, a quiet repeat following normal speech timed out. A reset alone restored detection but clipped the opening word.

- Start models concurrently, buffer up to 320 chunks during warm-up, and wait for recognition readiness with a timeout. The input remains 512 signed little-endian 16 kHz samples per 32 ms frame. VAD now requires six positive chunks in eight at 0.35, retains 800 ms of pre-roll, and resets Silero after an utterance. PTT bypasses the speech threshold.
- Emit audio.stt_transcript for Listening… and Transcribing… with final false and latency_ms 0. Successful recognition immediately emits final true with measured latency, then one user transcript.append. Startup and inference failures identify the model and phase in models.status and the safety transcript. Empty results and queue overruns provide feedback. No raw exception contents or audio are logged.
- Re-ran the real local workers with `cd daemon && uv run --offline python -` using an in-memory harness. Synthesized “Open the calendar app.” with Kokoro af_heart, resampled to 16 kHz and fed channel 0x01 at 32 ms intervals with silence endpointing at normal and 0.005× amplitude. Silero, Whisper and Kokoro all reported ready. Both utterances retained the full command and each produced both interim events, one final and one user entry. Observed STT latencies were 581 ms and 510 ms. This tests daemon input onward. AirPods capture, native UI rendering, and the user's exact mic signal remain unverified.
- `cd daemon && uv run ruff check src tests && uv run ruff format --check src tests` passed (16 formatted files). At the repository root with `PYTEST_ADDOPTS='-o cache_dir=daemon/.pytest_cache'` exported, `uv run --project daemon pytest` passed all 102 tests in 5.86s, including WebSocket feedback ordering, startup/retry errors, quiet repeats, launch dispatch, and destructive-action gates.

## Current product update — autonomous Act and recovery

- Act now sends valid single actions and batches directly, including previously medium/high operations. There is no daemon approval or three-second delay. The model has 17 tools in Act and 8 in Guide. Removed the confirmation tool and all risk instructions from both the system prompt and pinned state. Legacy risk tags are accepted, hidden from tool schemas and stripped before dispatch.
- Guide still excludes and rejects all desktop tools. Takeover cancels the active stream and batch, stops playback and pauses. Esc+Esc and Stop end the session and clear overlays. Spend limits, mute, PTT, secure AX masking and the app's existing sensitive-app redaction remain in place.
- Investigation found two daemon paths consistent with the report. Moving toward a HUD could cancel the pending turn via physical takeover. Every subsequent mouse event reset the audio queue and canceled recognition even when already paused. Without a trace we cannot tell if the observed Allow prompt belonged to OpenDive or macOS. OS permissions are unaffected.
- The first takeover discards old input and stops work. Repeated takeover events while paused leave new PCM, VAD and STT running. A completed voice command or typed request transitions directly from PAUSED_USER_TAKEOVER to THINKING unless capped. Mere speech onset cannot resume an old task. A shared cleanup path clears prompt, batch and action count, resets idle VAD and preserves speech that is actively interrupting a turn. A canceled turn cannot override the pause or kill destination.
- Replaced retired classifier and approval tests with direct dispatch and recovery coverage. `cd daemon && uv run ruff check src tests && uv run ruff format --check src tests` passed for 17 files. From the repo root with `PYTEST_ADDOPTS='-o cache_dir=daemon/.pytest_cache'` exported, `uv run --project daemon pytest` passed 92 tests in 3.36s. Coverage includes stale responses, repeated movement during STT, aborts, successful completion, upstream failures, Guide, mute, spend cap and Esc+Esc.
- `cd daemon && uv run --offline python -u -` ran an in-memory smoke test with cached Kokoro, Silero and Whisper, mocked OpenRouter and simulated action results. Both normal and 0.005× amplitude versions of “Create a calendar event.” resumed from pause despite repeated mouse movement during capture. Each dispatched a save action without a prompt and returned to LISTENING on an aborted result. No event was actually created. AirPods, native HUDs and real desktop input were outside this check. The app must continue streaming mic frames and forwarding text during takeover for both recovery paths to work.

## Live testing follow-up — Calendar activation and missing observation

**Status** — Implemented and verified in the daemon. No protocol changes. The two Swift files were inspected read-only.

### Causes and evidence

- The previous Swift executor treated a failed `NSRunningApplication.activate()` on an already-running app as `app not found`. The current `ActionExecutor.swift` documents this ~25 ms background activation failure and now uses LaunchServices. In the daemon, every non-ok result raised `Halt` inside `execute()` after a generic status message. That skipped THINKING, recording the tool result and requesting a fresh frame. Turn cleanup went directly from ACTING to LISTENING. This reproduces the observed sequence. The original state-only logs lack the action IDs, errors and cancellation reasons required to attribute each of the five attempts conclusively.
- There was a second early exit. A streamed `task_complete` could clear annotations, announce success and end the loop before observation, or preempt a later action when it parsed first. A successful action had already transitioned to THINKING. `speak` alone did not suppress observation. A trailing stream failure could also lose a completed action before history was saved.
- Swift can stop a batch early with one terminal `ok` carrying `stopped_on_ui_change` and a partial count. Waiting for every action ID could stall for 60 seconds. This is a separate failure from the 25 ms exit. Swift can also return `ok` after its five-second activation wait with another app still frontmost.
- No argument-name mismatch was found. Checked `ActionExecutor.swift` and `Messages.swift` against actual serialized clicks, moves, drags, scrolls, text, keys, focus and wait payloads. Single actions and flattened batches use snake_case, including `app_name`, `element_id`, `clear_first`, `submit`, `keys` and `repeat`. Planner-only reason and risk tags stay off the wire.

### Behavior and diagnostics

- Desktop dispatch takes precedence over completion regardless of streamed tool order. The harness and controller require a later response after a fresh paired screenshot and AX metadata. A deferred completion gets its own tool result without speech or overlay changes. Reused frames are rejected. After two failed post-action captures the model is told the frame is missing and cannot complete on that response. The model judges goal success from the fresh evidence.
- On `error` the drawer gets a tool entry and DeepSeek receives the complete serialized Swift result, including the exact error and completed count. The daemon skips dependent actions and speech from the failed plan, observes again and lets the model replan, including via Spotlight or Dock. Partial UI-change stops also trigger observation. Abort, Guide lock, user interruption and spend limits still stop autonomous work. A timeout cancels the unknown batch. Completed calls survive a broken trailing stream, subject to spend accounting.
- Capture daemon stderr alongside the Swift logs. Follow `turn.start`, `model.tool`, `action.execute`, `action.result`, `task_complete.deferred`, `frame.request`, `frame.received` or `frame.timeout`, and `turn.end` by turn, batch and action IDs. Results include status, error, elapsed time, match flag and count. Interruptions and exits include a reason. Diagnostics omit model arguments and voice content, mask OpenRouter keys in errors and preserve the stdout handshake.

### Verification

- `cd daemon && uv run pytest -q tests/test_observation.py tests/test_recovery.py --tb=short` passed 25 targeted cases before adding the wrong-frontmost regression. The full suite also compiled the actual Swift action message types with `swiftc` and round-tripped all eight actions and an eight-step batch through JSONDecoder/JSONEncoder. The Swift test skips when the project or compiler is absent. It ran here.
- `cd daemon && uv run --offline python -u -` ran an in-memory smoke test with cached Kokoro, Silero and Whisper. Three synthesized Calendar requests in one session each encountered a simulated 25 ms focus error and early completion, observed Finder, issued a scripted Spotlight batch, observed Calendar and returned to LISTENING. Nine model requests total. The automated authenticated WebSocket test separately sends three consecutive mic utterances with mocked voice adapters.
- Final checks from the repository root ran `(cd daemon && uv run ruff check src tests && uv run ruff format --check src tests)` and `export PYTEST_ADDOPTS='-o cache_dir=daemon/.pytest_cache' && uv run --project daemon pytest`. Ruff passed for 19 files. All 106 tests passed in 8.56s with no skips. No live AirPods, paid OpenRouter calls or native desktop actions were used. A live app run is still needed to verify actual foreground activation and the model's choice of recovery.

## 2026-12-14 AirPods feedback, latency and Calendar follow-up

- The retained Mac logs from 17:46:27.191–.202 show dispatch, a transition to LISTENING at .197, then Swift aborting at .202. The unmatched result was late. It did not cause that transition. Session.interrupt detaches the batch and cancels it before a late acknowledgment. VAD previously did this on six speech-positive packets even during the assistant's own playback. New input and configuration changes can also interrupt. The old logs do not identify the interrupt source or prove acoustic echo in this particular run.
- Three separate paths spoke unfiltered model content, speak and task_complete. A speak-only reply requested another observe loop indefinitely. The old system prompt advertised automatic speech. Dedicated reasoning_details had been retained in history, never intentionally spoken. Historical raw deltas were unavailable. Controlled live SSE samples carried reasoning in dedicated fields. No evidence of Kokoro itself replaying chunks.
- Old Normal requested medium reasoning. In a live controlled comparison using the prior payload, a synthetic 1440×810 WebP, one Calendar AX button and a 1,024-token diagnostic ceiling, InferenceNet returned the following times. Values are milliseconds to first tool delta / total, then reasoning tokens. Medium 3842 / 4554, 369. Default 2218 / 2286, 249. Disabled 761 / 1055, 0 and 646 / 821, 0. Effort none 535 / 751, 0. A forced tool_choice required request returned HTTP 404 with the provider filter. It is omitted. These are individual samples, not a breakdown of the original 8–15 seconds.
- The prior pinned goal kept the initial launch alongside later requests. The model saw three potentially competing images, AX deltas, no display dimensions or local date, and no Calendar strategy. No evidence of a wire-coordinate mismatch. The OSLog clicks never showed a successful save. Exact historical screen contents are unknown.

### Changes and integration details

- Voice now counts sent Float32 samples at 24 kHz, accumulates queued utterances, resets VAD on playback, and gates hands-free mic packets through the estimated playback interval plus 450 ms. During the next three seconds a speech onset defers cancellation until Whisper can rule out a replay. Matching uses the onset time even if the utterance is longer. Normal VAD interrupts immediately outside that window. PTT, text input, mouse takeover and emergency stop remain available. The tradeoff is that speaking hands-free over the reply can lose a real command. Silence endpointing is 352 or 576 ms. Sentence boundaries no longer split dates at commas.
- The router discards content, reasoning and reasoning_details deltas. Speech comes from one validated public tool per response, with task_complete preferred. Desktop calls suppress both speech tools until observation. A successful speak ends the loop. A bounded retry handles text-only or rejected public responses. The extra filter on tool text is heuristic and cannot judge every possible paraphrase. No raw model deltas enter speech or the transcript. The drawer receives Working… immediately and Checking the result… after actions through existing transcript.append events.
- Both profiles set reasoning.enabled false. Normal requests a 1280-pixel edge at quality 75 and allows 768 output tokens. Fastest retains 1024/70 and allows 1024 tokens for larger batches. Guide allows 1536 for diagrams. Function schemas are compacted and cached. Act sends only the newest screenshot and self-contained AX table, preserving prior text and tool outcomes. Guide retains the three-frame window. The latest request and local date are pinned. AX target changes, replayed IDs, pre-request metadata and unsolicited diff frames cannot stand in for a requested post-action observation.
- The prompt gives the top-left screenshot pixel extents, display ID and per-axis conversion into Swift's normalized 0–1000 space. Calendar guidance prefers Cmd+N, natural-language Quick Event input and Return, then a saved-event check on the requested day. With no supplied title or time the prompt suggests New Event or the app default and an all-day date. Semantic verification still depends on what the model sees.
- Follow vad.start/end, whisper.final, llm.request/response, model.tool, speech.public, tts.start/end, echo.suppressed/resume, barge.in/deferred and turn.interrupt/end on stderr. tts.end means PCM was sent, with queued_ms estimating the remaining playback. As requested, INFO now contains short transcript and spoken-text previews even when local JSONL logging is off. The previews are bounded to 100 characters, single-line and filtered for credentials and redaction markers. They may contain personal speech. No key or raw PCM is logged. WebSocket validation errors log only exception type.

### Verification

- Ran `cd daemon && uv run python -u -` for the in-memory httpx SSE comparison above. Counted fields, usage, timing and tool names without dumping reasoning, headers or key. OpenDive's saved credential was available under the Keychain service com.opendive.openrouter. No real user screen or microphone capture went upstream.
- Ran `cd daemon && uv run --with pillow python -m tests.live_calendar --live` with the actual OpenRouter model, local Silero, MLX Whisper and Kokoro af_heart. This opt-in paid script uses generated WebP fixtures, AX snapshots and a simulated action executor in one Session. It exercises MIC/TTS framing, VAD, STT, live tool streams, post-action observations, and feedback from the actual synthesized PCM. No real calendar or device was modified. The initial blank-screen fixture induced a wait and an early diagnostic sent a short final packet. The script now renders the calendar and validates every packet.
- Two successful runs used the Quick Event AX button and Cmd+N respectively, followed by type_text with submit and a separate saved-event frame before task_complete. Each yielded one spoken confirmation per request. Both immediate PCM loopback and delayed real-time replay through Silero and Whisper were suppressed. In the final run Whisper took 584 and 495 ms. The five LLM requests took 1400, 2164, 1138, 1691 and 2348 ms, all with zero reasoning tokens. TTS took 164 and 155 ms to send 1.875 and 4.725 seconds of speech. OpenRouter reported $0.001264698 for that five-request run alone. Device acoustics, Swift playback, native Calendar parsing and real four-monitor positioning remain unverified.
- Ran `cd daemon && uv run ruff format src tests && uv run ruff check src tests && uv run ruff format --check src tests`. All checks passed, 22 files formatted. From the root ran `export PYTEST_ADDOPTS='-o cache_dir=daemon/.pytest_cache'; uv run --project daemon pytest`. All 122 passed in 9.85s with no skips, including WebSocket and Swift decoder checks, delayed echo while ACTING, PTT override, distinct follow-up speech, stale AX targets, fresh Calendar frames, public speech selection, bounded retries, payload limits and credential masking.
- Proposal #13 implemented. Display-only switches during THINKING or ACTING preserve the turn and batch, discard old frames and accept the new display’s post-action capture. Existing mode and spend-cap interrupts remain. Swift can now follow Calendar mid-turn.
- Both switch timings passed with late packets from display 1 and a fresh frame from display 5. `uv run --project daemon pytest` passed all 124 tests in 10.18s. From daemon, `uv run ruff check src tests` and `uv run ruff format --check src tests` passed for 22 files.

## 2026-12-14 Calendar and Messages follow-up, PIDs 85748 and 63740

### Findings and changes

- The supplied logs identify Cmd+Option+M as actual model output. Previously any nonempty list of key names passed. Keys now validates a single chord, normalizes aliases and returns repeat/separate-action guidance for malformed sequences. Session checks every batch member before dispatch. Cmd+M, Cmd+Option+M, Cmd+H, Cmd+Option+H, Cmd+Q and Cmd+Option+W require a matching operation in the current user instruction. Negation and common message-body markers are excluded. A blocked chord returns a tool error and the model can replan. Red and yellow traffic-light avoidance is a model instruction. Native button hit testing belongs to Swift.
- The prior 352/576 ms endpoint, 800 ms pre-roll, dropped 450 ms after playback, six-frame active interruption and cancellation of unfinished STT could all lose words. Normal now waits 950 ms, or 1250 ms with under 1.6 seconds of voiced evidence. Fastest waits 750 ms. Decisions round up to whole 32 ms frames. Pre-roll holds 38 frames, VAD probability threshold is 0.30 and active THINKING/ACTING interruption requires 11 positive frames out of 13. PTT stays immediate. Predicted active playback is still gated. PCM resumes immediately afterward with delayed transcript echo matching. Swift must keep sending onset packets.
- A hands-free continuation starting within 1.8 seconds of a voice turn and before any dispatch can replace it with the joined command. Explicit corrections such as “No” or “Cancel” replace the previous request. If Whisper was still decoding, its PCM is included in the new decode. The local initial prompt supplies Mac app names and common command phrasing without dates or contacts.
- The old action counter reset every model response. A separate 18-action budget now includes each batch member and key repeat. The model gets remaining-budget warnings and a recovery hint after three similar clicks or text entries with unchanged screen or AX evidence, including interleaved attempts. A click moving focus from Calendar or Messages to another app prompts refocus. These hints guide the model. The cap is enforced locally, with a spoken and visible summary of acknowledged operations and last observed app. Three rejected desktop responses without a dispatch also stop repeated invalid requests.
- Replaced the incorrect Calendar Cmd+N shortcut guidance and the diagnostic fixture that encoded it. Use a visible + Quick Event control, edit the inspector date explicitly, or check the day number and weekday column before a double-click. The Messages prompt requires thread identity first, then recipient selection and verification before the body and Return. These remain visual/model judgments. No wire changes.

### Live checks and decision

- Ran two in-memory comparisons with `cd daemon && uv run --with pillow python -u -` using the actual OpenRouter endpoint, synthetic WebP/AX inputs and alternating off/minimal order. Four runs per setting per task, 24 calls total. Total SSE time median was 669 ms off (472–2076 ms) and 951 ms minimal (717–2429 ms). First correct next actions for off vs minimal were 4/4 vs 3/4 for search/new conversation in the wrong thread, 4/4 vs 2/4 for the date field in an inspector, and 2/4 vs 4/4 for double-clicking the December 17 Thursday cell. These are small fixture samples. Normal uses minimal for likely visual Calendar date tasks without an exposed date/text field or Quick Event AX target. Other tasks and Fastest use off. SSE reasoning and raw text remain excluded from TTS, the drawer and history.
- `cd daemon && uv run --offline python -u -` exercised cached Kokoro, Silero and Whisper on four generated command recordings in memory. Heard “Open the Calendar app for me.”, “Create an event on Thursday the 17th.” with 850 ms of inserted silence, “Set an event for December 25th.” and “No open iMessage.” Decode times were 598, 525, 501 and 502 ms respectively.
- `cd daemon && uv run --with pillow python -m tests.live_calendar --live` passed with real voice models and OpenRouter, simulated Calendar + button, type/submit, fresh saved-event observation and immediate/delayed echo suppression. A content-only response was withheld and the bounded retry returned task_complete. A separate `cd daemon && uv run --with pillow python -u -` simulated Messages with a wrong active thread. Across seven live model responses it searched, entered the recipient name, selected a contact, inspected the matching header, focused the message input, typed the body, pressed Return once and verified the simulated delivered state. No real message, Calendar edit or native window operation occurred. AirPods, actual UI geometry and device audio timing still require app-level verification.
- Final checks from the repository root ran `(cd daemon && uv run ruff format src tests && uv run ruff check src tests && uv run ruff format --check src tests) && export PYTEST_ADDOPTS='-o cache_dir=daemon/.pytest_cache' && uv run --project daemon pytest`. Ruff passed for 24 files. All 156 tests passed in 12.85s without skips.

## Local Flight Recorder — 2026-12-14

- Replaced the synchronous text log with an ordered background writer per connection. Recording defaults on. The root is `~/.local/share/opendive/logs` or `OPENDIVE_LOG_DIR`. Each enabled session creates `YYYYMMDD_HHMMSS_<session UUID>/`, atomically updates the relative `latest-daemon` symlink and keeps the newest 25 daemon sessions. Retention counts sessions, with no byte limit on an individual session. Unrelated Swift folders and symlinks are skipped. Private directories use 0700, files 0600, with no-follow directory descriptors and exclusive file creation.
- `session.config_update` with `local_text_log=false` stops new submissions, clears startup buffering and leaves prior recordings intact. Already queued writes can finish. Re-enabling resumes the same session. Recording disabled from startup creates no folder or worker. Before session start up to 32 IPC events can be buffered in memory. The writer queue holds up to 1,024 jobs and 64 MiB of pending raw media. On overload it drops new jobs, warns on stderr and records `dropped_before` on the next accepted event. Disk faults report exception type only. Close drains the queue off the event loop.
- Each `daemon.jsonl` row carries epoch `ts` and monotonic `mono_ms` in milliseconds, event, nullable turn_id and payload. Look for `ipc.in` and `ipc.out` envelopes, state changes, turn start/end and interruption, recovery hints, action budgets, validation failures, dispatch/results and frame deadlines. Heartbeats and audio meter spam are omitted. Heartbeat timeouts, RMS summaries, VAD boundaries, echo and barge decisions, merged commands, full Whisper and Kokoro texts, latency and playback queue duration are recorded.
- `llm.request` includes the actual body, profile, system, AX, history and pinned session state. Image URLs become frame_ref objects. `llm.response` includes provider-returned content, reasoning, reasoning details, ignored fields, full tool arguments, timing, finish, usage, cost, HTTP errors and cancellations. Provider commentary remains excluded from speech, the drawer and model history. `frame.saved` links paired JPEG or WebP bytes with validated full FrameMeta and AX metadata under `frames/`. `vad.end` and `whisper.final` reference 16 kHz user WAVs. `tts.audio` and `tts.end` reference 24 kHz synthesized WAVs under `audio/`. Both use mono signed 16-bit PCM.
- Authentication headers are excluded. The writer filters private keys, known IPC and OpenRouter secrets including rotations, and common credential patterns before JSON encoding. It reassembles streamed text before filtering and rejects media containing literal credential bytes. Secure AX values stay masked even when logging incoming envelopes. Files are sensitive plaintext. Exact screenshot and voice recording relies on upstream screen masking and does not identify secrets rendered as pixels or spoken aloud. Do not share complete recordings without review.
- Verification ran `(cd daemon && uv run ruff format src tests && uv run ruff check src tests && uv run ruff format --check src tests) && export PYTEST_ADDOPTS='-o cache_dir=daemon/.pytest_cache' && uv run --project daemon pytest`. All 167 passed in 13.50s and Ruff passed on all 26 files. Pytest redirects all recordings to tmp_path. Eleven recorder tests cover real authenticated socket envelopes, rotated credentials, split SSE, media bytes, WAV samples, permissions, pruning, toggling, multiple sessions, cancellation, policy errors, symlinks, slow/failing writes and overload. An existing voice test observed cancellation before the speed command finished. It now waits for recognition to complete before checking the setting.
- `cd daemon && uv run --offline --with pillow python -u -` ran an in-memory smoke script in a temporary recording root with cached Kokoro speech, Silero, Whisper, simulated OpenRouter and a synthetic screen. Verified 53 rows, “Is Calendar visible?”, a 43,520-frame 16 kHz user WAV, “Calendar is visible.”, a 45,600-frame 24 kHz TTS WAV and a referenced 1280×720 WebP. No real desktop capture, AirPods, live provider or Swift Settings UI was used for this recorder check.

## Performance Hill-Climb Baseline & Plan

**Phase 1 completed 2026-12-14 on Apple M4 Max, 36 GiB, Python 3.12.14.** All experiments are isolated under `daemon/benchmarks/`. Production daemon, Swift and IPC v1 are unchanged.

### Decision

**Keep DeepSeek for planning. Put repeated target recognition and input next to the captured pixel buffer in Swift.** The requested 1440×810 Q80 reference averaged 621.882 ms to the first complete tool and 642.025 ms through stream close across six identical requests. Even the fastest valid tool in the entire run took 354.142 ms. On the isolated blue circle the model hit 45/45 with 590.091 ms mean, equivalent to at most 101.7 serialized decisions/min before capture, effects or verification. The user's 150 ms / 350+ clicks/min and the supplied comparison video timings are targets. No native reaction or sustained click rate has been demonstrated here.

1. **First speed experiment** should drain the HTTP stream after the terminal sentinel with a bounded deadline. Median complete-tool latency went from 642.086 to 534.589 ms. HTTP/2 also preserved connections, but had a higher median than drained HTTP/1.1 here. Test both under realistic gaps and cancellation. Keep the current model and latency sort pending a larger routing experiment.
2. **First accuracy experiment** should select an unambiguous current AX ID and keep geometry local. In 45 matched screenshot settings the tiny April 17 scored 3/45 visually and 41/45 with the same full AX fixture. In a separate pinned experiment a grouped ID table, three tools and no image scored 6/6 at 5,744 bytes and 407.368 ms median versus 5/6 at 162,305 bytes and 515.487 ms with the full payload. This narrow task justifies testing a specialized path. It does not establish reliability across apps or justify removing screenshot verification.
3. **First capture experiment** should replace the unconditional settle with a compositor-fresh observation correlated to the last input. The normal settle alone consumed 150.850 ms. Sending the frame request to a simulated client took just 0.560 ms.
4. **First visual experiment** should test a cheap overview with escalation to original-detail crops or a fresh AX snapshot. The measured frontier across mean tool latency, mean body bytes and success was 768 Q75, 768 Q55, 640 Q65 and 640 Q55. The 640 Q65 setting reduced mean body size by 67.2% versus 1440 Q80 but still missed the tiny date 3/3. Keep current defaults until trials include varied content, Retina and wide displays, and complete tasks.

### What was measured

- Client-side timings use a monotonic clock starting immediately before HTTPX builds the request. TTFT is the first nonempty content, reasoning or tool delta. Tool is the first named call with ID and complete dictionary arguments accepted by production `Call.merge`. Total ends after stream close. Tail is total minus tool per sample. HTTP headers, first SSE, first tool delta, TCP, TLS and request-body completion are separate cumulative timestamps in the raw rows. The provider does not expose exact internal queue, inference or network splits. Payload bytes exclude HTTP headers, TLS and TCP. Response bytes are HTTPX downloaded body bytes. No billing lookup was required for successful calls.
- Tables show medians in ms unless labelled mean, min or p95. Byte and token medians can be fractional. In, Out and Cached come from actual provider usage. A missing measurement is shown as a dash. Each hit requires exactly one valid plain left click on the correct current AX ID or inside an independently specified normalized hit region. No actions were executed. The control with tools removed cannot score a click. First token and tool completion are distinct from an observed native reaction.
- The fixtures use Apple's public [Calendar guide](https://support.apple.com/guide/calendar/welcome/mac) [week screenshot](https://ipcdn-web.apple.com/assets/v2/web/6a4d41b2-7616-4411-8b4f-6d8edb0c2352) and [Messages guide](https://support.apple.com/guide/messages/welcome/mac) [conversation screenshot](https://ipcdn-web.apple.com/assets/v2/web/8140b25d-aee5-400a-9003-2004e156d3d3), SHA-256 checked, fit and padded to 16:9. Source windows are 814×522 and 814×612, so larger settings include upsampling. G is a dense Friday event cell, T the small sidebar date, M a named thread, H a heart Tapback, D an isolated synthetic dot and A the same date with accessibility data. Only A uses the full 46-element hand-labelled AX fixture. Public screenshots have no OS accessibility dump. No personal screen, microphone data or credential was used as model content.
- Three shuffled passes covered all six cases at each of 15 JPEG settings. All 270 went to InferenceNet, 180 hits in total. These are six fixed tasks with repeat sampling, not 270 independent UI designs. The matrix holds Normal prompt, full tools, reasoning off and cap 768 fixed. The separate tuning trials include actual Fastest profile and WebP variants. Hit boxes approximate clickable regions. Full vs ROI tests used the corresponding fixed bottom-left or top-right quadrant of the 1440×810 canvas at 720×405, scored in crop-local coordinates. Quadrant selection was supplied. No extra model step or automatic region selection was included.
- Test traffic was sequential per script. Some independent sweeps overlapped. Random order uses seed 1729 plus repetition. These samples include network variance, changing upstream loads and implicit caches. Single endpoint samples and low-count wins are diagnostic. The run recorded 51,206,783 request body bytes, 1,177,506 downloaded bytes, 2,929,745 prompt tokens, 2,670,208 cached and 35,101 completion tokens. The total below covers only recorded responses. Six additional provider-policy probes returned HTTP 404 and one interrupted TLS attempt had no usage record. No key was printed or saved.

### Daemon cost breakdown

| Path | Observed cost | Interpretation |
| --- | --- | --- |
| HTTPX 0.29.0, httpcore 1.0.9 | Six-request median milestones in ms were build 0.520, TCP 19.102, TLS 44.239, sent 87.693, headers 490.619, TTFT 493.118, tool 579.678, close 601.007 | Same AsyncClient, 60 s timeout in production, HTTP/1.1, 5 s default idle expiry, 20 idle connections, no warmup. Client-side send completion does not imply remote receipt. Median download was 2,373 B. |
| Input and image | JPEG 106,950 B, IPC binary 106,991 B, JSON metadata 5,342 B, base64 142,600 B | Base64 adds 35,650 B. UUID-framed binary adds 41 B including the 4-byte header. HTTP JSON was 162,249 B. |
| Prompt and tools | System 3,147 B, schemas 12,506 B, AX text 2,703 B, state tail 321 B before outer JSON escaping | Pinned InferenceNet differences from 7,346 tokens were 684 for system vs a period, 4,632 for tools plus parallel flag, 1,191 for AX including display metadata, 1,116 for elements alone, and 723 for image. Differences include provider formatting effects. |
| AX prototype | IPC array 4,979 B became 862 B zlib level 1, 1,152 B with base64. Encode/decode 0.009917/0.003333 ms | Verified byte-for-byte round trip. Grouped role, repeated label pattern and exact ID mapping consumed 239 incremental tokens vs 1,191, a 4.98× reduction. Original bounds stayed local. The geometry and metadata removed from model context can matter for other tasks. |
| protocol.py, main.py | Pydantic metadata parse 0.059625 ms, unpack plus second screen extraction 0.006375 ms, frame request encode 0.004458 ms | The binary validator slices the image, then Session slices it again. Consider memoryview only after larger bottlenecks. The wsproto reader serializes sends. Its 50 ms watchdog waits independently of dispatch. |
| harness.py, tools.py | Context add and messages 0.160958 ms including base64 0.106334 and AX-only dump 0.020666. Schema build 3.575 ms cold and 0.000083 cached. Body object 0.000292 ms | Medians, different sample populations. HTTPX request build 0.331958 ms. Standard compact JSON 0.338833 ms vs byte-identical orjson 0.019167 ms. Three fixture SSE deltas plus validation 0.006375 vs 0.003458 ms. The largest serializer win is about 0.32 ms. |
| recorder.py | Enqueue median 0.003166 ms and p95 0.019298, average through drain 1.382 ms and 137,646 B per inbound metadata, saved frame and model request triplet | 40 triplets in a temporary root. No dropped jobs. Background JSON/redaction still competes for the GIL. Keep high-frequency reflex buffers native and log summaries, never 120 full frames per second. |
| state.py | An action payload was 348/349 B, result 249 B, perception request 162 B | Complete desktop calls are already dispatched while the 128-item SSE queue drains. Public speech and completion wait for the response. A missing cost can add a separate lookup with 4 s timeout. Capture retries two 650 ms waits after settle. The action timeout is 60 s. |

**Context regression to address.** Act already sends one image and one AX table at turns 1, 3, 10 and 20. Request bytes were 162,249 / 163,384 / 167,395 / 173,155. Three image strings stay resident. Guide sends 1 / 3 / 3 / 3 images and 1 / 3 / 10 / 20 AX tables, growing from 154,359 to 509,493 B. On turn 21 both modes compact to 12 turns plus extractive summary. The image eviction itself already has constant cost. Replace per-turn media with one latest frame slot, snapshot a text stub at insertion, index IDs once per frame and bound history by bytes and tokens. Preserve tool-result pairing, goal, pin and current annotation IDs. Offer older images only for explicit comparison.

### Actual loopback and offline workers

A real authenticated localhost WebSocket with uvicorn, wsproto, Session, HTTPX mock SSE and a Python client returned pre-encoded JPEG plus current metadata immediately. Each row has 10 post-action cycles. ACK to frame includes sending the simulated result. It excludes Swift input, AX extraction, capture and JPEG encoding. Timings are medians except p95.

| Mode and recorder | Settle | Request to client | Request to paired frame | Capture incl settle | ACK to frame | ACK to frame p95 | Frame to mock ACK |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Normal off | 151.082 | 0.347 | 1.569 | 152.558 | 152.807 | 153.588 | 2.071 |
| Normal on | 150.850 | 0.560 | 3.145 | 154.081 | 155.062 | 158.750 | 3.484 |
| Fastest off | 50.941 | 0.333 | 1.412 | 52.247 | 52.803 | 53.463 | 2.704 |
| Fastest on | 51.082 | 0.370 | 1.627 | 52.687 | 53.140 | 54.599 | 2.456 |

**Local voice.** Three offline worker processes loaded concurrently. Silero ready in 723.344 ms, Whisper in 3,102.753 ms and Kokoro including warmup in 3,625.217 ms. Kokoro generated five phrases which were resampled to 16 kHz and passed through real VAD and Whisper. All five preserved the intended words and dates. Normal endpoints fed Whisper. Both endpoint profiles were evaluated on the same probabilities. Times below are ms from PCM start for onset and end, inference duration for the others.

| Phrase | TTS | PCM duration | VAD p50 per packet | Onset | Normal end | Fastest end | Whisper |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Open Calendar | 78.057 | 1775 | 0.169 | 576 | 2624 | 2112 | 683.459 |
| Create an event on Thursday the seventeenth | 239.473 | 3100 | 0.181 | 480 | 3648 | 3456 | 501.932 |
| Send a message to Alex | 56.770 | 1975 | 0.179 | 480 | 2912 | 2400 | 494.993 |
| Calendar is open | 51.896 | 1875 | 0.1775 | 576 | 2752 | 2240 | 490.782 |
| Set an event for December twenty fifth | 84.771 | 2700 | 0.178 | 480 | 3136 | 2944 | 503.949 |

First Silero inference took 46.252 ms. Mic is 1,024+4 B every 32 ms, 32,125 B/s. TTS is 9,600+4 B per full 100 ms, 96,040 B/s. Worker pipes add a 4-byte length in each direction. Kokoro collects the sentence before IPC. The voice budget is dominated by endpointing and recognition. Retain 1,216 ms pre-roll, 192/352 ms onset and rounded 768/960/1,280 ms silence rules. Test silent worker warmup and speculative partial STT during silence with generation cancellation, never dispatch a partial transcript. These were offline timing probes without Bluetooth, AEC, speaker playback or real-time microphone scheduling.

### Reading the live tables

- `h1` and `h2` reuse clients and break at SSE DONE, as production does on HTTP/1.1. `fresh` constructs a new HTTP/1.1 client outside each timed request. `keep1` and `keep2` drain through end of body. New TCP counts actual HTTPX trace events. Mean tool ms were 656.378 / 766.428 / 648.873 / 530.611 / 574.105 respectively. The baseline six repeats went from 5,248 cached tokens to 7,296 of 7,346. The first request already had a cached prefix.
- `base` uses production request() and 17 tools. `prompt` substitutes a short benchmark-only prompt, `tools` selects six functions, `rows` retains role, label, value and bounds, `ids` omits bounds, `short` combines those reductions. `grouped` keeps each ID and groups labels, `lookup` also omits image, `focused` additionally narrows to click, speak and completion. `minimal` requests minimal reasoning. These variants are controlled experiments with reduced capabilities.
- The [OpenRouter endpoint list](https://openrouter.ai/api/v1/models/deepseek/deepseek-v4.1-flash-1214/endpoints) returned 26 tags. Each was probed with `only`, disabled fallbacks and required parameters. Five accepted the current payload, 23 accepted it after omitting `parallel_tool_calls`. Alibaba, Chutes and DeepSeek direct were excluded by account policy. HTTP 404 is unavailable for that request, not a time. Do not relax policy, ZDR or required parameter checks. Omitting the flag can also open very slow routes. Latency sort selected InferenceNet in all three routing comparisons, throughput selected PrimeIntellect and default mixed PrimeIntellect with Cohere.
- JPEG matrix uses 16:9 height. AX JPEG B and AX body B are exact for case A. Mean B and Mean tool cover all six tasks. Frontier means no other setting had equal or better accuracy, bytes and mean tool latency with a strict gain in at least one. The 270-case mean complete-tool time was 635.707 ms. Timings, costs, completion reasons and per-call usage are retained in JSONL.
496 recorded calls, 472 HTTP 200. Reported cost $0.083939921.

#### Repeated 1440×810 Q80 requests

| Condition | Hits | TTFT | Tool | Total | Bytes | In | Out | Cached | Tail | New TCP |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 1 | 1/1 | 722.58 | 822.079 | 843.538 | 162249 | 7346 | 63 | 5248 | 21.459 | 1 |
| 2 | 1/1 | 492.79 | 565.7 | 582.532 | 162249 | 7346 | 68 | 7296 | 16.832 | 1 |
| 3 | 1/1 | 494.011 | 593.656 | 619.483 | 162249 | 7346 | 65 | 7296 | 25.827 | 1 |
| 4 | 0/1 | 493.445 | 635.869 | 654.306 | 162249 | 7346 | 78 | 7296 | 18.437 | 1 |
| 5 | 1/1 | 451.295 | 557.967 | 580.179 | 162249 | 7346 | 64 | 7296 | 22.212 | 1 |
| 6 | 1/1 | 444.596 | 556.022 | 572.112 | 162249 | 7346 | 65 | 7296 | 16.09 | 1 |
| Median | 5/6 | 493.118 | 579.678 | 601.007 | 162249 | 7346 | 65 | 7296 | 19.948 | 6 |

#### Connection reuse

| Condition | Hits | TTFT | Tool | Total | Bytes | In | Out | Cached | Tail | New TCP |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| fresh | 6/8 | 505.526 | 616.817 | 627.879 | 162249 | 7346 | 65 | 7296 | 18.627 | 8 |
| h1 | 6/8 | 516.296 | 642.086 | 660.38 | 162249 | 7346 | 65 | 7296 | 18.294 | 8 |
| h2 | 8/8 | 464.733 | 575.768 | 592.935 | 162249 | 7346 | 65 | 7296 | 13.72 | 1 |
| keep1 | 5/8 | 407.75 | 534.589 | 554.025 | 162249 | 7346 | 65 | 7296 | 16.353 | 2 |
| keep2 | 5/8 | 435.044 | 589.02 | 606.221 | 162249 | 7346 | 72.5 | 7296 | 20.643 | 1 |

#### Prompt ablations with latency routing

| Condition | Hits | TTFT | Tool | Total | Bytes | In | Out | Cached | Tail | New TCP |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| base | 1/1 | 516.123 | 614.248 | 633.633 | 162249 | 7346 | 64 | 7296 | 19.385 | 1 |
| ids | 0/1 | 644.344 | 770.439 | 831.648 | 160798 | 6725 | 78 | 5248 | 61.209 | 1 |
| minimal | 1/1 | 545.562 | 1866.785 | 1867.723 | 162252 | 7371 | 274 | 0 | 0.938 | 1 |
| no_ax | 0/1 | 495.087 | 706.759 | 724.688 | 159137 | 6155 | 93 | 5248 | 17.929 | 1 |
| no_elements | 0/1 | 595.449 | 781.352 | 814.269 | 159388 | 6230 | 81 | 5376 | 32.917 | 1 |
| no_image | 1/1 | 443.548 | 571.376 | 599.962 | 19582 | 6623 | 68 | 6528 | 28.586 | 1 |
| no_system | 0/1 | 504.995 | 625.834 | 641.629 | 159064 | 6662 | 83 | 0 | 15.795 | 1 |
| no_tools | 0/1 | 368.025 | — | 415.386 | 149707 | 2714 | 39 | 0 | — | 1 |
| prompt | 1/1 | 531.827 | 654.761 | 673.886 | 159473 | 6752 | 68 | 0 | 19.125 | 1 |
| rows | 1/1 | 555.558 | 646.07 | 676.247 | 161599 | 7093 | 65 | 5248 | 30.177 | 1 |
| short | 0/1 | 497.086 | 856.024 | 933.683 | 147576 | 2363 | 79 | 512 | 77.659 | 1 |
| tools | 1/1 | 489.798 | 617.948 | 637.07 | 151803 | 3578 | 63 | 1024 | 19.122 | 1 |

#### Prompt ablations pinned to InferenceNet US

| Condition | Hits | TTFT | Tool | Total | Bytes | In | Out | Cached | Tail | New TCP |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| base | 1/1 | 462.299 | 607.035 | 612.217 | 162305 | 7346 | 65 | 7296 | 5.182 | 1 |
| ids | 0/1 | 554.517 | 732.52 | 779.267 | 160854 | 6725 | 78 | 6656 | 46.747 | 1 |
| minimal | 1/1 | 416.955 | 667.343 | 689.44 | 162308 | 7371 | 79 | 7296 | 22.097 | 1 |
| no_ax | 0/1 | 478.099 | 604.354 | 622.778 | 159193 | 6155 | 79 | 6144 | 18.424 | 1 |
| no_elements | 0/1 | 656.973 | 778.964 | 802.289 | 159444 | 6230 | 79 | 6144 | 23.325 | 1 |
| no_image | 1/1 | 396.236 | 475.668 | 506.709 | 19638 | 6623 | 65 | 6528 | 31.041 | 1 |
| no_system | 1/1 | 449.288 | 696.823 | 725.18 | 159120 | 6662 | 120 | 6656 | 28.357 | 1 |
| no_tools | 0/1 | 388.749 | — | 547.839 | 149763 | 2714 | 17 | 640 | — | 1 |
| prompt | 1/1 | 544.642 | 664.604 | 679.825 | 159529 | 6752 | 70 | 6656 | 15.221 | 1 |
| rows | 1/1 | 463.26 | 553.689 | 573.352 | 161655 | 7093 | 65 | 7040 | 19.663 | 1 |
| short | 0/1 | 468.307 | 606.354 | 631.542 | 147632 | 2363 | 79 | 2304 | 25.188 | 1 |
| tools | 0/1 | 464.271 | 637.721 | 664.429 | 151859 | 3578 | 78 | 3456 | 26.708 | 1 |

#### April 17 grounding with persistent HTTP/1.1

| Condition | Hits | TTFT | Tool | Total | Bytes | In | Out | Cached | Tail | New TCP |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| base | 5/6 | 389.704 | 515.487 | 534.321 | 162305 | 7346 | 64.5 | 7296 | 18.898 | 0 |
| focused | 6/6 | 296.429 | 407.368 | 437.183 | 5744 | 1630 | 64 | 1536 | 18.948 | 0 |
| grouped | 6/6 | 401.543 | 504.621 | 521.062 | 159756 | 6394 | 63.5 | 6272 | 16.739 | 0 |
| lookup | 6/6 | 330.247 | 450.413 | 467.259 | 17089 | 5671 | 64 | 5632 | 21.17 | 1 |
| no_ax | 0/6 | 383.034 | 520.749 | 564.695 | 159193 | 6155 | 78 | 6144 | 20.728 | 0 |
| no_image | 6/6 | 322.861 | 448.344 | 461.184 | 19638 | 6623 | 65 | 6528 | 16.488 | 0 |

#### Full screen versus fixed quadrant

| Condition | Hits | TTFT | Tool | Total | Bytes | In | Out | Cached | Tail | New TCP |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| target base | 1/5 | 394.872 | 534.219 | 555.488 | 168170 | 6221 | 82 | 6144 | 17.275 | 0 |
| target roi | 3/5 | 329.536 | 470.351 | 493.324 | 65264 | 5689 | 80 | 5632 | 21.94 | 0 |
| tiny base | 0/5 | 436.162 | 567.285 | 590.463 | 159444 | 6230 | 78 | 6144 | 23.458 | 0 |
| tiny roi | 2/5 | 355.358 | 515.288 | 555.965 | 49018 | 5698 | 78 | 5632 | 26.641 | 1 |

#### Routing, cap and payload trials

| Condition | Hits | TTFT | Tool | Total | Bytes | In | Out | Cached | Tail | New TCP |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| default base 1440 JPEG 768 | 2/3 | 1018.496 | 1018.563 | 1019.997 | 162232 | 7431 | 64 | 7424 | 2.154 | 3 |
| latency base 1024 JPEG 1024 | 3/3 | 437.65 | 552.769 | 559.174 | 97313 | 6992 | 65 | 6912 | 6.405 | 3 |
| latency base 1024 WEBP 1024 | 3/3 | 577.982 | 670.918 | 703.371 | 62929 | 6992 | 65 | 6912 | 25.491 | 3 |
| latency base 1280 JPEG 768 | 2/3 | 531.021 | 662.704 | 688.341 | 131029 | 7202 | 70 | 7168 | 16.055 | 3 |
| latency base 1280 WEBP 768 | 2/3 | 461.08 | 599.07 | 619.528 | 75741 | 7202 | 80 | 7168 | 22.549 | 3 |
| latency base 1440 JPEG 128 | 2/3 | 493.652 | 668.273 | 685.318 | 162249 | 7346 | 78 | 7296 | 23.962 | 3 |
| latency base 1440 JPEG 256 | 1/3 | 465.21 | 582.576 | 601.474 | 162249 | 7346 | 78 | 7296 | 18.898 | 3 |
| latency base 1440 JPEG 64 | 1/3 | 503.482 | 626.893 | 630.368 | 162248 | 7346 | 64 | 7296 | 3.475 | 3 |
| latency base 1440 JPEG 768 | 3/3 | 510.611 | 649.92 | 654.871 | 162249 | 7346 | 64 | 7296 | 19.651 | 3 |
| latency ids 1440 JPEG 768 | 2/3 | 561.939 | 689.766 | 707.916 | 160798 | 6725 | 65 | 6656 | 18.15 | 3 |
| latency prompt 1440 JPEG 768 | 3/3 | 599.177 | 706.298 | 736.05 | 159473 | 6752 | 67 | 6656 | 19.627 | 3 |
| latency rows 1440 JPEG 768 | 3/3 | 474.98 | 586.427 | 611.24 | 161599 | 7093 | 65 | 7040 | 19.629 | 3 |
| latency short 1440 JPEG 768 | 1/3 | 442.822 | 590.247 | 600.443 | 147576 | 2363 | 81 | 2304 | 19.159 | 3 |
| latency short 768 JPEG 128 | 1/3 | 385.276 | 521.966 | 536.608 | 52924 | 1863 | 81 | 1792 | 16.751 | 3 |
| latency tools 1440 JPEG 768 | 2/3 | 439.479 | 574.751 | 595.489 | 151803 | 3578 | 79 | 3456 | 19.231 | 3 |
| throughput base 1440 JPEG 768 | 3/3 | 640.997 | 642.008 | 644.161 | 162252 | 7431 | 65 | 7424 | 5.913 | 3 |

#### Endpoint probes with fallback disabled

| Endpoint | Parallel TTFT | Tool | Total | Flag omitted TTFT | Tool | Total |
| --- | --- | --- | --- | --- | --- | --- |
| alibaba | HTTP 404 | — | — | HTTP 404 | — | — |
| chutes/fp8 | HTTP 404 | — | — | HTTP 404 | — | — |
| cloudflare | HTTP 404 | — | — | 1320.978 | 1434.776 | 1443.627 |
| cohere/fp8 | 1010.881 | 1062.839 | 1089.117 | 885.242 | 885.272 | 895.828 |
| crusoe/fp8 | HTTP 404 | — | — | 525.64 | 584.355 | 584.713 |
| deepinfra/fp8 | HTTP 404 | — | — | 2281.676 | 2281.89 | 2320 |
| deepseek | HTTP 404 | — | — | HTTP 404 | — | — |
| featherless/fp8 | HTTP 404 | — | — | 1431.522 | 1432.426 | 1433.534 |
| fireworks | HTTP 404 | — | — | 1183.9 | 1381.052 | 1388.292 |
| fireworks/ultrafast | HTTP 404 | — | — | 632.986 | 722.826 | 723.597 |
| fireworks/us | HTTP 404 | — | — | 559.328 | 699.481 | 701.209 |
| inferact-vllm | HTTP 404 | — | — | 857.647 | 949.967 | 951.179 |
| inference-net/fp8 | 434.652 | 542.775 | 568.841 | 505.436 | 634.333 | 659.239 |
| inference-net/fp8/us | 376.823 | 492.536 | 526.384 | 420.783 | 554.531 | 570.309 |
| makora/fp8 | HTTP 404 | — | — | 12915.98 | 12916.552 | 12917.102 |
| modal | HTTP 404 | — | — | 647.28 | 647.311 | 648.268 |
| modal/fast | HTTP 404 | — | — | 3023.09 | 3023.195 | 3070.477 |
| morph/fp8 | HTTP 404 | — | — | 960.58 | 1135.551 | 1136.357 |
| parasail/fp8 | HTTP 404 | — | — | 905.577 | 972.881 | 973.212 |
| pareto-inference/fp8 | 1587.679 | 1684.583 | 1703.407 | 1354.747 | 1411.748 | 1418.818 |
| particle-ai/us | HTTP 404 | — | — | 666.431 | 666.465 | 671.456 |
| particle-ai/us/fast | HTTP 404 | — | — | 625.493 | 629.927 | 630.195 |
| primeintellect | 615.438 | 676.983 | 680.36 | 449.015 | 506.301 | 512.723 |
| relace/fp4 | HTTP 404 | — | — | 847.758 | 847.894 | 855.803 |
| relace/prime | HTTP 404 | — | — | 846.903 | 846.918 | 847.279 |
| tenstorrent/fp8 | HTTP 404 | — | — | 14901.301 | 14901.919 | 14911.664 |

#### JPEG accuracy and cost

| Width Q | Hits | G T M H D A | AX JPEG B | AX body B | Mean B | Mean tool | TTFT | Tool | Total | In | Out | Cached | Frontier |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 1440 Q80 | 13/18 | 3 0 3 1 3 3 | 106950 | 162249 | 143377.167 | 665.407 | 491.869 | 634.721 | 655.066 | 6219.5 | 77.5 | 6144 |   |
| 1280 Q75 | 10/18 | 3 0 3 1 3 0 | 83534 | 131029 | 114561.833 | 654.925 | 473.232 | 647.544 | 666.678 | 6075.5 | 78 | 6016 |   |
| 1024 Q75 | 10/18 | 2 0 1 1 3 3 | 63006 | 103657 | 89121.833 | 681.949 | 499.453 | 637.543 | 657.264 | 5863.5 | 79 | 5760 |   |
| 1024 Q70 | 12/18 | 2 0 1 3 3 3 | 58248 | 97313 | 83805.833 | 636.501 | 476.356 | 614.829 | 630.615 | 5863.5 | 77.5 | 5760 |   |
| 1024 Q65 | 11/18 | 3 0 0 3 3 2 | 53936 | 91565 | 79016.5 | 762.214 | 464.184 | 611.473 | 624.331 | 5863.5 | 78 | 5760 |   |
| 1024 Q55 | 12/18 | 2 0 1 3 3 3 | 47660 | 83197 | 71892.5 | 616.944 | 455.382 | 594.251 | 623.03 | 5863.5 | 76.5 | 5760 |   |
| 896 Q75 | 10/18 | 1 0 3 0 3 3 | 53117 | 90471 | 77070.5 | 625.022 | 484.267 | 617.726 | 632.725 | 5773.5 | 77 | 5760 |   |
| 896 Q65 | 11/18 | 1 1 3 0 3 3 | 45152 | 79851 | 68355.833 | 664.181 | 446.558 | 592.607 | 610.493 | 5773.5 | 77.5 | 5760 |   |
| 896 Q55 | 10/18 | 0 1 3 0 3 3 | 39901 | 72851 | 62544.5 | 584.933 | 438.475 | 585.401 | 605.118 | 5773.5 | 77.5 | 5760 |   |
| 768 Q75 | 14/18 | 3 0 3 2 3 3 | 42789 | 76699 | 64537.167 | 587.375 | 437.945 | 579.468 | 592.741 | 5717.5 | 78 | 5632 | yes |
| 768 Q65 | 14/18 | 2 1 3 2 3 3 | 35961 | 67595 | 57297.167 | 616.648 | 472.767 | 597.995 | 615.954 | 5717.5 | 76 | 5632 |   |
| 768 Q55 | 12/18 | 1 0 3 2 3 3 | 31563 | 61731 | 52466.5 | 584.328 | 428.235 | 570.559 | 609.802 | 5717.5 | 78 | 5632 | yes |
| 640 Q75 | 14/18 | 3 0 3 2 3 3 | 31455 | 61587 | 52345.167 | 655.81 | 453.578 | 624.939 | 649.308 | 5687.5 | 78 | 5632 |   |
| 640 Q65 | 14/18 | 3 0 3 2 3 3 | 26590 | 55103 | 47057.167 | 612.882 | 434.316 | 581.704 | 606.072 | 5687.5 | 78 | 5632 | yes |
| 640 Q55 | 13/18 | 2 0 3 2 3 3 | 23202 | 50583 | 43422.5 | 586.489 | 428.495 | 541.407 | 562.884 | 5687.5 | 77 | 5632 | yes |

#### Visual tasks across all JPEG settings

| Task | Hits | Tool mean | Tool p95 | Tool min | TTFT | Tool | Total | Bytes | In | Out | Cached |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| grid | 31/45 | 635.795 | 725.994 | 518.924 | 442.647 | 588.477 | 612.425 | 76966 | 5772 | 79 | 5632 |
| tiny | 3/45 | 610.198 | 725.174 | 496.49 | 456.204 | 597.704 | 621.824 | 76990 | 5784 | 79 | 5632 |
| messages | 36/45 | 636.834 | 777.727 | 515.157 | 476.618 | 619.922 | 643.216 | 74394 | 5767 | 76 | 5632 |
| target | 24/45 | 648.675 | 865.936 | 515.953 | 469.719 | 621.764 | 646.063 | 74408 | 5775 | 82 | 5632 |
| dot | 45/45 | 590.091 | 688.937 | 499.56 | 460.779 | 578.041 | 604.769 | 27526 | 5757 | 75 | 5632 |
| ax | 41/45 | 692.651 | 1162.34 | 491.61 | 466.036 | 576.181 | 599.584 | 79851 | 6900 | 65 | 6784 |

### IPC proposals for Orchestrator and Swift

**All names and fields below are proposals.** Keep v1 exact until both owners agree. Use the next protocol version in the ready handshake plus explicit capability negotiation before enabling extensions. Old peers continue with v1 pull, full metadata and ordinary action tools. Unknown fields currently fail strict validation.

1. **Push the first relevant post-input frame.** Negotiate `post_action_push`. Carry `observation_id`, display generation, source frame ID and requested max edge/quality on `action.execute`. Swift should timestamp the last completed input and emit the normal `action.result` immediately. Pair the next compositor-presented frame after that input with fresh AX, the same observation and batch IDs, display generation and presentation time. Use the existing frame metadata plus binary pair. Permit a terminal unchanged observation after a bounded quiet period. Store one matching pair even if it arrives before SSE completion. Consume only after successful result correlation or a partial/error result needing inspection. Ignore unrelated diff, stale, duplicate, aborted or pre-input frames. On display handoff require the new display generation. Cancel on user override. If no correlated frame arrives within a trial 80 ms, request one on demand with the same ID and deduplicate the race. Keep the current no-success-on-missing-frame rule. Measure actual capture, AX, encode and present-to-delivery latencies before choosing final deadlines.
2. **Compact AX with lossless reconstruction.** Negotiate `ax_snapshot_v2` with snapshot ID, optional base ID, display/window generation, stable element keys, role dictionary, integer normalized bounds, secure flag, label and value. Encode full rows or add/update/remove deltas. On any base mismatch request a full snapshot. Keep original secure-field masking ahead of all encoding. Test bounded zlib plus base64 of the exact array as the simplest 4.32× wire reduction, with size limits before and during inflate. Decode and validate into the existing Pydantic representation. Maintain an exact local ID map. Provide role-grouped model rows and expose geometry on ambiguity. Require byte-equivalent reconstructed fields and identical ID hit tests across the complete fixture suite before promotion. The six successful lookup probes do not prove universal accuracy.
3. **Original-detail ROI.** Negotiate `region_capture`. Extend `perception.request_frame` with request ID, basis frame ID, display generation, normalized bounds and requested output size. Return actual clipped bounds, parent ID, scale, pixel dimensions and redaction metadata. A model `inspect_region` is read-only. Return local coordinates on the crop and have the daemon map once via `x = round(left + x_local * (right-left)/1000)` and similarly for y. Reject stale geometry instead of clamping a click into another window. Request the full fresh frame for effect verification. The fixed-quadrant experiment improved tiny-date hits from 0/5 to 2/5 and heart hits from 1/5 to 3/5. Prefer a unique AX match when possible.
4. **Bounded native reflex.** Negotiate `watch_and_act` for explicit repeated target tasks in Act only. DeepSeek chooses the target once. The daemon validates the plan against the user's instruction, current app, window, display, frame generation and remaining budget. Proposed start fields are `watch_id, turn_id, basis_frame_id, display_id, window_id, roi, matcher, click_anchor, min_confidence, stable_frames, cooldown_ms, max_hits, timeout_ms`. Matchers are declarative color and size ranges, an in-frame template rectangle, a bounded visual change against a reference, or text via AX/Vision. No executable code. Allow one left click per unique match with an in-window hit test. Exclude secure and redacted regions, overlay pixels, ambiguous targets, app switching and unverified external actions.
   - Swift owns a latest-only 60–120 Hz pixel buffer and native event injection. Use vImage or Metal for ROI downsampling, color masks, connected components, template matching and diffs. Run AX or OCR on changed regions off the critical path. Recheck the exact window, generation and physical-input ownership immediately before clicking. Require stable evidence, disappearance or motion before rearming, and no second click on an unchanged target.
   - Keep the 18-action budget including every local hit. A 400/min sustained run over a minute needs an explicitly scoped benchmark budget or a separately agreed bounded product policy. No silent cap bypass. Return `watch.progress` with cumulative hits and timing counters at low frequency, then `watch.result` with reason, counts, last observation, misses, ambiguity, and mean/p50/p95 timings. Follow with a correlated frame for verification. Use idempotent `watch.cancel`. Swift must synchronously revoke on mouse/keyboard takeover, Esc+Esc, window or display change, Guide, disconnect, timeout, redaction, or no progress. Daemon also cancels on barge-in, spend cap and stop. Return control to DeepSeek only with a valid new observation and live ownership.
   - **Feasibility only.** The `reflex.py` CPU probe inspected every fourth pixel per axis on generated 1440×810 RGB buffers. A stable blue circle after ambiguous distractors was detected once in 200/200 trials at each simulated cadence, zero false detections on this fixture. Measured CPU mean/p95 was 0.224/0.249 ms over 2,000 frames and 0.225/0.240 over 4,000. Uniform phase plus two-frame confirmation modeled 25.753 ms at 60 Hz and 12.989 ms at 120 Hz. These numbers exclude actual scheduling, capture, input injection, app response and target respawn. Do not present these as device reaction times.

### Daemon rollout and acceptance gates

1. Add timing spans for source presentation, capture, AX, encoding, IPC arrival, HTTP connection reuse, first token, complete validated call, dispatch, OS input and visible effect. Use monotonic clocks with a measured cross-process offset. Track click reaction from first eligible **visible** frame to native input, and completion separately. Count successful clicks/min over the full wall-clock interval including initial planning, misses, retries and pauses. Also report steady-state separately. Trial 350+ valid hits/min, mean ≤150 ms and native goal under 50 ms on a controlled target with known respawn delay. Track p50/p95/p99, false clicks, lost frames, stop latency, bytes, live token cost and recorder drops.
2. Keep early desktop dispatch on complete validated JSON. Drain the terminal SSE tail concurrently with native input and correlated observation. Avoid interpreting data after DONE. Bound drain time, close on malformed streams and propagate cancellation immediately. Keep cost accounting and duplicate prevention. Try 30 s idle reuse and a non-billable same-origin connection warmup on session start. Compare HTTP/2 versus drained HTTP/1.1 again. Canonicalize a fixed system/tool prefix per mode and capability set, keep volatile state last, and compare byte-identical orjson serialization with HTTPX. Cache hits depend on upstream token prefixes. Do not pad prompts just for cache hits.
3. Batch 2–3 predictable actions in Normal and 2–6 in Fastest under existing 3/8 limits. Use current `batch_actions` with stop-on-change, e.g. focus an already verified editable field and type a draft. Require a fresh observation across app changes, modal transitions, recipient selection, submission or an unknown outcome. Charge every expanded repeat. Preserve shortcut checks and Guide exclusion. Reconcile completed prefixes on errors. Never replay a send on missing feedback.
4. Generalize focus tracking from Calendar and Messages to the source window identity for Finder, native, web and Electron apps. Detect expected versus unexpected navigation, changed titles, changed AX rows, newly focused controls, changed regions and error dialogs. Return compact structured deltas and explicit failed preconditions. Reject stale IDs and out-of-window coordinates. Force a different strategy or stop after unchanged repeats, budget every reasoning-only retry and retain the 18-action ceiling. Verify final effects using fresh evidence, including dates, recipients and delivery. Compare semantic-only, screenshot and ROI strategies on unseen dashboards, dialogs, file lists, tables, scrolling and cross-display moves. Measure end-to-end task success alongside latency.
5. Repeat the same shuffled conditions before and after **each** change. Preserve row-level samples, commit, model, route, profile, versions, network and hardware. Compare paired hit-rate changes and confidence intervals across different screens, cold versus warm caches and actual inter-action gaps. Test degraded links, replayed/late frames, blank surfaces, negative examples, sleep/wake, physical takeover and recorder on/off. Reject throughput wins that introduce erroneous input, duplicate effects or privacy regressions.

### Reproduction and verification

Commands were run from `daemon/` unless specified. Live diagnostics use Keychain service `com.opendive.openrouter` in memory, never serialize headers and never execute the returned action. The diagnostic client uses a 20 s timeout and stops after the reported cost reaches the per-invocation threshold (default $0.15, evaluated after each response). The scripts refuse to overwrite samples. Use new run names for subsequent rounds. Dependencies from `uv run --with` were Pillow 13.0.0, h2 4.4.1 and orjson 3.13.0. The JSONL names below correspond to the raw series. The second matrix script stopped after 55 rows on a TLS record error. The resume invocation completed its remaining 125 rows. No verification was disabled.

```sh
uv run --with h2 --with pillow --with orjson python -m benchmarks.live --live --name baseline cache ablate providers
uv run --with h2 --with pillow --with orjson python -m benchmarks.live --live --name vision matrix
uv run --with h2 --with pillow --with orjson python -m benchmarks.live --live --name endpoints matched serial
uv run --with h2 --with pillow --with orjson python -m benchmarks.live --live --name tuning --reps 3 tune
uv run --with h2 --with pillow --with orjson python -m benchmarks.live --live --name transport --reps 8 connections
uv run --with h2 --with pillow --with orjson python -m benchmarks.live --live --name repeat --offset 1 --reps 2 matrix
uv run --with h2 --with pillow --with orjson python -m benchmarks.live --live --name resume --skip 55 --offset 1 --reps 2 matrix
uv run --with h2 --with pillow --with orjson python -m benchmarks.live --live --name grounding --reps 6 grounding
uv run --with h2 --with pillow --with orjson python -m benchmarks.live --live --name zoom --reps 5 zoom
uv run --with h2 --with pillow --with orjson python -m benchmarks.local > benchmarks/cpu.json
uv run --offline python -m benchmarks.voice > benchmarks/speech.json
uv run --offline python -m benchmarks.reflex > benchmarks/reflex.json
uv run python -m benchmarks.report
uv run ruff format benchmarks
uv run ruff check src tests benchmarks
uv run ruff format --check src tests benchmarks
```

- The report reads the recorded files offline. Pass alternate JSONL paths for future rounds. Raw byte counts reflect the run date, exact prompt, fixture and HTTPX version. A separate in-memory validation checked 496 recorded calls, 270 unique resolution/task/repetition tuples, ordering of TTFT, tool and total, hit-box and ID scoring, and absence of the Keychain credential in every benchmark file.
- Ruff passed for 32 files. From the root, after exporting `PYTEST_ADDOPTS='-o cache_dir=daemon/.pytest_cache'`, `uv run --project daemon pytest` passed 167 tests in 13.57 s. No live desktop input, native Swift benchmark, AirPods trial or new protocol implementation was performed in Phase 1.

## Phase 2 Scoreboard (Before vs After)

- Transport checkpoint. Added orjson with stdlib fallback, 30 s idle reuse, anonymous background HEAD warmup and a 250 ms terminal drain in the SSE producer. Timing spans include connection reuse, first delta, first complete arguments and bytes. `uv lock` added orjson 3.13.0. Ruff passed and 171 tests passed in 13.43 s. `cd daemon && uv run --with pillow python -m benchmarks.checkpoint --live` recorded 4/4 reused TCP connections including the first POST after HEAD, versus 0/6 reused at baseline. Same 162,249 B reference, 7,346 tokens, tool 819.780 and 480.550 ms vs previous 579.678 ms median across six. Small samples cannot establish a latency gain. Four calls cost $0.000477904.
- IPC checkpoint. Added v1.1 capability intersection on every start, optional timing and capture schemas, post-action correlation and deadline-based fallback. v1 retains legacy pull and settle. Normal changed from 1280 Q75 to 1024 Q65 (131,029 → 91,565 B with the Phase 1 AX fixture), Fastest 1024 Q70 to 768 Q65 (97,313 → 67,595 B before context changes). Push waits at most 140+80 / 70+80 ms after ACK before a correlated pull. `cd daemon && uv run --with pillow python -m benchmarks.local > benchmarks/push_after.json` measured median ACK to paired frame Normal 155.062 → 0.768 ms and Fastest 53.140 → 0.897 ms, n=10 per mode, recorder on, simulated immediate Swift peer. Native settle, AX and compositor timing remain unmeasured.
- IPC checkpoint passed 175 tests in 13.80 s. The existing standalone Swift v1 decoder test now supplies placeholder aliases for two optional Swift types when defined outside Messages.swift. It verifies the unchanged nine v1 action payloads only. Python tests exercise negotiated payloads, invalid IDs, fallback and the late push race.
- Context checkpoint passed 178 tests in 14.27 s with Ruff lint and format clean. Latest-only media and AX apply to Guide and Act. Role grouping retains exact IDs and bounds on blank or duplicated labels. New read-only inspect_region requires negotiated roi_capture, a basis frame, matching request ID and rectangle. It requests 1024 Q75 without AX, then maps validated crop-relative coordinates back into viewport coordinates. Added cross-app focus and window, AX and image deltas plus batching guidance.
- Repeated `cd daemon && uv run --with pillow python -m benchmarks.local > benchmarks/context_after.json` and `uv run --with pillow python -m benchmarks.checkpoint --live` (context_after.jsonl). Guide turn 20 at fixed 1440 Q80 went from three images and 20 AX tables, 509,493 B to one each, 163,629 B. AX text 2,703 → 1,013 B. Reference prompt 7,346 → 6,707 tokens. Full Normal 131,029 B / 7,202 tokens → 89,929 B / 6,351 tokens. Fastest 97,313 B / 6,992 tokens → 65,959 B / 6,207 tokens. Normal tool 600.415 → 659.570 ms and Fastest 544.194 → 499.646 ms (single samples). Four more calls reused connections. Combined 8-call spend $0.001586458. No native click rate or universal accuracy claim.
- Paused after priority 3 at 7% remaining with clean pytest and Ruff checkpoints. Resumed after the Dec 15 02:39 Eastern reset and completed priorities 4 and 5.
- Reactive checkpoint passed 203 tests. The daemon now advertises all four capabilities. Only Act with negotiated reactive_reflex exposes reactive_click. All five signatures validate before dispatch. One loop per user command counts as one dispatch, capped separately at 300 native actions and 60 s. Reject stale focus, secure intersections and unrequested destructive key chords. Barge-in, override, stop or configuration interruption cancels the loop. Match event and ended IDs, record actions, stale rejections, p50/p95 and CPM, then require verification before continuing. Missing end or frame halts the turn. The final Swift round-trip tests supersede the interim aliases above and compile the real Messages.swift and MessagesV11.swift for legacy actions, capture_after, crop requests, reactive.start and reactive.cancel.
- Final context tuning grouped repeated numbered labels while keeping exact sparse IDs. The first compact trial selected e33 on only 2/6 AX requests. Pin up to four unique controls matching words in the current goal and clear matches on every observation. The interim phase2_match no-AX trial still included a pin and is excluded from the comparisons below. The final control removes both AX and the pin.

### Final measured results

Production Router, DeepSeek via InferenceNet. Public Apple Calendar sidebar screenshot with a manually constructed 46-element AX fixture. Times are client medians in ms. Tool time ends at the first complete arguments. Phase 1 scores use the original benchmark hit rule. Phase 2 scores count the exact requested e33 ID. Request bytes are serialized HTTP body bytes.

| Case | Bytes | Input tokens | TTFT | Tool | Total | Hits |
|---|---:|---:|---:|---:|---:|---:|
| Before, 1440 Q80 | 162249 | 7346 | 493.118 | 579.678 | 601.007 | 5/6 |
| After, 1440 Q80 v1 | 160314 | 6563 | 414.377 | 502.283 | 520.623 | 6/6 |
| After, 1440 Q80 without AX or pin | 159578 | 6262 | 433.748 | 581.798 | 599.933 | 0/3 |
| Before, Normal 1280 Q75 | 131029 | 7202 | 531.021 | 662.704 | 688.341 | 2/3 |
| After, Normal 1024 Q65 v1 | 89630 | 6207 | 448.415 | 542.290 | 559.077 | 3/3 |
| After, Normal 1024 Q65 v1.1 | 92800 | 7362 | 481.052 | 576.373 | 592.501 | 3/3 |
| Before, Fastest 1024 Q70 | 97313 | 6992 | 437.650 | 552.769 | 559.174 | 3/3 |
| After, Fastest 768 Q65 v1 | 65660 | 6063 | 465.761 | 586.826 | 603.997 | 1/3 |
| After, Fastest 768 Q65 v1.1 | 68830 | 7218 | 504.639 | 582.178 | 604.637 | 2/2 |

- All 49 paid Phase 2 calls reused TCP after warmup, compared with 0/6 in the original trace. Combined reported spend was $0.008847240. The final run spent $0.003111882 on 20 calls, reaching the script's soft $0.003 cutoff before the third v1.1 Fastest trial. Of 17 final AX calls, 15 selected e33. Two v1 Fastest calls guessed pixels (150,369) and (166,346). No conclusion about general accuracy from this single task. Cache state, load and sample count vary. Fastest median tool time increased despite smaller payloads.
- AX text shrank from 2,703 to 618 B. The incremental prompt cost including metadata and matches fell from 1,191 to 301 tokens (3.96× smaller). Enabling both new Act tool schemas adds 3,170 B and 1,155 tokens versus the new v1 catalog. With all capabilities, Normal and Fastest body bytes fell 29.2% and 29.3%, while total input tokens rose by 160 and 226 respectively.
- Guide turn 20 at fixed 1440 Q80 fell from 509,493 B to 163,330 B, three images and 20 AX tables to one of each. With the new settings and ROI tool it measured 93,055 B Normal and 69,084 B Fastest. Act also retained one image and one AX table. Median serialization fell from 0.338833 to 0.015979 ms (300 samples). Context add plus messages rose from 0.160958 to 0.217563 ms.
- Recorder-on authenticated WebSocket loopback, 10 samples per profile. Median action ACK to paired frame fell from 155.062 to 0.796417 ms Normal and 53.140 to 0.684563 ms Fastest. Push p95 was 1.007589 and 0.977254 ms. Same-build v1 pulls measured 155.225667 and 55.091770 ms. The simulated Swift peer had pre-encoded frames ready immediately. These numbers exclude native settle, compositor, AX extraction, encoding and physical input. No live desktop clicks were issued. Verify the 150 ms / 350 CPM target separately on a native target with reactive.ended telemetry.

### Phase 2 verification commands

From daemon/ the final benchmarks used `uv run --with pillow python -m benchmarks.local > benchmarks/phase2_local_final.json` and `uv run --with pillow python -m benchmarks.checkpoint --live --full --reps 3 > benchmarks/phase2_final.jsonl`. Intermediate live runs used the same checkpoint module with `--live` or `--live --full`. Outputs are local ignored files. No private desktop screenshots were sent.

From daemon/ ran `uv run ruff format src tests benchmarks`, `uv run ruff check src tests benchmarks` and `uv run ruff format --check src tests benchmarks` (36 files clean). From repository root exported `PYTEST_ADDOPTS='-o cache_dir=daemon/.pytest_cache'` and ran `uv run --project daemon pytest` (206 passed in 14.98 s). The last regressions cover sparse numbered labels and stale pin removal, crop-relative batches and Guide drawings, and metadata arriving before ACK.

## Phase 3 Scoreboard (Before vs After)

### Live model results

The same 1024 Q65 Calendar fixture with all v1.1 capabilities dropped from **7,362 to 3,212 input tokens** (56.4% smaller). Model-facing tools no longer carry the full dispatch validator tree. Each mode sends only its own tools plus speech, completion and negotiated zoom. The runtime Pydantic models, batch union validation, Swift actions and IPC contract are unchanged.

| Median or score | Phase 2 | Phase 3 |
|---|---:|---:|
| Calendar body, bytes | 92,800 | 81,478 |
| Calendar cached tokens | 7,296 | 3,200 |
| Calendar TTFT, ms | 436.8725 | 393.789 |
| Calendar first complete tool, ms | 554.0315 | 535.774 |
| Calendar exact target ID | 4/6 | 5/6 |
| Cross-app first decision | 24/36 (66.7%) | 35/36 (97.2%) |
| Cross-app median input tokens | 7,148 | 2,980.5 |
| Cross-app median body, bytes | 48,314 | 36,884 |
| Cross-app TTFT, ms | 439.2045 | 386.3135 |
| Cross-app first complete tool, ms | 556.2955 | 513.7355 |

Shuffled adjacent pairs used DeepSeek through InferenceNet, reasoning disabled, Normal Act, all capabilities. The stored Phase 2 baseline in `daemon/benchmarks/data/phase2.json` freezes the system prompt and catalog from defab97. The harness adds first-step grounding to the candidate's state tail only. The static prompt and tools stay byte-stable for a fixed mode and capability set. Actual provider cache hits vary. The Calendar run used seed 751 and six pairs. One new miss used reactive_click on a static date. The suite used seed 625, two pairs per task, a public Calendar screenshot with manual AX and synthetic screens for the others. No private frames, live desktop inputs or messages were involved. This measures first decisions and validated arguments. It cannot establish end-to-end success rates or generalize to all apps.

### Live per-tool token audit

Measured marginal prompt tokens by adding one tool at a time to the same tiny request. The first row also carries the shared function-calling wrapper. Guide-only rows were measured by continuing the diagnostic sequence after the Act tools. They cost zero in the new Act request. Before and after were 5,789 and 1,719 incremental Act tokens (earlier Phase 2 estimate 5,787), 15,676 and 4,945 bytes of compact tool JSON. The new Guide catalog is 3,438 bytes. InferenceNet served all tool trials except the new empty control, which returned the same five-token count from Particle AI.

| Tool | Before | After |
|---|---:|---:|
| `mouse_click` | 452 | 355 |
| `mouse_move` | 148 | 74 |
| `mouse_drag` | 186 | 112 |
| `scroll` | 172 | 97 |
| `type_text` | 97 | 76 |
| `key_press` | 106 | 77 |
| `focus_app` | 70 | 59 |
| `wait` | 73 | 56 |
| `batch_actions` | 1690 | 139 |
| `annotate_highlight` | 339 | 173 |
| `annotate_arrow` | 230 | 137 |
| `annotate_diagram` | 454 | 233 |
| `annotate_callout` | 181 | 113 |
| `annotate_draw` | 237 | 134 |
| `clear_annotations` | 58 | 52 |
| `speak` | 74 | 65 |
| `task_complete` | 67 | 59 |
| `reactive_click` | 1002 | 450 |
| `inspect_region` | 153 | 100 |

The original batch schema embedded eight step variants with duplicated arguments. The slim schema enumerates desktop tool names and refers the planner to each tool's existing arguments. Shared guidance gives one batch example and keeps limits, verification and submission rules. Runtime parsing still rejects malformed actions. Guide excludes desktop, batch and reactive tools. Act excludes all six annotation tools.

### Cross-app detail

Each cell shows before → after. TTFT and complete tool are median client milliseconds. Triggering the right batch requires the complete edit sequence in one call. A click that only starts the sequence misses. Reactive tasks check mode, signature, region, primary click, action cap, timeout and stop count. The compact request took longer on some tasks, including the full three-action batch where the old output only selected a field.

| Task | Hits out of 2 | TTFT | Complete tool | Input tokens | Bytes |
|---|---:|---:|---:|---:|---:|
| allow | 0 → 2 | 578.013 → 457.256 | 867.283 → 750.1615 | 7121 → 2941 | 40373 → 28943 |
| batch | 0 → 2 | 366.4375 → 501.382 | 448.301 → 752.1465 | 7131 → 2981 | 44679 → 33356 |
| calendar | 2 → 2 | 494.886 → 386.5705 | 612.2915 → 489.476 | 7362 → 3212 | 92800 → 81478 |
| canvas | 2 → 2 | 435.6915 → 422.0065 | 551.785 → 525.0985 | 7089 → 2909 | 38944 → 27514 |
| draft | 1 → 2 | 389.0375 → 346.2295 | 559.907 → 536.9245 | 7163 → 2983 | 46100 → 34670 |
| edit | 2 → 2 | 473.229 → 377.8265 | 608.021 → 469.974 | 7261 → 3111 | 51231 → 39908 |
| event | 2 → 2 | 403.3135 → 493.814 | 492.971 → 604.5605 | 7179 → 2999 | 52125 → 40695 |
| field | 2 → 2 | 461.4625 → 366.217 | 556.2955 → 453.6175 | 7259 → 3109 | 51221 → 39898 |
| open | 2 → 2 | 456.2355 → 385.3745 | 578.722 → 536.8355 | 7145 → 2995 | 62006 → 50683 |
| react | 2 → 2 | 569.3035 → 406.872 | 1101.351 → 852.5105 | 7125 → 2945 | 39096 → 27666 |
| recovery | 2 → 2 | 438.3305 → 344.899 | 533.298 → 451.9355 | 7145 → 2965 | 45177 → 33747 |
| rename | 0 → 1 | 487.2825 → 441.0255 | 572.066 → 575.5715 | 7151 → 2971 | 62039 → 50609 |
| save | 2 → 2 | 412.424 → 404.848 | 499.372 → 501.178 | 7256 → 3106 | 51215 → 39893 |
| scroll | 0 → 2 | 394.921 → 405.623 | 597.3015 → 604.2355 | 7129 → 2965 | 61959 → 50575 |
| send | 0 → 2 | 352.9765 → 283.5315 | 483.515 → 400.5605 | 7175 → 2995 | 46200 → 34770 |
| tab | 2 → 2 | 450.7645 → 365.125 | 531.956 → 451.224 | 7138 → 2958 | 48312 → 36882 |
| thread | 1 → 2 | 1218.6235 → 352.829 | 1329.627 → 429.060 | 7160 → 2980 | 46107 → 34677 |
| toggle | 2 → 2 | 419.988 → 400.518 | 506.4395 → 525.0455 | 7142 → 2962 | 48316 → 36886 |

The first pilot split edits, used pixel ROIs and included timing words in button labels. The scorer initially assumed negative scroll deltas meant down. Read-only verification of Swift ActionExecutor established positive dy for down. Corrected before scoring the final trials. A four-repeat intermediate suite reached 60/72 vs 48/72, with only 1/4 exact Calendar hits. The final revision pins a unique first-click AX ID or an unambiguous same-row control, clears it on the next observation, and supplies the signed scroll example. The remaining suite miss selected the correct Finder row but omitted Return to begin renaming. No task's hit count regressed in the final two-repeat sample.

**Total Phase 3 spend was $0.041485602 across 380 paid calls**, including all diagnostics, pilots and retests. No further paid requests are required. Local aggregate charges live in the ignored phase3_charges.jsonl under benchmarks. CLI runs share a conservative $0.047 cumulative stop threshold.

### Voice replay on Apple Silicon

Real local Silero, Whisper and Kokoro workers ran offline in separate processes, with the same six synthetic PCM clips paced at 32 ms per packet for each profile and version. The benchmark sink records delivery to the daemon's binary output callback. It excludes Bluetooth, physical speaker and WebSocket playback latency. The replay compares defab97 workers with Phase 3 using the same benchmark driver. Times below are ms.

| Metric | Normal before → after | Fastest before → after |
|---|---:|---:|
| First nonempty Silero packet | 18.377 → 0.502 | 20.174 → 0.422 |
| Median post-endpoint STT wait | 518.9295 → 0.053 | 516.8065 → 130.526 |
| 850 ms pause, wait after final endpoint | 914.154 → 0.050 | 518.352 → 134.509 |
| Median first audio, six phrases | 69.799 → 65.7125 | 72.2535 → 67.9165 |
| First audio, two-clause sentence | 149.862 → 50.671 | 134.309 → 55.655 |
| Entire two-clause synthesis | 150.646 → 150.580 | 135.139 → 157.292 |
| Whisper worker ready | 918.629 → 1391.547 | 1109.741 → 2101.516 |
| Correct words with equivalent dates | 6/6 → 6/6 | 6/6 → 6/6 |
| Ordinal-sensitive comparison | 6/6 → 6/6 | 5/6 → 5/6 |

- Replayed Open Calendar, Thursday the 17th, message to Alex, Calendar is open, December 25th and the Thursday command with exactly 850 ms inserted silence. Both Fastest runs rendered December 25 without the ordinal suffix. Both scores are retained. No live AirPods recording, user audio or remote voice endpoint was used.
- Pre-roll remains 1,216 ms. Onset remains 192/352 ms. Silence boundaries remain Fastest 768 ms and Normal 960/1,280 ms. Workers silently prime Silero and reset its history, run a short bounded silent Whisper decode and discard Kokoro warmup output. This shifts some cost into worker startup. Full decoding still takes about half a second. Normal's near-zero wait reflects work completed during silence.
- Speculation starts after 416 ms Normal or 384 ms Fastest. A generation change, VAD resumption, suspicious energy or reset invalidates the preview. Only endpoint handling may publish. Empty or failed previews retry on full audio. PTT bypasses speculation. The first Fastest prototype returned an incomplete phrase at the 850 ms pause. Fastest now holds a dangling phrase or rising onset for the remainder of a 512 ms grace interval after its endpoint. The new onset cancels publication and merges the PCM segments. This heuristic can delay commands ending in a preposition and cannot detect every possible pause.
- Kokoro now emits each clause and generator output through the worker pipe immediately. The daemon forwards PCM packets, tracks the echo window, records one clip per queued sentence and drains cancelled worker frames. The tradeoff was a longer total Fastest synthesis for the two-clause sample. The first usable audio was earlier in both profiles.
- Guide has a separate static system prompt for teaching and annotations. Its tool list and prompt are tested offline. Paid trials covered Act. No Swift, IPC contract, model weights or external services were changed.

### Phase 3 reproduction

From `daemon/`, the live commands below are billable and share the local budget ledger. The final cross-app report command is offline. Intermediate trials used seeds 419, 743 and 392 and the diet smoke used two and eight pairs. The six-pair and seed 625 runs above include the final AX hints.

```sh
uv run --with pillow python -m benchmarks.diet --live --tools before > benchmarks/phase3_tools_before.jsonl
uv run --with pillow python -m benchmarks.diet --live --tools after > benchmarks/phase3_tools_final.jsonl
uv run --with pillow python -m benchmarks.diet --live --reps 6 > benchmarks/phase3_ground_calendar.jsonl
uv run --with pillow python -m benchmarks.cross_app --live --reps 2 --seed 625 > benchmarks/phase3_ground_cross.jsonl
uv run python -m benchmarks.cross_app --report benchmarks/phase3_ground_cross.jsonl
uv run python -m benchmarks.voice --clips benchmarks/phase3_clips.json --speed normal
uv run python -m benchmarks.voice --clips benchmarks/phase3_clips.json --speed fastest
```

The paired voice replay ran the same module via `uv run python` and subprocesses with the current Python interpreter. For the old side only, a temporary package under daemon/benchmarks used `git show defab97:daemon/src/opendive_daemon/<module>.py` for __init__, protocol, worker and voice on PYTHONPATH. The replay deleted the temporary package on exit. Raw local outputs are ignored.

Final verification used `uv run ruff format src tests benchmarks`, `uv run ruff check src tests benchmarks` and `uv run ruff format --check src tests benchmarks` from daemon/ (39 clean files). From the root, `export PYTEST_ADDOPTS='-o cache_dir=daemon/.pytest_cache'` then `uv run --project daemon pytest` passed all 219 tests in 14.88 s. `git diff --check -- daemon handoffs/codex.md` passed. Existing prompt assertions now check the compact wording, both coordinate conversions and the fresh-observation rule.

## Phase 4 Final Scoreboard

Headless DeepSeek planning on generated images and AX data only. No screen capture, native input, window interaction or execution of returned calls. The Calendar sidebar was generated locally to avoid downloading the Phase 3 public fixture.

| First-turn plans | Complete run before final tuning | Latest two trials per case, combined |
|---|---:|---:|
| Cross-app, 18 tasks | 29/36 | 36/36 |
| Reactive + Guide + static controls + Finder | 19/20 | 20/20 |

- Finder improved from Phase 3's 1/2 to 2/2 in both full suites. The miss selected the correct row but omitted Return. A unique matched Finder row plus explicit select, rename and Return intent now pins both steps together. Input fell from 2,971 to 2,955 tokens.
- All five modes passed 2/2 each on the latest versions. Checked exact mode, signature, region, click, count, timeout and stop count. Visible date and button controls used ordinary clicks 4/4. Guide passed 4/4 with highlight or paired arrow and callout, including geometry and IPC serialization. Matched AX centers fixed raw pixel arrows. Additional hints distinguish template from search area, preserve count and ROI, remove timing words from labels and reduce redundant focus calls.
- The combined results include targeted reruns, not an independent clean sweep. Cross-app retained 24 trials and replaced 12 for six changed cases. Planning retained 16 and replaced four for two changed cases. The blue-target task is shared. Offline rescoring checked current request byte counts and hit rules. Cross-app median input was 2,950 tokens, TTFT 402.79 ms and first complete tool 587.97 ms. Results measure planner output only.
- OpenRouter reported **$0.018393656 for 135 responses**. One additional request failed with a TLS alert before headers and returned no billing information. A new connection completed the suite. Live checks stopped with headroom under the $0.02 cap.
- From daemon/ ran `uv run --offline --with pillow python -m benchmarks.reactive_plan --live` with `--cross --seed 625 --reps 2` and `--seed 870 --reps 2`. Reran with `--only diff_centroid react allow send draft scroll recovery --reps 2 --seed 281`, then `--only recovery --reps 2 --seed 519`. Earlier pilots used seeds 1703, 214 and 705. Local files are benchmarks/phase4_*.jsonl. Use `uv run --offline python -m benchmarks.reactive_plan --report benchmarks/phase4_verify.jsonl` for the single planning run.
- With UV_OFFLINE=1 and PYTEST_ADDOPTS='-o cache_dir=daemon/.pytest_cache', `uv run --project daemon pytest` passed 235 tests in 15.24 s. From daemon/ `uv run ruff check src tests benchmarks` and `uv run ruff format --check src tests benchmarks` passed for 41 files. No contract change.

## v0.0.2 P0 findings and verification

### What happened in the flight recorder

- Read `latest-daemon/daemon.jsonl` first. It resolved to session `20261215_145503_d5625aeb-7774-4ab5-a55d-cf9ff87e2bf2`. The stock-market request produced **one Whisper final, one user entry, one turn** (`5406a3a9`). Two different model calls asked to submit the identical Google Finance indexes URL. The daemon dispatched both at monotonic 702524537 and 702533422 ms, **8,885 ms apart**. Both returned OK. The browser showed the URL in AX after the first submit and the Google Finance stock-market title after the wait. Two intervening crops had blank titles and no AX. The model refocused Chrome, pressed Cmd+L and submitted again. Earlier actions were still in history. The unchanged-UI detector reset across changing observations and there was no durable submission check. Three further zoom requests past the cap ended the turn with `repeated_rejection` after 17.232 s. No TTS ran in that turn.
- The speech came from **two later final summaries**. ADP queued 13,575 + 4,775 ms and Freeform queued 5,700 + 5,650 ms. Each second sentence was an unsolicited explanation. Four distinct sentence jobs ran once each. The half-duplex playback gate discarded **572 + 353 mic packets** before VAD, so speech could not interrupt playback. The log cannot establish what the discarded packets contained.

### Changes

- Per-turn progress now checks HTTP(S) URL submissions by exact trimmed text and app before dispatch, including batches and typing followed by Return. Successful prefixes are remembered across UI changes. The model receives a recoverable error on a repeat. A failed submission with zero completed steps can retry. Another command gets a fresh ledger. Deliberately visiting the identical URL twice in the same app in one command is also blocked. Zoom feedback retains the parent window title without reusing stale AX IDs. Follow-ups flag exhausted zoom and ask the model to finish a show request once visible.
- Replayed text envelope IDs, superseded input starts, stale decodes and duplicate publication of one VAD segment are suppressed. Segment identity avoids time-based deduplication of legitimate repeated commands and preserves quick continuations.
- The first planning request stays byte-identical. Follow-up system instructions limit speech to one sentence and 15 words unless asked for detail. The local rule also applies on the first response and to action-limit notices. It keeps the public reply in the drawer, shortens numeric lists and asides for speech, and directs the user to the transcript when a long sentence cannot be shortened cleanly. Detail intent detection is English-oriented. Replaying the logged summaries through local Kokoro yielded **4.45 s** for ADP and **3.60 s** for Freeform.
- `tts_enabled` defaults to true. An omitted start field preserves any configuration sent ahead of start. Disabling playback leaves the mic, transcript and desktop turn active, skips reply synthesis and stops playback immediately. A silent model warmup already started before configuration may finish. `audio.interrupt` maps click/hotkey to `user_interrupt`, mute to `tts_muted`, and speech to `barge_in`. Only the setting persists mute. A generation check protects both synthesis and the locked socket write. Stop clears the queue, tail, reference audio and playback deadline. The current native kernel may finish privately. Its pipe drains to the response boundary and further clauses are never queued.
- Mic packets during playback now use normalized waveform matching against the recent 24 kHz output resampled to 16 kHz. Independent speech stops audio at VAD onset. Recent transcript matching still filters delayed echo before interrupting desktop work. Onset, pre-roll and endpoint rules are unchanged. Swift must forward mic samples during playback or send an explicit interrupt. No device capture, playback through speakers, screen access or live desktop input was used.

### Verification

From daemon/ with `UV_OFFLINE=1`, ran `uv run pytest` (**255 passed in 15.01 s**, including 20 P0 regressions), `uv run ruff check .` and `uv run ruff format --check .` (42 clean files). The recorder test checks both the full drawer text and the actual shorter audio. `git diff --check -- daemon handoffs/codex.md` passed from the root.

- `uv run python -m benchmarks.voice --interrupt` used real offline Kokoro and an in-memory IPC sink. Stop handling took **0.128 ms** during inference and **0.082 ms** after the first packet. Zero late packets arrived. The same worker produced all 129,600 bytes of the next reply both times. Synthetic attenuated 123 ms delayed loopback matched **179/179** packets, independent noise **0/179**, median matching cost 0.354/0.374 ms per 32 ms packet. These timings exclude device buffering, VAD onset and Swift. Physical AirPods overlap remains unverified.
- `uv run --offline --with pillow python -` regenerated both synthetic suites via `benchmarks.reactive_plan.suite/plans`. Before/after serialized request SHA-256 prefixes matched (`d8b71ca5d9c7` cross-app, `2447d631f27c` planning). Offline rescoring the same Phase 4 composite logs retained **36/36 and 20/20**. Historical first-turn medians remain 2,950 and 2,942.5 input tokens, 35,690.5 and 31,994.5 bytes. Follow-up hints add context only where applicable. No paid calls or new cloud latency claims.
- The same offline Python entry point ran `benchmarks.local.loopback` with `synthetic_calendar`, push enabled, recording off, five ten-action runs per profile against 169b50a and this build. Median of run medians for ACK to capture was **0.383 → 0.362 ms Normal** and **0.361 → 0.385 ms Fastest**. Mock planning to ACK was **0.656 → 0.637 ms** and **0.583 → 0.646 ms**.

Ran `uv run python -m benchmarks.voice --clips benchmarks/phase3_clips.json --speed normal` and the same command with `--speed fastest`. Six synthetic phrases per run included the 850 ms pause. Original baseline and last P0 replay in ms follow.

| Metric | Normal before → after | Fastest before → after |
|---|---:|---:|
| Median post-endpoint STT | 0.057 → 0.047 | 136.327 → 133.484 |
| Median first audio | 74.465 → 68.096 | 79.289 → 64.323 |
| Two-clause first audio | 62.001 → 50.728 | 58.136 → 49.445 |
| Median first VAD packet | 0.497 → 0.414 | 0.433 → 0.417 |
| Date-equivalent phrases | 6/6 → 6/6 | 6/6 → 6/6 |
| Strict ordinals | 6/6 → 6/6 | 5/6 → 5/6 |

Timing varied markedly. Two baseline and three P0 runs per speed included a reverse-order pair using 169b50a modules in a temporary daemon/benchmarks folder. Normal post-endpoint medians ranged 0.057–0.071 ms before and 0.047–724.008 ms after. Fastest ranged 136.327–718.182 ms before and 133.484–324.896 ms after. Slow runs showed longer raw MLX inference. All ten runs preserved date accuracy. The final run met the earlier latency range, but these samples cannot establish a universal speedup or rule out tail latency. Raw local reports are ignored under `daemon/benchmarks/p0_*.json`.

## Wave 2 verification

- **R1** matches final voice and text input in Act before any frame or model request. Local commands work without an API key, respect the existing spend cap, mode and shortcut guards, log `instant.hit`, and acknowledge only a successful native result. Scroll uses signed 100-unit steps, default 5, range 1–20. Repeat uses the last successful directional scroll within 15 seconds and resets on session, mode or display changes. Launch accepts one app token or a recognized multiword app name. Ambiguous or compound tasks fall through. The launch acknowledgement reports dispatch without asserting visual verification.
- **R2** reads one optional `~/.config/opendive/skills/<bundle_id>.md` off the event loop. `OPENDIVE_SKILLS_DIR` selects an absolute alternative. The bounded cache checks inode, mtime and ctime. Files must be regular, with no leaf symlinks. Notes are sanitized, escaped and bounded to 1,200 characters. An explicit untrusted-data block follows the pinned session state on the current user message only. Matching notes are sent to the configured model and may appear in the local recorder. No notes ship by default.
- **R6** emits complete objects from fragmented action arrays into the bounded SSE queue. Each step passes normal Pydantic validation, mode, speed, budget, AX and shortcut checks. The dispatcher awaits a matching ACK per native batch ID and returns one model tool result with ordered receipts. Override cancels the active batch. Refusal closes the stream and discards the suffix. Earlier successful input cannot be rolled back. The final dispatched step owns the correlated verification frame. A trailing `stop_on_ui_change` cannot affect steps already sent, so they use the conservative default true unless specified before the array. Complete calls with no early element retain native atomic validation and a single IPC batch.
- **Tests** added 91 instant checks including 63 negatives, four skill checks and 24 streaming checks. Legacy cloud-loop fixtures now explicitly request window verification, and the quiet-onset voice fixture acknowledges its instant launch before repeating. From daemon/ with `UV_OFFLINE=1`, `uv run pytest` passed **404 tests in 15.39 s**, `uv run ruff check .` passed and `uv run ruff format --check .` reported 51 formatted files. The total includes concurrent schema and replay tests. No changes to the reserved files, docs or app.
- **Offline benchmarks** used `uv run --offline --with pillow python -` with a temporary empty skills directory, the synthetic `reactive_plan.suite()` / `plans()` tasks and the Phase 4 composite response logs. Instant false positives **0/36 cross-app, 0/20 planning**. Serialized SHA-256 prefixes matched P0 (`d8b71ca5d9c7`, `2447d631f27c`), zero first-turn byte changes. Reapplying `reactive_plan.score` and `cross_app.correct` retained **36/36 and 20/20**. These are saved first-turn decisions, not fresh cloud or GUI trials.
- **Local timing** via `uv run --offline python -` measured 300 commands after five warmups, alternating launch, chord, scroll, tab and zoom. From final text entering `Session.utterance` to `action.execute` in the in-memory sink, median **0.105 ms**, p95 **0.130 ms** with recording off. Excludes STT, sockets and Swift execution. The streaming test holds the second SSE fragment until after the first native dispatch, so completion cannot depend on EOF.

## Freeform coordinate hotfix D1–D4

- Removed raw dimensions and pixel ranges from model frame headers. Each of the four pointer/ROI tools shares one x,y normalization reminder across its axes (+64 bytes total for Act tools). Validation identifies the offending coordinate and range. Act guidance directs missing controls to menus, visible canvas tools or a question.
- Focus loss and native `off_target:` refusals now count once per attempt. The first miss prompts refocus and normalized targeting. Two consecutive or three total misses end the turn with a transcript and optional speech. The synthetic Rex → refocus → Chrome sequence stopped at three actions.
- `cd daemon && uv run --offline pytest -q && uv run ruff check . && uv run ruff format --check .` passed **413 tests in 15.76 s**, lint clean, 52 files formatted. Offline Phase 4 saved-response rescore via `uv run --offline --with pillow python -` retained **36/36 cross-app and 20/20 reactive planning**. No live GUI or model run.

## v1.3 daemon integration

- Negotiated outcome, discovery and native-action capabilities. Every accepted turn shares one terminal reporter. It sends a transcript and, when negotiated, `turn.outcome` plus status text and input state. Stop, takeover, barge-in and mute remain silent. Initial transport failures retry once on a fresh client. A dispatched prefix is never replayed.
- Act supports menu selection, AX actions and normalized paths. Guide can inspect menus, AX subtrees and OCR. Read results are frame-scoped and a planner must inspect them before acting. Repeated controls and cycles trigger strategy changes. Refused inputs receive separate accounting. Progress checkpoints, read-only reviews, round and time limits bound long tasks. Unrelated goals reset stale summaries.
- The two historical clock sessions produced nine user clips. Replaying transcript and level data with conservative all-speech evidence rejected only the 0.004501 RMS phantom. The recorded palette cycle triggered a strategy switch. The shared v1.3 schema update subsequently passed all 20 conformance checks.

## Proposal 27 — precision pointer grounding and clock verification

The daemon now advertises explicit image-pixel mouse arguments on spatial Act requests, including drag handles, paths and drawings. It scales x and y independently with the current frame dimensions, validates the result and maps crop-local coordinates into the parent viewport once. Untagged inputs remain normalized. Mixed units and out-of-bounds pixels fail before dispatch. AX targets, ROI, Guide and Swift IPC retain their existing conventions. No dimension fields were added to the AX header. The ordinary catalog is unchanged.

### Live coordinate experiment

Ran headless OpenRouter probes with `uv run --offline --with pillow python -B -` using only the designated saved benchmark frames. The final paired run used `deepseek/deepseek-v4.1-flash-1214`, Particle AI, temperature 0, Normal's 768-token cap, full tool schemas, forced `mouse_drag`, shuffled seed 17 and non-streamed results. It cost $0.014261232 for 12 calls. This measures choosing a handle when explicitly asked to drag. It excludes tool selection and macOS execution. Exploratory runs with a 135-token cap produced incomplete arguments on some calls. An axis reminder alone still missed the 576-row diagonal endpoint by 11.30 pt in the reduced-catalog probe.

The two boards are under `/tmp/opendive-bench-runs/run-hivx33az/`. Original frames 0012, 0005 and 0006 are 1024×730. For the 1024×576 test I center-cropped those frames in memory, removing 77 rows at each edge and omitting unadjusted AX bounds. No independent 16:9 capture was taken. Errors are Euclidean point distances after IPC rounding at 1113×793 pt for the original image. Each cell shows normalized baseline → explicit pixel fields. One pair per target and size.

| Target | Original 1024×730 | Center crop 1024×576 |
| --- | ---: | ---: |
| Blue rectangle right-middle (585,403) | 6.31 → 0.90 | 10.62 → 1.28 |
| Diagonal endpoint (585,335) | 0.33 → 1.44 | 12.47 → 1.44 |
| Horizontal endpoint (585,472) | 8.51 → 1.90 | 22.42 → 4.72 |
| Mean | 5.05 → 1.41 | 15.17 → 2.48 |

The rendered horizontal line in frame 0006 is centered near y=472. Proposal 27 cites the drag destination y=467. Scoring against 467 instead gives horizontal errors 3.28 → 4.42 and 17.01 → 4.41 pt. All six pixel predictions meet the <15 pt target either way. The controlled normalized baseline did not reproduce the field run’s 118 pt miss. Spatial payloads added 33 prompt tokens in the paired run. Disabling the precision branch changed zero serialized bytes on all 18 cross-app and 10 planning fixtures. Offline Phase 4 saved-response rescoring retained **36/36 cross-app and 20/20 reactive planning**. These scores do not measure new live planning decisions.

### Clock edge cases

Round 2 already handles duplicate batch fields, long inspection sequences and progress-gated extensions. An acting model could still report a circle as complete, including at a budget checkpoint. Analog clock construction now gets a two-hand plan, including continuous hour-angle offsets for explicit H:MM times. A separate read-only review sees the latest image and AX without the acting model’s completion claim or target vectors. The daemon checks the reported center, radius, tip positions, relative lengths, direction separation and requested time. Missing evidence prompts repair within the existing budget. Repeated completion with no further input stops with a specific blocker. This relies on model-observed landmarks. Scripted tests cover repairing a face-only result for both clock tasks. A fresh live board build and independent visual grading remain unverified.

**Final checks from daemon/** — `uv run --offline pytest -q` passed **659 tests in 31.10 s**, including 24 new precision regressions. `uv run --offline ruff check .` passed. `uv run --offline ruff format --check .` reported 75 files already formatted. `git diff --check -- src tests ../handoffs/codex.md` passed. No Swift, benchmark or docs edits by this agent.

## Round 3 — Freeform recovery and canvas checks

- Blocked OpenDive self-focus by name, path or bundle ID before dispatch, including batch and streamed calls. The planner gets a target-app and fresh-frame recovery instruction.
- Normalized review text and clipped individual findings to 96 characters and summaries to 320. Replaying the recorded clock-time reviews retained all three missing items at both checkpoints, including the reviews with a 130-character finding and a 344-character summary. The replay granted 18 → 36 for the disk and denied 36 → 54. Each grant records `persistent_ax_content` or `verified_visual_edit`. Visual verification depends on the review and an observed edit.
- Matched palette cycles across AX ID changes and coordinate clicks. Separated tool changes and strokes, required unobstructed canvas checks, and added precision-only guidance for native geometry and immediate strategy changes after invisible marks. Offline checks flagged the mixed batch at #22–24 and active Selection at #33. This was a replay of saved inputs. A live clock rebuild remains unverified.
- From `daemon/`, `uv run --offline pytest -q` passed **688 in 30.83 s**. `uv run --offline ruff check .` passed and `uv run --offline ruff format --check .` found **77 files formatted**. Phase 4 saved-response rescore passed **36/36 cross-app** and **20/20 reactive planning**. First-turn payload hashes matched before and after across 18 cross-app fixtures (691,276 B total) and 10 planning fixtures (339,435 B total), **0 B added**.
- In-memory single AX click with immediate mock acknowledgement, 30 alternating pairs of 200 dispatches each, measured median 23.34 µs without the two new dispatch guards and 23.64 µs with them. Median paired difference was +0.01 µs. Ordinary clicks add no round trips. This isolates guard overhead and excludes live app and network latency.

## v0.0.3 Batch 1 — IPC 1.4, Hermes and MCP

- Added the two negotiated capabilities to the existing `OPENDIVE_READY` handshake. The runtime protocol reproduces the locked JSON schema byte for byte, including its `_V14TurnOutcome` definition key. The controller sends route, source, job and lockout fields only to negotiated peers.
- Added `decisions.py` with a single typed Decisions request, a 400 ms deadline, cost accounting, and deterministic fallback. Explicit local commands skip the request. New hands-free sessions use 0.50 onset, −55 dBFS preflight, noise filtering and directed finals. PTT retains 0.30. Stop words bypass classification. Presence, physical takeover, the 8 s lockout and fresh Calculator/Save As evidence are enforced by the session.
- Added `hermes_client.py` and wired jobs, controls, hybrid drafting and the availability-gated `delegate_to_hermes` tool. The gateway keeps its model. Idempotent submission, SSE sequence replay, reconciliation, 429 backoff and protected-window checks are covered by mock transports. Insertion rechecks the destination and never presses Return. A changed window leaves the draft in Jobs.
- **Gateway compatibility** — inspected the installed Hermes 1.0.3 Runs implementation. It resolves toolsets from the API server profile and has no per-run `exclude_toolsets` filter. The daemon checks `/v1/toolsets` before each submission and refuses unsafe or unverifiable profiles. Keep computer use and the OpenDive MCP adapter out of the delegated server profile. Runs receive origin metadata, but the installed server does not propagate it as a tool policy. The local broker independently rejects recursive origins, hops and synchronous callbacks. A protected local gateway can receive an explicitly injected `OPENDIVE_HERMES_API_KEY` at runtime. No secret files or gateway settings were changed.
- Added `server.py` and `mcp_broker.py`. The packaged daemon owns a 0600 Unix socket from launch through stdin EOF. Embedded ASGI hosts attach on negotiation. The broker supports all five methods, one input lease, Guide-only annotations, redacted observations, source badges, cancellation and takeover. Registered both console entry points and declared the jsonschema dev dependency in `pyproject.toml`.
- Added 69 tests in `test_decisions.py`, `test_hermes_bridge.py`, `test_mcp_broker.py` and `test_v14_protocol.py`. Updated the daemon handshake and Swift compiler fixtures and pinned legacy full-capability fixtures to the original v1.3 capabilities. No live user desktop, model spending or real gateway credentials were needed for verification.
- Offline rescore using `benchmarks.reactive_plan.suite/plans/score` with the saved Phase 4 cross_final, verify, recheck and recovery calls (the shared react case supplies color_blob) passed **36/36 cross-app** and **20/20 reactive**. Serialized first turns for 18 + 10 unique fixtures matched v1.3 with delegation unavailable, **0 B added** (691,258 B and 339,425 B excluding line terminators). In 10,000 local `instant.parse("Open Notes", None)` calls the median was 3.375 µs and p95 was 4.292 µs. This measures the parser only.
- Final checks from `daemon/` ran `uv run --offline pytest -q` (**778 passed, 2 skipped in 36.85 s**), `uv run --offline ruff check .` (clean) and `uv run --offline ruff format --check .` (**88 files formatted**). The two skips at `tests/test_outcome_graders.py:124,526` require a missing real screenshot. `uv run --offline pytest -q tests/test_ipc_schema.py` separately passed **26/26**. The earlier formatting issue in the protected schema test cleared during concurrent work without a Codex edit.

## v0.0.3 Batch 2 — Standby MCP and Hermes authentication

- The packaged daemon accepts an optional `hermes_api_key` on the stdin launch line. It takes precedence over `OPENDIVE_HERMES_API_KEY` and is restricted to the loopback Hermes client. A subprocess test checked the authenticated health probe against a synthetic gateway, redaction in logs and process output, stdin EOF and socket removal.
- On authenticated WebSocket open, the daemon registers the private broker for standby. A later `session.start` replaces the limited standby capabilities with the negotiated set. The current Swift standby path needs no user session, mic, model warmup or ongoing capture. The earlier PTT start/stop pair with `standby_negotiate` also works without creating or clearing a human lockout. Background jobs survive session changes on the same gateway.
- Cold observation tries AX first. Swift needs a frame basis, so missing or stale basis errors fall back to a fresh one-shot capture. Protected-app refusals stay blocked. Cold capture has a 2 s deadline. Guide annotations cannot dispatch desktop input. Autonomous goals publish their source on wake, enforce a single input lease and return to IDLE with the socket open. Human takeover cancels the batch and locks out further automated goals for 8 s.
- **Hermes deployment note.** Installed Hermes 1.0.3 `gateway/platforms/api_server.py` lists only configurable toolsets and calls `_get_platform_tools` with `include_default_mcp_servers=False` at line 2401. Runs use the default at line 2211. The daemon rejects malformed inventories and enabled computer-use or OpenDive aliases in names and expanded tools. The endpoint cannot prove absence of globally inherited MCP servers. For a non-GUI `api_server` profile explicitly exclude computer use and use `no_mcp` to disable inherited servers. No credentials or gateway settings changed.
- Added 37 cases in `tests/test_v14_scenarios_heavy.py` across all ten scenarios. Tests use real daemon classes, loopback WebSocket, HTTP and SSE, isolated 0600 sockets and installed stdio clients. Inputs, desktop effects, Decisions, DeepSeek and gateway responses are synthetic. Coverage includes ambient interruptions, read-back, simultaneous jobs, late events after cancellation, destination changes, delegation, six simultaneous lease contenders, takeover, offline operation, 429 recovery and loop guards.
- Saved Phase 4 calls rescored **36/36 cross-app** and **20/20 reactive**. First-turn request bytes matched v1.3 with delegation unavailable across all 28 fixtures, **0 B added** (691,258 B and 339,425 B excluding line endings). In 10,000 alternating local scroll and launch parses, median was 3.209 µs and p95 was 3.833 µs. This excludes IPC and app execution.
- Final checks from `daemon/` ran `uv run --offline pytest -q` (**815 passed, 2 skipped in 51.71 s** including all **37/37** new cases), `uv run --offline ruff check .` (clean) and `uv run --offline ruff format --check .` (89 files already formatted). The existing skips at `tests/test_outcome_graders.py:124,526` need an unavailable real clock screenshot. `uv run --offline pytest -q tests/test_ipc_schema.py` passed **26/26**.

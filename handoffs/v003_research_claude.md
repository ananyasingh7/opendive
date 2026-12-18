# OpenDive v0.0.3 Research: Ambient Speech, Four Skydive Alternatives, REA

> **Author:** Claude Opus 5.5 (app/ lane) · **Date:** 2026-12-17 · **Mode:** research only. No code in `app/` or `daemon/` was changed and nothing was committed.
> **Sources:** OpenDive source (read-only), shallow clones in `/tmp/v003_study_claude/` (now deleted), the local REA skill at `~/.agents/skills/reverse-engineer-anything/`, `mercuryagent.sh/blog/how-optimus-works`, and read-only measurements on this Mac.
> **Evidence labels:** **[obs]** = I saw it in code or measured it on this Mac. **[pub]** = published figure, not re-measured here. **[est]** = engineering estimate that needs a bench run.

---

## 0. Executive summary

1. **Why the room triggers OpenDive [obs]:**
   - Hands-free is the default (`pttEnabled` defaults to `false`).
   - A session stays open until you stop it. There is no idle close.
   - Silero VAD fires on *any* voice: threshold 0.30, onset ≈192 ms.
   - On your Yeti + AirPods route, VoiceProcessingIO is deliberately skipped, so you get the raw Yeti feed with no AGC and no voice isolation.
   - Nothing checks for a wake word, the speaker, whether you are at the desk, or whether the speech was meant for OpenDive.
   - Worse, any final transcript **interrupts a running task** (`state.py utterance()` calls `interrupt(..., "new_input")`). Room chatter can kill in-flight work, not only start new work.
2. **Recommended v0.0.3 default: a "listening window" plus presence gates plus a directedness gate. Not voice ID.**
   - The hands-free mic auto-closes after ~45 s with no accepted command.
   - It closes on screen lock or display sleep.
   - It mutes itself while another app is using the mic (calls).
   - A fast, fail-closed "was this addressed to me?" gate runs before any utterance can start or interrupt a task. Stop words are exempt.
   - Speaker verification ("Only my voice") and a wake word ("Hey Dive" with a 15 s follow-up window) come as **opt-in layers**.
   - Speaker ID blocks the TV and roommates. It **cannot** block *you* talking to a roommate, on the phone, or muttering. Only the window, presence and directedness layers address that.
3. **Freefall 0.3.0 already ships the directedness gate** (`addressed_to_agent`, fail-closed; MIT). It also shows that **macOS 27.3 moves the control permission from Accessibility to "System & App Protection Override"**. You are on 27.2, so our onboarding and permission copy will go stale on the next point update.
4. **On REA, the answer is split.**
   - **No** for Apple-native apps. REA has no sdef or AppIntents support at all [obs: zero matches in `rea/src`]. A 36–100 ms Swift/Python scan of `Info.plist` + `.sdef` + `Metadata.appintents` already finds **239 AppIntents actions across 29 apps, 25 scriptable apps and 77 apps with URL schemes** on this Mac. Examples: Freeform ships `CRLInsertShapeToBoardIntent` ("Add Shape to Board") and `CRLAddStickyNoteToBoardIntent`.
   - **Opt-in and offline only** for Electron and web apps, where REA's ASAR / IPC / route inventory and AgentEnv captures add real value.
   - **Never at runtime.**
   - Proposed architecture: an *Offline App Capability Compiler*. Tier 1 is a native indexer for every app. Tier 2 is an opt-in REA deep pass that writes reviewed skill cards.

---

## Track 1: Ambient room speech and false activation

### 1.1 Audit: the current mic → action pipeline

| Stage | Where | What it does | Why ambient speech gets through |
|---|---|---|---|
| Session lifetime | `AppModel.swift:184–250` (`toggleSession`, `startSession`, `stopSession`) | Hotkey / menu / dock start a session. It ends only on the hotkey, the Stop button, Esc+Esc or quit. | **No idle auto-close.** Once you have used OpenDive, the mic stays hot until you stop it, even after you walk away. |
| Input mode | `SettingsStore.swift:60` `pttEnabled … default: false`; `protocol.py:76` `ptt_enabled: bool = False` | Hands-free is the default. PTT (hold **Fn**, `HumanOverrideTap.swift:128–135`, `.maskSecondaryFn`) is opt-in. | Hands-free streams every 32 ms block to the daemon. |
| Audio graph | `AudioEngine.swift:156–200`, `AudioLifecyclePolicy.aecDecision` | `VoiceProcessingIO` (AEC + Apple's voice processing) is used **only** when no Bluetooth device is in the route. | **Yeti in + AirPods out yields `.skipBluetooth` ("echo cancellation skipped: Bluetooth output").** You get the raw Yeti feed: no AGC, no noise suppression, and the macOS "Voice Isolation" mic mode does not apply (it needs VP I/O). |
| App-side gate | `AudioEngine.gateAndChunk` | Mute, PTT-not-held, and the TTS echo gate with voice barge-in. | Echo gating covers only **our own TTS**, not the TV or people. |
| VAD / onset | `voice.py:44` `THRESHOLD = 0.30`; `Endpoint.feed` | Silero prob ≥ 0.30 in 6 of the last 8 frames (≈192 ms) starts an utterance. 11 of 13 frames are needed while a task is active. 1.2 s pre-roll. | Silero detects **speech**, not *your* speech and not speech *to the computer*. TV dialogue scores like you do. 0.30 is a permissive threshold. |
| Endpoint | `Endpoint.feed` | Ends after 750–1250 ms of silence, or at 60 s. | Continuous room talk produces long utterances that still go to STT. |
| STT | mlx-whisper (`worker.py`) | Transcribes everything that was endpointed. | Whisper transcribes whatever it is given. |
| Post-STT filters | `voice.py phantom()`, echo `similar()` | Drops hallucinations **only when `peak_rms < 0.009`**, plus TTS self-echo. | Loud, real ambient speech passes, because the phantom check is a quiet-noise filter. |
| Dispatch | `state.py:654 utterance()` | Any non-empty final interrupts a running task (`interrupt(State.LISTENING, "new_input")`) or barges into TTS, then starts a new turn. `instant.parse` runs local commands with no LLM. | **No wake word, no speaker check, no presence check, no directedness check.** "Scroll down" from a YouTube video runs locally and instantly. Any sentence from a roommate costs an LLM turn and cancels your task. |

**Root cause in one line:** an open-ended hands-free session over a raw omni-capable USB mic, with a speech-only VAD and an unconditional `utterance()` dispatch.

**Room context observed on this Mac [obs, `system_profiler`]:**
- The default input is the **Yeti** (USB).
- Other inputs include the **iPhone (Continuity) mic** and an eMeet webcam mic.
- An **Echo Studio** smart speaker is on the audio device list. That is a likely TV or music source in the room, and it is not in our echo reference.

### 1.2 Options for this exact Mac (M4 Max, 36 GiB, Yeti USB + AirPods, macOS 27.2)

#### Option A: Push-to-talk and tap-to-latch

- **What exists:**
  - Hold-**Fn** PTT behind a setting.
  - The ⌥⇧Space session toggle, with conflict detection from Batch 1.
  - Mute.
- **Improvements:**
  1. **Make PTT the first-run default, or ask during onboarding:** "Where do you use OpenDive? Quiet office / Shared room". Freefall, Altitude (overlay-bound), CloudGlide (⌃Space) and Mercury (talk key) all default to an explicit gesture [obs].
  2. **Tap-to-latch.** A quick tap of the hotkey or Fn latches the mic open. The latch drops after **N s (default 45) with no *accepted* command**, plus a falling earcon. Mercury does the same with a 60 s `idleStopSeconds` (`voice.rs:274`) and a 30 min cap. Altitude stops listening when the overlay closes and unloads Whisper after 2 idle minutes (`AppModel.swift:230–236`).
  3. **Chord PTT for people without a Globe/Fn habit.** Hold ⌥⇧Space for PTT; tap it to toggle. This needs no new permission because the event tap is already installed.
- **Cost:** 0 ms latency; app-only changes. Friction is low for PTT and none for the latch.
- **Limit:** a hands-free user who forgets to close is still exposed until the window expires.

#### Option B: Local always-on wake word ("Hey Dive") with a follow-up window

| Engine | License | Custom "Hey Dive" | CPU / latency on Apple Silicon | False accepts | Verdict |
|---|---|---|---|---|---|
| **openWakeWord** | Code Apache-2.0. **Pretrained models CC BY-NC-SA 4.0** (non-commercial) [pub] | Train your own from synthetic TTS clips (Colab, ~1 h) [pub]. A model you train yourself is yours. | 80 ms frames; a few % of one core [pub]. ONNX or TFLite. | Target <0.5/h at ~5% false rejects [pub]. Varies with the training data. | Good OSS choice **if we train our own model**. Do not ship their pretrained models in a commercial build. |
| **Porcupine** (Picovoice) | SDK Apache-2.0, but **needs an AccessKey** and periodic online validation. Custom words are trained in Picovoice Console; the free tier is personal-use [pub]. | Yes, in minutes, no data needed. | Lowest CPU of the field, about 1–4% of one core [pub]. | Best published false-accept figures [pub]. | Best accuracy and effort, but adds a vendor key and network dependency. That conflicts with "local-first, no extra keys". |
| **sherpa-onnx KWS** (zipformer transducer) | Apache-2.0 | **Open-vocabulary**: keywords are text tokens with per-keyword boost and threshold. No training. | ~3M-param model; tens of ms per chunk on CPU [est]. | Higher than a trained detector. Needs threshold tuning against TV audio [est]. | Fastest to prototype; no training or licensing friction. |
| **Apple (SFSpeechRecognizer / SpeechAnalyzer)** | OS | **No public custom wake-word API.** "Hey Siri" is not available to third parties. A keyword can be matched only in continuous on-device transcription. | Continuous ASR costs far more than KWS [est]. | Depends on ASR quality. | Not a wake-word solution. Useful as an on-device STT fallback; Freefall's `OnDeviceSpeech.swift` sets `requiresOnDeviceRecognition` [obs]. |
| **Transcript prefix** ("Dive, …") | none | Free | 0 extra, but Whisper still runs on everything. | Low for a distinctive name. | Cheap stopgap. Still pays STT on every room utterance and keeps audio in RAM. |

- **UX:**
  - Wake word → earcon → a 10–15 s **follow-up window** where commands need no wake word. Each accepted command extends the window.
  - The window closes on silence, on "thanks / that's all", or when a presence gate fires.
- **TV reality:** a wake word does stop TV and people *unless they say it*. It stops *you* only when you are not saying it.
- **Cost:**
  - Latency: +0 ms after the wake word, because the follow-up window carries on.
  - The wake utterance itself costs ~200–400 ms of KWS decision time [est].
  - Friction is medium: you must say "Hey Dive" after every lapse.
  - Complexity is medium: a model, a threshold UI, and Yeti/AirPods calibration.

#### Option C: Local speaker verification ("Voice recognition")

| Model | Params / size | Published EER (VoxCeleb1-O) | Runtime here | License |
|---|---|---|---|---|
| **CAM++** (3D-Speaker, sherpa-onnx export) | ~7.2 M / ~28 MB fp32 [pub] | ~0.7% [pub] | ONNX Runtime CPU or CoreML EP; **~5–20 ms per 2–3 s utterance on M4 Max [est]** | Apache-2.0 |
| **ECAPA-TDNN** (SpeechBrain `spkrec-ecapa-voxceleb`) | ~20.8 M / ~80 MB [pub] | ~0.8% [pub] | PyTorch. **The daemon already imports torch for Silero** (`worker.py` L15–19 [obs]), so the marginal dependency cost is low. ~10–30 ms [est]. | Apache-2.0 |
| **WeSpeaker ResNet34** | ~6.6 M [pub] | ~0.7% (with LM) [pub] | ONNX; ~5–20 ms [est] | Apache-2.0 |
| **pyannote embedding** | — | — | PyTorch | Gated Hugging Face model (token required). Skip for an app that ships to users. |

- **Enrollment UX:**
  - Read 4–5 short prompts of 3–5 s each, ~20 s in total.
  - Store **one centroid per input device**. AirPods HFP narrowband (16 kHz) and the Yeti wideband are different channels, and cross-channel scores drop noticeably [est].
  - Offer a "re-enroll" option and keep adapting the centroid from accepted commands (an exponential moving average gated by high scores).
- **Runtime:**
  - Embed the endpointed utterance in parallel with Whisper, so the added critical-path latency is ≈0 ms. Whisper takes longer than the embedding.
  - Score against the threshold: accept, **uncertain band → soft confirm**, reject.
- **RAM:** ~50–150 MB including the runtime [est]. That is negligible on 36 GiB.
- **Real-world accuracy caveat:** EER on 1–2 s commands ("scroll down", "next") is far worse than VoxCeleb's long-utterance numbers. Expect low single-digit to high single-digit % [est]. Hence the uncertain band, and never a hard drop of "stop".
- **Critical limitation:** speaker verification stops **other people and the TV**. It does **not** stop **you** while you:
  - talk to a roommate,
  - are on a phone or FaceTime call,
  - think out loud,
  - narrate while away from the desk.

  Voice ID answers "who spoke", not "was it meant for me".
- **Privacy:** a voiceprint is biometric data. Keep it local, store it 0600 under `~/Library/Application Support/OpenDive`, never log it, and make it deletable.

#### Option D: Acoustic near-field and desk-presence gates (native macOS)

**Acoustics:**
- **Yeti setup.** These are physical knobs; there is no software control.
  - Pattern: **cardioid** (heart icon). Omni, stereo and figure-8 all pick up the room.
  - **Gain:** about 9–10 o'clock.
  - Mouth 15–30 cm from the mic, speaking into the *side* of the capsule (the Yeti is side-address).
  - Point the null at the TV or Echo Studio.
  - The device name always reads "Yeti Stereo Microphone" whatever the pattern, so software cannot detect the pattern.
- **VoiceProcessingIO on Yeti + AirPods.**
  - Today the policy skips VP for any route that involves Bluetooth, because VP's aggregate device failed on HFP (`-10875`).
  - With **Yeti input + AirPods A2DP output**, VP *might* work if AirPods stay in A2DP.
  - **Proposal:** a guarded trial with the existing `skipPreviouslyFailed` circuit breaker, instead of a blanket skip. This would give AGC, noise suppression and the user-selectable **Voice Isolation** mic mode, which suppresses background voices and TV noticeably.
  - Risk: route thrash. Needs a live test before enabling.
- **Level/SNR floor.** Require utterance peak ≥ X dBFS *relative to the speaker-locked level*. CloudGlide's `SpeechVAD.swift` tracks "speaker-locked loudness … updated ONLY on clearly voiced speech frames" [obs]. Close-mic speech sits 10–20 dB above room talk at 3 m [est].
- **Direct-to-reverberant ratio (DRR) / spectral tilt.** Far speech is reverberant and loses highs. A cheap heuristic is the ratio of 2–4 kHz to 300–800 Hz energy plus envelope modulation depth.
  - Value: useful as a feature for the classifier.
  - Fragility: too fragile to use as a hard gate across rooms [est].

**Desk-presence signals (all public APIs, each costing microseconds):**

| Signal | API | Meaning / use |
|---|---|---|
| HID recency | `CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: kCGAnyInputEventType)`. Altitude already uses `.hidSystemState` keyDown recency in `Input.yieldToUser` [obs]. Measured live here: `HIDIdleTime=26.5 s` via `ioreg` [obs]. | **Soft signal.** You can talk hands-free while leaning back. Use it to *shorten* the listening window or raise the bar: if HID idle > 3 min, require a wake word or directedness ≥ high. |
| Screen locked / display asleep | `com.apple.screenIsLocked` / `screenIsUnlocked` distributed notifications; `NSWorkspace.screensDidSleepNotification`; `CGSessionCopyCurrentDictionary()["CGSSessionScreenIsLocked"]` | **Hard gate:** close or mute the hands-free mic. Nobody needs to drive a locked screen. |
| Another app capturing the mic (call in progress) | `kAudioHardwarePropertyProcessObjectList` + `kAudioProcessPropertyIsRunningInput` (macOS 14.2+), excluding our own pid. Note that `kAudioDevicePropertyDeviceIsRunningSomewhere` is **always true while we run**, so it cannot detect *other* users of the mic. | **Hard gate:** a Zoom, FaceTime or Meet call means you are talking to people. Auto-mute hands-free and show an "On a call, mic paused" chip. |
| AirPods route change | CoreAudio default-device listeners, which `AudioEngine` already has | AirPods connecting or disconnecting is a strong "user moved" hint. **There is no public in-ear detection API on macOS.** |
| Camera presence (opt-in, v0.0.4+) | AVCapture + `VNDetectFaceRectanglesRequest` / face-capture-quality at 1 fps | Strongest "at desk and facing the screen" signal. Privacy-heavy and costs energy; strictly opt-in. |

#### Option E: Fast directedness / intent gate

- **Prior art [obs]:**
  - Freefall `audio/voice.py` asks the decider `addressed_to_agent()` (`decide/base.py:84–93`): *"Is this transcript chunk a request or instruction addressed to the computer assistant (as opposed to background talk, a phone call, or the user talking to someone else)?"*
  - It acts on a **partial** only if p ≥ 0.7 and the partial has ≥ 4 words.
  - On the final, p ≥ 0.5, and it **fails closed** when the decider errors (`voice.py:233–236`: "speech nobody judged as addressed never starts a task").
  - The offline `LocalDecider` falls back to `0.85 if imperative(text) else 0.3`.
  - Note: in the shipped app this gate guards the CLI continuous mode; the app itself defaults to hold-⌃Space PTT.
- **OpenDive design, in cost order:**
  1. **Deterministic tier (~0.1 ms):**
     - A stop / cancel / "never mind" whole-utterance match: always directed, never gated (copy Freefall `utterance.is_stop` semantics: "stop the timer" stays a task).
     - An `instant.parse` grammar hit, *combined with* HID-recent or follow-up-window-open: directed.
     - Second-person or third-party markers ("he said", "you know what I mean", names of people, "mom", "babe"), questions without a screen referent, laughter tags, or >25 words of narrative: likely not directed.
  2. **Screen-relevance feature (~1 ms):** token overlap between the transcript and the **current app name, window title, AX labels and menu titles**. Introspection from v1.3 already holds these. "Make the title bold" while Pages is frontmost scores high; "did you feed the cat" scores zero. This is the cheapest strong feature and none of the four alternatives use it.
  3. **Tiny local classifier (~3–10 ms on M4 Max [est]):** a MiniLM-class sentence encoder (~22 M params via MLX or ONNX) plus a logistic head. Inputs: transcript, screen-relevance, HID idle, window state and the acoustic level feature. Train on synthetic data: (a) desktop commands, (b) phone and roommate chatter, (c) TV and podcast transcripts, (d) self-talk.
  4. **Cloud fast model (≈250–700 ms [est]):** only for the uncertain band. Run it **concurrently** with planner warm-up; do not dispatch any action until the verdict arrives (Freefall pattern).
- **Policy:**
  - Directed: run.
  - Uncertain: show the caption with a **"Run?" chip** for 6 s (a tap or "yes" runs it). Do **not** interrupt the running task.
  - Not directed: log `voice.ignored` with the reason and do nothing.
- **Interrupt rule change (high value):** only *directed* finals, or stop words, may `interrupt(..., "new_input")` an active task.
- **Limitation:** "Can you open Spotify?" said to a roommate is linguistically identical to a command. Layer presence and the window on top of this gate.

### 1.3 Recommendation matrix

| Layer | Stops other people? | Stops TV? | Stops *you* away from desk / on a call / to a roommate? | Added latency | UX friction | Complexity |
|---|---|---|---|---|---|---|
| A. PTT (hold Fn / chord) | ✅ | ✅ | ✅ | 0 | Medium (hold a key) | Exists |
| A′. Tap-to-latch + 45 s idle close | Partly (only after the window) | Partly | Partly | 0 | Very low | Low, app-only |
| B. Wake word + 15 s follow-up | ✅ unless they say it | ✅ unless it says it | Partly (only if you don't say it) | ~0 after wake | Medium | Medium |
| C. Speaker verification | ✅ (~90–97% on short commands [est]) | ✅ | ❌ | ≈0 (parallel with STT) | Low (one-time enrollment) | Medium |
| D1. Screen lock / display sleep gate | ✅ while locked | ✅ while locked | ✅ when you lock or leave | 0 | None | Low |
| D2. Mic-in-use (call) gate | n/a | n/a | ✅ phone/VoIP calls *on this Mac* | 0 | None | Low |
| D3. HID idle (soft) | Partly | Partly | Partly | 0 | None | Low |
| D4. VP / Voice Isolation + Yeti cardioid | Partly (far voices are attenuated) | Partly | ❌ | 0 | None (setup) | Low (needs a live test) |
| E. Directedness gate | Partly | ✅ mostly (narrative or ads score low) | ✅ partly (chatter, phone talk) | 0.1–10 ms locally; the cloud tier only when uncertain | None (uncertain → chip) | Medium |

### 1.4 Recommended layered defense for v0.0.3

**Default (on for everyone):**

| Step | Owner | What |
|---|---|---|
| 1 | app | **Listening window.** Hands-free auto-closes after **45 s with no accepted command**, with a falling earcon and the caption "Mic closed. ⌥⇧Space or hold Fn to talk." Configurable from 15 s to 5 min, or "never" for power users. |
| 2 | app | **Hard presence gates.** Screen locked or display asleep: close the session. Another process capturing input: auto-mute plus a chip. Report the reason in `state.changed` (`mic_paused_call`, `session_closed_lock`), as a protocol proposal. |
| 3 | daemon (proposal) | **Directedness gate before dispatch**, with deterministic + screen-relevance + tiny-classifier tiers and fail-closed behaviour. **Only directed finals or stop words may interrupt a running task.** |
| 4 | daemon (proposal) | Raise the hands-free onset: Silero threshold 0.30 → **0.5**, and add Freefall-style −55 dBFS "heard speech" and noise-tag cleanup. Keep 0.30 under PTT. |
| 5 | onboarding | "Shared room?" → defaults to **PTT**, and shows a Yeti cardioid + gain tip. |

**Opt-in:**
- **"Only my voice":** CAM++ via sherpa-onnx, or ECAPA via the existing torch. Per-device enrollment, with an uncertain band that leads to the Run chip.
- **"Hey Dive" mode:** sherpa-onnx KWS to prototype, then a self-trained openWakeWord model for production. 15 s follow-up window. Recommended for people who want hands-free all day in a shared room.
- **Try voice isolation on Yeti + AirPods:** the VP trial behind a circuit breaker (§1.2-D).

**Observability (AgentOps):**
- Every rejected utterance writes `voice.gate` with `{layer, score, reason, words, peak_dbfs, hid_idle_s}` and **no audio**. The transcript goes through the existing redaction path.
- The HUD shows a dim "ignored: not for me" ghost caption for 2 s, so false rejects are visible instead of silent.

**Tests:**
- Recorded fixtures: TV dialogue, two-person chatter, a phone call, user commands.
- Assert accept/reject per layer.
- Measure false accepts per hour on 1 h of TV audio replayed through `AudioEngine` → daemon (the CLI `--v11-integration` style).

---

## Track 2: Clean-room study of four Skydive alternatives

All four are **permissive** (none is AGPL):
- Freefall: **MIT**
- Altitude: **Apache-2.0**
- CloudGlide: **MIT**
- Mercury Agent: **MIT**

Rule kept: ideas only, reimplemented from scratch; no code copied.

### 2.1 Freefall: `walidboulanouar/freefall@301ada2` (v0.3.0, 2026-12-17; we studied 0.2.0 @38935eb in v0.0.2)

- **License / stack:** MIT.
- **Shape:**
  - Python "brain": `src/freefall/brain/loop.py` (2,559 lines) and `safety/gate.py` (2,118 lines).
  - Swift client: `app/Sources/FreefallClient/*`, `FreefallCore/*`.
  - 764 files. Now also previews Windows and Linux.
- **macOS APIs:**
  - AVAudioEngine at 24 kHz PCM16 (`Audio.swift`, with a discrete-channel-layout mono fix).
  - A listen-only CGEventTap (`InputTap.swift`).
  - AX, ScreenCaptureKit, SFSpeechRecognizer (`OnDeviceSpeech.swift`).

**New since 0.2.0, relevant to us [obs]:**

| Area | Mechanism (file) | Notes |
|---|---|---|
| Directedness | `audio/voice.py` + `decide/base.py addressed_to_agent` + `decide/local.py` imperative fallback | Fail-closed; partial ≥ 0.7 with ≥ 4 words; final ≥ 0.5. See Track 1-E. |
| PTT utterance hygiene | `audio/utterance.py`: `heard_speech` (−55 dBFS in every 30 ms window → no STT), `clean_transcript` (`[BLANK_AUDIO]`, `(coughing)`, `♪`), `is_stop` (multilingual whole-utterance stop words) | Cleaner than our `phantom()` list. |
| Energy VAD "noise escape" | `audio/vad.py`: a steady fan or hum after speech ends the utterance (`noise_escape_db`, `noise_steady_db`) | We use Silero, so this matters less; worth considering for the endpoint tail. |
| Early transcription | `audio/early.py`: STT starts in the hangover pause and is dropped if speech resumes | **We already have this** (`voice.py` `whisper.speculate`, L579–592). |
| Local STT catalog | `audio/local_speech.py`: Parakeet v3 / Canary-180M-flash / Whisper via onnx-asr, SHA-256 pinned | We use mlx-whisper. Parakeet v3 is worth a benchmark against Whisper turbo for command latency. |
| Secure-field masking | `SecureFieldMask.swift` (1,006 lines): masks password-field bounds; **if AX can't tell, the frame is held (not sent)** | We have `RedactionPlanner.swift`. Adopt the **fail-closed "hold frame on AX uncertainty"** rule if ours fails open. |
| **macOS 27.3 permission move** | `FreefallCore/ControlPermission.swift`: "macOS 27.3 moved it from Accessibility to 'System & App Protection Override' (support.apple.com/149699)" | **Action item.** Our permission copy and deep links will be wrong on 27.3. |
| Permission diagnosis | `InputReadiness.swift`: names the app that needs the switch, for installs whose TCC grants went to Terminal | Matches our "Terminal Local Signing" experience. Adopt the wording pattern. |
| Self-input attribution | `InjectedInput.swift`: event tag **plus** an "executor active + 0.3 s grace" window | We already tag with userData `0x4F50454E44495645`. The grace window is a cheap extra against in-flight events. |
| Own-window click check | `OwnWindows.swift`: a lock-protected copy of overlay window click-through state for the input queue | We refuse self-focus (Round 3). Equivalent. |
| Data disclosure | `Disclosure.swift`: per-vendor "who receives what" wording, shared by onboarding, popover and menu | Adopt for the OpenRouter / provider disclosure. |
| Talk-key conflict | `Shortcuts.swift`: ⌃Space default moves to ⌃⇧Space when macOS uses it for input sources | We already have Carbon + symbolichotkeys conflict detection (Batch 1). |
| Live mode | `live/agent.py`: Gemini Live / OpenAI Realtime / Qwen-Omni always-on, frames at ≤fps with `idle_gap_s=3` | Cloud-only and costly; **skip**. Ambient handling there relies on the realtime model. |
| Gemini Computer Use | `providers/gemini_computer_use.py`: native `computerUse` tool, 0–999 grid mapped to pixels | Matches our 0..1000 mapper. A possible future provider. |

**Verdict:**
- **Adopt (clean-room):**
  - the directedness gate plus fail-closed behaviour;
  - whole-utterance stop words;
  - the −55 dBFS heard-speech gate;
  - the noise-tag cleaner;
  - a ControlPermission 27.3 rename helper;
  - InputReadiness-style permission copy;
  - fail-closed frame hold on AX uncertainty;
  - a Disclosure table;
  - an injected-input grace window.
- **Already better in OpenDive v1.3:**
  - structured `turn.outcome`;
  - native introspection (`menu_bar`, `ax_subtree`, OCR) and native commands;
  - takeover forensics;
  - handle-grade drag;
  - hotkey conflict scanning;
  - early transcription;
  - the TTS echo gate with voice barge-in.
- **Skip:**
  - Live realtime mode (cloud cost, weaker control);
  - ChatGPT-plan-through-Codex-CLI (ToS gray zone);
  - Windows and Linux ports.

### 2.2 Altitude: `carbongotfound/altitude@2bc7d2f` (2026-12-16)

- **License / stack:** Apache-2.0. Pure Swift 6 SPM; 32 files; ~5 k LOC.
- **Bundled runtimes:**
  - whisper.cpp (Metal, in-process, `CWhisper`).
  - sherpa-onnx for Kokoro TTS (`CSherpa`, weak-linked so the app launches without it).
- Universal binary; not notarized (users go through "Open Anyway").

**Mechanisms [obs]:**
- **Voice** (`AltitudeCore/Voice.swift`):
  - Energy VAD with an adaptive noise floor: `threshold = max(0.012, noiseFloor*3.5)`, EMA 0.97.
  - **End of turn after 1.6 s of quiet, +1.0 s when the draft ends in a trailing word** (`Listener.unfinished`: "and", "um", "the", a comma…).
  - Draft transcripts are greedy with a shrunk `audio_ctx` (~3× faster). The final transcript uses beam search with 5 beams and a punctuated `initial_prompt`.
  - "Nothing acts on a draft."
  - The Send and Discard buttons let the user commit or kill a turn.
- **Ambient handling:**
  - The mic is live only while the overlay is open; closing it stops listening (`AppModel.swift:294–296`).
  - Whisper is unloaded after 2 idle minutes.
  - No wake word, speaker ID or directedness check.
- **Model routing** (`CLIModels.swift`):
  - Uses **the Claude Code CLI or the Codex CLI as a bare vision model**: `claude -p --input-format stream-json --output-format stream-json --tools "" --strict-mcp-config --no-session-persistence --setting-sources "" --system-prompt …`.
  - A process pool of warm spares (`Pool.shared.take`).
  - Also Ollama, LM Studio, llama.cpp, MLX and hosted APIs.
- **Agent loop** (`Agent.swift`, `Context.swift`):
  - Streaming JSON action extraction, so each action runs as soon as it closes.
  - A compact summary of older steps plus only the newest screenshot.
  - A `{"handoff": "…"}` action for sign-in, 2FA and captcha.
  - Action aliases (`press` → `key`) and coordinate validation (`problem()`).
- **Input** (`Input.swift`):
  - `focusIsSecure()` checks the AX secure-text subrole before typing.
  - **`yieldToUser`** waits while the user typed in the last 1.0 s (`secondsSinceLastEventType(.hidSystemState, .keyDown)`).
  - Drag uses a held press plus hover for drop targets.
  - Keys are posted to a pid when known.
- **Screen:** single-display SCScreenshotManager, max width 1024, JPEG q 0.55. Content hash used for change detection.

**Verdict:**
- **Adopt:**
  - the trailing-word end-of-turn extension (cheap and helpful for hands-free; the daemon's `Endpoint` could add +600 ms when the interim ends in a conjunction);
  - "mic lives with the UI" as the latch/idle-close inspiration;
  - Send/Discard affordances on the caption;
  - a `handoff` outcome (we have `turn.outcome`; add a `needs_user` reason if it is missing);
  - **Claude Code CLI as a provider option**, with all tools disabled and no settings or session persistence, as a no-key mode (a protocol and daemon proposal).
- **Already better in OpenDive:**
  - AEC and barge-in;
  - Silero VAD;
  - multi-display tight viewport;
  - AX introspection;
  - takeover detection;
  - IPC contract and tests.
- **Skip:**
  - a raw energy VAD as the primary detector;
  - un-notarized distribution;
  - the 1024-px single-display capture.

### 2.3 CloudGlide: `zqkra/cloudglide@e841be7` (v0.7.0, 2026-12-16)

- **License / stack:** MIT. Swift 6 + Metal; 116 files, ~45 k LOC.
- **Modules:** `CloudglideCore`, `CloudglideMacOS`, `CloudglideProviders`, `CloudglideUI`, a test runner, and a speculation benchmark.

**Mechanisms [obs]:**
- **VAD** (`Core/SpeechVAD.swift`, pure Swift, "~0.02 ms per 10 ms frame"):
  1. 220–3,400 Hz band-pass;
  2. autocorrelation voicing in the 85–320 Hz pitch band, plus zero-crossing rate;
  3. **speaker-locked loudness**, updated only on clearly voiced frames;
  4. 50 ms resume confirmation and a 750 ms strong-speech deadlock timeout.

  Constants: `minStartThreshold 0.011`, a start threshold of `noiseFloor*2.8+0.0045`, 300 ms lead-in and a 25 s cap. This is the best open reference for a cheap **near-field level gate**.
- **Listening model** (`UI/AppViewModel.swift:960–990`):
  - ⌃Space toggles live listening.
  - Pressing it while speaking flushes and sends.
  - New speech interrupts the engine ("New speech"), the same exposure as ours.
  - No wake word or speaker ID.
- **Speculation** (`Core/SpeculativeIntent.swift`; CHANGELOG 0.7.0): "Prepare the likely app or website while you are still speaking … Every action is still decided on the final transcript." Only hideable or undoable preparation is modelled.
- **Zero-model fast paths:**
  - `DirectedDesktopRequest.swift`: an app-agnostic EN/ES parser for "launch/focus app + control element/scroll", which **fails closed** on ambiguous, negated, deferred, multi-operation or risky input.
  - `MacOS/AccessibleDesktop.swift` (2,750 lines): an AX-only executor with no screenshot and no LLM.
- **App index** (`MacOS/InstalledApplicationIndex.swift`): a local in-memory index; spoken-name resolution ("VS Code" → `Visual Studio Code.app`); a forbidden-bundle list; re-reads identity from disk. Relevant to Track 3 Tier 1.
- **Provider bridges:**
  - `ClaudeSubscriptionProvider.swift`: a warm, persistent `claude -p … stream-json` session with `--tools ""`.
  - `CodexAppServerProvider.swift`: a warm `codex app-server` JSON-RPC process ("~850 ms warm turns", `turn/interrupt` on barge-in).
  - `ACPProvider.swift`: a generic **Agent Client Protocol** stdio JSON-RPC client (OpenCode, Cursor, Devin, Gemini CLI, …) with `session/cancel`.
- **Safety** (`Core/SafetyPolicy.swift`):
  - A zero-token bilingual confirmation classifier ("dale hazlo", "not yet");
  - a held-input tracker so interrupts never leave stuck modifiers;
  - LiveObservation blocks frames with secure fields or credentials.
- **Pointer** (`Core/PointerTrajectory.swift`): a minimum-jerk arc of at most 175 ms, then re-validation before the click: a frame-age limit and a perceptual-hash Hamming check between the decision frame and the pre-action frame.

**Verdict:**
- **Adopt:**
  - the **speaker-locked loudness** feature for the near-field gate (Option D);
  - the **perceptual-hash pre-click revalidation** (stale-frame protection);
  - the warm `claude` / ACP provider pattern as a daemon-side proposal (no-key mode, warm process, instant cancel);
  - spoken-name app resolution for Tier 1 (§3.5).
- **Already better in OpenDive:**
  - the held-input release (we fixed the modifier leak in Round 2);
  - Silero over hand DSP for onset;
  - native introspection breadth;
  - IPC v1.3 outcomes.
- **Skip:**
  - hard-coded Spotify / YouTube controllers (`SpotifyController.swift` has 1,409 lines; per-app code doesn't scale — use Tier-1 sdef/AppIntents instead);
  - Spanish-specific grammar.

### 2.4 Mercury Agent: `cosmicstack-labs/mercury-agent@d316c04` plus the Optimus blog post

- **License / stack:** MIT.
- **Shape:**
  - a Node/TypeScript agent platform (2,636 files): chat channels, memory, skills, `src/security/*`;
  - Rust crates `mercury-voice` and `mercury-voice-mobile`;
  - the **Optimus** plugin: a Rust companion (`plugins/optimus/companion/src/*`, ~4.4 k LOC) using `enigo` for input and `cpal` for audio.

**Mechanisms [obs + blog]:**
- **Process and permissions** (`mac.rs`):
  - The plugin builds `Optimus.app` from its own binary and signs it with a **locally generated certificate**, so TCC grants follow "bundle id + certificate" across updates instead of being charged to Terminal.
  - It launches through LaunchServices and talks over a Unix socket. This is the same idea as our stable "Terminal Local Signing" identity.
- **MCP:** Mercury starts Optimus as a child over MCP (JSON-RPC, line-delimited). Restart backoff runs from 1 s to 60 s, and the plugin is disabled after more than 5 crashes in 10 minutes (blog).
- **Tools:** seven in total: `look`, `act`, `act_consequential` (approval required), `open`, `windows`, `permissions`, `listen`.
- **Perception:** pixels only. 1280×800 JPEG q80; no AX and no OCR (blog).
- **Voice** (`voice.rs`, `audio.rs`, `hotkey.rs`):
  - A talk key (`ctrl+alt+m`, swallowed by the event tap). Its meaning depends on context: stop while working, interrupt while speaking, end the session when idle.
  - A mute key; spoken "stop" / "cancel" / "bye".
  - **A 60 s silence timeout (`idleStopSeconds`) and a 30 min cap.**
  - With speakers, the mic is muted while Mercury talks; there is an "I use headphones" setting for barge-in.
  - The voice model gets only `ask_mercury`, `answer_approval` and `end_conversation`.
  - **Voice approvals count only if the user's own transcribed words contain a yes after the question** (`src/security/call-approval.ts`).
- **Takeover:** the pointer moving more than 12 px hands control back, checked between actions, during glides and every 12 typed characters. A "stop" refuses new actions for 8 s.
- **Security modules worth reading as ideas:** `injection-scan.ts`, `exfil.ts`, `provenance.ts`, `protected-paths.ts`, `owner-approvals.ts`.

**Verdict:**
- **Adopt:**
  - the **60 s idle stop** (it validates our 45 s window);
  - the **8 s post-stop action lockout**, which prevents a "stop" that races a queued action;
  - **approval only from the user's own words after the question**, which applies to our voice confirmations;
  - the context-dependent talk key;
  - the narrated-progress tick (a quiet heartbeat that does not trigger the mic).
- **Already better in OpenDive:**
  - AX + OCR grounding (they use pixels only);
  - Esc+Esc and the forensics-backed takeover (both use a 12 pt/px threshold, so equal);
  - AEC barge-in (they mute half-duplex on speakers).
- **Skip:**
  - the speech-to-speech realtime voice model as the primary brain (cost; weaker tool control);
  - cross-platform `enigo`;
  - pixels-only perception.

### 2.5 Cross-repo synthesis for false activation

| Repo | Default gesture | Idle close | Wake word | Speaker ID | Directedness |
|---|---|---|---|---|---|
| Freefall | Hold ⌃Space (PTT) | n/a (PTT) | ❌ | ❌ | ✅ `addressed_to_agent` (CLI continuous) |
| Altitude | ⌥Space overlay | Mic stops when the overlay closes; Whisper unloaded after 2 min | ❌ | ❌ | ❌ (Send/Discard instead) |
| CloudGlide | ⌃Space toggle | ❌ | ❌ | ❌ | Partial (fail-closed directed parser) |
| Mercury / Optimus | Talk key | ✅ 60 s silence, 30 min cap | ❌ | ❌ | ❌ |
| **OpenDive today** | ⌥⇧Space toggle, hands-free | ❌ | ❌ | ❌ | ❌ |

**Nobody ships a wake word or speaker ID.** The field relies on an explicit gesture plus a timeout. OpenDive is the most exposed of the five: hands-free, no timeout, and ambient speech interrupts running work. The recommended defaults in §1.4 would put us ahead.

---

## Track 3: REA (`rea.tools` / `morluto/rea`) for OpenDive

### 3.1 What REA really is [obs]

- **Package:** `rea-agents`, **MIT**.
- **Version drift:** the repo is at **v7.1.0**. Your installed skill is "version 49" and pins `rea-agents@6.8.0`, so `setup` would update it.
- **What it does:** an MCP server and CLI (TypeScript/Node) with ~229 tools that give a coding agent *evidence-backed static and runtime reverse engineering*.
- **Native engines:** Hopper, Ghidra, IDA or Kuna, which you bring yourself. Setup can install Hopper; it never installs Java, Ghidra or IDA.
- **Apple bundle tools:**
  - `open_bundle_resources` → `inspect_plist`, `decode_interface_builder`, `inspect_asset_catalog`, `inspect_keyed_archive`.
  - These shell out to **`plutil` / `ibtool` / `assetutil` / `xcrun`** (`src/native/*`, `src/artifacts/apple/*`). Xcode is installed here.
  - `project_apple_application_graph` and `trace_dylib_resolution` cover bundle structure. The skill notes "System paths stay undetermined because the dyld shared cache provides them."
- **JavaScript and Electron:**
  - `analyze_javascript_application` (ASAR or tree) gives a module graph, a static **route inventory**, and "BrowserWindow preferences, preload and contextBridge surfaces, IPC registrations … static syntax observations".
  - The skill also says: "Never claim runtime reachability … from static analysis".
  - `inspect_electron_fuses`; `list_electron_targets` (a running app with an inspector).
  - `compare_application_versions`.
- **Web:**
  - `capture_browser_scenario` (Playwright-style declared actions, secrets from env vars, network capture);
  - `inspect_web_network_capture` (HAR, SAZ, qlog);
  - `export_environment_bundle` / `rea environment-build`. These produce **AgentEnv bundles**: an MCP server whose tools answer from what *one recording* observed, plus the writes that recording confirmed.
- **Desktop app capture** (`capture-desktop-application` → `export-desktop-application`): **Linux/X11 only.** It needs `DISPLAY`, `xprop` and EWMH (`docs/desktop-application-capture.md`). **Not usable on macOS.**
- **What REA lacks for our use case [obs: no matches in `src` or `docs`]:**
  - no `.sdef` / AppleScript dictionary support;
  - no **AppIntents** (`Metadata.appintents`) support;
  - no URL-scheme semantics, beyond a generic plist read;
  - no `NSUserKeyEquivalents` or menu-shortcut extraction.

### 3.2 Native Apple apps (Freeform, Calendar, Notes, Preview, Finder, Mail, Safari)

**Measured on this Mac (read-only; no REA needed) [obs]:**

| App | sdef | URL schemes | AppIntents actions | NSServices | nibs |
|---|---|---|---|---|---|
| Freeform | ❌ | `freeform`, `com.apple.apps.freeform-edit-in` | **24** (e.g. `CRLInsertShapeToBoardIntent` "Add Shape to Board", `CRLAddStickyNoteToBoardIntent`, `CRLAddTextToBoardIntent`, `CRLInsertURLToBoardIntent`, `CRLChangeBoardCanvasGridIntent`; hidden: `CRLChangeSelectionColorIntent`, `CRLResizeSelectionFontIntent`) | 0 | 15 |
| Calendar | ✅ | `webcal`, `ical` | 0 | 0 | 35 |
| Notes | ✅ | `notes`, `applenotes` | **51** (`CreateNoteLinkAction`, `AppendToNoteLinkAction`, `CreateChecklistItemLinkAction`, `CreateTableLinkAction`, `MoveNotesToFolderLinkAction`, …) | 0 | 81 |
| Preview | ❌ (scriptable flag only) | — | **17** (`ExportIntent`, `RotateIntent`, `RemoveBackgroundIntent`, `GetPagesIntent`, …) | 1 | 74 |
| Finder | ✅ | `afp`, `file`, `smb`, … | 16 | 3 | 77 |
| Mail | ✅ | `mailto`, `message` | 23 | 2 | 104 |
| Safari | ✅ | `http(s)`, `x-safari-https`, … | 0 (lives in extensions) | 2 | 28 |
| *All installed apps* | **25 / 121 scriptable** | **77 / 121** | **239 actions across 29 apps** | 15 | — |

The **full 121-app scan took 36–100 ms** (Python `plistlib` + glob + JSON) [obs].

**What REA adds on top, honestly:**
- `inspect_plist`: the same data as `plutil`. No added value.
- `decode_interface_builder` on `.nib` files:
  - Static nib object graphs can expose menu titles and key equivalents.
  - But OpenDive v1.3's **live `menu_bar` introspection** already returns the menu as it actually is at runtime: 40 items in 119.7 ms in the Batch 2 integration test. That includes dynamic and localized items that nibs miss.
  - SwiftUI apps (much of Freeform) build their views at runtime, so nibs show little.
  - Verdict: marginal.
- Native decompilation of Apple binaries (Ghidra/Hopper):
  - The frameworks live in the **dyld shared cache**, the binaries are stripped, and SIP protects them.
  - Decompiling Freeform to learn "how to draw a shape" costs minutes to hours and produces private-API knowledge that is brittle and legally gray to act on.
  - Verdict: **negative ROI**.
- **AppIntents caveat [important]:** there is **no public API to invoke another app's AppIntent directly**. Practical invocation paths:
  1. a user-installed Shortcut plus `shortcuts run "<name>"` (the CLI is public);
  2. Spotlight or Siri;
  3. using the intent catalog as **knowledge**: tell the planner what the app *can* do and which menu or UI path does it.

  For scriptable apps, **`osascript` against the sdef** is direct and public (Calendar, Notes, Mail, Finder, Safari, Music).

**Verdict for native apps:** **don't run REA.** Build the Tier-1 native scanner (§3.5). It is ~100× cheaper, needs nothing installed, and covers sdef and AppIntents, which REA does not support.

### 3.3 Electron / JS apps (Slack, VS Code, Notion, Discord, Spotify, Figma, Linear)

**Measured here [obs].** Installed Electron apps: Discord, Linear, Obsidian, VS Code Insiders, Claude, plus 7 others (**12 in total**). Spotify is CEF, not Electron. Fuse wire read directly from `Electron Framework` (read-only):

| App | app.asar | URL scheme | `EnableNodeCliInspectArguments` | Notes |
|---|---|---|---|---|
| Discord | 3.4 MB | `discord` | **off** | `--inspect` ignored |
| Linear | 0.7 MB | — | **off** | |
| Obsidian | 0.1 MB (thin loader) | `obsidian` | **off** | Real code lives in `obsidian.asar` / plugins |
| VS Code Insiders | unpacked `app/` | `vscode-insiders` | **on** | Also has a documented CLI (`code --command`) and keybindings JSON |
| Claude | 138.7 MB | `claude` | **off**; ASAR integrity **on**; OnlyLoadAppFromAsar **on** | Hardened |

**What REA's JS analysis can unlock offline:**
- Command-palette command IDs and their default keybindings, which are often string literals in the bundle.
- Deep-link routes (`setAsDefaultProtocolClient` + `open-url` handlers; static `route_inventory`).
- `preload` / `contextBridge` surfaces and IPC channel names.
- Local HTTP or IPC servers. Example: the Obsidian Local REST API exists as a plugin, not core.
- ARIA/DOM selector hints.

**What it can't or shouldn't do:**
- Runtime reachability is unproven by REA's own rules.
- Minified names change every release (`compare_application_versions` exists *because* of this).
- **Live CDP/inspector attach is blocked on 4 of 5 apps by fuses.**
- Driving internal IPC or private local APIs is brittle and may violate the vendor's TOS.

**Highest-value, lowest-risk outputs:**
- a per-app **skill card**: keyboard shortcuts, command-palette names, deep-link URL patterns, where the search box is, and known AX quirks;
- a **re-verify-on-update** hash (CFBundleVersion + asar SHA-256).

**Verdict:** **YES, opt-in and offline** for the handful of Electron apps you use daily (VS Code, Discord, Linear, Notion, Slack). Its job is to *author skill cards*, not to give OpenDive a runtime dependency.

### 3.4 Web apps (AgentEnv and network capture)

- `capture_browser_scenario` + `export_environment_bundle` turn one *recorded* workflow into an MCP server that **replays observed reads and confirmed writes from the capture**. That design suits **evaluation sandboxes and test environments**, not live control of your real accounts.
- The skill warns: "Record only against an instance the user says is disposable or seeded … every write step creates, edits or deletes its data."
- **Useful for OpenDive:**
  1. **regression and eval environments** for OpenDive's planner (a deterministic web app to test against);
  2. **API/route discovery**, to write a skill card that says "Linear: create issue = `C`, URL pattern `linear.app/<team>/issue/<id>`".
- **Not useful for:** runtime calls to private web APIs on your behalf. That is ToS-risky, breaks on auth changes, and bypasses the UI safety gates.

### 3.5 Practicality, maintenance, performance and legal reality

| Dimension | REA at runtime (during a voice command) | REA offline → cached capability cards | Tier-1 native scanner |
|---|---|---|---|
| Latency | **Seconds to minutes per call.** Ghidra's default startup deadline is 330 s; JS analysis of a 139 MB asar is minutes [est]. Unacceptable against our 17–29 ms reflex budget. | 0 ms at runtime (a card lookup) | 0 ms at runtime; the full scan is 36–100 ms [obs] |
| Install | Node 24+, `npx rea-agents`, MCP registration, plus Hopper, Ghidra or IDA for native | Same, but only on demand | None (Foundation) |
| Freshness | — | Stale after app updates. Key cards by `CFBundleVersion` + executable/asar hash and recompile on change. | Re-scan on an `NSWorkspace` app-install notification or daily |
| SIP / code signing | Reading bundles is fine; **attaching to or patching Apple apps is blocked** (hardened runtime, SIP) | Static reads only | Static reads only |
| Legal (EULA/DMCA/TOS) | Decompiling or patching Apple binaries and calling private APIs: **risky** (Apple macOS SLA limits on reverse engineering; DMCA §1201 for anything that circumvents protection) | Static metadata (Info.plist, sdef, AppIntents, URL schemes, documented shortcuts) is **public by design**; JS route and string inventories for *interoperability* are much lower risk, but keep them personal and don't redistribute | **Clean.** These are the interfaces the vendor published for automation. |
| Maintenance | High | Medium (cards need a review step) | Low |

### 3.6 Verdict and v0.0.3 / v0.0.4 design

**Should we run REA on the side for apps on this Mac?**
- **Native Apple apps: NO.** A Tier-1 scanner gets more (sdef + AppIntents, which REA lacks), ~100× faster, with zero dependencies and no legal gray areas.
- **Electron / JS apps: YES, opt-in and offline**, for the 3–6 apps you use daily, to *author skill cards*. Never at runtime, and never live-attached.
- **Web apps: SOMETIMES.** Use AgentEnv for **testing and evals** and for route discovery feeding skill cards. Do not proxy live private APIs.

**Proposed architecture: the Offline App Capability Compiler**

```
            ┌──────────── Tier 1 (default, every app, ~100 ms full scan) ────────────┐
NSWorkspace │ Info.plist: bundle id, version, URL schemes, NSServices, doc types,     │
install /   │   LSApplicationCategoryType, NSAppleScriptEnabled / OSAScriptingDef.    │
update  ───►│ .sdef → scriptable commands/classes (osascript-ready verbs)             │
events      │ Metadata.appintents/extract.actionsdata → intents + params + visibility │
            │ NSUserKeyEquivalents (user overrides), Electron? fuses? asar hash        │
            │ + LIVE at first use (already v1.3): menu_bar walk + key equivalents,     │
            │   ax_subtree landmarks → merged & cached                                 │
            └──────────────────────────────┬──────────────────────────────────────────┘
                                           ▼
           ~/Library/Application Support/OpenDive/app_profiles/<bundle_id>@<version>.json
                 (0600; no user content; schema-versioned; hash-keyed for staleness)
                                           ▲
            ┌──────────── Tier 2 (opt-in, offline, human-reviewed) ──────────────────┐
            │ REA deep pass for chosen Electron/web apps (asar commands, deep links,  │
            │ IPC/route inventory) → coding agent drafts a SKILL CARD (markdown):     │
            │ shortcuts, palette commands, URL patterns, AX quirks, "never do" list   │
            │ → user approves → stored beside the profile; invalidated on hash change │
            └─────────────────────────────────────────────────────────────────────────┘
Runtime: frontmost bundle id → profile + card (≤2 KB summary) injected into the planner context;
the planner may choose: native_command (menu/AX) > osascript (sdef verb, confirmation-gated) >
URL scheme > keyboard shortcut > pointer. Shortcuts-backed AppIntents only via user-installed shortcuts.
```

**Ownership and protocol notes:**
- **App side:**
  - Tier-1 scanning in `OpenDiveCore/Introspection/` as a pure parser, plus an app-side `CapabilityIndexer` service.
  - A new `app_capabilities` capability, extending v1.3 `app_introspection` with kind `capability_profile`.
- **Daemon side:**
  - planner prompt injection;
  - an `osascript` tool gated by the existing safety confirmations.
  - This is a protocol proposal for `docs/IPC_CONTRACT.md`, which I don't edit.
- **Security:**
  - profiles hold no user content;
  - skill cards are treated as untrusted data in the prompt;
  - they can never relax confirmation guards (Freefall: "they never turn confirmations off");
  - `osascript` verbs that send, delete or pay always go through confirmation.
- **Phasing:**
  - **v0.0.3:** Tier 1 (sdef + AppIntents + URL schemes + Electron flag), merged with the live menu_bar cache; planner hints.
  - **v0.0.4:** sdef-verb execution through `osascript` with confirmations; user-approved skill cards; the optional REA Tier-2 workflow documented as a "run in Claude Code with the REA skill" recipe, not bundled.

---

## Appendix A: Action items by owner

| # | Item | Owner | Effort | Priority |
|---|---|---|---|---|
| 1 | Hands-free listening window (45 s idle close, earcon, caption) | app | S | **P0** |
| 2 | Screen-lock / display-sleep close; other-process mic-in-use auto-mute (`kAudioProcessPropertyIsRunningInput`) | app | S–M | **P0** |
| 3 | Directedness gate + "only directed finals or stop words may interrupt" | daemon (proposal) | M | **P0** |
| 4 | Hands-free Silero onset 0.30 → 0.5; −55 dBFS heard-speech gate; noise-tag cleaner | daemon (proposal) | S | P1 |
| 5 | macOS 27.3 "System & App Protection Override" permission copy and links | app | S | **P0 before 27.3** |
| 6 | Onboarding "Shared room?" → PTT default + Yeti cardioid/gain tip | app | S | P1 |
| 7 | Opt-in "Only my voice" (CAM++/ECAPA), per-device enrollment, uncertain → Run chip | daemon + app | M–L | P2 |
| 8 | Opt-in "Hey Dive" (sherpa-onnx KWS prototype → self-trained openWakeWord), 15 s follow-up | app or daemon | M–L | P2 |
| 9 | VP trial on Yeti-in + AirPods-out behind a circuit breaker (Voice Isolation) | app | S + live test | P2 |
| 10 | Tier-1 App Capability Compiler (Info.plist / sdef / AppIntents / URL) + profile cache | app | M | P1 |
| 11 | Pre-click perceptual-hash revalidation (CloudGlide pattern) | app | M | P2 |
| 12 | Post-stop 8 s action lockout; voice approvals only from the user's words after the question | daemon (proposal) | S | P1 |
| 13 | Benchmarks to turn the [est] numbers into [obs]: CAM++ ONNX latency on M4 Max; sherpa-onnx KWS false accepts per hour on 1 h of TV audio; Parakeet v3 vs Whisper turbo | either | S each | P1 |

## Appendix B: Hygiene

- Repos were cloned only into `/tmp/v003_study_claude/` (freefall, altitude, cloudglide, mercury-agent, rea). The directory was **deleted** after this report was written; deletion was verified.
- No `.env` files, keys or tokens were read or logged. Fuse and plist reads were read-only on installed apps; no apps were launched or attached to.
- No files in `app/`, `daemon/`, `SPEC.md`, `docs/IPC_CONTRACT.md` or `mockups/` were changed. Nothing was committed.

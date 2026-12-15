# OpenDive — Technical Specification

> **Educational & Non-Affiliation Disclaimer:** OpenDive is an independent, clean-room, non-commercial project built strictly for **educational and research purposes only**. It is **not affiliated with, endorsed by, sponsored by, or associated with OpenAI, L.L.C.** (or DeepSeek, OpenRouter, or Apple Inc.), and contains zero OpenAI source code, model weights, APIs, or branding. Any reference to third-party products (including public announcements such as [Skydive](https://openai.com/index/meet-skydive/)) is purely for conceptual, educational context.
>
> **Goal:** Local-only macOS voice-first desktop assistant prototype exploring real-time screen observation, visual guidance overlays, and local desktop automation, powered by OpenRouter's `deepseek/deepseek-v4.1-flash-1214` model and a 100% local Apple Silicon voice stack.
>
> **Target Machine:** Local Apple Silicon macOS workstation (macOS 14+, `arm64`). No cloud services other than OpenRouter API calls for LLM inference.
>
> **Status:** Educational prototype — implemented and verified locally.

---

## 1. Product Vision & Capability Matrix

OpenDive is a real-time, voice- and vision-driven desktop collaborator that sees your Mac screen, speaks and listens naturally with instant barge-in, annotates your desktop with live visual overlays, and acts across native and web apps at high speed—while keeping you firmly in control at every millisecond.

| Reference Desktop-Assistant Concept | OpenDive Independent Implementation |
|---|---|
| **Real-time desktop perception** (live video feed) | Continuous `ScreenCaptureKit` frame stream locally (up to 30fps capture buffer) with perceptual diffing, adaptive keyframe dispatch, and macOS Accessibility (`AXUIElement`) element grounding. |
| **High-speed computer use** (Normal vs. Fastest tiers) | Two explicit speed modes mapped to `deepseek/deepseek-v4.1-flash-1214`'s `reasoning` effort, frame resolution/cadence, cursor animation speed, and parallel tool-call batching. |
| **Voice-first + seamless text switching** | 100% local Apple Silicon voice pipeline: CoreAudio `VoiceProcessingIO` hardware AEC → `silero-vad` → `mlx-whisper` (`whisper-large-v3-turbo`) STT and `mlx-audio` (`Kokoro-82M`) streaming TTS, paired with an always-available text input & expandable transcript drawer. |
| **Conversational barge-in / live steering** | Speaking immediately stops TTS playback, cancels queued/in-flight action batches, and injects the new utterance into the live loop. Optional Push-to-Talk mode included. |
| **On-screen visual overlays & annotations** | Full-screen click-through transparent `NSWindow` overlay (excluded from screen capture) supporting screen-edge active glow, animated AI cursor + click ripples, highlights (box, circle, spotlight), directional arrows, callout labels, and freehand/diagram sketches. |
| **Act vs. Guide / Teach mode** | Explicit `Act` mode (full cursor/keyboard automation + annotations) and `Guide` mode (hard-blocked input execution; voice + live on-screen annotations only to coach/teach software). |
| **Instant human takeover** | Global `CGEventTap` detects physical mouse movement (distinguished from synthetic AI cursor events via a custom `CGEvent` user-data tag) and immediately pauses/yields control. |
| **Emergency session kill** | Double-tap `Esc` (`Esc` + `Esc` within 400ms), on-screen Stop button, or pressing the launch global hotkey (`⌥ + Space`) immediately terminates the session and clears all overlays. |
| **Consequential action safeguards** | Risk classifier enforces explicit confirmation modals for high-risk actions (delete, send, checkout/payment, terminal/sudo, password entry) and a 3-second cancelable countdown buffer for medium-risk actions. |
| **Privacy & zero raw media retention** | Raw video frames and audio PCM buffers stay strictly ephemeral in memory (never written to disk). Sensitive apps (password managers, Keychain) and `AXSecureTextField` regions are masked before leaving the device. Optional text-only local transcript log. |

---

## 2. System Architecture

OpenDive runs as a **two-process local architecture** on loopback only (`127.0.0.1`):

1. **`OpenDive.app` (Native Swift / SwiftUI macOS App):** Owns all macOS OS-level surfaces and real-time I/O—Menu Bar + Dock lifecycle, global hotkeys, guided permission onboarding, `ScreenCaptureKit` capture, `AXUIElement` inspection, `CGEvent` synthetic input, global human-override `CGEventTap`, transparent click-through overlay canvas, floating pill + transcript drawer UI, Keychain secret storage, and `AVAudioEngine` (`VoiceProcessingIO` AEC) audio I/O.
2. **`opendive-daemon` (Local Python 3.12+ / `uv` Service):** Launched and supervised as a child process by `OpenDive.app`. Owns the `deepseek/deepseek-v4.1-flash-1214` OpenRouter streaming harness, context/image-window manager, action planner & safety risk classifier, and local Apple Silicon MLX voice models (`silero-vad`, `mlx-whisper`, `mlx-audio`/Kokoro).

```mermaid
flowchart LR
    subgraph Mac["macOS Host (Local Only — Apple Silicon)"]
        subgraph Swift["OpenDive.app (Swift / SwiftUI)"]
            UI["Floating Pill + Transcript Drawer<br/>Menu Bar + Dock + Settings"]
            OV["Overlay NSWindow<br/>(Glow, Cursor, Annotations, HUD)"]
            SCK["ScreenCaptureKit +<br/>AXUIElement Tree + Redactor"]
            INP["CGEvent Executor +<br/>Human Override EventTap"]
            AUD["AVAudioEngine<br/>(VoiceProcessingIO Hardware AEC)"]
        end

        IPC["Localhost WebSocket<br/>ws://127.0.0.1:PORT<br/>(Per-Launch Auth Token)"]

        subgraph Py["opendive-daemon (Python / uv)"]
            VAD["Silero VAD +<br/>Barge-In Controller"]
            STT["mlx-whisper<br/>(whisper-large-v3-turbo)"]
            TTS["mlx-audio<br/>(Kokoro-82M Streaming)"]
            AGENT["Agent Harness +<br/>Sliding Frame Context +<br/>Safety Risk Classifier"]
        end
    end

    OR["OpenRouter API<br/>deepseek/deepseek-v4.1-flash-1214"]

    SCK --> IPC
    INP <--> IPC
    OV <-- IPC
    UI <--> IPC
    AUD <--> IPC

    IPC <--> VAD
    VAD --> STT --> AGENT
    AGENT --> TTS --> IPC
    AGENT <-->|"HTTPS Streaming<br/>(Frames + AX + Tools)"| OR
```

### Process Lifecycle & Security
- When `OpenDive.app` starts, it generates a 256-bit random session token (`OPENDIVE_IPC_TOKEN`) and spawns `uv run opendive-daemon --port 0 --token-stdin`, reading the bound ephemeral port from stdout.
- The daemon binds strictly to `127.0.0.1` and rejects any WebSocket upgrade missing `Authorization: Bearer <token>`.
- Heartbeat pings run every 2 seconds; if `OpenDive.app` exits or crashes, the daemon detects EOF on stdin / missed heartbeats and terminates cleanly within 2 seconds.
- On launch, the daemon warms up `silero-vad`, `mlx-whisper`, and `Kokoro-82M` asynchronously (displaying a subtle model-download/warm-up indicator on first run).

---

## 3. Model Harness & OpenRouter Integration

### 3.1 Model Configuration & OpenRouter Routing
- **Provider Endpoint:** `https://openrouter.ai/api/v1/chat/completions` (OpenAI-compatible async streaming client via `openai` / `httpx`).
- **Model ID:** `deepseek/deepseek-v4.1-flash-1214` (hard default; hot-swappable in Settings for testing other OpenRouter vision+tool models).
- **Provider Routing Defaults:** Sends OpenRouter `extra_body`:
  ```json
  {
    "provider": {
      "sort": "latency",
      "require_parameters": true
    }
  }
  ```
  This guarantees requests only route to upstream hosts verified to support **vision + tools + reasoning** at the lowest TTFT. An optional **Zero Data Retention (`zdr: true`)** toggle is exposed in Settings.
- **Capabilities Leveraged:**
  - Native multimodal vision input (`image_url` data URIs in WebP/JPEG) with fast 8B-active prefill (CED sparse MoE) and strong GUI grounding (83.3% OSWorld V2.1).
  - ~1,048,576 token context window.
  - Native thinking/non-thinking toggle and configurable `reasoning` effort.
  - High-reliability **parallel tool calling** with **streaming tool-call execution**: as SSE tool-call deltas arrive, each completed tool call is validated by the risk classifier and dispatched immediately to `OpenDive.app` without waiting for subsequent tool calls or trailing narration to finish streaming.

### 3.2 Speed Modes: `Normal` vs. `Fastest`
Mirrors Skydive's two execution tiers by tuning model reasoning, perception payload, and execution pacing:

| Dimension | `Normal` Mode (Default) | `Fastest` Mode |
|---|---|---|
| **Reasoning Effort** | `medium` (thinking enabled for multi-step accuracy) | `none` / `minimal` (fast non-thinking path) |
| **Capture Dispatch** | Adaptive keyframe on UI change or post-action settle (150ms settle) | Aggressive streaming cadence (50ms settle, speculative pre-capture) |
| **Frame Resolution** | 1440px max long edge (WebP q=80) | 1024px max long edge (WebP q=70) |
| **Action Batching** | 1–3 chained actions per turn; verifies UI after state transitions | Up to 6–8 parallel/sequential actions per batch (e.g., click → type → enter → click) |
| **Cursor Animation** | Smooth eased 180ms Bézier movement + click ripple | Crisp 45ms fast-snap movement + subtle pulse |
| **Voice Narration** | Concise status commentary + explanations | Ultra-brief confirmations (skips play-by-play unless asked or blocked) |

Users can toggle `Normal` ↔ `Fastest` live mid-session from the floating pill or via voice ("switch to fastest mode").

### 3.3 Context Management & Sliding Image-Frame Pruner
Although `deepseek/deepseek-v4.1-flash-1214` has a 1M context window, blindly retaining every high-res frame inflates latency and token cost. The harness maintains a structured rolling context:
1. **Tier 1 — Hot Window (Last 3 turns):** Full-resolution masked frames + compact AX tree diff + full tool calls/results.
2. **Tier 2 — Warm Window (Turns −4 to −12):** Image attachments stripped and replaced with a compact text placeholder (`[Frame #N omitted — frontmost app: Safari, window: "Docs", delta: clicked Submit]`), retaining user/assistant messages and tool logs.
3. **Tier 3 — Long Session Compaction (>20 turns):** Background summarization compresses early turns into a structured session state summary while keeping the original user goal and latest 12 turns intact.
4. **Pinned Tail State Block (Recency-Bias Mitigation):** Because `deepseek-v4.1-flash-1214`'s sparse attention weights the most recent tokens most heavily, every request injects a compact `<session_state>` block directly into the **latest user/frame message tail** containing:
   - `active_goal` (current user objective & any mid-task corrections)
   - `mode` (`act` or `guide`) and `speed` (`normal` or `fastest`)
   - `constraints` (safety rules, user preferences, active restrictions)
   - `active_annotations` (IDs & labels currently visible on screen so the model can update/clear them cleanly)
5. **Prompt Caching:** System prompt, tool schemas, and stable session prefix are ordered deterministically to maximize upstream KV-cache hit rates on OpenRouter.

### 3.4 Credentials, Cost Tracking & Spend Caps
- **API Key Storage:** Stored securely in **macOS Keychain** (`service: com.opendive.openrouter`, `account: api_key`), passed to the daemon over stdin/IPC (never logged or written to disk). Fallback to `OPENROUTER_API_KEY` environment variable / local `.env` for CLI dev runs.
- **Live Telemetry:** Parses `usage` (`prompt_tokens`, `completion_tokens`, `cached_tokens`, and OpenRouter `cost` field / `/api/v1/generation` fallback) on every turn and streams running session tokens + USD cost to the UI drawer and Settings.
- **Optional Spend Cap:** Configurable soft/hard per-session USD limit (disabled by default or user-set, e.g., `$1.00`). Reaching the cap pauses the session cleanly with a one-click "Continue (+$0.50)" option.

---

## 4. Perception Engine (Screen + Accessibility Grounding)

### 4.1 Real-Time Screen Capture (`ScreenCaptureKit`)
- Uses `SCStream` capturing the selected display (defaults to the display containing the mouse cursor / active window; selectable via display picker in the floating pill for multi-monitor setups).
- `SCContentFilter` explicitly **excludes `OpenDive.app`'s own windows** (overlay canvas, floating pill, transcript drawer, confirmation HUD) so the model always sees a clean, unobstructed desktop and never confuses its own annotations with real UI elements.
- Maintains a ring buffer of the latest 2 frames in RAM.
- **Perceptual Diff Gate:** Computes a fast downsampled 64×36 luminance hash/MSE on GPU/CPU to detect whether the screen actually changed before dispatching a frame, avoiding redundant API calls when the desktop is idle.

### 4.2 Coordinate Normalization
- All vision coordinates sent to and returned by the model use a **normalized `0..1000` coordinate space** `(x, y)` relative to the captured display's logical bounds, eliminating Retina 2×/3× scaling ambiguity.
- `OpenDive.app` converts `(x, y)` ↔ macOS logical display points (`CGPoint`) using the active display's `frame` (`origin.x`, `origin.y`, `width`, `height`), seamlessly handling multi-monitor negative offsets and mixed DPI scaling.

### 4.3 Hybrid Accessibility (`AXUIElement`) Grounding
Alongside every dispatched frame, `OpenDive.app` captures a lightweight snapshot (budget: ≤25ms, capped at 120 interactive elements) of the frontmost application's Accessibility tree:
- Extracts: `app_name`, `bundle_id`, `window_title`, focused element, and visible interactive elements (`AXButton`, `AXTextField`, `AXTextArea`, `AXLink`, `AXMenuItem`, `AXCheckBox`, `AXPopUpButton`, `AXTab`, `AXStaticText` labels) with:
  - Short ephemeral ID (`e1`, `e2`, …)
  - Role, title/label/value (redacted if `AXSecureTextField`)
  - Normalized bounding box `[x1, y1, x2, y2]` in `0..1000` space
- **Why Hybrid Wins:** The model can target either a semantic AX element ID (`target_id: "e14"`, whose exact center is resolved live at execution time even if layout shifted slightly) **or** raw normalized visual coordinates (`x, y`) for canvases, games, custom WebGL/Electron widgets, or image editors.

### 4.4 Privacy Masking & Sensitive-App Redaction
Before a frame is JPEG/WebP-encoded in Swift:
1. **Sensitive App Blackout:** Any visible window belonging to a configurable blocklist (default: `1Password`, `Bitwarden`, `Keychain Access`, `Apple Passwords`, `KeePassXC`, `LastPass`, `Dashlane`, plus private/incognito banking patterns if user-configured) is painted over with a solid dark `[REDACTED: Sensitive App]` rectangle on the captured pixel buffer, and its AX tree is withheld.
2. **Password Field Masking:** Any `AXSecureTextField` bounding box in any app has its pixel region masked and its `AXValue` replaced with `"[SECURE_FIELD]"`.
3. **User Controls:** Users can add/remove apps in Settings → Privacy Blocklist at any time.

---

## 5. Action Execution Engine & Tool Schemas

### 5.1 Synthetic Input Tagging (Zero-False-Positive Human Takeover)
Every `CGEvent` synthesized by OpenDive sets a custom 64-bit magic marker on `CGEventField.eventSourceUserData` (e.g. `0x4F50454E44495645` — `"OPENDIVE"`).
- The global `CGEventTap` inspects incoming `mouseMoved`, `leftMouseDown`, `rightMouseDown`, `scrollWheel`, and `keyDown` events.
- If `eventSourceUserData != OPENDIVE_MAGIC`, the event is **guaranteed to be physical human input** → triggers instant takeover/pause (for mouse movement beyond a 12pt jitter threshold or any physical click) or double-Esc kill.

### 5.2 Complete Tool Catalog Exposed to `deepseek/deepseek-v4.1-flash-1214`

#### A. Desktop Action Tools *(Blocked in `Guide` Mode)*
All pointer tools accept either `{ "x": int, "y": int }` (0..1000) **or** `{ "element_id": "e14" }` (resolved to live AX bounds center).

| Tool Name | Parameters | Behavior |
|---|---|---|
| `mouse_click` | `x?`, `y?`, `element_id?`, `button` (`left`/`right`/`middle`), `clicks` (`1`/`2`/`3`), `modifiers?` (`cmd`/`shift`/`opt`/`ctrl`), `reason` | Moves animated cursor to target, emits click ripple, performs `CGEvent` click. |
| `mouse_move` | `x?`, `y?`, `element_id?`, `reason` | Moves cursor (e.g. to trigger hover menus/tooltips). |
| `mouse_drag` | `from_x`, `from_y`, `to_x`, `to_y`, `duration_ms?`, `reason` | Smooth interpolated drag-and-drop or slider adjustment. |
| `scroll` | `x?`, `y?`, `dx` (`int`), `dy` (`int`), `reason` | Smooth pixel/line scroll at target location. |
| `type_text` | `text` (`string`), `submit?` (`bool`), `clear_first?` (`bool`), `reason` | Types unicode text via `CGEventKeyboardSetUnicodeString` (or clipboard paste for long strings >80 chars, restoring clipboard after). |
| `key_press` | `keys` (`string[]`, e.g. `["cmd", "k"]`), `repeat?` (`int`), `reason` | Dispatches key combo / special key (`return`, `tab`, `escape`, `delete`, arrows, `f1`-`f12`). |
| `focus_app` | `app_name` (`string`), `reason` | Brings running macOS app to front or launches it via `NSWorkspace`. |
| `wait` | `ms` (`100..5000`), `reason` | Waits for UI animation/page load, then captures a fresh frame. |
| `batch_actions` | `actions` (`Action[]`, max 8), `stop_on_ui_change?` (`bool`) | Executes a fast ordered sequence of actions locally with minimal round-trip latency (heavily used in `Fastest` mode). Interrupted immediately on human override or risk gate. |

#### B. On-Screen Visual Overlay & Annotation Tools *(Enabled in Both `Act` and `Guide` Modes)*
| Tool Name | Parameters | Behavior |
|---|---|---|
| `annotate_highlight` | `id?`, `shape` (`box` \| `circle` \| `spotlight`), `x1`, `y1`, `x2`, `y2` (or `element_id`), `color?`, `label?`, `pulse?`, `ttl_ms?` | Draws an animated glowing highlight ring, bounding box, or dimmed-backdrop spotlight around a UI element. |
| `annotate_arrow` | `id?`, `from_x`, `from_y`, `to_x`, `to_y`, `label?`, `color?`, `ttl_ms?` | Draws a curved/straight directional pointer arrow with optional callout pill. |
| `annotate_callout` | `id?`, `x`, `y`, `text`, `style` (`info` \| `step` \| `warning`), `ttl_ms?` | Places a crisp glassmorphic floating text badge/tooltip on screen. |
| `annotate_diagram` | `id?`, `nodes` (`Array<{id, label, x, y, style?}>`), `edges` (`Array<{from, to, label?}>`), `ttl_ms?` | Renders clean, structured visual diagrams (flow boxes + routed connector arrows) without raw coordinate wobble. |
| `annotate_draw` | `id?`, `strokes` (`Array<{points: [x,y][], color?, width?}>`), `ttl_ms?` | Renders smooth Catmull-Rom spline freehand sketches (quick underlines, circles, emphasis marks) directly on the overlay canvas. |
| `clear_annotations` | `ids?` (`string[]`, empty = clear all) | Smoothly fades out specific or all active annotations. |

#### C. Session & Communication Tools
| Tool Name | Parameters | Behavior |
|---|---|---|
| `speak` | `text` (`string`), `priority?` (`normal` \| `urgent`) | Streams spoken response via local Kokoro TTS and logs to transcript drawer. (Assistant text content also streams to TTS automatically unless `silent: true`.) |
| `request_confirmation` | `title`, `description`, `risk_level` (`medium` \| `high`), `proposed_action_summary` | Explicitly pauses execution and surfaces the confirmation HUD when the agent detects an ambiguous or consequential step. |
| `task_complete` | `summary` (`string`), `keep_annotations?` (`bool`) | Signals task completion, speaks summary, transitions session to `LISTENING` (idle-ready) instead of ending the session abruptly. |

---

## 6. Voice Pipeline (100% Local Apple Silicon + Hardware AEC Barge-In)

### 6.1 Audio Routing & Acoustic Echo Cancellation (AEC)
To achieve Skydive-grade hands-free conversation without speaker output triggering false barge-ins:
- **Both microphone capture and TTS playback run inside a single `AVAudioEngine` in `OpenDive.app`** with `inputNode.setVoiceProcessingEnabled(true)` (Apple's hardware/CoreAudio `VoiceProcessingIO` unit).
- `VoiceProcessingIO` uses the playback bus as an exact acoustic echo reference, canceling OpenDive's own Kokoro voice output from the mic feed in real time.
- Mic audio is resampled to **16 kHz, 16-bit signed PCM mono** and streamed in 32 ms chunks (512 samples) over binary WebSocket frames to `opendive-daemon`.
- TTS audio from Kokoro (**24 kHz float32 PCM**) is streamed in sentence/clause chunks back over binary WebSocket frames and scheduled onto an `AVAudioPlayerNode` inside the same `AVAudioEngine`.

### 6.2 Speech-to-Text, VAD & Barge-In Flow
1. **Live VAD (`silero-vad`):** Runs on every 32 ms PCM chunk (<1 ms latency on CPU). Computes speech probability + RMS energy level (also streamed at 30 Hz to animate the floating pill waveform).
2. **Barge-In Trigger:** When continuous speech is detected for ≥180 ms while OpenDive is in `SPEAKING`, `THINKING`, or `ACTING`:
   - Immediately sends `audio.stop_playback` to Swift (halts TTS within <25 ms).
   - Immediately sends `action.cancel_batch` to Swift (halts any in-flight `batch_actions` between steps).
   - Aborts the current OpenRouter SSE stream if one is in flight.
   - Transitions state to `LISTENING` and buffers the user's utterance.
3. **End-of-Turn & Transcription (`mlx-whisper`):**
   - Uses `mlx-community/whisper-large-v3-turbo` loaded once in Apple Silicon unified memory.
   - Dynamic silence endpointing (default 450 ms trailing silence; extended to 750 ms if trailing intonation/incomplete clause).
   - Transcribes typical 2–5 s commands in ~120–250 ms on M-series silicon.
4. **Streaming TTS (`mlx-audio` + `Kokoro-82M`):**
   - As DeepSeek streams text tokens, a sentence/clause splitter flushes complete phrases immediately into `Kokoro-82M` (`af_heart` default voice; selectable in Settings).
   - First-audio latency target: <300 ms from first complete clause.
5. **Push-to-Talk (Optional Toggle):**
   - Toggleable in Settings or pill menu (e.g., hold `fn` or custom key). Disables continuous VAD trigger and only streams/transcribes while held—useful in loud environments.

---

## 7. UI, Overlay & Annotation System

### 7.1 Entry Points & macOS Lifecycle
- **Menu Bar Status Item:** Always available in the macOS top menu bar with live status dot (idle / active / paused) and quick actions (Start/Stop OpenDive, Switch Mode, Settings, Quit).
- **Dock Icon:** Standard macOS Dock presence; clicking opens/toggles OpenDive or brings Settings/Onboarding forward.
- **Global Hotkey:** Default **`⌥ + Space`** (customizable in Settings). Starts a session if idle; cleanly ends the session if active (exact Skydive parity).
- **Guided Permission Onboarding:** On first launch (or whenever a permission is revoked), displays a clean native SwiftUI checklist verifying and deep-linking to System Settings for:
  1. **Screen Recording** (`CGPreflightScreenCaptureAccess` / `ScreenCaptureKit`)
  2. **Accessibility** (`AXIsProcessTrusted`)
  3. **Microphone** (`AVCaptureDevice.authorizationStatus(for: .audio)`)
  4. **OpenRouter API Key** (Keychain validation test ping)
  5. **Local Voice Models** (one-click download + progress bar for `whisper-large-v3-turbo` and `Kokoro-82M`)

### 7.2 Floating Control Pill & Expandable Transcript Drawer
- **Floating Pill (`NSPanel`, `.floating` / `.statusBar` level, draggable, remembers position, defaults bottom-center):**
  - Left: Animated **state orb / live audio waveform** (Listening = cyan pulse, Thinking = violet shimmer, Acting = emerald flow, Guiding = amber glow, Paused = muted amber).
  - Center-left: Compact **text input field** (press `/` or click to type anytime; seamlessly mixed with voice).
  - Center-right: Quick toggles — **Mic mute / PTT indicator**, **Mode pill (`Act` / `Guide`)**, **Speed pill (`Normal` / `Fastest`)**, **Display picker** (shown when >1 display connected).
  - Right: **Transcript Drawer toggle**, **Pause/Resume**, and red **Stop** button (tooltip: `Esc × 2`).
- **Expandable Transcript Drawer (anchored smoothly above/below the floating pill):**
  - Shows scrollable live conversation history (voice transcripts, typed messages, assistant replies, collapsible tool/action badges, and safety confirmation logs).
  - Footer displays live **session token count, estimated USD cost, and current model/latency readout**.

### 7.3 Full-Screen Visual Overlay (`OverlayWindow`)
- One borderless, transparent, non-activating `NSWindow` per active display (`ignoresMouseEvents = true`, `level = .screenSaver - 1`, `collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]`, `sharingType = .none`).
- **Screen-Edge Active Glow:** Subtle, GPU-accelerated animated border gradient around the captured display perimeter whose hue reflects state (Act / Guide / Listening / Paused / Confirmation), giving unmistakable ambient awareness that OpenDive is live.
- **Animated AI Cursor & Click Ripples:**
  - Floating translucent cursor halo + tiny `"OpenDive"` pill tag following the synthetic pointer during `Act` mode.
  - Expanding ring ripple animation at every click coordinate (left = cyan, right = purple, double = double-ring).
- **Annotation Layer (SwiftUI `Canvas` / Metal-backed CALayers):**
  - Renders `highlight_box`, `highlight_circle`, `spotlight` (dims rest of screen softly around target), `arrow` (smooth cubic Bézier with arrowhead), `callout` (frosted glass label pill), and `freehand_path` / diagrams.
  - Every annotation supports smooth spring-in appearance, optional gentle pulse, and automatic TTL fade-out (or explicit `clear_annotations`).

---

## 8. Human-in-the-Loop Safety & Control State Machine

```mermaid
stateDiagram-v2
    [*] --> IDLE
    IDLE --> LISTENING: Hotkey / Pill Start
    LISTENING --> THINKING: Voice Turn Complete / Text Sent
    THINKING --> ACTING: Act Mode Tool Batch (Low Risk)
    THINKING --> GUIDING: Guide Mode Annotations / Speech
    THINKING --> COUNTDOWN_BUFFER: Medium-Risk Action Detected
    THINKING --> AWAITING_CONFIRMATION: High-Risk Action Detected

    COUNTDOWN_BUFFER --> ACTING: 3s Timer Elapsed (Not Canceled)
    COUNTDOWN_BUFFER --> LISTENING: User Cancels / Speaks / Esc

    AWAITING_CONFIRMATION --> ACTING: User Clicks Approve / Says "Yes"
    AWAITING_CONFIRMATION --> LISTENING: User Denies / Says "No"

    ACTING --> THINKING: Batch Done -> Capture Next Frame
    ACTING --> LISTENING: task_complete / Barge-In
    GUIDING --> LISTENING: Speech/Annotation Complete

    ACTING --> PAUSED_USER_TAKEOVER: Physical Mouse Move / Click
    THINKING --> PAUSED_USER_TAKEOVER: Physical Mouse Move / Click
    COUNTDOWN_BUFFER --> PAUSED_USER_TAKEOVER: Physical Mouse Move / Click

    PAUSED_USER_TAKEOVER --> LISTENING: User Clicks Resume / Speaks Command

    LISTENING --> IDLE: Esc+Esc / Stop / Hotkey
    THINKING --> IDLE: Esc+Esc / Stop / Hotkey
    ACTING --> IDLE: Esc+Esc / Stop / Hotkey
    GUIDING --> IDLE: Esc+Esc / Stop / Hotkey
    PAUSED_USER_TAKEOVER --> IDLE: Esc+Esc / Stop / Hotkey
    AWAITING_CONFIRMATION --> IDLE: Esc+Esc / Stop / Hotkey
    COUNTDOWN_BUFFER --> IDLE: Esc+Esc / Stop / Hotkey
```

### 8.1 Override & Kill Guarantees
1. **Physical Mouse Override:** Any non-synthetic `mouseMoved` (>12pt displacement from last synthetic position) or physical `leftMouseDown`/`rightMouseDown` immediately aborts pending `CGEvent` batches in Swift (<5 ms latency, does **not** wait for daemon round-trip), pauses the session into `PAUSED_USER_TAKEOVER`, dims the edge glow, and shows a small floating `"You have control — Speak or click Resume"` chip.
2. **Double-Escape Emergency Kill (`Esc` + `Esc`):** Global `CGEventTap` tracks physical `keyDown` for keycode `53` (Escape). Two presses within 400 ms immediately halt all input, stop TTS, clear all overlays, close the active session, and return to `IDLE` (<10 ms).
3. **`Guide` Mode Hard Lock:** In `Guide` mode, the Swift `CGEvent` executor physically refuses all pointer/keyboard mutation commands (defense-in-depth beyond prompt instructions); only overlay annotations and TTS are allowed.

### 8.2 Consequential Action Risk Classifier
Every tool call is evaluated by a deterministic rule engine + model self-classification before execution:

| Risk Tier | Triggers (Examples) | Enforcement |
|---|---|---|
| **Low** | Navigation, scrolling, opening apps, reading docs, clicking non-destructive UI controls, annotations | Execute immediately. |
| **Medium** | Saving/overwriting files, closing tabs/windows with unsaved indicators, submitting search/filter/non-payment forms, moving files to Trash | **3-second cancelable countdown HUD** anchored near the target element (with highlight ring + action label + one-click Cancel / mouse-move cancels). |
| **High** | Permanent deletion (`rm`, Empty Trash, Delete Account), sending messages/emails/posts (`Send`, `Publish`, `Submit Order`), checkout/payment/banking buttons, `sudo` / destructive Terminal commands, typing into password/auth/2FA prompts, changing macOS System Settings security/permissions | **Hard pause + explicit modal confirmation HUD** showing target highlight, exact action summary, and `Approve` / `Deny` buttons (also responds to voice `"Yes, go ahead"` / `"Cancel"`). Never auto-executes. |

---

## 9. Local IPC Protocol Specification

Communication between `OpenDive.app` (client) and `opendive-daemon` (server) runs over a single authenticated local WebSocket (`ws://127.0.0.1:<port>/ws`).

- **Text Frames:** JSON envelopes `{ "type": "<namespace.event>", "id": "<uuid>", "ts": <epoch_ms>, "payload": { ... } }`.
- **Binary Frames:** 4-byte header `[channel: uint8, flags: uint8, seq: uint16]` followed by raw bytes:
  - `channel = 0x01`: Mic audio input (16 kHz, 16-bit LE PCM mono).
  - `channel = 0x02`: TTS audio output (24 kHz, 32-bit float LE PCM mono).
  - `channel = 0x03`: Screen capture frame (WebP/JPEG bytes, referenced by `frame_id` in paired JSON `perception.frame_meta`).

### Key Message Types

| Direction | Event Type | Purpose |
|---|---|---|
| App → Daemon | `session.start` / `session.stop` / `session.pause` / `session.resume` | Lifecycle control; carries `mode` (`act`/`guide`), `speed` (`normal`/`fastest`), `display_bounds`. |
| App → Daemon | `session.config_update` | Live changes to mode, speed, PTT, voice ID, spend cap, or API key update. |
| App → Daemon | `user.text_input` | Typed message from floating pill / transcript drawer. |
| App → Daemon | `user.override` | Immediate physical mouse takeover or `esc_esc` kill notification (with last completed action index). |
| App → Daemon | `user.confirmation_response` | `{ "request_id", "decision": "approve" \| "deny" }`. |
| App → Daemon | `perception.frame_meta` | Paired with binary channel `0x03`: `frame_id`, `display_id`, `width`, `height`, `frontmost_app`, `ax_elements[]`, `redacted_regions[]`. |
| App → Daemon | `action.result` | Execution acknowledgment (`action_id`, `status`: `ok`/`aborted`/`blocked`, `elapsed_ms`, `error?`). |
| Daemon → App | `state.changed` | Canonical state machine transition (`IDLE`, `LISTENING`, `THINKING`, `ACTING`, `GUIDING`, `PAUSED_USER_TAKEOVER`, `AWAITING_CONFIRMATION`, `COUNTDOWN_BUFFER`). |
| Daemon → App | `audio.level` / `audio.stop_playback` / `audio.stt_transcript` | Waveform meter updates, instant barge-in TTS cut, and live user transcript text. |
| Daemon → App | `transcript.append` / `transcript.delta` | Streaming assistant text, tool execution badges, and running session token/cost telemetry. |
| Daemon → App | `action.execute` / `action.cancel_batch` | Dispatches single or batched actions to Swift `CGEvent` executor. |
| Daemon → App | `overlay.command` | Renders/updates/clears highlights, arrows, callouts, freehand drawings, cursor target, or click ripples. |
| Daemon → App | `safety.prompt` | Triggers medium-risk 3s countdown HUD or high-risk confirmation modal at target coordinates. |

---

## 10. Privacy, Security & Data Retention

- **100% Local Processing (Except LLM Inference):** Voice capture, VAD, Whisper STT, Kokoro TTS, screen capture, Accessibility inspection, and action execution all run strictly on-device. Only redacted keyframe images + compact AX text + conversation messages are sent over HTTPS to OpenRouter (`deepseek/deepseek-v4.1-flash-1214`).
- **Zero Raw Media Retention:** Screen frames and raw audio buffers exist solely in volatile RAM and are released immediately after processing. Nothing is written to `/tmp` or disk caches.
- **Optional Text-Only Local Log:** Off by default; if enabled in Settings, saves JSONL text-only transcripts (no images, no audio, no redacted values) under `~/Library/Application Support/OpenDive/sessions/`.
- **Hardened Local Transport:** Ephemeral loopback port + 256-bit launch token + strict `Origin` rejection prevents local browser/webpage cross-site WebSocket hijacking.
- **OpenRouter Data Policy Header:** Sends standard OpenRouter headers (`HTTP-Referer`, `X-Title: OpenDive`) and supports configurable provider routing / Zero Data Retention (`zdr`) preference in Settings.

---

## 11. Repository Structure & Phased Build Milestones

### 11.1 Planned Directory Layout
```text
/Users/ananyasingh/opendive/
├── SPEC.md                          # This specification
├── Makefile                         # Dev scripts (setup, build-app, run-daemon, run, test)
├── app/                             # Native macOS Swift / SwiftUI app (SwiftPM / Xcode)
│   ├── Package.swift
│   └── Sources/OpenDiveApp/
│       ├── App/                     # AppDelegate, MenuBar, Dock, Hotkey, DaemonSupervisor
│       ├── Permissions/             # Onboarding wizard & macOS permission checks
│       ├── Capture/                 # ScreenCaptureKit manager, diffing, AXTree, Redactor
│       ├── Input/                   # CGEvent executor (magic-tagged) & HumanOverride EventTap
│       ├── Audio/                   # AVAudioEngine + VoiceProcessingIO AEC I/O
│       ├── Overlay/                 # Click-through OverlayWindow, Glow, Cursor, Annotations, Safety HUD
│       ├── UI/                      # FloatingPill, TranscriptDrawer, Settings, Keychain
│       └── IPC/                     # Authenticated local WebSocket client & binary framing
└── daemon/                          # Python 3.12+ uv project
    ├── pyproject.toml
    └── src/opendive_daemon/
        ├── main.py                  # CLI entrypoint, token auth, FastAPI/WebSocket server
        ├── state.py                 # Session state machine & barge-in coordinator
        ├── harness/                 # OpenRouter DeepSeek V4.1 Flash client, tool router, context pruner
        ├── safety/                  # Risk classifier (Low/Medium/High) & confirmation manager
        ├── voice/                   # Silero VAD, mlx-whisper STT, mlx-audio Kokoro TTS streaming
        └── protocol/                # Pydantic schemas & binary frame codec
```

### 11.2 Implementation Milestones

1. **Milestone 1 — Core Skeleton, IPC & Permissions**
   - Scaffold `daemon/` (`uv`) and `app/` (SwiftPM macOS `.app` bundle).
   - Authenticated local WebSocket bridge + daemon child-process supervision + heartbeat.
   - Menu bar item, Dock icon, global hotkey (`⌥ + Space`), Keychain API key storage, and guided macOS permission onboarding.
   - *Exit criteria:* App launches daemon, passes permissions checks, opens floating pill on hotkey, and echoes round-trip messages.

2. **Milestone 2 — Perception, Redaction & Safe Input Execution**
   - `ScreenCaptureKit` display stream (excluding `OpenDive.app`) + display picker + perceptual diffing.
   - `AXUIElement` snapshot extractor + sensitive-app & `AXSecureTextField` masking.
   - Magic-tagged `CGEvent` executor (`click`, `move`, `drag`, `scroll`, `type`, `key_press`, `focus_app`, `batch_actions`).
   - Physical mouse override `CGEventTap` + `Esc`+`Esc` instant kill.
   - *Exit criteria:* Verified sub-10ms pause on mouse movement, instant `Esc`+`Esc` termination, and verified redaction of 1Password / password fields.

3. **Milestone 3 — OpenRouter `deepseek/deepseek-v4.1-flash-1214` Harness (Text Loop)**
   - Streaming OpenRouter client with parallel tool calling, `Normal` vs `Fastest` reasoning/batching profiles, sliding image-frame pruner, and live token/cost telemetry.
   - Expandable transcript drawer + text input end-to-end desktop task execution.
   - *Exit criteria:* OpenDive completes multi-step real desktop tasks (e.g., open Safari/Notes, search, navigate, type) via text in both `Normal` and `Fastest` modes.

4. **Milestone 4 — Visual Overlays, Annotations & `Guide` Mode**
   - Full-screen transparent click-through `OverlayWindow` with animated screen-edge glow, AI cursor halo, and click ripples.
   - Full annotation primitives (`highlight`, `spotlight`, `arrow`, `callout`, `draw`, `clear`) with smooth animations and TTL.
   - `Guide` mode with hard input-executor lock.
   - *Exit criteria:* Model visually coaches the user through an unfamiliar app using live highlights, arrows, callouts, and sketches without moving the cursor.

5. **Milestone 5 — 100% Local Apple Silicon Voice & Hardware AEC Barge-In**
   - Swift `AVAudioEngine` with `VoiceProcessingIO` AEC capturing 16 kHz PCM and playing 24 kHz TTS.
   - Python `silero-vad` + `mlx-whisper` (`whisper-large-v3-turbo`) + `mlx-audio` (`Kokoro-82M`) sentence-streaming TTS.
   - Mid-speech and mid-action barge-in + Push-to-Talk toggle + live waveform animation in the floating pill.
   - *Exit criteria:* Natural hands-free voice session where speaking mid-response or mid-click immediately interrupts TTS/actions without speaker echo false-triggers.

6. **Milestone 6 — Consequential Safety Guardrails & End-to-End Polish**
   - Deterministic + model risk classifier with 3s cancelable countdown HUD (Medium-risk) and explicit modal confirmation (High-risk, voice + click approval).
   - Optional spend cap enforcement, optional text-only local session log, Settings polish, and end-to-end parity verification suite.
   - *Exit criteria:* All Skydive parity scenarios verified cleanly on-device.

---

## 12. Finalized Configuration Defaults

All baseline configuration defaults locked in for implementation (all user-customizable in Settings):

| Setting | Finalized Default |
|---|---|
| **Primary Model** | `deepseek/deepseek-v4.1-flash-1214` (OpenRouter, hot-swappable in Settings) |
| **OpenRouter Routing** | `provider: { sort: "latency", require_parameters: true }` (optional `zdr: true` toggle in Settings) |
| **Default Global Hotkey** | `⌥ + Space` (customizable in Settings) |
| **Default TTS Voice** | Kokoro-82M `af_heart` (local via `mlx-audio`, other Kokoro presets selectable in Settings) |
| **Default STT Model** | `mlx-community/whisper-large-v3-turbo` (local via `mlx-whisper`) |
| **Default Privacy Blocklist** | `1Password`, `Bitwarden`, `Keychain Access`, `Apple Passwords`, `KeePassXC`, `LastPass`, `Dashlane` + automatic `AXSecureTextField` masking |
| **Default Session Mode & Speed** | `Act` mode, `Normal` speed (both live-toggleable mid-session) |
| **Default Retention** | Ephemeral RAM-only media; optional text-only local session log disabled by default |

# OpenDive Local IPC & Wire Protocol Contract

> **Owner:** Orchestrator (`handoffs/orchestrator.md`)
> **Revision:** `1.4` (strictly backward-compatible with v1.0–v1.3)
> **Consumers:** `daemon/` (Codex) and `app/` (Claude Code)
> **Machine-Readable Schema:** [`docs/ipc-schema.v1.json`](ipc-schema.v1.json) (drift-tested by `daemon/tests/test_ipc_schema.py`)
> **Rule:** Neither `daemon/` nor `app/` may break or unilaterally change this contract. If a change is needed, document the proposal in your `handoffs/*.md` file for the Orchestrator to reconcile across both sides.

---

## 1. Process Launch & Handshake

1. `OpenDive.app` spawns the daemon:
   ```text
   uv run --project <repo>/daemon opendive-daemon --port 0 --token-stdin
   ```
2. `OpenDive.app` writes **one line** to the daemon's `stdin` (JSON) and keeps `stdin` open for process-lifetime supervision (daemon exits cleanly within 2s on `stdin` EOF):
   ```json
   {"token":"<64-hex-random-token>","openrouter_api_key":"<key-or-empty>"}
   ```
3. Once bound on `127.0.0.1`, the daemon prints **one line** to `stdout` and flushes:
   ```text
   OPENDIVE_READY {"host":"127.0.0.1","port":54321,"protocol_version":1,"capabilities":["post_action_push","roi_capture","frame_timing","reactive_reflex","turn_outcomes","app_introspection","native_commands","hermes_bridge","mcp_broker"]}
   ```
   *(Optional `capabilities` array is additive and backward-compatible with v1 peers. In v1.4, peers negotiate two optional capabilities during `hello` / `hello.ack` (equivalently `OPENDIVE_READY` / `session.start`):*
   - *`"hermes_bridge"` — background Hermes job streaming, steer/cancel, gateway status, OpenRouter Decisions routing config, and app presence signals.*
   - *`"mcp_broker"` — local `0600` Unix domain socket MCP broker allowing Hermes CLI/WebUI/cron to invoke OpenDive (`desktop_observe`, `desktop_annotate`, `desktop_run_goal`, `desktop_status`, `desktop_cancel`) with single input lease & `max_hops = 1`.)*
4. `OpenDive.app` connects to:
   ```text
   ws://127.0.0.1:<port>/ws
   ```
   with HTTP header:
   ```text
   Authorization: Bearer <token>
   ```
   The daemon rejects any upgrade missing the exact bearer token or containing a non-empty `Origin` header (anti-CSWSH).

---

## 2. Heartbeat

- Client sends `{"type":"ping","id":"<uuid>","ts":<epoch_ms>,"payload":{}}` every **2000 ms**.
- Daemon replies `{"type":"pong","id":"<uuid>","ts":<epoch_ms>,"payload":{}}`.
- If no ping is received for 8000 ms (or `stdin` hits EOF), daemon terminates cleanly.

---

## 3. Wire Framing

### 3.1 Text Frames (JSON Envelope)
Every JSON WebSocket text frame uses this exact envelope:
```json
{
  "type": "<namespace.event>",
  "id": "<uuid-v4>",
  "ts": 1797280000000,
  "payload": {}
}
```

### 3.2 Binary Frames (Big-Endian 4-Byte Header)
Every binary WebSocket frame begins with a **4-byte header**:

| Byte Offset | Field | Type | Description |
|---|---|---|---|
| `0` | `channel` | `uint8` | `0x01` = Mic PCM (App→Daemon), `0x02` = TTS PCM (Daemon→App), `0x03` = Screen Frame (App→Daemon) |
| `1` | `flags` | `uint8` | Bit 0 (`0x01`): end-of-utterance / end-of-TTS-chunk; `0x00` otherwise |
| `2..3` | `seq` | `uint16` BE | Monotonic wrapping sequence counter per channel |
| `4..N` | `body` | `bytes` | Channel payload (below) |

**Channel Body Formats:**
- **`0x01` (Mic PCM, App → Daemon):** 16,000 Hz, 16-bit signed little-endian PCM, mono (`512 samples = 1024 bytes` per 32 ms chunk).
- **`0x02` (TTS PCM, Daemon → App):** 24,000 Hz, 32-bit float little-endian PCM, mono.
- **`0x03` (Screen Frame, App → Daemon):** `[frame_id_len: uint8][frame_id_utf8: bytes][image_bytes: WebP or JPEG]`. Always paired immediately with a JSON `perception.frame_meta` message referencing the same `frame_id`.

---

## 4. Canonical State Enum

```text
IDLE
LISTENING
THINKING
ACTING
GUIDING
PAUSED_USER_TAKEOVER
COUNTDOWN_BUFFER
AWAITING_CONFIRMATION
```

---

## 5. Coordinate Space & Synthetic Event Tag

- **Normalized Coordinates:** All `x`, `y`, `x1`, `y1`, `x2`, `y2` across IPC and LLM tools are integers in **`0..1000`** relative to the active captured display's logical bounds.
- **Magic `CGEvent` Tag:** `0x4F50454E44495645` (`"OPENDIVE"` as `Int64`) written to `CGEventField.eventSourceUserData` on every synthetic event emitted by `OpenDive.app`.

---

## 6. JSON Message Catalog

### 6.1 App → Daemon

#### `session.start`
```json
{
  "mode": "act",
  "speed": "normal",
  "display": { "id": 1, "name": "Studio Display", "width": 2560, "height": 1440, "scale": 2.0 },
  "ptt_enabled": false,
  "tts_enabled": true,
  "capabilities": ["post_action_push", "roi_capture", "frame_timing", "reactive_reflex", "turn_outcomes", "app_introspection", "native_commands", "hermes_bridge", "mcp_broker"],
  "hermes_enabled": true,
  "hermes_url": "http://127.0.0.1:8642",
  "decision_enabled": true,
  "decision_model": "typesafe/jev-1.16",
  "ambient_gate_enabled": true,
  "listening_window_s": 45
}
```
*(Optional `capabilities`: Daemon only sends v1.1/v1.3/v1.4 extensions that App advertised in `session.start`. Optional v1.4 fields and defaults: `hermes_enabled` (`true`), `hermes_url` (`"http://127.0.0.1:8642"`), `decision_enabled` (`true`), `decision_model` (`"typesafe/jev-1.16"`), `ambient_gate_enabled` (`true`), `listening_window_s` (`45`, `0` = disabled). v1.0–v1.3 clients omitting them remain 100% valid.)*

#### `session.stop` / `session.pause` / `session.resume`
```json
{ "reason": "user_hotkey" }
```

#### `session.config_update`
Any subset of mutable settings:
```json
{
  "mode": "act | guide",
  "speed": "normal | fastest",
  "model": "deepseek/deepseek-v4.1-flash-1214",
  "openrouter_api_key": "<optional>",
  "zdr_only": false,
  "sort_latency": true,
  "spend_cap_usd": 2.0,
  "voice": "af_heart",
  "ptt_enabled": false,
  "ptt_active": false,
  "mic_muted": false,
  "tts_enabled": true,
  "local_text_log": false,
  "display": { "id": 1, "name": "Studio Display", "width": 2560, "height": 1440, "scale": 2.0 }
}
```

#### `user.text_input`
```json
{ "text": "Open Safari and check docs" }
```

#### `audio.interrupt`
Sent immediately by App when the user clicks the orb to silence speech, presses the interrupt hotkey, toggles TTS off, or triggers local barge-in:
```json
{ "reason": "user_click | user_hotkey | tts_muted | user_barge_in" }
```
Daemon cancels any in-flight TTS synthesis/streaming immediately and drops queued audio chunks.

#### `user.override`
Sent immediately (<5 ms) when Swift `CGEventTap` detects physical takeover or double-Esc:
```json
{
  "kind": "mouse_move | mouse_click | esc_esc | stop_button",
  "aborted_batch_id": "<optional-uuid>",
  "last_completed_index": 1
}
```

#### `user.confirmation_response`
```json
{
  "request_id": "<uuid>",
  "decision": "approve | deny | cancel_countdown | execute_now"
}
```

#### `perception.frame_meta`
Paired with binary channel `0x03`:
```json
{
  "frame_id": "<uuid>",
  "mime_type": "image/jpeg",
  "display_id": 1,
  "width": 1024,
  "height": 576,
  "trigger": "on_demand | diff | post_action | roi | reactive_end",
  "batch_id": "<optional-uuid>",
  "observation_id": "<optional-uuid>",
  "roi": [0, 0, 1000, 1000],
  "basis_frame_id": "<optional-uuid>",
  "settle_ms": 21.4,
  "settled": true,
  "timing": {
    "captured_at_ms": 123456.7,
    "frame_age_ms": 4.2,
    "compose_ms": 3.1,
    "ax_ms": 6.4,
    "bytes": 74210
  },
  "frontmost_app": { "name": "Mail", "bundle_id": "com.apple.mail", "window_title": "New Message" },
  "ax_elements": [
    { "id": "e1", "role": "AXButton", "label": "Send", "value": null, "bounds": [820, 410, 895, 448], "secure": false }
  ],
  "redacted_regions": [
    { "reason": "sensitive_app:1Password", "bounds": [40, 410, 380, 620] }
  ]
}
```
*(All fields `batch_id`, `observation_id`, `roi`, `basis_frame_id`, `settle_ms`, `settled`, `timing` are optional for backward compatibility. Omit `roi` for full-viewport captures; when `roi` is present, image coordinates `0..1000` are relative to that ROI crop and mapped back to viewport via `x = round(x1 + nx * (x2 - x1) / 1000)`.)*

#### `action.result`
```json
{
  "action_id": "<uuid>",
  "batch_id": "<optional-uuid>",
  "status": "ok | aborted | blocked_guide_mode | error",
  "completed_count": 1,
  "elapsed_ms": 62,
  "error": null
}
```

#### `models.status_request` / `models.download_request`
```json
{}
```

---

### 6.2 Daemon → App

#### `state.changed`
```json
{
  "state": "LISTENING",
  "previous": "IDLE",
  "reason": "session_started",
  "message": null,
  "needs_input": false,
  "source": "user | hermes_cli | hermes_webui | hermes_cron | mcp",
  "active_job_id": null,
  "lockout_until_ms": null
}
```
*(Optional `message` and `needs_input` are additive and backward-compatible; when present, App surfaces `message` visibly even when TTS is muted. Optional v1.4 fields: `source` (nullable origin enum; omitted/`null` means unspecified/legacy), `active_job_id` (`string | null`), and `lockout_until_ms` (`integer | null`, epoch ms for the 8 s post-stop lockout).)*

#### `turn.outcome` (`turn_outcomes` capability)
Emitted once at the end of every accepted user turn (guaranteed on every non-trivial termination path, including errors, action limits, loops, and clarifying questions):
```json
{
  "turn_id": "<uuid>",
  "status": "completed | partial | blocked | failed | cancelled | interrupted | needs_input",
  "code": "ok | action_limit | no_progress | loop_detected | off_target_limit | network_error | model_error | unexpected_error | action_timeout | missing_frame | barge_in | user_override | spend_cap | needs_input",
  "message": "The clock face is ready, but I couldn't finish both hands.",
  "completed": ["Clock face"],
  "remaining": ["Two hands"],
  "retryable": true,
  "actions": 18,
  "elapsed_ms": 14268,
  "route": "instant | screen_gui | hermes_background | hybrid_screen_to_hermes | steer_active_job | cancel_active_job | quick_answer | ambient_rejected | mcp_goal",
  "job_id": null,
  "source": "user | hermes_cli | hermes_webui | hermes_cron | mcp"
}
```
*(Optional v1.4 fields: `route`, `job_id` (`string | null`), and `source`. All three are optional/nullable so v1.0–v1.3 payloads remain 100% valid.)*

#### `perception.request_frame`
Daemon requests a fresh frame + AX snapshot immediately:
```json
{
  "reason": "turn_start | post_action | observe | roi",
  "request_id": "<optional-uuid>",
  "max_edge": 1024,
  "quality": 65,
  "include_ax": true,
  "roi": [0, 0, 1000, 1000],
  "basis_frame_id": "<optional-uuid>"
}
```
*(Optional: `request_id` echoed as `observation_id`; `include_ax` defaults to `true`, when `false` App skips AX extraction and returns `ax_elements: []`; `roi` when present crops the live full-res buffer to `[x1, y1, x2, y2]` in viewport `0..1000` and encodes at `max_edge`/`quality`.)*

#### `audio.level`
Throttled to ~20–30 Hz for floating pill waveform:
```json
{ "rms": 0.42, "speech_prob": 0.91, "is_speaking": true }
```

#### `audio.stop_playback`
Immediate barge-in / interrupt TTS flush (<25 ms):
```json
{ "reason": "barge_in | session_stop | tts_muted | user_interrupt" }
```

#### `audio.stt_transcript`
```json
{ "text": "Actually change the subject line first", "final": true, "latency_ms": 178 }
```

#### `transcript.append` / `transcript.delta`
```json
{
  "entry_id": "<uuid>",
  "role": "user | assistant | tool | safety",
  "text": "Updating the subject line now.",
  "tool_summary": "mouse_click(element_id=\"e6\")",
  "telemetry": {
    "prompt_tokens": 1420,
    "completion_tokens": 184,
    "cached_tokens": 1150,
    "session_cost_usd": 0.0004,
    "ttft_ms": 340
  }
}
```

#### `action.execute`
Dispatches either a single action or an ordered batch (`actions.length` 1..8):
```json
{
  "batch_id": "<uuid>",
  "speed": "normal | fastest",
  "stop_on_ui_change": true,
  "capture_after": {
    "observation_id": "<uuid>",
    "max_edge": 896,
    "quality": 65,
    "include_ax": true,
    "settle_ms_max": 120
  },
  "actions": [
    {
      "action_id": "<uuid>",
      "tool": "mouse_click | mouse_move | mouse_drag | mouse_path | scroll | type_text | key_press | focus_app | wait | menu_select | ax_action",
      "args": { "x": 500, "y": 420, "element_id": "e1", "button": "left", "clicks": 1, "modifiers": [] }
    }
  ]
}
```
*(Optional v1.3 tools gated by `native_commands` capability, ACT mode only:
- `menu_select`: `{"path": ["Insert", "Shape", "Oval"]}` or `{"menu_id": "m7"}` — invokes the frontmost app's macOS menu item directly via `AXPress` after revalidating frontmost PID and `AXEnabled`.
- `ax_action`: `{"element_id": "e15", "action": "press | show_menu | confirm | increment | decrement | set_value", "value": "<optional>"}` — directly performs a native AX action or safe attribute setter on an observed `eN` or `xN` element (never on secure fields).
- `mouse_path`: `{"points": [[500, 500], [560, 440]], "duration_ms": 320, "modifiers": []}` — smooth multi-point drag in normalized `0..1000` viewport coordinates with optional held modifiers, occlusion-guarded and cleanly released on abort.)*
*(When `capture_after` is present and capability `post_action_push` was negotiated: App emits `action.result` immediately after the batch's last input finishes, then—unless the batch was aborted/blocked/errored—waits for the first compositor-fresh changed frame after `last_input_at` capped at `settle_ms_max` and pushes `0x03` + `perception.frame_meta` with `trigger: "post_action"`, `batch_id`, `observation_id`, `settle_ms`, and `settled`. Daemon skips blind `asyncio.sleep(settle)` and `perception.request_frame`, falling back to `perception.request_frame` only if no correlated frame arrives within `settle_ms_max + 80 ms`.)*

#### `action.cancel_batch`
```json
{ "batch_id": "<uuid>", "reason": "barge_in | user_override | session_stop" }
```

#### `overlay.command`
```json
{
  "op": "add | clear",
  "ids": [],
  "annotation": {
    "id": "ann-1",
    "kind": "highlight | arrow | callout | diagram | draw",
    "ttl_ms": 8000,
    "data": {}
  }
}
```
Supported `data` payloads by `kind`:
- `highlight`: `{ "shape": "box | circle | spotlight", "bounds": [x1, y1, x2, y2], "color": "amber | blue | danger", "label": "Step 1", "pulse": true }`
- `arrow`: `{ "from": [x1, y1], "to": [x2, y2], "color": "amber | blue", "label": "Click here" }`
- `callout`: `{ "pos": [x, y], "text": "Select Soft Light", "style": "info | step | warning" }`
- `diagram`: `{ "pos": [x, y], "title": "Export flow", "nodes": [{"id":"n1","label":"Select","highlight":false}], "edges": [{"from":"n1","to":"n2","label":""}] }`
- `draw`: `{ "strokes": [{"points":[[x,y],[x,y]], "color":"amber", "width":2.5}] }`

#### `safety.prompt`
```json
{
  "request_id": "<uuid>",
  "risk_level": "medium | high",
  "title": "Send email externally",
  "description": "Sending messages cannot be undone.",
  "action_summary": "mouse_click(element_id=\"e9\") -> Send",
  "anchor_bounds": [820, 410, 895, 448],
  "countdown_ms": 3000
}
```
*(For `high`, `countdown_ms` is `null` and requires explicit approval.)*

#### `models.status`
```json
{
  "stt_ready": true,
  "tts_ready": true,
  "vad_ready": true,
  "downloading": false,
  "progress": 1.0,
  "detail": "Ready"
}
```

---

### 6.3 Bounded Native Reactive Reflex (`reactive_reflex` capability, ACT Mode Only)

#### `reactive.start` (Daemon → App)
Configures a declarative, bounded 60 Hz local perception-action loop in `OpenDive.app` directly on the hot `SCStream` buffer. **ACT mode only** (refused in Guide mode with `reason: "blocked_guide_mode"`). `HumanOverrideTap` remains armed at all times (physical mouse/click/`Esc`×2 aborts within one event). Window/display switches or redacted/secure intersections abort immediately. Hard app-side safety caps: `max_actions <= 300`, `timeout_ms <= 60000`.
```json
{
  "reactive_id": "<uuid>",
  "basis_frame_id": "<optional-uuid>",
  "display_id": 1,
  "roi": [0, 0, 1000, 1000],
  "mode": "color_blob | diff_centroid | template_match | text_match | ax_appear",
  "signature": {
    "rgb": [0, 122, 255],
    "tolerance": 45,
    "min_area_px": 100,
    "max_area_px": 50000,
    "template_roi": [450, 450, 550, 550],
    "text": "Continue",
    "ax_role": "AXButton",
    "ax_label": "Allow",
    "diff_threshold": 28
  },
  "action": {
    "tool": "mouse_click | key_press",
    "button": "left",
    "keys": null,
    "offset_x": 0,
    "offset_y": 0
  },
  "cooldown_ms": 30,
  "stable_frames": 1,
  "max_actions": 50,
  "max_cpm": 600,
  "timeout_ms": 15000,
  "stop_on": {
    "signature_absent_ms": 2500,
    "count": 50
  }
}
```

#### `reactive.cancel` (Daemon → App)
```json
{ "reactive_id": "<uuid>", "reason": "barge_in | user_override | session_stop | daemon_cancel" }
```

#### `reactive.event` (App → Daemon, throttled ≤4 Hz)
```json
{ "reactive_id": "<uuid>", "actions": 12, "last_reaction_ms": 21.4, "stale_rejected": 2 }
```

#### `reactive.ended` (App → Daemon)
Emitted once when the loop terminates; unless `reason` is `session_stop` or `user_override`/`esc_esc`, App follows immediately with a fresh `0x03` + `perception.frame_meta` (`trigger: "reactive_end"`) so DeepSeek has fresh verification evidence.
```json
{
  "reactive_id": "<uuid>",
  "reason": "done | count_reached | absent_timeout | timeout | user_override | esc_esc | window_changed | redacted | blocked_guide_mode | cancelled | session_stop | error",
  "actions": 30,
  "misses": 0,
  "stale_rejected": 4,
  "elapsed_ms": 4820.5,
  "clicks_per_min": 373.4,
  "reaction_mean_ms": 22.1,
  "reaction_p50_ms": 21.3,
  "reaction_p95_ms": 28.9,
  "error": null
}
```

---

### 6.4 On-Demand App Introspection (`app_introspection` capability, Read-Only)

Runs on an isolated background worker in `OpenDive.app` only when explicitly requested by the daemon (zero added latency or bytes on ordinary per-frame snapshots or hot-path actions). Allowed in both Act and Guide modes; respects redaction, secure-field exclusion, and app blocklist.

#### `introspect.request` (Daemon → App)
```json
{
  "request_id": "<uuid>",
  "kind": "menu_bar | ax_subtree | visual_ocr",
  "query": "shape",
  "path_prefix": ["Insert"],
  "element_id": null,
  "roi": [0, 0, 1000, 1000],
  "depth": 5,
  "all_roles": true,
  "max_items": 40
}
```
- `kind: "menu_bar"`: Walks the frontmost app's `AXMenuBar` (works even when the app has zero open windows), filtered by optional `path_prefix` and/or case-insensitive `query` substring match across menu path segments. Returns compact items `{ "id": "m1", "path": ["Insert", "Shape", "Oval"], "enabled": true, "marked": false, "shortcut": "⌘⌥G" }`.
- `kind: "ax_subtree"`: Deeper scoped AX read of `element_id`, `roi`, or active popover/inspector/canvas (`all_roles: true` includes containers such as `AXGroup`, `AXImage`, `AXLayoutItem`, `AXPopover`, `AXSheet`, `AXToolbar`, plus typed `value`, `enabled`, `selected`, `help`, `role_description`, `actions`). Emits scoped element IDs (`x1`, `x2`, ...) valid for `ax_action` / `mouse_click` until the next window/frame invalidation.
- `kind: "visual_ocr"`: Runs on-device Apple Vision `VNRecognizeTextRequest` on the redacted latest captured frame (cropped to optional `roi`). Returns `{ "text": "12", "bounds": [485, 310, 515, 340], "confidence": 0.96 }` in normalized `0..1000` viewport coordinates.

#### `introspect.result` (App → Daemon)
```json
{
  "request_id": "<uuid>",
  "kind": "menu_bar | ax_subtree | visual_ocr",
  "status": "ok | partial | error",
  "app": { "name": "Freeform", "bundle_id": "com.apple.freeform", "window_title": "Untitled 4" },
  "complete": true,
  "elapsed_ms": 28.4,
  "items": [
    { "id": "m1", "path": ["Insert", "Shape", "Oval"], "enabled": true, "marked": false, "shortcut": null }
  ],
  "error": null
}
```

---

### 6.5 Hermes Bridge & Presence (`hermes_bridge` capability, v1.4)

Additive messages keeping background Hermes jobs, gateway availability, and app presence signals decoupled from the foreground GUI loop. All fields outside each message's required list are optional so clients remain backward-compatible.

#### `job.update` (Daemon → App)
Streams lifecycle transitions and progress for background Hermes jobs:
```json
{
  "job_id": "job-1",
  "status": "queued | running | progress | steering | needs_input | completed | failed | cancelled",
  "title": "Compare Thunderbolt 5 docks",
  "origin_turn_id": null,
  "detail": "Checking 140W charging specs",
  "progress_pct": 45.0,
  "summary": null,
  "artifact_paths": [],
  "can_steer": true,
  "can_cancel": true,
  "source": "opendive | hermes_cli | hermes_webui | hermes_cron",
  "error": null,
  "ts_ms": 1797280000000
}
```
- **Required:** `job_id`, `status`, `title`.
- **Optional:** `origin_turn_id` (`string | null`), `detail` (`string | null`), `progress_pct` (`number | null`, `0..100`), `summary` (`string | null`), `artifact_paths` (`string[]`, default `[]`), `can_steer` (`boolean`, default `true`), `can_cancel` (`boolean`, default `true`), `source` (nullable enum), `error` (`string | null`), `ts_ms` (`integer | null`).

#### `job.cancel` (App → Daemon)
Requests cancellation of a running or queued background job. Wait for a terminal `job.update` (`status: "cancelled" | "completed" | "failed"`) before displaying the job as finished:
```json
{
  "job_id": "job-1",
  "reason": "user_cancel"
}
```
- **Required:** `job_id`. **Optional:** `reason` (`string | null`).

#### `job.steer` (App → Daemon)
Sends a follow-up instruction to an active, steerable job without starting a duplicate run:
```json
{
  "job_id": "job-1",
  "instruction": "Focus only on docks under $300 with 140W PD."
}
```
- **Required:** `job_id`, `instruction`.

#### `hermes.status` (Daemon → App)
Reports local Hermes Runs API availability and MCP broker state:
```json
{
  "available": true,
  "url": "http://127.0.0.1:8642",
  "model": "deepseek/deepseek-v4.1-flash-1214",
  "mcp_active": true,
  "rate_limited": false,
  "detail": null,
  "ts_ms": 1797280000000
}
```
- **Required:** `available`. **Optional:** `url`, `model`, `mcp_active`, `rate_limited`, `detail`, `ts_ms`.

#### `presence.update` (App → Daemon)
Lightweight local presence signals used by the ambient speech gate and hands-free listening window (no audio or private content leaves the Mac):
```json
{
  "screen_locked": false,
  "display_asleep": false,
  "other_mic_active": false,
  "hid_idle_s": 12.4,
  "listening_window_expired": false,
  "ts_ms": 1797280000000
}
```
- All fields optional (`screen_locked`, `display_asleep`, `other_mic_active`, `hid_idle_s` ≥ 0, `listening_window_expired`, `ts_ms`).

---

## 7. Local MCP Broker Unix Socket Contract (`mcp_broker` capability, v1.4)

Allows local Hermes CLI, WebUI, or cron jobs (via the `opendive-mcp` stdio adapter) to observe, annotate, or execute bounded desktop goals through `opendive-daemon` without receiving the WebSocket bearer token or accessing macOS input directly.

- **Transport:** Unix domain socket, **NDJSON** framing (one UTF-8 JSON object per line, `\n`-terminated).
- **Default Path:** `~/Library/Application Support/OpenDive/mcp-broker.sock` (override via `OPENDIVE_MCP_SOCKET`).
- **Permissions:** Socket mode **`0600`** (owner read/write only); parent directory created with user-only permissions when missing.

### 7.1 Envelopes

**Request:**
```json
{
  "id": "<req_id>",
  "method": "desktop_observe | desktop_annotate | desktop_run_goal | desktop_status | desktop_cancel",
  "params": {},
  "meta": {
    "source": "hermes_cli | hermes_webui | hermes_cron | mcp",
    "origin_chain": [],
    "hop_count": 0
  }
}
```

**Response (success):**
```json
{
  "id": "<req_id>",
  "ok": true,
  "result": {},
  "error": null
}
```

**Response (error):**
```json
{
  "id": "<req_id>",
  "ok": false,
  "result": null,
  "error": {
    "code": "loop_guard_exceeded | lease_busy | app_disconnected | cancelled_by_user | lockout_active | invalid_params | timeout",
    "message": "Human-readable explanation"
  }
}
```

### 7.2 Methods

| Method | Params | Result | Notes |
|---|---|---|---|
| `desktop_observe` | `{"include_screenshot": false, "include_ocr": false}` | `{active_app, bundle_id, window_title, ax_summary, ocr_text?, screenshot_b64?, observation_id}` | Read-only; respects redaction & secure-field exclusion. |
| `desktop_annotate` | `{"goal": "...", "instruction": "..."}` | `{status, summary, annotations_added}` | Guide-mode overlay annotation only (**zero clicking**). |
| `desktop_run_goal` | `{"goal": "...", "timeout_s": 120}` | `{status, summary, actions_taken, outcome, cancelled_by_user}` | Acquires the single input lease, wakes the orb with visible Hermes-task status, runs autonomous OpenDive goal. |
| `desktop_status` | `{}` | `{connected, state, mode, input_lease_owner, active_job_count, lockout_active}` | Read-only status snapshot; safe during lockout or busy lease. |
| `desktop_cancel` | `{"reason": "mcp_cancel"}` | `{cancelled: true}` | Immediately aborts any active desktop goal and releases the lease. |

### 7.3 Error Codes

- `loop_guard_exceeded` — `meta.hop_count >= 1` or `"opendive"` is present in `meta.origin_chain` (strict `max_hops = 1`, zero recursive delegation).
- `lease_busy` — another active foreground or MCP desktop goal already holds the single input lease.
- `app_disconnected` — `OpenDive.app` is not connected to the daemon WebSocket.
- `cancelled_by_user` — aborted by physical mouse/keyboard takeover, `Esc+Esc`, or explicit stop command (human always wins).
- `lockout_active` — refused during the 8 s post-stop lockout window.
- `invalid_params` — unknown method, malformed envelope, or missing/invalid parameter values.
- `timeout` — goal or observation exceeded its timeout (`timeout_s` for `desktop_run_goal`).

### 7.4 Safety Invariants

1. **Single input owner:** Only `OpenDive.app` injects synthetic input; Hermes `cua-driver` is excluded from OpenDive-delegated runs.
2. **Loop guard (`max_hops = 1`):** Delegations crossing from OpenDive → Hermes cannot bounce back into the MCP broker (and vice versa).
3. **Human always wins:** `Esc+Esc`, stop button/voice stop, or physical mouse/keyboard takeover immediately aborts even autonomous cron/Hermes desktop goals, triggers the 8 s post-stop lockout on stop/`Esc+Esc`, and reports `cancelled_by_user`.

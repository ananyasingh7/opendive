# OpenDive Local IPC & Wire Protocol Contract

> **Owner:** Orchestrator (`handoffs/orchestrator.md`)
> **Consumers:** `daemon/` (Codex) and `app/` (Claude Code)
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
   OPENDIVE_READY {"host":"127.0.0.1","port":54321,"protocol_version":1}
   ```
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
  "ptt_enabled": false
}
```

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
  "local_text_log": false,
  "display": { "id": 1, "name": "Studio Display", "width": 2560, "height": 1440, "scale": 2.0 }
}
```

#### `user.text_input`
```json
{ "text": "Open Safari and check docs" }
```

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
  "mime_type": "image/webp",
  "display_id": 1,
  "width": 1440,
  "height": 900,
  "trigger": "on_demand | diff | post_action",
  "frontmost_app": { "name": "Mail", "bundle_id": "com.apple.mail", "window_title": "New Message" },
  "ax_elements": [
    { "id": "e1", "role": "AXButton", "label": "Send", "value": null, "bounds": [820, 410, 895, 448], "secure": false }
  ],
  "redacted_regions": [
    { "reason": "sensitive_app:1Password", "bounds": [40, 410, 380, 620] }
  ]
}
```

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
{ "state": "LISTENING", "previous": "IDLE", "reason": "session_started" }
```

#### `perception.request_frame`
Daemon requests a fresh frame + AX snapshot immediately:
```json
{ "reason": "turn_start | post_action | observe", "max_edge": 1440, "quality": 80 }
```

#### `audio.level`
Throttled to ~20–30 Hz for floating pill waveform:
```json
{ "rms": 0.42, "speech_prob": 0.91, "is_speaking": true }
```

#### `audio.stop_playback`
Immediate barge-in TTS flush (<25 ms):
```json
{ "reason": "barge_in | session_stop" }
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
  "actions": [
    {
      "action_id": "<uuid>",
      "tool": "mouse_click | mouse_move | mouse_drag | scroll | type_text | key_press | focus_app | wait",
      "args": { "x": 500, "y": 420, "element_id": "e1", "button": "left", "clicks": 1, "modifiers": [] }
    }
  ]
}
```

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

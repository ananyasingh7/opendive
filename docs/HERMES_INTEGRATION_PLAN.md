# Unified OpenDive ↔ Hermes Integration Plan

> **Goal:** Make OpenDive and local Hermes Agent feel like **one unified assistant**. You never have to say *"ask Hermes"* or manually pick which agent to talk to—whether you speak to OpenDive or message Hermes from CLI, WebUI, or cron.
> **Status:** Proposed — awaiting user approval before writing code.

---

## 1. What Changes When Hermes Also Uses OpenRouter DeepSeek?

Switching Hermes from `grok-4.6` to OpenRouter's DeepSeek model actually makes the unified blueprint **cleaner, faster, and cheaper**:

1. **Why we STILL keep them as two cooperating layers (not merged into one):**
   - The split isn't about using two different LLMs—it's about **two different jobs**:
     - **OpenDive** = Lean, real-time **eyes, ears, and fast hands** (~1–2 KB prompt, live screen crops, macOS AX/Menus, 17–29 ms native reflex, voice orb). Keeping Hermes's 40+ tools and long memory *out* of OpenDive's hot click loop keeps clicking lightning-fast.
     - **Hermes** = Persistent **brain, memory, and toolbelt** (`~/.hermes/` memory across sessions, skills, cron jobs, terminal/code tools, file search, web research, WebUI dashboard).
2. **Concrete wins from sharing OpenRouter DeepSeek:**
   - **One bill, one API key, pennies per day** across OpenDive screen actions, OpenRouter Decisions routing, and Hermes background tasks.
   - **Snappier background handoffs:** DeepSeek V4.1 Flash responds fast, so voice-triggered memory/file/draft jobs feel conversational instead of sluggish.
   - **One consistent personality:** No jarring tone shift between voice, screen, CLI, and WebUI.
   - **Simpler routing:** The OpenRouter Decisions router only decides *where the task belongs* (Screen vs Hermes tools/memory vs Hybrid)—not which LLM is smarter.
   - **No lock-in:** OpenDive never overrides Hermes's configured model, so if you change Hermes's model later, everything keeps working.
3. **One safeguard we add:**
   - **Shared OpenRouter rate-limit priority:** Because OpenDive, Decisions, and Hermes share one OpenRouter key, live interactive clicks get retry priority over background Hermes jobs if OpenRouter ever throttles (`429`).

---

## 2. How the Unified Assistant Works (4 Everyday Scenarios)

| What You Say / Do | What Happens Automatically |
|---|---|
| *"Scroll down"* / *"Open Calendar and add lunch tomorrow at 1"* | **OpenDive direct** — instant local parser (`<1 ms`) or DeepSeek GUI (`~460 ms`). Zero Hermes delay. |
| *"Research the top 3 Thunderbolt 5 docks and save a summary"* / *"What was I working on yesterday?"* / *"Check X every morning at 9"* | **Hermes background** — routed in ~100 ms by OpenRouter Decisions (`POST /api/v1/decisions`) to Hermes's local Runs API. Orb shows a subtle background progress badge while you keep using your Mac. You can say *"cancel that"* or *"focus only on under $300"* mid-run. |
| *"Look at this email, check my notes from last week, and draft a reply here"* | **Hybrid (Screen + Hermes + Screen)** — OpenDive grabs the active window's text/context, sends *only* that snippet to Hermes to check memory/files and write the reply, then OpenDive types/inserts it into your open app. |
| From **Hermes CLI, WebUI, or a cron job:** *"Check what's open on my Mac"* or *"Open Freeform and sketch a quick flowchart"* | **Hermes → OpenDive MCP** — Hermes calls OpenDive's local MCP server. OpenDive wakes up autonomously on screen with visual orb feedback; `Esc+Esc` or moving your physical mouse/keyboard immediately aborts and hands control back to you. |

---

## 3. Architecture & Safety Rules

```
Voice / Keyboard (OpenDive)                   CLI / WebUI / Cron (Hermes)
         │                                                 │
         ▼                                                 ▼
 [1] Instant Local Rules (<1 ms)                Hermes Agent (OpenRouter DeepSeek)
     scroll, stop, Esc+Esc, override            Memory · Skills · Code · Web · Cron
         │                                                 │
         ▼                                                 │ MCP (stdio → 0600 Unix socket)
 [2] OpenRouter Decisions (~100 ms)                        │ desktop_observe / annotate /
     POST /api/v1/decisions                                │ run_desktop_goal / status / cancel
     • route: screen | hermes | hybrid | steer             │
     • needs_screen_context (yes/no)                       │
     • insert_into_active_app (yes/no)                     │
         │                    │                            │
         ▼                    ▼                            ▼
 [3a] OpenDive GUI      [3b] Hermes Runs API      [Single Mouse/Keyboard Lease]
      DeepSeek + Swift       127.0.0.1:8642       • Only OpenDive moves mouse/keys
      + mid-task tool        SSE streaming        • Hermes cua-driver disabled on
        delegate_to_hermes   + stop / steer         OpenDive-delegated jobs
                                                  • Max hop depth = 1 (no loops)
                                                  • Esc+Esc / mouse move ALWAYS wins
```

**Non-Negotiable Safety & Performance Invariants:**
1. **Zero regression on OpenDive hot path:** Instant commands stay `<1 ms`; normal screen turns add **0 extra bytes** to DeepSeek's prompt; `1,025` existing tests + `36/36` cross-app + `20/20` reactive gates stay green.
2. **Single mouse/keyboard owner:** Hermes's built-in `cua-driver` is excluded from OpenDive-delegated runs, and only one desktop goal can hold OpenDive's input lease at a time.
3. **Zero infinite loops (`max_hops = 1`):** A task originating in OpenDive → Hermes cannot bounce back into OpenDive MCP (and vice versa).
4. **Human always wins:** `Esc+Esc` or physical mouse/keyboard takeover immediately aborts even autonomous Hermes/cron-initiated desktop goals and reports `cancelled_by_user`.
5. **Local-only & secret-free:** Loopback HTTP (`127.0.0.1:8642`) and user-only (`0600`) Unix socket; never sends raw audio, full flight logs, or secrets to Hermes or OpenRouter Decisions.

---

## 4. Phased Implementation & Agent Split

### Pre-Step (Recommended)
- Commit and push our already-verified v1.3 Round 3 baseline (`1,025` tests passing, clean tree) as a safe git checkpoint before adding Hermes code.

### Phase 1 — Smart Router + OpenDive → Hermes Background & Hybrid Flow
- **IPC Contract (`docs/IPC_CONTRACT.md` v1.4, Orchestrator):** Add backward-compatible `hermes_bridge` capability (`job.update`, `job.cancel`, `job.steer`).
- **Daemon (`Codex Astra` — owns `daemon/`):**
  - `decisions.py`: OpenRouter `POST /api/v1/decisions` router (`typesafe/jev-1.16` / `nvidia/nemotron-3.5-decision-8b` configurable, 400 ms budget, graceful fallback to DeepSeek if unavailable).
  - `hermes_client.py`: Async loopback client for Hermes `POST /v1/runs`, SSE streaming, `POST /v1/runs/{id}/stop`, idempotency keys, reconnect reconciliation, clean `"Hermes unavailable"` handling.
  - `tools.py` & `state.py`: `delegate_to_hermes` tool for mid-task DeepSeek handoffs, hybrid screen-context extraction → Hermes → insert-into-active-app flow, voice steer/cancel of running background jobs, and OpenRouter 429 priority handling.
  - Unit + integration tests covering routing accuracy, offline/down gateway, cancel races, duplicate delivery, and zero-regression benchmarks.
- **App (`Claude Opus` — owns `app/`):**
  - `MessagesV14.swift` & `AppModel.swift`: Track non-blocking background Hermes jobs independently from foreground voice/screen turns.
  - **Orb & Drawer UI:** Subtle background progress indicator + live status text + one-click Cancel button + soft completion chime/summary card (while keeping your Mac & quick screen commands usable).
  - **Settings UI:** Toggle Hermes integration, configure local Hermes URL (`http://127.0.0.1:8642`), pick OpenRouter Decisions model.

### Phase 2 — Hermes → OpenDive MCP Server (Reverse Direction)
- **Daemon (`Codex Astra`):**
  - Local `0600` Unix socket broker inside `opendive-daemon` enforcing single input lease + `max_hops = 1` + physical-takeover propagation.
  - Standalone lightweight stdio MCP entrypoint (`opendive-mcp`) exposing 5 tools: `desktop_observe`, `desktop_annotate`, `desktop_run_goal`, `desktop_status`, `desktop_cancel`.
- **App (`Claude Opus`):**
  - Support autonomous MCP-initiated sessions (wake orb with a clear `"Hermes task"` indicator so you always see what's running, while preserving `Esc+Esc` and mouse-move physical override).

### Phase 3 — Local Wiring & Live End-to-End Verification
- Show exact config diff and (with your OK) enable Hermes's local loopback API (`127.0.0.1:8642`) and register `opendive-mcp` in Hermes's MCP servers.
- Run live E2E tests of all 4 scenarios:
  1. Direct screen command (verify zero added lag).
  2. Voice → Hermes background research/memory job + mid-run voice cancel.
  3. Hybrid: read active window → Hermes checks memory/writes draft → OpenDive types it back.
  4. Hermes CLI / WebUI / cron → `opendive-mcp` autonomous screen task + `Esc+Esc` / mouse-move takeover test.
- Full release gate: `pytest`, `ruff`, `swift test`, signed `./scripts/bundle.sh release`, relaunch app, clean up all temp test artifacts.

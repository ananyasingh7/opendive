# Gemini Helium Handoff — IPC v1.4 Contract (Batch 0) & MCP/Setup Bridge (Batch 1)

## Owned Files
- **Batch 0:**
  - `docs/IPC_CONTRACT.md`
  - `docs/ipc-schema.v1.json`
  - `daemon/tests/test_ipc_schema.py`
- **Batch 1:**
  - `daemon/src/opendive_daemon/mcp_server.py`
  - `scripts/setup_hermes_bridge.py`
  - `daemon/tests/test_mcp_server.py`
  - `daemon/tests/test_v14_e2e_bridge.py`
  - `handoffs/helium.md`

- **Batch 2:**
  - `scripts/setup_hermes_bridge.py`
  - `scripts/verify_v14_scenarios.py`
  - `daemon/tests/test_mcp_server.py`
  - `handoffs/helium.md`

Untouched: `app/**`, `daemon/pyproject.toml`, all existing `daemon/src/opendive_daemon/*.py` modules, and all `~/.hermes/.env` / `auth.json` / secrets.

## Summary

### Batch 0 — IPC v1.4 Contract & Schema
- Extended `docs/IPC_CONTRACT.md` cleanly from v1.3 → v1.4 (strictly backward-compatible with v1.0–v1.3):
  - Negotiated capabilities: `"hermes_bridge"`, `"mcp_broker"`.
  - Extended optional fields on `session.start`, `state.changed`, and `turn.outcome`.
  - Added §6.5 WebSocket messages: `job.update`, `job.cancel`, `job.steer`, `hermes.status`, `presence.update`.
  - Added §7 NDJSON `0600` Unix domain socket MCP broker contract (`~/Library/Application Support/OpenDive/mcp-broker.sock`, override `OPENDIVE_MCP_SOCKET`), 5 methods, 7 error codes, and safety invariants (`max_hops = 1`, single input lease, human takeover always wins).
- Regenerated `docs/ipc-schema.v1.json` (`x-protocol.revision = "1.4"`, 9 capabilities, 20 incoming, 19 outgoing).
- Updated `daemon/tests/test_ipc_schema.py` with full v1.4 schema/contract validation and v1.0–v1.3 legacy fixture checks. While `protocol.py` is still v1.3, `_protocol_has_v14()` uses a temporary Pydantic v1.4 overlay and automatically switches to strict live `protocol.py` drift checking once Codex implements v1.4.

### Batch 1 — Standalone `opendive-mcp` Server, Hermes Setup Helper & E2E Tests
- **`daemon/src/opendive_daemon/mcp_server.py`:**
  - Zero-extra-dependency (Python stdlib only) JSON-RPC 2.0 MCP stdio server with `def main() -> None:`.
  - Logs strictly to `stderr` (zero `stdout` pollution).
  - Implements `initialize` (`protocolVersion: "2024-11-05"`, `serverInfo: {name: "opendive-mcp", version: "0.0.3"}`, `capabilities: {tools: {}}`), `notifications/initialized`, `ping`, `tools/list` (exact 5 tools), and `tools/call`.
  - Forwards `meta` (`OPENDIVE_MCP_SOURCE`, `OPENDIVE_ORIGIN_CHAIN`, `OPENDIVE_HOP_COUNT`, plus optional `desktop_run_goal.source` override stripped from broker `params`).
  - Uses 16 MiB `StreamReader` limit for base64 screenshots.
  - Handles `TimeoutError` before `OSError` (fixed during testing because `TimeoutError` subclasses `OSError` in Python 3.12) and cleanly propagates `loop_guard_exceeded`, `lease_busy`, `cancelled_by_user`, `lockout_active`, `app_disconnected`, `invalid_params`, and `timeout`.
- **`scripts/setup_hermes_bridge.py`:**
  - Executable, secret-free helper targeting `~/.hermes/config.yaml` only (verified against Hermes v1.0.3 `mcp.md` and `api-server.md`: `mcp_servers.opendive` and `gateway.api_server.{enabled,host,port}`).
  - Implements `--status` (config + TCP loopback probe + live `desktop_status` Unix socket probe, `--json` supported), `--dry-run` (redacted unified diff, zero writes), and `--apply` (idempotent, `0600` timestamped backup, surgical comment/structure-preserving YAML edit, `yaml.safe_load` round-trip check).
  - Never reads `~/.hermes/.env` or `auth.json`; redacts secret-bearing key lines in printed diffs.
- **Tests:**
  - `daemon/tests/test_mcp_server.py`: real `0600` Unix socket mock broker + real stdio subprocess tests (lifecycle, all 5 tools, >100 KiB screenshot, `meta` propagation, all error codes, missing socket, malformed JSON, unknown method, invalid args, timeout, zero stdout pollution) + full `setup_hermes_bridge.py` suite.
  - `daemon/tests/test_v14_e2e_bridge.py`: contract broker enforcing `max_hops = 1`, `origin_chain` loop guard, single input lease, zero-click `desktop_annotate`, `Esc+Esc` takeover → `cancelled_by_user` + 8 s `lockout_active`, plus mocked loopback HTTP server for OpenRouter Decisions and Hermes Runs API (idempotency replay, steer, stop, SSE). Includes `test_live_mcp_broker_integration_when_available` (currently skips until Codex lands `mcp_broker.py`).

## Verification
- `cd /Users/ananyasingh/opendive/daemon && uv run --offline pytest tests/test_mcp_server.py tests/test_ipc_schema.py tests/test_v14_e2e_bridge.py -q` → **38 passed, 1 skipped** (3.27s)
- `uv run --offline ruff check src/opendive_daemon/mcp_server.py tests/test_mcp_server.py tests/test_v14_e2e_bridge.py ../scripts/setup_hermes_bridge.py` → **All checks passed!**
- `uv run --offline ruff format --check src/opendive_daemon/mcp_server.py tests/test_mcp_server.py tests/test_v14_e2e_bridge.py ../scripts/setup_hermes_bridge.py` → **4 files already formatted**

## Integration Notes for Orchestrator / Codex
1. In `daemon/pyproject.toml`, add console script: `opendive-mcp = "opendive_daemon.mcp_server:main"`. *(Done by Codex; `daemon/.venv/bin/opendive-mcp` verified live.)*
2. In `daemon/src/opendive_daemon/protocol.py`, when adding `JobUpdate.artifact_paths`, match `default=[]` (or `Field(default_factory=list, json_schema_extra={"default": []})`) so `test_committed_schema_matches_protocol_byte_for_byte` matches `docs/ipc-schema.v1.json`. *(Done by Codex; byte-for-byte drift check passes.)*
3. `scripts/setup_hermes_bridge.py` automatically prefers `daemon/.venv/bin/opendive-mcp` when executable and falls back to `daemon/.venv/bin/python -m opendive_daemon.mcp_server` otherwise.
4. Note for Phase 3 live wiring: Hermes gateway requires `API_SERVER_KEY` in `~/.hermes/.env` (intentionally never read or modified by `setup_hermes_bridge.py`).

### Batch 2 — Safe `api_server` Toolset Isolation & Live E2E Scenario Verifier
- **Verified Hermes v1.0.3 Toolset Isolation (read-only inspection of `tools/toolsets.py` & `gateway/platforms/api_server.py`):**
  - `platform_toolsets.api_server: [hermes-api-server, no_mcp]` keeps `mcp_servers.opendive` enabled on CLI/WebUI/Cron (`cli has opendive: True`) while excluding BOTH `computer_use` and ALL MCP servers including `opendive` on `api_server` (`api has opendive: False`, `api has computer_use: False`), closing the runtime `/v1/runs` loop hole that `/v1/toolsets` alone didn't reflect (`include_default_mcp_servers=False`).
  - Verified directly via Hermes's own `tools.toolsets._get_platform_tools`.
- **Updated `scripts/setup_hermes_bridge.py`:**
  - Inserts/updates `platform_toolsets.api_server` (`["hermes-api-server", "no_mcp"]` by default, or strips unsafe entries & ensures `"no_mcp"` if a custom list already exists) while preserving all comments and sibling `platform_toolsets.*` entries; adds `--no-toolset-isolation`.
  - `--status` reports `api_server_toolsets` and `api_server_isolated`, and both `--status` and `--dry-run` print the 1-line `API_SERVER_KEY` instruction (`>=16` chars, e.g. `openssl rand -hex 32`) when `127.0.0.1:8642` is not listening.
- **Created `scripts/verify_v14_scenarios.py`:**
  - Non-destructive local/live verifier (`--live-app`, `--live-openrouter`).
  - Default mode verifies `setup_hermes_bridge.py --status --json`, `opendive-mcp` (`initialize` + exact 5 tools), and real packaged `opendive-daemon --port 0 --token-stdin` (`OPENDIVE_READY` v1.4 caps, real WS `session.start`, `0600` socket creation, live `desktop_status`, `loop_guard_exceeded`, clean EOF shutdown + socket unlink).
  - `--live-app` runs strictly read-only checks (`desktop_status`, `desktop_observe`, `loop_guard_exceeded` for `hop_count=1` and `origin_chain=opendive`).
  - `--live-openrouter` runs OpenRouter `POST /api/v1/decisions` on 6 utterances using `OPENROUTER_API_KEY` from env (never reads `.env` or prints the key).
- **Updated `daemon/tests/test_mcp_server.py`:** added coverage for `platform_toolsets.api_server` isolation, unsafe-entry stripping, sibling preservation, `--no-toolset-isolation`, and the `API_SERVER_KEY` instruction note.

#### Batch 2 Verification
- `cd /Users/ananyasingh/opendive/daemon && uv run --offline pytest tests/test_mcp_server.py tests/test_ipc_schema.py tests/test_v14_e2e_bridge.py -q` → **39 passed in 3.51s**
- `uv run --offline ruff check ../scripts/setup_hermes_bridge.py ../scripts/verify_v14_scenarios.py tests/test_mcp_server.py` → **All checks passed!**
- `uv run --offline ruff format --check ../scripts/setup_hermes_bridge.py ../scripts/verify_v14_scenarios.py tests/test_mcp_server.py` → **3 files already formatted**
- `uv run --offline --project daemon python scripts/verify_v14_scenarios.py` → **All local/packaged checks PASS** (v1.4 caps=9, `0600` socket, `desktop_status`, `loop_guard_exceeded`, clean EOF unlink).
- `uv run --offline --project daemon python scripts/setup_hermes_bridge.py --dry-run` → exact 3-line surgical diff adding `platform_toolsets.api_server: [hermes-api-server, no_mcp]` (no files modified).

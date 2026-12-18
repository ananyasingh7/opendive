# ABOUTME: End-to-end v1.4 bridge integration tests covering MCP broker, Decisions, and Hermes Runs.
# ABOUTME: Validates max_hops=1, single input lease, Esc+Esc lockout, and mocked HTTP/SSE flows.

from __future__ import annotations

import asyncio
import http.server
import json
import os
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path
from typing import Any, Self

import httpx
import pytest

REPO_ROOT = Path(__file__).resolve().parents[2]
DAEMON_SRC = REPO_ROOT / "daemon" / "src"


class ContractBroker:
    """In-test reference broker implementing docs/IPC_CONTRACT.md §7 invariants."""

    def __init__(self, socket_path: Path):
        self.socket_path = socket_path
        self.lease_owner: str | None = None
        self.lockout_until: float = 0.0
        self.user_takeover_next = False
        self.active_job_count = 0
        self.clicks_emitted = 0
        self._ready = threading.Event()
        self._error: BaseException | None = None
        self._stop: asyncio.Event | None = None
        self._loop: asyncio.AbstractEventLoop | None = None
        self._thread = threading.Thread(target=self._run, daemon=True)

    def __enter__(self) -> Self:
        self._thread.start()
        assert self._ready.wait(timeout=3.0)
        if self._error is not None:
            raise self._error
        return self

    def __exit__(self, *_) -> None:
        if self._loop and self._stop:
            self._loop.call_soon_threadsafe(self._stop.set)
        self._thread.join(timeout=3.0)

    def _run(self) -> None:
        try:
            asyncio.run(self._serve())
        except OSError as exc:
            self._error = exc
            self._ready.set()

    async def _handle(self, req: dict[str, Any]) -> dict[str, Any]:
        req_id = req["id"]
        method = req["method"]
        params = req.get("params") or {}
        meta = req.get("meta") or {}

        # Loop guard: max_hops = 1 and never bounce back from opendive.
        hop_count = int(meta.get("hop_count", 0))
        origin_chain = list(meta.get("origin_chain") or [])
        if hop_count >= 1 or "opendive" in origin_chain:
            return {
                "id": req_id,
                "ok": False,
                "result": None,
                "error": {
                    "code": "loop_guard_exceeded",
                    "message": "max_hops = 1 exceeded or 'opendive' already in origin_chain",
                },
            }

        if method == "desktop_status":
            return {
                "id": req_id,
                "ok": True,
                "result": {
                    "connected": True,
                    "state": "ACTING" if self.lease_owner else "IDLE",
                    "mode": "act",
                    "input_lease_owner": self.lease_owner,
                    "active_job_count": self.active_job_count,
                    "lockout_active": time.monotonic() < self.lockout_until,
                },
                "error": None,
            }

        if method == "desktop_annotate":
            # Guide-mode annotation performs zero clicks and skips input lease.
            return {
                "id": req_id,
                "ok": True,
                "result": {
                    "status": "ok",
                    "summary": f"Annotated: {params['goal']}",
                    "annotations_added": 1,
                },
                "error": None,
            }

        if method == "desktop_run_goal":
            if time.monotonic() < self.lockout_until:
                return {
                    "id": req_id,
                    "ok": False,
                    "result": None,
                    "error": {
                        "code": "lockout_active",
                        "message": "8 s post-stop lockout active",
                    },
                }
            if self.lease_owner is not None:
                return {
                    "id": req_id,
                    "ok": False,
                    "result": None,
                    "error": {
                        "code": "lease_busy",
                        "message": f"lease held by {self.lease_owner}",
                    },
                }
            self.lease_owner = meta.get("source", "mcp")
            try:
                if self.user_takeover_next:
                    self.user_takeover_next = False
                    self.lockout_until = time.monotonic() + 8.0
                    return {
                        "id": req_id,
                        "ok": False,
                        "result": None,
                        "error": {
                            "code": "cancelled_by_user",
                            "message": "Esc+Esc physical takeover",
                        },
                    }
                self.clicks_emitted += 1
                return {
                    "id": req_id,
                    "ok": True,
                    "result": {
                        "status": "completed",
                        "summary": f"Finished {params['goal']}",
                        "actions_taken": 2,
                        "outcome": "ok",
                        "cancelled_by_user": False,
                    },
                    "error": None,
                }
            finally:
                self.lease_owner = None

        if method == "desktop_cancel":
            self.lease_owner = None
            return {
                "id": req_id,
                "ok": True,
                "result": {"cancelled": True},
                "error": None,
            }

        return {
            "id": req_id,
            "ok": False,
            "result": None,
            "error": {"code": "invalid_params", "message": f"unknown {method}"},
        }

    async def _serve(self) -> None:
        self._loop = asyncio.get_running_loop()
        self._stop = asyncio.Event()

        async def on_client(
            reader: asyncio.StreamReader, writer: asyncio.StreamWriter
        ) -> None:
            try:
                raw = await reader.readline()
                if not raw:
                    return
                resp = await self._handle(json.loads(raw.decode("utf-8")))
                writer.write((json.dumps(resp) + "\n").encode("utf-8"))
                await writer.drain()
            finally:
                writer.close()
                await writer.wait_closed()

        server = await asyncio.start_unix_server(
            on_client, path=str(self.socket_path), limit=16 * 1024 * 1024
        )
        os.chmod(self.socket_path, 0o600)
        self._ready.set()
        try:
            await self._stop.wait()
        finally:
            server.close()
            await server.wait_closed()
            if self.socket_path.exists():
                self.socket_path.unlink()


def _call_mcp(
    socket_path: Path,
    tool: str,
    arguments: dict[str, Any],
    *,
    extra_env: dict[str, str] | None = None,
) -> dict[str, Any]:
    env = os.environ.copy()
    env["PYTHONPATH"] = str(DAEMON_SRC)
    env["OPENDIVE_MCP_SOCKET"] = str(socket_path)
    if extra_env:
        env.update(extra_env)
    line = json.dumps(
        {
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/call",
            "params": {"name": tool, "arguments": arguments},
        }
    )
    proc = subprocess.run(
        [sys.executable, "-m", "opendive_daemon.mcp_server"],
        input=line + "\n",
        capture_output=True,
        text=True,
        env=env,
        timeout=10.0,
        check=False,
    )
    assert proc.returncode == 0
    assert proc.stderr == ""
    return json.loads(proc.stdout)["result"]


def test_e2e_loop_guard_lease_annotate_and_takeover_lockout():
    with tempfile.TemporaryDirectory(dir="/tmp", prefix="od-") as short_dir:
        sock = Path(short_dir) / "b.sock"
        with ContractBroker(sock) as broker:
            # 1. Loop guard rejects hop_count >= 1 or 'opendive' in origin_chain.
            r_hop = _call_mcp(
                sock,
                "desktop_run_goal",
                {"goal": "loop"},
                extra_env={"OPENDIVE_HOP_COUNT": "1"},
            )
            assert r_hop["isError"] is True
            assert "loop_guard_exceeded" in r_hop["content"][0]["text"]

            r_chain = _call_mcp(
                sock,
                "desktop_run_goal",
                {"goal": "bounce"},
                extra_env={"OPENDIVE_ORIGIN_CHAIN": "opendive,hermes_cli"},
            )
            assert r_chain["isError"] is True
            assert "loop_guard_exceeded" in r_chain["content"][0]["text"]

            # 2. Guide-mode desktop_annotate emits zero clicks.
            r_ann = _call_mcp(sock, "desktop_annotate", {"goal": "Highlight Send"})
            assert r_ann["isError"] is False
            assert broker.clicks_emitted == 0

            # 3. Single input lease blocks concurrent run_goal.
            broker.lease_owner = "opendive_fg"
            r_busy = _call_mcp(sock, "desktop_run_goal", {"goal": "steal mouse"})
            assert r_busy["isError"] is True
            assert "lease_busy" in r_busy["content"][0]["text"]
            broker.lease_owner = None

            # 4. Simulated Esc+Esc takeover reports cancelled_by_user & activates lockout.
            broker.user_takeover_next = True
            r_cancel = _call_mcp(sock, "desktop_run_goal", {"goal": "draw clock"})
            assert r_cancel["isError"] is True
            assert "cancelled_by_user" in r_cancel["content"][0]["text"]

            r_locked = _call_mcp(sock, "desktop_run_goal", {"goal": "retry too soon"})
            assert r_locked["isError"] is True
            assert "lockout_active" in r_locked["content"][0]["text"]

            # desktop_status remains read-only and reports lockout_active = True.
            r_status = _call_mcp(sock, "desktop_status", {})
            assert r_status["isError"] is False
            status = json.loads(r_status["content"][0]["text"])
            assert status["lockout_active"] is True


class _MockGatewayServer:
    """Loopback HTTP mock for OpenRouter Decisions + Hermes Runs API (SSE/steer/stop)."""

    def __init__(self):
        self.runs: dict[str, dict[str, Any]] = {}
        self.idempotency: dict[str, str] = {}
        outer = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *_args):
                return

            def _send_json(self, code: int, payload: dict[str, Any], headers=None):
                raw = json.dumps(payload).encode("utf-8")
                self.send_response(code)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(raw)))
                if headers:
                    for k, v in headers.items():
                        self.send_header(k, v)
                self.end_headers()
                self.wfile.write(raw)

            def do_POST(self):
                length = int(self.headers.get("Content-Length", "0"))
                body = json.loads(self.rfile.read(length).decode("utf-8") or "{}")
                if self.path == "/api/v1/decisions":
                    text = body.get("input", "").lower()
                    route = (
                        "hermes_background"
                        if "research" in text
                        else "steer_active_job"
                        if "140w" in text
                        else "screen_gui"
                    )
                    self._send_json(
                        200,
                        {
                            "route": route,
                            "needs_screen_context": route == "screen_gui",
                            "insert_into_active_app": False,
                        },
                    )
                    return

                if self.path == "/v1/runs":
                    idem = self.headers.get("Idempotency-Key")
                    if idem and idem in outer.idempotency:
                        run_id = outer.idempotency[idem]
                        self._send_json(
                            202,
                            {"run_id": run_id, "status": "started"},
                            headers={"Idempotency-Replayed": "true"},
                        )
                        return
                    run_id = f"run-{len(outer.runs) + 1}"
                    outer.runs[run_id] = {
                        "input": body.get("input", ""),
                        "status": "running",
                        "steers": [],
                    }
                    if idem:
                        outer.idempotency[idem] = run_id
                    self._send_json(202, {"run_id": run_id, "status": "started"})
                    return

                if self.path.startswith("/v1/runs/") and self.path.endswith("/steer"):
                    run_id = self.path.split("/")[3]
                    outer.runs[run_id]["steers"].append(body.get("input", ""))
                    self._send_json(200, {"run_id": run_id, "status": "running"})
                    return

                if self.path.startswith("/v1/runs/") and self.path.endswith("/stop"):
                    run_id = self.path.split("/")[3]
                    outer.runs[run_id]["status"] = "cancelled"
                    self._send_json(200, {"run_id": run_id, "status": "stopping"})
                    return

                self._send_json(404, {"error": "not_found"})

            def do_GET(self):
                if self.path.startswith("/v1/runs/") and self.path.endswith("/events"):
                    run_id = self.path.split("/")[3]
                    status = outer.runs[run_id]["status"]
                    sse = (
                        ": keepalive\n\n"
                        f"event: tool.started\ndata: {json.dumps({'tool': 'web_search'})}\n\n"
                        f"event: run.{status}\ndata: {json.dumps({'run_id': run_id, 'status': status})}\n\n"
                    ).encode()
                    self.send_response(200)
                    self.send_header("Content-Type", "text/event-stream")
                    self.send_header("Content-Length", str(len(sse)))
                    self.end_headers()
                    self.wfile.write(sse)
                    return
                self._send_json(404, {"error": "not_found"})

        self._server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.base_url = f"http://127.0.0.1:{self._server.server_port}"
        self._thread = threading.Thread(target=self._server.serve_forever, daemon=True)

    def __enter__(self) -> Self:
        self._thread.start()
        return self

    def __exit__(self, *_) -> None:
        self._server.shutdown()
        self._server.server_close()
        self._thread.join(timeout=3.0)


def test_e2e_mocked_decisions_and_hermes_runs_contract():
    with _MockGatewayServer() as gw, httpx.Client(base_url=gw.base_url) as client:
        d1 = client.post(
            "/api/v1/decisions", json={"input": "Research 3 TB5 docks"}
        ).json()
        assert d1["route"] == "hermes_background"

        headers = {"Idempotency-Key": "idem-1"}
        r1 = client.post(
            "/v1/runs", json={"input": "Research 3 TB5 docks"}, headers=headers
        )
        assert r1.status_code == 202
        run_id = r1.json()["run_id"]

        # Exact retry replays same run_id.
        r1_retry = client.post(
            "/v1/runs", json={"input": "Research 3 TB5 docks"}, headers=headers
        )
        assert r1_retry.json()["run_id"] == run_id
        assert r1_retry.headers["Idempotency-Replayed"] == "true"

        # Steer and stop existing run.
        d2 = client.post("/api/v1/decisions", json={"input": "Focus on 140W"}).json()
        assert d2["route"] == "steer_active_job"
        client.post(f"/v1/runs/{run_id}/steer", json={"input": "Focus on 140W"})
        assert gw.runs[run_id]["steers"] == ["Focus on 140W"]

        stop = client.post(f"/v1/runs/{run_id}/stop").json()
        assert stop["status"] == "stopping"

        sse = client.get(f"/v1/runs/{run_id}/events").text
        assert "event: tool.started" in sse
        assert "event: run.cancelled" in sse


def test_live_mcp_broker_integration_when_available():
    try:
        from opendive_daemon.mcp_broker import MCPBroker
    except ImportError:
        pytest.skip("opendive_daemon.mcp_broker not yet implemented (Codex Batch 2)")

    ready = threading.Event()
    stop_ref: list[tuple[asyncio.AbstractEventLoop, asyncio.Event]] = []
    err_ref: list[OSError] = []

    with tempfile.TemporaryDirectory(dir="/tmp", prefix="od-") as short_dir:
        sock = Path(short_dir) / "live.sock"
        broker = MCPBroker(session=None, path=sock)

        def run_broker() -> None:
            async def serve() -> None:
                stop = asyncio.Event()
                stop_ref.append((asyncio.get_running_loop(), stop))
                await broker.start()
                ready.set()
                try:
                    await stop.wait()
                finally:
                    await broker.close()

            try:
                asyncio.run(serve())
            except OSError as exc:
                err_ref.append(exc)
                ready.set()

        thread = threading.Thread(target=run_broker, daemon=True)
        thread.start()
        try:
            assert ready.wait(timeout=3.0)
            assert not err_ref, f"MCPBroker failed to start: {err_ref[0]}"
            assert sock.exists()

            # 1. desktop_status with session=None -> ok=True, connected=False.
            r_status = _call_mcp(sock, "desktop_status", {})
            assert r_status["isError"] is False
            status = json.loads(r_status["content"][0]["text"])
            assert status["connected"] is False
            assert status["lockout_active"] is False

            # 2. Loop guard on real MCPBroker (hop_count >= 1 & case-insensitive chain).
            r_hop = _call_mcp(
                sock,
                "desktop_run_goal",
                {"goal": "loop"},
                extra_env={"OPENDIVE_HOP_COUNT": "1"},
            )
            assert r_hop["isError"] is True
            assert "loop_guard_exceeded" in r_hop["content"][0]["text"]

            r_chain = _call_mcp(
                sock,
                "desktop_run_goal",
                {"goal": "bounce"},
                extra_env={"OPENDIVE_ORIGIN_CHAIN": "OpenDive,hermes_cli"},
            )
            assert r_chain["isError"] is True
            assert "loop_guard_exceeded" in r_chain["content"][0]["text"]

            # 3. Disconnected app refusal on real MCPBroker.
            r_disc = _call_mcp(sock, "desktop_run_goal", {"goal": "open Notes"})
            assert r_disc["isError"] is True
            assert "app_disconnected" in r_disc["content"][0]["text"]
        finally:
            if stop_ref:
                loop, stop = stop_ref[0]
                loop.call_soon_threadsafe(stop.set)
            thread.join(timeout=3.0)

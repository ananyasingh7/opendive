# ABOUTME: Unit and stdio integration tests for opendive-mcp and setup_hermes_bridge.py.
# ABOUTME: Uses real 0600 Unix domain sockets, subprocess pipes, and temp YAML configs.

from __future__ import annotations

import asyncio
import importlib.util
import json
import os
import stat
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path
from typing import Any, Self

import pytest
import yaml

REPO_ROOT = Path(__file__).resolve().parents[2]
DAEMON_SRC = REPO_ROOT / "daemon" / "src"
SETUP_SCRIPT = REPO_ROOT / "scripts" / "setup_hermes_bridge.py"


def _load_setup_module():
    spec = importlib.util.spec_from_file_location("setup_hermes_bridge", SETUP_SCRIPT)
    assert spec and spec.loader
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class UnixMockBroker:
    """Thread-hosted 0600 Unix domain socket NDJSON broker for real stdio tests."""

    def __init__(self, socket_path: Path, handler):
        self.socket_path = socket_path
        self.handler = handler
        self.requests: list[dict[str, Any]] = []
        self._ready = threading.Event()
        self._error: BaseException | None = None
        self._stop: asyncio.Event | None = None
        self._loop: asyncio.AbstractEventLoop | None = None
        self._thread = threading.Thread(target=self._run, daemon=True)

    def __enter__(self) -> Self:
        self._thread.start()
        assert self._ready.wait(timeout=3.0), "mock broker failed to start"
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

    async def _serve(self) -> None:
        self._loop = asyncio.get_running_loop()
        self._stop = asyncio.Event()
        if self.socket_path.exists():
            self.socket_path.unlink()

        async def on_client(
            reader: asyncio.StreamReader, writer: asyncio.StreamWriter
        ) -> None:
            try:
                raw = await reader.readline()
                if not raw:
                    return
                req = json.loads(raw.decode("utf-8"))
                self.requests.append(req)
                resp = await self.handler(req)
                if resp is not None:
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


def _run_mcp_stdio(
    messages: list[str],
    *,
    env_overrides: dict[str, str],
    timeout_s: float = 10.0,
) -> tuple[list[dict[str, Any]], str, int]:
    env = os.environ.copy()
    env["PYTHONPATH"] = str(DAEMON_SRC)
    env.update(env_overrides)
    stdin_payload = "".join(line + "\n" for line in messages)
    proc = subprocess.run(
        [sys.executable, "-m", "opendive_daemon.mcp_server"],
        input=stdin_payload,
        capture_output=True,
        text=True,
        env=env,
        timeout=timeout_s,
        check=False,
    )
    # Every single stdout line must be strict valid JSON-RPC 2.0 (zero pollution!).
    parsed: list[dict[str, Any]] = []
    for line in proc.stdout.splitlines():
        item = json.loads(line)
        assert item["jsonrpc"] == "2.0"
        parsed.append(item)
    return parsed, proc.stderr, proc.returncode


def _rpc(req_id: int, method: str, params: dict[str, Any] | None = None) -> str:
    body: dict[str, Any] = {"jsonrpc": "2.0", "id": req_id, "method": method}
    if params is not None:
        body["params"] = params
    return json.dumps(body)


def _ok_handler(req: dict[str, Any]):
    method = req["method"]
    params = req["params"]

    async def _reply() -> dict[str, Any]:
        if method == "desktop_observe":
            res: dict[str, Any] = {
                "active_app": "Notes",
                "bundle_id": "com.apple.Notes",
                "window_title": "Ideas",
                "ax_summary": "1 text area",
                "observation_id": "obs-1",
            }
            if params.get("include_ocr"):
                res["ocr_text"] = "hello world"
            if params.get("include_screenshot"):
                # >100 KiB to prove StreamReader handles large screenshot frames.
                res["screenshot_b64"] = "A" * 120_000
            return {"id": req["id"], "ok": True, "result": res, "error": None}
        if method == "desktop_annotate":
            return {
                "id": req["id"],
                "ok": True,
                "result": {
                    "status": "ok",
                    "summary": f"Highlighted {params['goal']}",
                    "annotations_added": 2,
                },
                "error": None,
            }
        if method == "desktop_run_goal":
            return {
                "id": req["id"],
                "ok": True,
                "result": {
                    "status": "completed",
                    "summary": f"Done: {params['goal']}",
                    "actions_taken": 3,
                    "outcome": "ok",
                    "cancelled_by_user": False,
                },
                "error": None,
            }
        if method == "desktop_status":
            return {
                "id": req["id"],
                "ok": True,
                "result": {
                    "connected": True,
                    "state": "IDLE",
                    "mode": "act",
                    "input_lease_owner": None,
                    "active_job_count": 0,
                    "lockout_active": False,
                },
                "error": None,
            }
        if method == "desktop_cancel":
            return {
                "id": req["id"],
                "ok": True,
                "result": {"cancelled": True},
                "error": None,
            }
        return {
            "id": req["id"],
            "ok": False,
            "result": None,
            "error": {"code": "invalid_params", "message": f"unknown {method}"},
        }

    return _reply()


@pytest.fixture
def sock_path() -> Path:
    """Short Unix socket path safely under macOS's 104-byte AF_UNIX limit."""
    with tempfile.TemporaryDirectory(dir="/tmp", prefix="od-") as short_dir:
        yield Path(short_dir) / "b.sock"


def test_mcp_stdio_lifecycle_and_all_five_tools(sock_path: Path):
    sock = sock_path
    with UnixMockBroker(sock, _ok_handler) as broker:
        assert stat.S_IMODE(sock.stat().st_mode) == 0o600
        msgs = [
            _rpc(1, "initialize", {"protocolVersion": "2024-11-05"}),
            json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}),
            _rpc(2, "ping"),
            _rpc(3, "tools/list"),
            _rpc(
                4,
                "tools/call",
                {
                    "name": "desktop_observe",
                    "arguments": {"include_ocr": True, "include_screenshot": True},
                },
            ),
            _rpc(
                5,
                "tools/call",
                {
                    "name": "desktop_annotate",
                    "arguments": {"goal": "Find Export button", "instruction": "Arrow"},
                },
            ),
            _rpc(
                6,
                "tools/call",
                {
                    "name": "desktop_run_goal",
                    "arguments": {
                        "goal": "Open Notes",
                        "timeout_s": 30,
                        "source": "hermes_cron",
                    },
                },
            ),
            _rpc(7, "tools/call", {"name": "desktop_status", "arguments": {}}),
            _rpc(
                8,
                "tools/call",
                {"name": "desktop_cancel", "arguments": {"reason": "test_stop"}},
            ),
        ]
        responses, stderr, code = _run_mcp_stdio(
            msgs,
            env_overrides={
                "OPENDIVE_MCP_SOCKET": str(sock),
                "OPENDIVE_MCP_SOURCE": "hermes_cli",
                "OPENDIVE_ORIGIN_CHAIN": "hermes_webui,cron",
                "OPENDIVE_HOP_COUNT": "0",
            },
        )

    assert code == 0
    assert stderr == ""
    by_id = {r["id"]: r for r in responses}
    assert set(by_id) == {1, 2, 3, 4, 5, 6, 7, 8}  # Notification emitted no reply.

    init = by_id[1]["result"]
    assert init["protocolVersion"] == "2024-11-05"
    assert init["serverInfo"] == {"name": "opendive-mcp", "version": "0.0.3"}
    assert init["capabilities"] == {"tools": {}}
    assert by_id[2]["result"] == {}

    tools = by_id[3]["result"]["tools"]
    assert [t["name"] for t in tools] == [
        "desktop_observe",
        "desktop_annotate",
        "desktop_run_goal",
        "desktop_status",
        "desktop_cancel",
    ]

    obs = json.loads(by_id[4]["result"]["content"][0]["text"])
    assert by_id[4]["result"]["isError"] is False
    assert obs["ocr_text"] == "hello world"
    assert len(obs["screenshot_b64"]) == 120_000

    assert by_id[5]["result"]["isError"] is False
    assert (
        json.loads(by_id[5]["result"]["content"][0]["text"])["annotations_added"] == 2
    )
    assert json.loads(by_id[6]["result"]["content"][0]["text"])["status"] == "completed"
    assert json.loads(by_id[7]["result"]["content"][0]["text"])["connected"] is True
    assert json.loads(by_id[8]["result"]["content"][0]["text"])["cancelled"] is True

    # Verify meta propagation and source stripping from params.
    run_req = next(r for r in broker.requests if r["method"] == "desktop_run_goal")
    assert run_req["params"] == {"goal": "Open Notes", "timeout_s": 30}
    assert run_req["meta"] == {
        "source": "hermes_cron",
        "origin_chain": ["hermes_webui", "cron"],
        "hop_count": 0,
    }
    obs_req = next(r for r in broker.requests if r["method"] == "desktop_observe")
    assert obs_req["meta"]["source"] == "hermes_cli"


@pytest.mark.parametrize(
    "error_code",
    [
        "cancelled_by_user",
        "loop_guard_exceeded",
        "lease_busy",
        "lockout_active",
        "app_disconnected",
    ],
)
def test_mcp_propagates_broker_error_codes(sock_path: Path, error_code: str):
    sock = sock_path

    async def err_handler(req: dict[str, Any]) -> dict[str, Any]:
        return {
            "id": req["id"],
            "ok": False,
            "result": None,
            "error": {"code": error_code, "message": f"blocked by {error_code}"},
        }

    with UnixMockBroker(sock, err_handler):
        responses, stderr, code = _run_mcp_stdio(
            [
                _rpc(
                    1,
                    "tools/call",
                    {"name": "desktop_run_goal", "arguments": {"goal": "x"}},
                )
            ],
            env_overrides={"OPENDIVE_MCP_SOCKET": str(sock)},
        )

    assert code == 0
    assert stderr == ""
    res = responses[0]["result"]
    assert res["isError"] is True
    text = res["content"][0]["text"]
    assert error_code in text
    assert f"blocked by {error_code}" in text


def test_mcp_missing_socket_malformed_json_unknown_method_and_invalid_args(
    tmp_path: Path,
):
    missing = tmp_path / "does-not-exist.sock"
    msgs = [
        "{not valid json",
        _rpc(1, "no/such/method"),
        _rpc(2, "tools/call", {"name": "desktop_status", "arguments": {}}),
        _rpc(3, "tools/call", {"name": "desktop_run_goal", "arguments": {}}),
        _rpc(
            4,
            "tools/call",
            {"name": "desktop_run_goal", "arguments": {"goal": "ok", "timeout_s": 0}},
        ),
        _rpc(5, "tools/call", {"name": "unknown_tool", "arguments": {}}),
    ]
    responses, stderr, code = _run_mcp_stdio(
        msgs, env_overrides={"OPENDIVE_MCP_SOCKET": str(missing)}
    )
    assert code == 0
    assert stderr == ""
    assert responses[0]["error"]["code"] == -32700
    assert responses[1]["error"]["code"] == -32601
    assert responses[2]["result"]["isError"] is True
    assert "unavailable" in responses[2]["result"]["content"][0]["text"]
    assert "app_disconnected" in responses[2]["result"]["content"][0]["text"]
    for idx in (3, 4, 5):
        assert responses[idx]["result"]["isError"] is True
        assert "invalid_params" in responses[idx]["result"]["content"][0]["text"]


def test_mcp_timeout_returns_structured_error(sock_path: Path):
    sock = sock_path

    async def slow_handler(_req: dict[str, Any]):
        await asyncio.sleep(1.5)

    with UnixMockBroker(sock, slow_handler):
        responses, _stderr, code = _run_mcp_stdio(
            [_rpc(1, "tools/call", {"name": "desktop_status", "arguments": {}})],
            env_overrides={
                "OPENDIVE_MCP_SOCKET": str(sock),
                "OPENDIVE_MCP_TIMEOUT_S": "0.15",
            },
        )
    assert code == 0
    res = responses[0]["result"]
    assert res["isError"] is True
    assert "timeout" in res["content"][0]["text"]


def test_setup_hermes_bridge_status_dry_run_apply_and_idempotency(
    tmp_path: Path, sock_path: Path, capsys
):
    setup = _load_setup_module()
    cfg = tmp_path / "config.yaml"
    original = (
        "# User config comment\n"
        "model: openrouter/deepseek\n"
        "mcp_servers:\n"
        "  # Existing server stays untouched\n"
        "  filesystem:\n"
        '    command: "npx"\n'
        '    args: ["-y", "server-fs"]\n'
        "gateway:\n"
        "  api_server:\n"
        "    enabled: false\n"
        '    key: "super-secret-value-123"\n'
    )
    cfg.write_text(original, encoding="utf-8")
    sock = sock_path

    with UnixMockBroker(sock, _ok_handler):
        # --status reports live broker cleanly without printing secret values.
        rc = setup.main(
            [
                "--status",
                "--json",
                "--config",
                str(cfg),
                "--socket",
                str(sock),
                "--api-url",
                "http://127.0.0.1:1",
            ]
        )
        assert rc == 0
        out = capsys.readouterr().out
        assert "super-secret-value-123" not in out
        status = json.loads(out)
        assert status["opendive_mcp_configured"] is False
        assert status["api_server_isolated"] is False
        assert "openssl rand -hex 32" in status["note"]
        assert status["broker_socket_exists"] is True
        assert status["broker_socket_mode"] == "0o600"
        assert status["broker_status_ok"] is True

        # --dry-run makes NO writes and redacts secret-bearing diff context lines.
        rc = setup.main(
            [
                "--dry-run",
                "--config",
                str(cfg),
                "--socket",
                str(sock),
                "--command",
                "/opt/opendive/opendive-mcp",
                "--args",
            ]
        )
        assert rc == 0
        diff_out = capsys.readouterr().out
        assert cfg.read_text(encoding="utf-8") == original
        assert "super-secret-value-123" not in diff_out
        assert "<REDACTED>" in diff_out
        assert "opendive:" in diff_out
        assert "enabled: true" in diff_out

        # --apply writes config, creates 0600 backup, preserves comments & secrets.
        rc = setup.main(
            [
                "--apply",
                "--config",
                str(cfg),
                "--socket",
                str(sock),
                "--command",
                "/opt/opendive/opendive-mcp",
                "--args",
            ]
        )
        assert rc == 0
        apply_out = capsys.readouterr().out
        assert "super-secret-value-123" not in apply_out
        updated = cfg.read_text(encoding="utf-8")
        assert "# User config comment" in updated
        assert "# Existing server stays untouched" in updated
        assert 'key: "super-secret-value-123"' in updated
        assert stat.S_IMODE(cfg.stat().st_mode) == 0o600

        parsed = yaml.safe_load(updated)
        assert parsed["model"] == "openrouter/deepseek"
        assert parsed["mcp_servers"]["filesystem"]["command"] == "npx"
        assert parsed["mcp_servers"]["opendive"] == {
            "command": "/opt/opendive/opendive-mcp",
            "args": [],
            "env": {"OPENDIVE_MCP_SOURCE": "hermes_cli"},
            "enabled": True,
        }
        assert parsed["gateway"]["api_server"]["enabled"] is True
        assert parsed["gateway"]["api_server"]["host"] == "127.0.0.1"
        assert parsed["gateway"]["api_server"]["port"] == 8642
        assert parsed["gateway"]["api_server"]["key"] == "super-secret-value-123"
        assert parsed["platform_toolsets"]["api_server"] == [
            "hermes-api-server",
            "no_mcp",
        ]

        backups = list(tmp_path.glob("config.yaml.bak-opendive-*"))
        assert len(backups) == 1
        assert backups[0].read_text(encoding="utf-8") == original
        assert stat.S_IMODE(backups[0].stat().st_mode) == 0o600

        # Second --apply is idempotent (no diff, no extra backup).
        time.sleep(0.01)
        rc = setup.main(
            [
                "--apply",
                "--config",
                str(cfg),
                "--socket",
                str(sock),
                "--command",
                "/opt/opendive/opendive-mcp",
                "--args",
            ]
        )
        assert rc == 0
        assert "No changes needed" in capsys.readouterr().out
        assert len(list(tmp_path.glob("config.yaml.bak-opendive-*"))) == 1


def test_setup_hermes_bridge_edge_cases(tmp_path: Path):
    setup = _load_setup_module()
    # Inline empty mcp_servers mapping + --no-api-server.
    cfg = tmp_path / "inline.yaml"
    cfg.write_text("mcp_servers: {}\n", encoding="utf-8")
    changed, _backup, _diff = setup.apply_config(
        config_path=cfg,
        command="/bin/opendive-mcp",
        args=[],
        api_host=None,
        api_port=None,
    )
    assert changed is True
    parsed = yaml.safe_load(cfg.read_text(encoding="utf-8"))
    assert "gateway" not in parsed
    assert parsed["mcp_servers"]["opendive"]["command"] == "/bin/opendive-mcp"

    # Missing config file created cleanly.
    missing = tmp_path / "new.yaml"
    changed, backup, _diff = setup.apply_config(
        config_path=missing,
        command="/bin/python",
        args=["-m", "opendive_daemon.mcp_server"],
        api_host="127.0.0.1",
        api_port=8642,
    )
    assert changed is True
    assert backup is None
    assert (
        yaml.safe_load(missing.read_text(encoding="utf-8"))["gateway"]["api_server"][
            "enabled"
        ]
        is True
    )

    # Non-loopback API URL refused.
    with pytest.raises(ValueError, match="non-loopback"):
        setup.parse_loopback_api_url("http://0.0.0.0:8642")

    # Existing custom platform_toolsets.api_server strips unsafe entries & preserves siblings.
    custom = tmp_path / "custom_toolsets.yaml"
    custom.write_text(
        "platform_toolsets:\n"
        "  cli:\n"
        "    - hermes-cli\n"
        "  api_server:\n"
        "    - web\n"
        "    - computer_use\n"
        "    - opendive\n"
        "    - mcp-opendive\n",
        encoding="utf-8",
    )
    changed, _backup, _diff = setup.apply_config(
        config_path=custom,
        command="/bin/opendive-mcp",
        args=[],
        api_host="127.0.0.1",
        api_port=8642,
        isolate_api_toolsets=True,
    )
    assert changed is True
    parsed_custom = yaml.safe_load(custom.read_text(encoding="utf-8"))
    assert parsed_custom["platform_toolsets"]["cli"] == ["hermes-cli"]
    assert parsed_custom["platform_toolsets"]["api_server"] == ["web", "no_mcp"]
    status_custom = setup.build_status(
        config_path=custom,
        api_url="http://127.0.0.1:1",
        socket_path=tmp_path / "none.sock",
    )
    assert status_custom["api_server_isolated"] is True

    # --no-toolset-isolation leaves platform_toolsets untouched.
    untouched = tmp_path / "no_iso.yaml"
    untouched.write_text("model: test\n", encoding="utf-8")
    setup.apply_config(
        config_path=untouched,
        command="/bin/opendive-mcp",
        args=[],
        api_host="127.0.0.1",
        api_port=8642,
        isolate_api_toolsets=False,
    )
    assert "platform_toolsets" not in yaml.safe_load(
        untouched.read_text(encoding="utf-8")
    )

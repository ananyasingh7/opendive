"""Exercise real Session dispatch and NDJSON, with a fake Swift peer."""

import asyncio
import json
import socket
import tempfile
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock

import pytest

from opendive_daemon.mcp_broker import MCPBroker
from opendive_daemon.protocol import State

from .support import START, emit, frame, session
from .test_observation import CLICK, ack, response, scripted

pytestmark = pytest.mark.anyio


@pytest.fixture
def sock(monkeypatch):
    # macOS sockaddr_un.sun_path is only 104 bytes.
    with tempfile.TemporaryDirectory(dir="/tmp") as root:
        path = Path(root) / "private" / "broker.sock"
        monkeypatch.setenv("OPENDIVE_MCP_SOCKET", str(path))
        yield path


async def connect(router=None):
    s = await session(router, openrouter_api_key="test", local_text_log=False)
    await emit(
        s,
        "session.start",
        **START,
        capabilities=["mcp_broker", "turn_outcomes", "app_introspection"],
    )
    assert s.broker.active
    return s


def request(method="desktop_run_goal", params=None, **meta):
    return {
        "id": "job1",
        "method": method,
        "params": {"goal": "Open Notes"} if params is None else params,
        "meta": {"source": "hermes_cli", "origin_chain": [], "hop_count": 0, **meta},
    }


async def call(sock, data):
    reader, writer = await asyncio.open_unix_connection(sock)
    try:
        writer.write(json.dumps(data).encode() + b"\n")
        await writer.drain()
        return json.loads(await asyncio.wait_for(reader.readline(), 3))
    finally:
        writer.close()
        await writer.wait_closed()


async def test_socket_lifetime_and_user_lease(sock):
    sock.parent.mkdir(mode=0o700)
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as stale:
        stale.bind(str(sock))
    s = await connect()
    try:
        assert sock.stat().st_mode & 0o777 == 0o600
        assert sock.parent.stat().st_mode & 0o777 == 0o700
        with pytest.raises(FileExistsError):
            await MCPBroker(s).start()
        await s.utterance("Open Calendar")
        await s.ws.wait("action.execute")
        status = await call(sock, request("desktop_status", {}))
        assert status["result"]["input_lease_owner"] == "user"
        assert (await call(sock, request()))["error"]["code"] == "lease_busy"
    finally:
        await s.close()
    assert not sock.exists()


async def test_never_unlink_unrelated_files(sock):
    sock.parent.mkdir()
    sock.write_text("existing")
    with pytest.raises(PermissionError):
        await MCPBroker(None).start()
    assert sock.read_text() == "existing"


@pytest.mark.parametrize("meta", [{"hop_count": 1}, {"origin_chain": ["opendive"]}])
async def test_guard(sock, meta):
    s = await connect()
    try:
        assert (await call(sock, request(**meta)))["error"][
            "code"
        ] == "loop_guard_exceeded"
        s.jobs = SimpleNamespace(waiting=True)
        assert (await call(sock, request()))["error"]["code"] == "loop_guard_exceeded"
        assert not s.ws.get("action.execute")
    finally:
        s.jobs = None
        await s.close()


@pytest.mark.parametrize(
    "bad",
    [
        {},
        {"goal": ""},
        {"goal": "go", "timeout_s": True},
        {"goal": "go", "timeout_s": 601},
        {"goal": "go", "evil": 1},
    ],
)
async def test_invalid(sock, bad):
    s = await connect()
    try:
        assert (await call(sock, request(params=bad)))["error"][
            "code"
        ] == "invalid_params"
    finally:
        await s.close()


@pytest.mark.parametrize("kind", ["mouse_move", "esc_esc", "stop_button"])
async def test_single_lease_physical_takeover_and_clear(sock, kind):
    s = await connect()
    try:
        task = asyncio.create_task(call(sock, request()))
        await s.ws.wait("action.execute")
        assert s.input_lease_owner == "mcp:job1"
        assert (await call(sock, request()))["error"]["code"] == "lease_busy"
        await emit(s, "user.override", kind=kind)
        assert (await task)["error"]["code"] == "cancelled_by_user"
        assert s.input_lease_owner is None and s.locked_out
        assert (await call(sock, request()))["error"]["code"] == "lockout_active"
        assert s.ws.get("turn.outcome")[-1]["source"] == "hermes_cli"
        await emit(s, "user.text_input", text="Open Calendar")
        assert not s.locked_out and s.input_lease_owner == "user"
    finally:
        await s.close()


async def test_idle_wake_and_cancel(sock):
    s = await connect()
    try:
        s.state = State.IDLE
        task = asyncio.create_task(call(sock, request(source="hermes_cron")))
        await ack(s, await s.ws.wait("action.execute"))
        answer = await task
        assert answer["ok"] and answer["result"]["actions_taken"] == 1
        assert any(
            c.get("source") == "hermes_cron" and c["state"] == "THINKING"
            for c in s.ws.get("state.changed")
        )
        assert s.ws.get("turn.outcome")[-1]["route"] == "mcp_goal"
        s.ws.events.clear()
        task = asyncio.create_task(call(sock, request()))
        await s.ws.wait("action.execute")
        assert (await call(sock, request("desktop_cancel", {})))["result"]["cancelled"]
        assert (await task)["error"]["code"] == "cancelled_by_user"
        assert s.input_lease_owner is None
    finally:
        await s.close()


async def test_observe_redacts_secure_fields(sock):
    s = await connect()
    try:
        meta = frame()
        meta.ax_elements[0].secure = True
        meta.ax_elements[0].value = "private"
        s.capture = AsyncMock(return_value=(meta, b"secret image"))
        answer = await call(
            sock, request("desktop_observe", {"include_screenshot": True})
        )
        assert answer["ok"] and "screenshot_b64" not in answer["result"]
        assert "private" not in str(answer) and not answer["result"]["ax_summary"]
    finally:
        await s.close()


async def test_guide_even_for_hostile_model(sock):
    router, requests = scripted(
        response(CLICK),
        response(
            (
                "annotate_highlight",
                {"shape": "box", "element_id": "e1", "label": "Save"},
            ),
            ("task_complete", {"summary": "Here.", "keep_annotations": True}),
        ),
    )
    s = await connect(router)
    try:
        s.frame = (frame(), b"x")
        s.capture = AsyncMock(return_value=s.frame)
        answer = await call(
            sock,
            request(
                "desktop_annotate",
                {"goal": "Open Notes", "instruction": "highlight Save"},
            ),
        )
        assert not s.ws.get("action.execute")
        assert answer["result"]["annotations_added"] == 1
        assert "batch_actions" not in str(requests[0]["tools"])
        assert s.cfg.mode == "act"
    finally:
        await s.close()


async def test_process_broker_before_connect_and_eof(sock, monkeypatch):
    import sys

    import websockets

    from .support import AUTH, TOKEN, envelope

    monkeypatch.setenv("OPENROUTER_API_KEY", "")
    proc = await asyncio.create_subprocess_exec(
        sys.executable,
        "-c",
        "from opendive_daemon.server import main; main()",
        "--token-stdin",
        "--port",
        "0",
        stdin=-1,
        stdout=-1,
        stderr=-1,
        cwd=sock.parent.parent,
    )
    try:
        proc.stdin.write(
            json.dumps({"token": TOKEN, "openrouter_api_key": ""}).encode() + b"\n"
        )
        ready = await asyncio.wait_for(proc.stdout.readline(), 5)
        info = json.loads(ready.split(b" ", 1)[1])
        assert "mcp_broker" in info["capabilities"]
        assert (await call(sock, request()))["error"]["code"] == "app_disconnected"
        status = request("desktop_status", {})
        assert not (await call(sock, status))["result"]["connected"]
        async with websockets.connect(
            f"ws://127.0.0.1:{info['port']}/ws", additional_headers=AUTH, proxy=None
        ) as ws:
            await ws.send(
                envelope("session.start", **START, capabilities=["mcp_broker"])
            )
            while (
                json.loads(await asyncio.wait_for(ws.recv(), 3))["type"]
                != "state.changed"
            ):
                pass
            assert (await call(sock, status))["result"]["connected"]
            proc.stdin.close()
            assert await asyncio.wait_for(proc.wait(), 4) == 0
        assert not sock.exists()
    finally:
        if proc.returncode is None:
            proc.kill()
            await proc.wait()


async def test_timeout_releases_lease_and_cancels_batch(sock):
    s = await connect()
    try:
        result = await call(
            sock, request(params={"goal": "Open Notes", "timeout_s": 1})
        )
        assert result["error"]["code"] == "timeout"
        assert s.input_lease_owner is None and s.ws.get("action.cancel_batch")
    finally:
        await s.close()


async def test_ocr_and_base64_use_same_observation(sock):
    s = await connect()
    try:
        s.frame = (frame(), b"blob")
        s.capture = AsyncMock(return_value=s.frame)
        task = asyncio.create_task(
            call(
                sock,
                request(
                    "desktop_observe", {"include_ocr": True, "include_screenshot": True}
                ),
            )
        )
        message = await s.ws.wait("introspect.request")
        assert message["kind"] == "visual_ocr"
        await emit(
            s,
            "introspect.result",
            request_id=message["request_id"],
            kind="visual_ocr",
            status="ok",
            complete=True,
            elapsed_ms=1,
            items=[{"text": "Visible"}, {"text": "hidden", "secure": True}],
        )
        answer = await task
        assert answer["result"]["ocr_text"] == "Visible"
        assert answer["result"]["screenshot_b64"] == "YmxvYg=="
    finally:
        await s.close()

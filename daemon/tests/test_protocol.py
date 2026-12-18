import asyncio
import json
import re
import sys
from uuid import UUID, uuid4

import pytest
import websockets
from fastapi.testclient import TestClient
from starlette.websockets import WebSocketDisconnect
from websockets.exceptions import InvalidStatus

from opendive_daemon.main import create_app
from opendive_daemon.protocol import (
    MIC,
    TTS,
    encode,
    pack,
    parse,
    screen,
    screen_parts,
    unpack,
)
from opendive_daemon.state import Session

from .support import AUTH, START, TOKEN, envelope, frame, voice


@pytest.mark.parametrize(
    "channel,data", [(MIC, bytes(1024)), (TTS, b"\x00\x00\x80\x3f")]
)
def test_codec(channel, data):
    raw = pack(channel, 1, 0x1234, data)
    assert raw == bytes([channel, 1, 0x12, 0x34]) + data
    assert unpack(raw) == (channel, 1, 0x1234, data)
    assert unpack(pack(channel, 0, 65536, data))[2] == 0


@pytest.mark.parametrize(
    "raw",
    [
        b"",
        bytes(3),
        bytes(4),
        bytes([3, 0, 0, 0, 3, 1]),
        bytes([2, 0, 1, 0, 1]),
        bytes([1, 0, 0, 0]),
        bytes([2, 2]) + bytes(6),
    ],
)
def test_invalid(raw):
    with pytest.raises(ValueError):
        unpack(raw)


def test_screen():
    raw = screen(65535, "å", b"webp")
    assert raw == b"\x03\x00\xff\xff\x02\xc3\xa5webp"
    assert screen_parts(raw[4:]) == ("å", b"webp")


@pytest.mark.parametrize(
    "raw",
    [
        "{}",
        '{"type":"ping","payload":{}}',
        envelope("ping", extra=1),
        envelope("session.config_update", speed="fast"),
        envelope("unknown"),
    ],
)
def test_bad_envelope(raw):
    with pytest.raises(ValueError):
        parse(raw)


def test_envelope():
    e = json.loads(encode("pong"))
    assert list(e) == ["type", "id", "ts", "payload"] and UUID(e["id"]).version == 4
    assert e["type"] == "pong" and e["payload"] == {} and len(str(e["ts"])) == 13
    assert parse(envelope("session.config_update", mic_muted=True))[
        1
    ].model_fields_set == {"mic_muted"}


@pytest.mark.parametrize(
    "headers",
    [
        {},
        {"Authorization": "Bearer wrong"},
        AUTH | {"origin": "null"},
        AUTH | {"origin": "http://localhost"},
    ],
)
def test_reject(headers):
    with (
        TestClient(create_app(TOKEN)) as client,
        pytest.raises(WebSocketDisconnect),
        client.websocket_connect("/ws", headers=headers.copy()),
    ):
        pass


def test_ws_lifecycle():
    sessions = []

    def factory(ws, cfg):
        sessions.append(Session(ws, cfg, voice=voice))
        return sessions[-1]

    with (
        TestClient(create_app(TOKEN, session_factory=factory)) as client,
        client.websocket_connect("/ws", headers=AUTH.copy()) as ws,
    ):

        def receive(event):
            for _ in range(12):
                data = ws.receive_json()
                if data["type"] == event:
                    return data["payload"]
            pytest.fail(event)

        ws.send_text(envelope("session.start", **START))
        assert receive("state.changed") == {
            "previous": "IDLE",
            "state": "LISTENING",
            "reason": "session_started",
        }
        m = frame()
        ws.send_bytes(screen(1, m.frame_id, b"raw"))
        ws.send_text(envelope("perception.frame_meta", **m.model_dump()))
        ws.send_bytes(pack(MIC, 0, 1, bytes(1024)))
        assert receive("audio.level")["rms"] == 0
        assert sessions[0].frame == (m, b"raw")
        ws.send_text(envelope("models.download_request"))
        while not receive("models.status")["tts_ready"]:
            pass
        for event, payload, state in [
            ("user.override", {"kind": "mouse_move"}, "PAUSED_USER_TAKEOVER"),
            ("session.resume", {"reason": "user"}, "LISTENING"),
            ("user.override", {"kind": "esc_esc"}, "IDLE"),
        ]:
            ws.send_text(envelope(event, **payload))
            assert receive("state.changed")["state"] == state
        ws.send_text(envelope("ping"))
        assert receive("pong") == {}
        ws.send_text("invalid")
        with pytest.raises(WebSocketDisconnect):
            ws.receive_json()


@pytest.mark.anyio
async def test_process():
    proc = await asyncio.create_subprocess_exec(
        sys.executable,
        "-m",
        "opendive_daemon.main",
        "--port",
        "0",
        "--token-stdin",
        stdin=-1,
        stdout=-1,
        stderr=-1,
    )
    try:
        proc.stdin.write(
            json.dumps({"token": TOKEN, "openrouter_api_key": ""}).encode() + b"\n"
        )
        line = await asyncio.wait_for(proc.stdout.readline(), 5)
        match = re.fullmatch(
            rb'OPENDIVE_READY {"host":"127\.0\.0\.1","port":(\d+),"protocol_version":1,"capabilities":\["post_action_push","roi_capture","frame_timing","reactive_reflex","turn_outcomes","app_introspection","native_commands","hermes_bridge","mcp_broker"\]}\n',
            line,
        )
        assert match
        url = "ws://127.0.0.1:" + match[1].decode() + "/ws"
        with pytest.raises(InvalidStatus):
            async with websockets.connect(
                url, additional_headers=AUTH, origin="https://example.org", proxy=None
            ):
                pass
        async with websockets.connect(url, additional_headers=AUTH, proxy=None) as ws:
            await ws.send(envelope("ping"))
            while json.loads(await asyncio.wait_for(ws.recv(), 2))["type"] != "pong":
                pass
            proc.stdin.close()
            assert await asyncio.wait_for(proc.wait(), 2) == 0
        assert await proc.stdout.read() == b""
        assert await proc.stderr.read() == b""
    finally:
        if proc.returncode is None:
            proc.kill()
        await proc.wait()


@pytest.mark.anyio
async def test_heartbeat_timeout():
    from opendive_daemon.main import TIMEOUT

    assert TIMEOUT == 8
    # Accelerate the watchdog while exercising the same server and stdin path.
    proc = await asyncio.create_subprocess_exec(
        sys.executable,
        "-c",
        "import opendive_daemon.main as m; m.TIMEOUT=.6; m.main()",
        "--token-stdin",
        stdin=-1,
        stdout=-1,
        stderr=-1,
    )
    try:
        proc.stdin.write(
            json.dumps({"token": TOKEN, "openrouter_api_key": ""}).encode() + b"\n"
        )
        port = json.loads(
            (await asyncio.wait_for(proc.stdout.readline(), 5)).split(b" ", 1)[1]
        )["port"]
        async with websockets.connect(
            f"ws://127.0.0.1:{port}/ws", additional_headers=AUTH, proxy=None
        ) as ws:
            for _ in range(3):
                await asyncio.sleep(0.25)
                await ws.send(envelope("ping"))
                while (
                    json.loads(await asyncio.wait_for(ws.recv(), 1))["type"] != "pong"
                ):
                    pass
            assert proc.returncode is None
            assert await asyncio.wait_for(proc.wait(), 2) == 0
    finally:
        if proc.returncode is None:
            proc.kill()
        await proc.wait()


def test_socket_autonomous_turn_and_fresh_capture():
    import httpx

    from .test_harness import mock, sse, tool

    responses = iter(
        [
            sse(tool(0, '{"element_id":"e1",', "mouse_click"))
            + sse(tool(0, '"reason":"Continue"}'))
            + sse(usage={"cost": 0.01}),
            sse(tool(0, '{"summary":"Finished."}', "task_complete"))
            + sse(usage={"cost": 0.02}),
        ]
    )

    def factory(ws, cfg):
        return Session(
            ws, cfg, mock(lambda _: httpx.Response(200, content=next(responses))), voice
        )

    with (
        TestClient(create_app(TOKEN, "test", factory)) as client,
        client.websocket_connect("/ws", headers=AUTH.copy()) as ws,
    ):
        received = []

        def until(event):
            for _ in range(20):
                data = ws.receive_json()
                received.append(data)
                if data["type"] == event:
                    return data["payload"]
            pytest.fail(event)

        def capture(reason):
            assert until("perception.request_frame") == {
                "reason": reason,
                "max_edge": 768,
                "quality": 65,
            }
            meta = frame(
                trigger="post_action" if reason == "post_action" else "on_demand"
            )
            ws.send_text(envelope("perception.frame_meta", **meta.model_dump()))
            ws.send_bytes(screen(int(reason == "post_action"), meta.frame_id, b"webp"))

        ws.send_text(envelope("session.start", **(START | {"speed": "fastest"})))
        ws.send_text(envelope("user.text_input", text="continue"))
        capture("turn_start")
        batch = until("action.execute")
        assert not any(
            m["type"] == "safety.prompt"
            or m["payload"].get("state")
            in ("COUNTDOWN_BUFFER", "AWAITING_CONFIRMATION")
            for m in received
        )
        ws.send_text(envelope("ping"))
        until("pong")
        [action] = batch["actions"]
        assert action["tool"] == "mouse_click" and action["args"]["element_id"] == "e1"
        ws.send_text(
            envelope(
                "action.result",
                action_id=action["action_id"],
                batch_id=batch["batch_id"],
                status="ok",
                completed_count=1,
                elapsed_ms=55,
                error=None,
            )
        )
        capture("post_action")
        assert until("overlay.command")["op"] == "clear"
        assert until("state.changed")["state"] == "LISTENING"
        assert any(m["payload"].get("text") == "Finished." for m in received)


def test_nullable_frontmost_app_fields():
    raw_null_title = envelope(
        "perception.frame_meta",
        frame_id=str(uuid4()),
        mime_type="image/jpeg",
        display_id=5,
        width=1440,
        height=405,
        trigger="on_demand",
        frontmost_app={"name": "Finder", "bundle_id": None, "window_title": None},
        ax_elements=[],
        redacted_regions=[],
    )
    _, meta = parse(raw_null_title)
    assert meta.frontmost_app.name == "Finder"
    assert meta.frontmost_app.bundle_id == ""
    assert meta.frontmost_app.window_title == ""

    raw_null_app = envelope(
        "perception.frame_meta",
        frame_id=str(uuid4()),
        mime_type="image/jpeg",
        display_id=5,
        width=1440,
        height=405,
        trigger="diff",
        frontmost_app=None,
        ax_elements=[],
        redacted_regions=[],
    )
    _, meta2 = parse(raw_null_app)
    assert meta2.frontmost_app.name == "Desktop"

"""Session recordings use the isolated root in conftest, including child processes."""

import asyncio
import base64
import json
import re
import stat
import struct
import threading
import wave
from unittest.mock import AsyncMock
from uuid import uuid4

import httpx
import pytest
from fastapi.testclient import TestClient

from opendive_daemon.main import create_app
from opendive_daemon.protocol import Settings, screen, unpack
from opendive_daemon.recorder import Files, Recorder
from opendive_daemon.state import Session

from .support import AUTH, START, TOKEN, emit, envelope, frame, session, voice
from .test_harness import mock, sse, tool
from .test_observation import ack, nth, response, scripted


def events(folder):
    return [
        json.loads(line) for line in (folder / "daemon.jsonl").read_text().splitlines()
    ]


def rows(data, name):
    return [row["payload"] for row in data if row["event"] == name]


@pytest.mark.anyio
async def test_recorded_voice_action_observation_and_files(isolated_recorder):
    assert Settings().local_text_log
    heard = "Open Calendar and check " + "Thursday " * 15 + "before lunch."
    spoken = "Calendar is open and your schedule is visible for the requested day, including the team meeting scheduled before lunch."
    hidden = "private provider reasoning " * 18
    args = {"app_name": "Calendar", "reason": "Open it " + "carefully " * 30}
    first = (
        sse({"reasoning": hidden[:50], "content": "private "})
        + sse(
            {
                "reasoning": hidden[50:],
                "reasoning_details": [{"text": "detail"}],
                "content": "commentary",
            }
        )
        + sse(tool(0, json.dumps(args)[:20], "focus_app"))
        + sse(tool(0, json.dumps(args)[20:]))
        + b'data: {"choices":[{"finish_reason":"tool_calls","delta":{}}],"usage":{"cost":0.001,"prompt_tokens":42,"completion_tokens":10}}\n\ndata: [DONE]\n\n'
    )
    router, requests = scripted(first, response(("task_complete", {"summary": spoken})))
    s = await session(router, openrouter_api_key="sk-or-v1-recording-key")
    images = [b"\xff\xd8test jpeg\xff\xd9", b"RIFFwebp-content"]
    metas = []
    try:
        s.voice.warm(True)
        await s.voice.loading
        s.voice.models["stt"].infer = AsyncMock(return_value=heard.encode())
        s.voice.models["tts"].infer = AsyncMock(
            return_value=struct.pack("<ffff", -1, 0, 0.5, 1) * 600
        )
        for i in range(6):
            await s.binary(1, int(i == 5), i, b"\x00\x40" * 512)
        for i, raw in enumerate(images):
            req = await nth(s, "perception.request_frame", i + 1)
            m = frame(
                trigger="post_action" if i else "on_demand",
                mime_type="image/webp" if i else "image/jpeg",
                frontmost_app={"name": "Calendar" if i else "Finder"},
            )
            assert req["reason"] == ("post_action" if i else "turn_start")
            m.ax_elements[0].label = "AX button " + "label" * 120
            metas.append(m)
            await s.handle("perception.frame_meta", m)
            await s.binary(*unpack(screen(i, m.frame_id, raw)))
            if not i:
                task = s.task
                await ack(s, await s.ws.wait("action.execute"))
        await task
        async with asyncio.timeout(2):
            while not s.ws.audio:
                await asyncio.sleep(0.001)
        await asyncio.sleep(0)
        assert hidden not in str(s.ws.events)
    finally:
        await s.close()
    root = isolated_recorder
    latest = root / "latest-daemon"
    folder = latest.resolve()
    assert latest.is_symlink() and folder.parent == root
    assert re.fullmatch(r"\d{8}_\d{6}_" + s.session_id, folder.name)
    for path in [root, folder, *folder.rglob("*")]:
        assert stat.S_IMODE(path.stat().st_mode) == (0o700 if path.is_dir() else 0o600)
    data = events(folder)
    for row in data:
        assert set(row) >= {"ts", "mono_ms", "event", "turn_id", "payload"}
    assert all(
        row["turn_id"] == s.turn_id
        for row in data
        if row["event"].startswith(("turn.", "llm.", "action."))
    )
    for name in (
        "state.changed",
        "turn.start",
        "turn.end",
        "vad.start",
        "barge.in",
        "frame.request",
        "frame.received",
        "frame.saved",
        "action.execute",
        "action.result",
        "tool.results",
    ):
        assert rows(data, name), name
    assert rows(data, "turn.end")[0]["reason"] == "task_complete"
    assert rows(data, "action.execute")[0]["remaining"] == 17
    assert rows(data, "action.result")[0]["matched"]
    assert not any(e["type"] in ("audio.level", "pong") for e in rows(data, "ipc.out"))
    [stt] = rows(data, "whisper.final")
    [tts] = rows(data, "tts.end")
    [vad] = rows(data, "vad.end")
    assert vad["peak_rms"] == vad["rms"] == 0.5 and vad["duration_ms"] == 192
    assert stt["text"] == heard and stt["path"] == vad["path"]
    assert tts["text"] == spoken.split(",")[0] + "."
    assert any(e["payload"].get("text") == spoken for e in rows(data, "ipc.out"))
    assert tts["audio_ms"] == 100 and tts["queued_ms"] >= 0
    for item, rate, nframes, first_samples in [
        (stt, 16000, 3072, (16384,) * 4),
        (tts, 24000, 2400, (-32768, 0, 16384, 32767)),
    ]:
        assert item["latency_ms"] >= 0
        with wave.open(str(folder / item["path"])) as clip:
            assert (
                clip.getnchannels(),
                clip.getsampwidth(),
                clip.getframerate(),
                clip.getnframes(),
            ) == (1, 2, rate, nframes)
            assert struct.unpack("<hhhh", clip.readframes(4)) == first_samples
    for i, entry in enumerate(rows(data, "llm.request")):
        assert entry["profile"] == "normal" and entry["message_count"] == len(
            requests[i]["messages"]
        )
        assert entry["messages"][0] == requests[i]["messages"][0]
        content = entry["messages"][-1]["content"]
        assert "AX:" in content[0]["text"] and "<session_state>" in content[-1]["text"]
        ref = content[1]["image_url"]["url"]["frame_ref"]
        assert ref.startswith(
            f"frames/{i + 1:04d}_{metas[i].trigger}_{metas[i].frame_id}"
        )
        assert ref.endswith(".webp" if i else ".jpg")
        assert (folder / ref).read_bytes() == images[i]
        assert (
            json.loads((folder / ref).with_suffix(".meta.json").read_text())
            == metas[i].model_dump()
        )
        assert base64.b64encode(images[i]).decode() not in str(data)
    assert len(rows(data, "llm.request")) == 2
    result = rows(data, "llm.response")[0]
    assert result["reasoning"] == hidden and result["content"] == "private commentary"
    assert result["finish_reason"] == "tool_calls" and result["http_status"] == 200
    assert result["tool_calls"][0] == {
        "name": "focus_app",
        "id": "call-0",
        "arguments": args,
        "complete": True,
    }
    assert rows(data, "model.tool")[0]["arguments"] == args
    assert rows(data, "mic.summary")[0]["chunks"] == 6
    assert result["usage"]["prompt_tokens"] == 42 and result["cost_usd"] == 0.001
    assert result["elapsed_ms"] >= result["first_tool_ms"] >= 0


def test_authenticated_socket_redacts_envelopes_and_rotated_keys(isolated_recorder):
    old = "old-key-not-patterned"
    new = "updated-credential-not-patterned"
    secret_text = f"{old} / {new} / {TOKEN} / Authorization: Bearer unrecognized-value"

    def factory(ws, cfg):
        return Session(ws, cfg, voice=voice)

    with (
        TestClient(create_app(TOKEN, old, factory)) as client,
        client.websocket_connect("/ws", headers=AUTH.copy()) as ws,
    ):

        def receive(kind):
            while True:
                msg = ws.receive_json()
                if msg["type"] == kind:
                    return msg

        status_request = envelope("models.status_request")
        ws.send_text(status_request)
        receive("models.status")
        start = envelope("session.start", **START)
        ws.send_text(start)
        started = receive("state.changed")
        ws.send_text(envelope("session.config_update", openrouter_api_key=new))
        m = frame(frontmost_app={"name": "Calendar", "window_title": secret_text})
        payload = m.model_dump()
        payload["frontmost_app"]["bundle_id"] = None
        payload["ax_elements"][0].update(role="AXSecureTextField", value="secure-value")
        ws.send_text(envelope("perception.frame_meta", **payload))
        ws.send_bytes(screen(0, m.frame_id, b"webp"))
        ws.send_text(envelope("ping"))
        receive("pong")
        ws.send_text(envelope("session.stop", reason=secret_text))
        receive("state.changed")
    folder = (isolated_recorder / "latest-daemon").resolve()
    data = events(folder)
    assert json.loads(status_request) in rows(data, "ipc.in")
    assert [e["mono_ms"] for e in data] == sorted(e["mono_ms"] for e in data)
    assert json.loads(start) in rows(data, "ipc.in")
    assert started in rows(data, "ipc.out")
    assert all(
        e["type"] not in ("ping", "pong")
        for e in rows(data, "ipc.in") + rows(data, "ipc.out")
    )
    [update] = [e for e in rows(data, "ipc.in") if e["type"] == "session.config_update"]
    assert update["payload"]["openrouter_api_key"] == "<redacted>"
    [meta] = [e for e in rows(data, "ipc.in") if e["type"] == "perception.frame_meta"]
    assert meta["payload"]["frontmost_app"]["bundle_id"] is None
    assert meta["payload"]["ax_elements"][0]["value"] == "[SECURE_FIELD]"
    for file in folder.rglob("*"):
        if file.is_file():
            assert all(
                v.encode() not in file.read_bytes()
                for v in (
                    TOKEN,
                    old,
                    new,
                    "unrecognized-value",
                    "Authorization: Bearer",
                    "secure-value",
                )
            )


@pytest.mark.anyio
async def test_model_error_and_sse_split_credentials(isolated_recorder):
    key = "key-from-settings"
    stream = (
        sse(
            {
                "reasoning": key[:5],
                "content": TOKEN[:30],
                "reasoning_details": [{"text": key[:5]}],
            }
        )
        + sse(
            {
                "reasoning": key[5:],
                "content": TOKEN[30:],
                "reasoning_details": [{"text": key[5:]}],
            }
        )
        + response(("speak", {"text": "Hello " + key}))
    )
    replies = iter(
        [
            httpx.Response(200, content=stream),
            httpx.Response(
                429,
                json={
                    "error": {
                        "message": "Busy",
                        "Authorization": "Basic private-header",
                        "detail": key,
                    }
                },
            ),
        ]
    )
    s = await session(mock(lambda req: next(replies)), openrouter_api_key=key)
    s.recorder.protect(TOKEN)
    try:
        for i in (1, 2):
            await s.utterance("Hello")
            task = s.task
            await nth(s, "perception.request_frame", i)
            m = frame(trigger="on_demand")
            await s.handle("perception.frame_meta", m)
            await s.binary(*unpack(screen(i, m.frame_id, key.encode())))
            await task
    finally:
        await s.close()
    folder = isolated_recorder / "latest-daemon"
    assert not list((folder / "frames").iterdir())
    data = events(folder)
    a, b = rows(data, "llm.response")
    assert a["reasoning"] == a["content"] == "<redacted>"
    assert a["reasoning_details"] == [{"text": "<redacted>"}]
    assert a["tool_calls"][0]["arguments"]["text"] == "Hello <redacted>"
    assert b["http_status"] == 429 and b["error"] == "HTTPStatusError"
    assert b["http_error"]["error"]["message"] == "Busy"
    assert all(v not in str(data) for v in (key, TOKEN, "private-header"))


@pytest.mark.anyio
async def test_disabled_and_reenabled(isolated_recorder):
    s = await session(local_text_log=False)
    try:
        await s.entry("user", "not recorded")
        assert not isolated_recorder.exists() and s.recorder.worker is None
        await emit(s, "session.config_update", local_text_log=True)
        await s.entry("user", "enabled one")
        await s.recorder.flush()
        folder = isolated_recorder / "latest-daemon"
        previous = (folder / "daemon.jsonl").read_bytes()
        await emit(s, "session.config_update", local_text_log=False)
        await s.entry("user", "hidden data")
        s.recorder.frame(frame(), b"redacted")
        s.recorder.clip(bytes(1024), "user")
        await s.recorder.flush()
        assert (folder / "daemon.jsonl").read_bytes() == previous
        assert not list((folder / "frames").iterdir()) and not list(
            (folder / "audio").iterdir()
        )
        await emit(s, "session.config_update", local_text_log=True)
        await s.entry("user", "enabled two")
    finally:
        await s.close()
    logs = (folder / "daemon.jsonl").read_text()
    assert "enabled one" in logs and "enabled two" in logs
    assert "hidden data" not in logs and "not recorded" not in logs


@pytest.mark.anyio
async def test_prune_only_own_sessions(isolated_recorder):
    root = isolated_recorder
    unrelated = root / ("20000101_000000_" + str(uuid4()))
    unrelated.mkdir(parents=True)
    (unrelated / "swift.jsonl").touch()
    link = root / ("20000102_000000_" + str(uuid4()))
    link.symlink_to(unrelated)
    r = Recorder()
    ids = [str(uuid4()) for _ in range(28)]
    for session_id in ids:
        r.start(session_id, True)
        r.event("test", session=session_id)
        r.finish()
    await r.close()
    sessions = [
        p
        for p in root.iterdir()
        if not p.is_symlink() and (p / "daemon.jsonl").is_file()
    ]
    assert len(sessions) == 25
    assert {p.name[16:] for p in sessions} == set(ids[-25:])
    assert (root / "latest-daemon").resolve().name.endswith(ids[-1])
    assert link.is_symlink() and (unrelated / "swift.jsonl").exists()


@pytest.mark.anyio
async def test_slow_disk_never_blocks_session(monkeypatch):
    blocked = threading.Event()
    resume = threading.Event()
    original = Files.write

    def stalled(*args):
        blocked.set()
        resume.wait(4)
        original(*args)

    monkeypatch.setattr(Files, "write", stalled)
    s = await session()
    try:
        assert await asyncio.to_thread(blocked.wait, 1)
        async with asyncio.timeout(0.5):
            await s.entry("assistant", "queued")
            await s.send("pong")
            assert s.ws.get("pong")
    finally:
        resume.set()
        await s.close()


@pytest.mark.anyio
async def test_backlog_drops_media_then_reports_and_recovers(
    monkeypatch, isolated_recorder
):
    monkeypatch.setattr("opendive_daemon.recorder.MAX_PENDING_BYTES", 4)
    s = await session()
    try:
        s.recorder.frame(frame(), b"too large")
        s.recorder.frame(frame(), b"ok")
    finally:
        await s.close()
    folder = isolated_recorder / "latest-daemon"
    [saved] = [e for e in events(folder) if e["event"] == "frame.saved"]
    assert saved["dropped_before"] == 1
    assert (folder / saved["payload"]["path"]).read_bytes() == b"ok"


@pytest.mark.anyio
async def test_refuse_symlink_root(tmp_path, isolated_recorder):
    target = tmp_path / "outside"
    target.mkdir()
    isolated_recorder.symlink_to(target)
    s = await session()
    await s.entry("user", "still responsive")
    await s.close()
    assert not list(target.iterdir())


@pytest.mark.anyio
async def test_cancellation_and_policy_diagnostics(isolated_recorder):
    from .test_harness import Stream, supply

    stream = Stream()
    s = await session(
        mock(lambda _: httpx.Response(200, stream=stream)),
        openrouter_api_key="example-key",
    )
    try:
        assert "Blocked" in await s.tool(
            "key_press", '{"keys":["cmd","option","m"],"reason":"minimize"}'
        )
        assert "Invalid" in await s.tool(
            "key_press", '{"keys":["right+right"],"reason":"navigate"}'
        )
        await s.utterance("Open Safari and check the window")
        await s.ws.wait("perception.request_frame")
        await supply(s)
        await s.ws.wait("action.execute")
        await emit(s, "user.override", kind="mouse_move")
        assert stream.closed
    finally:
        await s.close()
    data = events(isolated_recorder / "latest-daemon")
    assert rows(data, "action.blocked")[0]["reason"] == "window_shortcut"
    assert "repeat" in rows(data, "tool.invalid_arguments")[0]["error"]
    assert rows(data, "turn.interrupt")[0]["reason"] == "mouse_move"
    assert rows(data, "turn.end")[0]["reason"] == "cancelled mouse_move"
    result = rows(data, "llm.response")[0]
    assert result["error"] in ("CancelledError", "GeneratorExit")
    assert not result["tool_calls"][1]["complete"]


@pytest.mark.anyio
async def test_failed_frame_write_does_not_stop_recorder(
    monkeypatch, isolated_recorder, caplog
):
    def fail(*args):
        raise OSError("sensitive file details")

    monkeypatch.setattr(Files, "save", fail)
    s = await session()
    try:
        s.recorder.frame(frame(), b"bad")
        await s.entry("assistant", "continued after bad frame")
    finally:
        await s.close()
    assert "recorder.failure" in caplog.text
    assert "sensitive file details" not in caplog.text
    assert "continued after bad frame" in str(
        events(isolated_recorder / "latest-daemon")
    )


@pytest.mark.anyio
async def test_two_sessions_on_one_socket_have_separate_logs(isolated_recorder):
    s = await session()
    await s.entry("user", "first session text")
    first = s.recorder.folder
    await emit(s, "session.stop", reason="stop")
    await emit(s, "session.start", **START)
    await s.entry("user", "second session text")
    second = s.recorder.folder
    await s.close()
    assert first != second
    assert (isolated_recorder / "latest-daemon").resolve() == isolated_recorder / second
    old = events(isolated_recorder / first)
    new = events(isolated_recorder / second)
    assert "first session text" in str(old) and "second session text" not in str(old)
    assert "second session text" in str(new) and "first session text" not in str(new)

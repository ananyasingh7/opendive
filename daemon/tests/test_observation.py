"""Multi-response regressions for desktop actions, observation and error recovery."""

import asyncio
import base64
import json
import logging
import time

import httpx
import pytest
from fastapi.testclient import TestClient

from opendive_daemon.main import create_app
from opendive_daemon.protocol import MIC, TTS, State, pack, screen, unpack
from opendive_daemon.state import Session

from .support import AUTH, START, TOKEN, emit, envelope, frame, session, voice
from .test_harness import mock, sse, tool

FOCUS = ("focus_app", {"app_name": "Calendar", "reason": "Open Calendar"})
EARLY = ("task_complete", {"summary": "Premature summary"})
DONE = ("task_complete", {"summary": "Calendar is visible."})
SPEAK = ("speak", {"text": "Opening Calendar."})
CLICK = ("mouse_click", {"x": 440, "y": 920, "reason": "Click Dock icon"})
SPOTLIGHT = (
    "batch_actions",
    {
        "actions": [
            {
                "tool": "key_press",
                "args": {"keys": ["cmd", "space"], "reason": "Spotlight"},
            },
            {
                "tool": "type_text",
                "args": {"text": "Calendar", "submit": True, "reason": "Launch"},
            },
        ]
    },
)


def response(*calls):
    return (
        b"".join(
            sse(tool(i, json.dumps(args), name)) for i, (name, args) in enumerate(calls)
        )
        + sse(usage={"cost": 0.001})
        + b"data: [DONE]\n\n"
    )


def scripted(*streams):
    requests = []

    def handler(req):
        requests.append(json.loads(req.content))
        return httpx.Response(200, content=streams[len(requests) - 1])

    return mock(handler), requests


async def nth(s, event, n):
    async with asyncio.timeout(2):
        while len(s.ws.get(event)) < n:
            await asyncio.sleep(0.001)
    return s.ws.get(event)[n - 1]


async def capture(s, n, app="Finder"):
    req = await nth(s, "perception.request_frame", n)
    assert req["reason"] == ("turn_start" if n == 1 else "post_action")
    m = frame(
        trigger="on_demand" if n == 1 else "post_action", frontmost_app={"name": app}
    )
    await s.handle("perception.frame_meta", m)
    await s.binary(*unpack(screen(n, m.frame_id, app.encode())))
    return m


async def ack(s, batch, status="ok", error=None, count=1):
    await emit(
        s,
        "action.result",
        batch_id=batch["batch_id"],
        action_id=batch["actions"][max(0, count - 1)]["action_id"],
        status=status,
        completed_count=count,
        error=error,
        elapsed_ms=25,
    )


def tool_results(req):
    return [m for m in req["messages"] if m["role"] == "tool"]


@pytest.mark.anyio
@pytest.mark.parametrize(
    "calls",
    [
        (FOCUS, EARLY),
        (EARLY, FOCUS),
        (SPEAK, FOCUS, EARLY),
        (FOCUS, SPEAK),
        (FOCUS, EARLY, EARLY),
    ],
)
async def test_completion_must_wait_for_observation(calls):
    router, requests = scripted(response(*calls), response(DONE))
    s = await session(router, openrouter_api_key="mock")
    try:
        await s.utterance("Open Calendar and check the window")
        task = s.task
        await capture(s, 1)
        batch = await nth(s, "action.execute", 1)
        assert batch["actions"][0]["args"] == {"app_name": "Calendar"}
        await ack(s, batch)
        await nth(s, "perception.request_frame", 2)
        assert len(requests) == 1 and s.state == State.THINKING
        assert not s.ws.get("overlay.command")
        await capture(s, 2, "Calendar")
        await asyncio.wait_for(task, 2)
        assert len(requests) == 2
        prompt = requests[0]["messages"][0]["content"]
        assert "task_complete for direct answers or verified results" in prompt
        assert "Never combine either with input" in prompt
        assert "After actions inspect fresh evidence" in prompt
        assert base64.b64encode(b"Calendar").decode() in str(
            requests[1]["messages"][-1]
        )
        results = tool_results(requests[1])
        assert [m["tool_call_id"] for m in results] == [
            f"call-{i}" for i in range(len(calls))
        ]
        for call, m in zip(calls, results, strict=True):
            if call == EARLY:
                assert "Deferred" in m["content"]
        assert "Premature summary" not in str(s.ws.events)
        assert len(s.ws.get("overlay.command")) == 1
        assert any(
            m["text"] == "Calendar is visible." for m in s.ws.get("transcript.append")
        )
        assert [m["state"] for m in s.ws.get("state.changed")] == [
            "LISTENING",
            "THINKING",
            "ACTING",
            "THINKING",
            "LISTENING",
        ]
    finally:
        await s.close()


@pytest.mark.anyio
@pytest.mark.parametrize("fallback", [SPOTLIGHT, CLICK])
async def test_error_exact_feedback_replan_and_verify(fallback, caplog):
    caplog.set_level(logging.INFO, logger="opendive_daemon")
    error = "app not found: Calendar"
    router, requests = scripted(
        response(FOCUS, CLICK, EARLY), response(fallback, EARLY), response(DONE)
    )
    s = await session(router, openrouter_api_key="private-key")
    try:
        await s.utterance("Private voice input")
        task = s.task
        await capture(s, 1)
        first = await nth(s, "action.execute", 1)
        await ack(s, first, "error", error, 0)
        await capture(s, 2)
        second = await nth(s, "action.execute", 2)
        assert len(requests) == 2
        assert second["actions"][0]["tool"] == (
            "key_press" if fallback == SPOTLIGHT else "mouse_click"
        )
        results = tool_results(requests[1])
        assert json.loads(results[0]["content"]) == {
            "action_id": first["actions"][0]["action_id"],
            "batch_id": first["batch_id"],
            "status": "error",
            "error": error,
            "completed_count": 0,
            "elapsed_ms": 25,
        }
        assert (
            "Skipped" in results[1]["content"] and "Deferred" in results[2]["content"]
        )
        assert any(
            m["role"] == "tool" and error in m["text"]
            for m in s.ws.get("transcript.append")
        )
        await ack(s, second, count=len(second["actions"]))
        await capture(s, 3, "Calendar")
        await asyncio.wait_for(task, 2)
        assert len(requests) == 3 and len(s.ws.get("action.execute")) == 2
        assert "Premature summary" not in str(s.ws.events)
        assert s.state == State.LISTENING
        logs = caplog.text
        assert logs.count("model.tool turn=") == 6
        assert (
            logs.count("action.execute turn=") == logs.count("action.result turn=") == 2
        )
        assert "turn.end" in logs and "task_complete" in logs and error in logs
        assert "elapsed_ms=25" in logs and first["batch_id"] in logs
        assert "Private voice input" not in logs and "private-key" not in logs
    finally:
        await s.close()


@pytest.mark.anyio
async def test_successful_activation_with_wrong_frontmost_app_can_recover():
    # LaunchServices can accept a request without bringing the window forward.
    router, requests = scripted(response(FOCUS, EARLY), response(CLICK), response(DONE))
    s = await session(router, openrouter_api_key="mock")
    try:
        await s.utterance("Open Calendar and check the window")
        task = s.task
        await capture(s, 1)
        await ack(s, await nth(s, "action.execute", 1))
        await capture(s, 2, "Finder")
        click = await nth(s, "action.execute", 2)
        assert click["actions"][0]["tool"] == "mouse_click"
        assert json.loads(tool_results(requests[1])[0]["content"])["status"] == "ok"
        latest = requests[1]["messages"][-1]["content"]
        assert '"name":"Finder"' in latest[0]["text"]
        assert base64.b64encode(b"Finder").decode() in latest[1]["image_url"]["url"]
        assert not s.ws.get("overlay.command")
        await ack(s, click)
        await capture(s, 3, "Calendar")
        await asyncio.wait_for(task, 2)
        assert '"name":"Calendar"' in requests[2]["messages"][-1]["content"][0]["text"]
        assert s.ws.get("state.changed")[-1]["reason"] == "task_complete"
        assert "Premature summary" not in str(s.ws.events)
    finally:
        await s.close()


@pytest.mark.anyio
async def test_swift_stopped_on_ui_change_is_a_terminal_batch_result():
    router, requests = scripted(response(SPOTLIGHT, CLICK), response(DONE))
    s = await session(router, openrouter_api_key="mock")
    try:
        await s.utterance("Open Calendar and check the window")
        task = s.task
        await capture(s, 1)
        batch = await nth(s, "action.execute", 1)
        assert len(batch["actions"]) == 2
        await ack(s, batch, "ok", "stopped_on_ui_change", 1)
        await capture(s, 2, "Calendar")
        await asyncio.wait_for(task, 2)
        result = json.loads(tool_results(requests[1])[0]["content"])
        assert (
            result["completed_count"] == 1 and result["error"] == "stopped_on_ui_change"
        )
        assert len(s.ws.get("action.execute")) == 1
    finally:
        await s.close()


@pytest.mark.anyio
async def test_stale_frame_cannot_authorize_completion(monkeypatch):
    monkeypatch.setattr("opendive_daemon.state.FRAME_TIMEOUT", 0.05)
    router, requests = scripted(response(FOCUS, EARLY), response(DONE))
    s = await session(router, openrouter_api_key="mock")
    try:
        await s.utterance("Open Calendar and check the window")
        task = s.task
        old = await capture(s, 1)
        await ack(s, await nth(s, "action.execute", 1))
        await nth(s, "perception.request_frame", 2)
        await s.handle("perception.frame_meta", old)
        await s.binary(*unpack(screen(2, old.frame_id, b"Finder")))
        await asyncio.wait_for(task, 2)
        assert len(s.ws.get("perception.request_frame")) == 3
        assert "No fresh post-action" in str(requests[1]["messages"][-1])
        assert "image_url" not in str(requests[1]["messages"][-1])
        assert not s.ws.get("overlay.command")
        assert "Calendar is visible." not in str(s.ws.events)
        assert s.ws.get("state.changed")[-1]["reason"] == "missing_post_action_frame"
    finally:
        await s.close()


@pytest.mark.anyio
async def test_broken_trailing_sse_does_not_lose_completed_action():
    bad = sse(tool(0, json.dumps(FOCUS[1]), FOCUS[0])) + sse(
        tool(1, '{"summary":', "task_complete")
    )
    router, requests = scripted(bad, response(DONE))
    s = await session(router, openrouter_api_key="mock")
    try:
        await s.utterance("Open Calendar and check the window")
        task = s.task
        await capture(s, 1)
        await ack(s, await nth(s, "action.execute", 1))
        await capture(s, 2, "Calendar")
        await asyncio.wait_for(task, 2)
        assert json.loads(tool_results(requests[1])[0]["content"])["status"] == "ok"
        assert len(s.ws.get("action.execute")) == 1
    finally:
        await s.close()


def test_three_voice_requests_through_one_websocket():
    router, requests = scripted(*[response(FOCUS, EARLY), response(DONE)] * 3)
    commands = iter(
        [
            b"Open Calendar and check the window",
            b"Open Calendar again",
            b"Show Calendar now",
        ]
    )

    async def recognize(pcm):
        assert len(pcm) == 6144
        return next(commands)

    def factory(ws, cfg):
        s = Session(ws, cfg, router, voice)
        s.voice.models["stt"].infer = recognize
        return s

    with (
        TestClient(create_app(TOKEN, "mock", factory)) as client,
        client.websocket_connect("/ws", headers=AUTH.copy()) as ws,
    ):
        ws.send_text(envelope("models.download_request"))
        while True:
            msg = ws.receive_json()
            if msg["type"] == "models.status" and msg["payload"]["progress"] == 1:
                break
        ws.send_text(envelope("session.start", **START))
        while ws.receive_json()["type"] != "state.changed":
            pass
        ids = set()
        for turn in range(3):
            if turn:
                time.sleep(0.65)  # Simulated 125 ms speech + echo tail.
            for i in range(6):
                ws.send_bytes(pack(MIC, int(i == 5), 6 * turn + i, b"\x00\x10" * 512))
            captures = []
            states = []
            heard = []
            for _ in range(50):
                packet = ws.receive()
                if packet.get("bytes") is not None:
                    assert unpack(packet["bytes"])[0] == TTS
                    continue
                msg = json.loads(packet["text"])
                event, p = msg["type"], msg["payload"]
                if event == "audio.stt_transcript" and p["final"]:
                    heard.append(p["text"])
                if event == "perception.request_frame":
                    captures.append(p["reason"])
                    m = frame(
                        trigger="post_action" if len(captures) > 1 else "on_demand",
                        frontmost_app={
                            "name": "Calendar" if len(captures) > 1 else "Finder"
                        },
                    )
                    ws.send_text(envelope("perception.frame_meta", **m.model_dump()))
                    ws.send_bytes(
                        screen(2 * turn + len(captures), m.frame_id, b"image")
                    )
                if event == "action.execute":
                    [a] = p["actions"]
                    assert a["tool"] == "focus_app" and a["args"] == {
                        "app_name": "Calendar"
                    }
                    ids.add(a["action_id"])
                    ws.send_text(
                        envelope(
                            "action.result",
                            batch_id=p["batch_id"],
                            action_id=a["action_id"],
                            status="ok",
                            elapsed_ms=25,
                            completed_count=1,
                            error=None,
                        )
                    )
                if event == "state.changed":
                    states.append(p["state"])
                    if p["state"] == "LISTENING":
                        break
            assert states == ["THINKING", "ACTING", "THINKING", "LISTENING"]
            assert captures == ["turn_start", "post_action"]
            assert len(heard) == 1 and heard[0] in str(
                requests[2 * turn]["messages"][-1]
            )
        assert len(ids) == 3 and len(requests) == 6


@pytest.mark.anyio
@pytest.mark.parametrize("switch_at", [State.ACTING, State.THINKING])
async def test_follow_calendar_to_another_display_mid_turn(switch_at):
    router, requests = scripted(response(FOCUS), response(DONE))
    s = await session(router, openrouter_api_key="mock")
    try:
        await s.utterance("Open Calendar and check the window")
        task = s.task
        await capture(s, 1)
        batch = await nth(s, "action.execute", 1)
        if switch_at == State.THINKING:
            await ack(s, batch)
            await nth(s, "perception.request_frame", 2)
        assert s.state == switch_at
        old = frame(trigger="post_action")
        await s.handle("perception.frame_meta", old)
        display = {**START["display"], "id": 5, "name": "Monitor 3"}
        await emit(s, "session.config_update", display=display, mode="act")
        assert s.task is task and not task.done() and s.state == switch_at
        assert s.cfg.display.id == 5
        assert s.frame is s.observed is s.meta is s.image is None
        assert not s.fresh.is_set() and not s.ws.get("action.cancel_batch")
        await s.binary(*unpack(screen(2, old.frame_id, b"late")))
        if switch_at == State.ACTING:
            await ack(s, batch)
        assert (await nth(s, "perception.request_frame", 2))["reason"] == "post_action"
        await capture(s, 2, "Finder")  # Late full frame from display 1.
        assert s.frame is None and not s.fresh.is_set()
        new = frame(
            trigger="post_action", display_id=5, frontmost_app={"name": "Calendar"}
        )
        await s.handle("perception.frame_meta", new)
        await s.binary(*unpack(screen(3, new.frame_id, b"Calendar")))
        await asyncio.wait_for(task, 2)
        assert len(s.ws.get("perception.request_frame")) == 2
        assert s.frame == (new, b"Calendar")
        latest = requests[1]["messages"][-1]["content"]
        assert '"display_id":5' in latest[0]["text"]
        assert (
            base64.b64decode(latest[1]["image_url"]["url"].split(",")[1]) == b"Calendar"
        )
        assert s.ws.get("state.changed")[-1]["reason"] == "task_complete"
    finally:
        await s.close()

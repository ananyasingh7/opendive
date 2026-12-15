"""AirPods loopback, public speech isolation and fresh Calendar observations."""

import asyncio
import base64
import json
import logging
from unittest.mock import AsyncMock

import pytest

from opendive_daemon.harness import Context, request
from opendive_daemon.protocol import Settings, State, screen, unpack
from opendive_daemon.tools import public_speech

from .support import emit, frame, session
from .test_harness import sse
from .test_observation import DONE, EARLY, SPEAK, ack, capture, nth, response, scripted
from .test_recovery import speak

pytestmark = pytest.mark.anyio


async def wait_audio(s, n):
    async with asyncio.timeout(1):
        while len(s.ws.audio) < n:
            await asyncio.sleep(0.001)


async def test_playback_guard_echo_and_distinct_followup_during_action(
    monkeypatch, caplog
):
    now = 100.0
    monkeypatch.setattr("opendive_daemon.voice.monotonic", lambda: now)
    caplog.set_level(logging.INFO, logger="opendive_daemon")
    s = await session()
    try:
        s.voice.warm(True)
        await s.voice.loading
        s.voice.say("Calendar is open. December is visible.", True)
        await wait_audio(s, 4)
        assert s.voice.playback_until == 100.25
        assert [unpack(chunk)[2] for chunk in s.ws.audio] == list(range(4))
        assert len(s.voice.models["tts"].inputs) == 2
        s.task = asyncio.create_task(
            s.tool(
                "mouse_click", json.dumps({"x": 175, "y": 210, "reason": "Select date"})
            )
        )
        batch = await s.ws.wait("action.execute")
        for now in (100.01, 100.24):
            await speak(s)
        assert not s.voice.models["vad"].inputs and not s.voice.models["stt"].inputs
        now = 100.26
        stt = s.voice.models["stt"]
        stt.infer = AsyncMock(
            side_effect=[b"Calender is open!", b"Switch to fastest mode"]
        )
        await speak(s)
        await nth(s, "audio.stt_transcript", 3)
        assert s.state == State.ACTING and s.batch[0] == batch["batch_id"]
        assert not s.ws.get("action.cancel_batch")
        assert not any(m["final"] for m in s.ws.get("audio.stt_transcript"))
        assert (
            "echo.suppressed source=mic" in caplog.text
            and "echo.suppressed source=whisper" in caplog.text
        )
        await speak(s)
        await s.ws.wait("action.cancel_batch")
        # Cancellation is sent before interrupt() joins the previous task.
        # The speed command takes effect only after that join.
        await asyncio.wait_for(s.voice.recognition, timeout=2)
        assert s.cfg.speed == "fastest"
        assert [
            p["text"] for p in s.ws.get("transcript.append") if p["role"] == "user"
        ] == ["Switch to fastest mode"]
        await ack(s, batch, status="aborted", count=0)
        assert "matched=False" in caplog.text
    finally:
        await s.close()


async def test_ptt_explicit_interrupt_during_audio():
    s = await session()
    try:
        s.voice.warm(True)
        await s.voice.loading
        s.voice.say("Switch to fastest mode.", True)
        await wait_audio(s, 2)
        await emit(s, "session.config_update", ptt_enabled=True, ptt_active=True)
        await s.binary(1, 0, 0, bytes(1024))
        await emit(s, "session.config_update", ptt_active=False)
        await nth(s, "audio.stt_transcript", 3)
        assert s.cfg.speed == "fastest"
        assert s.ws.get("audio.stop_playback")
    finally:
        await s.close()


@pytest.mark.parametrize(
    "text",
    [
        "The user is saying create an event.",
        "User wants to open Calendar.",
        "<think>Click the button</think>",
        "Reasoning: the day is wrong.",
        "I should use Cmd+N.",
        "Let me see what is on screen.",
        "Step 1: click.",
    ],
)
async def test_no_planner_speech_in_public_tools(text):
    assert not public_speech(text)
    s = await session()
    try:
        for name, key in (("speak", "text"), ("task_complete", "summary")):
            assert await s.tool(name, json.dumps({key: text})) != "ok"
        assert text not in str(s.ws.events)
        assert not s.ws.audio
    finally:
        await s.close()


async def test_one_voice_source_despite_parallel_calls_and_untrusted_sse(caplog):
    caplog.set_level(logging.INFO, logger="opendive_daemon")
    secret = "private-planning"
    stream = (
        sse(
            {
                "content": "<thi",
                "reasoning": secret,
                "reasoning_details": [{"text": secret}],
            }
        )
        + sse({"content": "nk>" + secret})
        + sse({"content": "The user is saying create an event."})
        + response(SPEAK, DONE, DONE)
    )
    router, requests = scripted(stream)
    s = await session(router, openrouter_api_key="private-token")
    try:
        s.voice.warm(True)
        await s.voice.loading
        await s.utterance("Open Calendar and check the window")
        task = s.task
        await capture(s, 1, "Calendar")
        await task
        await wait_audio(s, 2)
        assert len(requests) == 1
        assert [json.loads(d)[1] for d in s.voice.models["tts"].inputs] == [
            "Calendar is visible."
        ]
        assert [
            m["text"]
            for m in s.ws.get("transcript.append")
            if m["role"] == "assistant" and m["text"]
        ] == ["Calendar is visible."]
        for hidden in (
            secret,
            "private-token",
            "The user is saying",
            "Opening Calendar.",
        ):
            assert hidden not in str(s.ws.events) + caplog.text
        assert "llm.response" in caplog.text and "tts.start" in caplog.text
        assert not s.ws.get("transcript.delta")
    finally:
        await s.close()


async def test_speak_alone_is_terminal():
    router, requests = scripted(
        response(("speak", {"text": "Which month? Which month?"}))
    )
    s = await session(router, openrouter_api_key="test")
    try:
        await s.utterance("the 16th")
        task = s.task
        await capture(s, 1)
        await asyncio.wait_for(task, 1)
        assert len(requests) == 1 and s.state == State.LISTENING
        assert s.ws.get("transcript.append")[-1]["text"] == "Which month?"
    finally:
        await s.close()


async def test_calendar_quick_event_observes_new_frames_and_ax():
    new = ("mouse_click", {"element_id": "e4", "reason": "Open Quick Event"})
    enter = (
        "type_text",
        {"text": "New Event December 16 all day", "submit": True, "reason": "Save"},
    )
    done = ("task_complete", {"summary": "New Event is on December 16."})
    router, requests = scripted(
        response(new, SPEAK, EARLY), response(enter, EARLY), response(done)
    )
    s = await session(router, openrouter_api_key="mock")
    try:
        await s.utterance("Create an event on the 16th")
        task = s.task
        labels = ["Add", "Quick Event", "New Event December 16"]
        for i, label in enumerate(labels, 1):
            req = await nth(s, "perception.request_frame", i)
            assert req["reason"] == ("turn_start" if i == 1 else "post_action")
            if i == 2:
                # A new UUID from background diffing is not a requested snapshot.
                old = frame(trigger="diff")
                await s.handle("perception.frame_meta", old)
                await s.binary(*unpack(screen(0, old.frame_id, b"old")))
                await asyncio.sleep(0)
                assert len(requests) == 1
            m = frame(
                width=1280,
                height=360,
                trigger="on_demand" if i == 1 else "post_action",
                frontmost_app={"name": "Calendar"},
                ax_elements=[
                    {
                        "id": "e4",
                        "role": "AXButton",
                        "label": label,
                        "bounds": [1, 2, 3, 4],
                    }
                ],
            )
            await s.handle("perception.frame_meta", m)
            await s.binary(*unpack(screen(i, m.frame_id, label.encode())))
            if i < 3:
                batch = await nth(s, "action.execute", i)
                [action] = batch["actions"]
                assert action["tool"] == (new if i == 1 else enter)[0]
                assert action["args"] == (
                    {"element_id": "e4", "button": "left", "clicks": 1, "modifiers": []}
                    if i == 1
                    else {
                        "text": "New Event December 16 all day",
                        "submit": True,
                        "clear_first": False,
                    }
                )
                await ack(s, batch)
            else:
                await task
            messages = requests[-1]["messages"]
            assert str(messages).count("data:image/") == 1
            latest = messages[-1]["content"]
            assert (
                base64.b64decode(latest[1]["image_url"]["url"].split(",")[1])
                == label.encode()
            )
            assert label in latest[0]["text"] and '"display_id":1' in latest[0]["text"]
            assert (
                '"coords":"0..1000"' in latest[0]["text"]
                and "pixels" not in latest[0]["text"]
            )
            assert (
                "Cmd+N" in messages[0]["content"]
                and "pixelY*1000/height" in messages[0]["content"]
                and "pixelX*1000/width" in messages[0]["content"]
            )
        drawer = s.ws.get("transcript.append")
        assert drawer[1]["text"] == "Working…"
        assert [
            p["text"] for p in drawer if p["role"] == "assistant" and p["text"]
        ] == [done[1]["summary"]]
        assert sum(p["text"] == "Checking the result…" for p in drawer) == 2
    finally:
        await s.close()


async def test_payload_profiles_and_no_stale_active_goal():
    c = Context()
    for i in range(4):
        await c.add(f"request {i}", (frame(), bytes(10000)))
    for speed in ("normal", "fastest"):
        cfg = Settings(speed=speed)
        data = request(cfg, c.messages(cfg, {}))
        assert (
            data["reasoning"] == {"enabled": False} and 0 < data["max_tokens"] <= 1024
        )
        assert data["provider"] == {"sort": "latency", "require_parameters": True}
        assert "tool_choice" not in data
        assert str(data).count("data:image/") == 1
        assert (
            '"active_goal": "request 3"' in data["messages"][-1]["content"][-1]["text"]
        )
        assert len(json.dumps(data["tools"])) < 15000


async def test_nonpublic_retry_is_bounded_and_silent():
    hidden = "The user is saying create an event"
    router, requests = scripted(
        sse({"content": hidden}) + sse(usage={"cost": 0.001}),
        response(("task_complete", {"summary": hidden})),
    )
    s = await session(router, openrouter_api_key="test")
    try:
        await s.utterance("Create an event")
        task = s.task
        await capture(s, 1)
        req = await nth(s, "perception.request_frame", 2)
        assert req["reason"] == "observe"
        meta = frame(trigger="on_demand")
        await s.handle("perception.frame_meta", meta)
        await s.binary(*unpack(screen(2, meta.frame_id, b"new")))
        await asyncio.wait_for(task, 1)
        assert len(requests) == 2
        assert hidden not in str(s.ws.events) and not s.ws.audio
        assert s.ws.get("state.changed")[-1]["reason"] == "no_public_response"
    finally:
        await s.close()


async def test_changed_ax_target_during_inference():
    s = await session()
    try:
        s.observed = frame()
        current = frame()
        current.ax_elements[0].label = "Delete"
        s.frame = (current, b"new")
        result = await asyncio.wait_for(
            s.tool("mouse_click", '{"element_id":"e1","reason":"Send"}'), 1
        )
        assert "Changed AX target" in result and not s.ws.get("action.execute")
    finally:
        await s.close()


async def test_telemetry_hides_keys(caplog):
    caplog.set_level(logging.INFO, logger="opendive_daemon")
    s = await session(openrouter_api_key="fake-credential")
    try:
        s.voice.warm(True)
        await s.voice.loading
        s.voice.models["stt"].infer = AsyncMock(
            return_value=b"fake-credential sk-or-test-dummy"
        )
        await s.voice.transcribe(bytes(1024))
        await s.tool("speak", '{"text":"fake-credential sk-or-test-dummy"}')
        await wait_audio(s, 2)
        assert "whisper.final" in caplog.text and "[REDACTED]" in caplog.text
        assert "fake-credential" not in caplog.text and "sk-or-test" not in caplog.text
    finally:
        await s.close()

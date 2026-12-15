"""Exercise the receive path through mocked model streams and action acknowledgments."""

import asyncio
import json

import httpx
import pytest

from opendive_daemon.protocol import MIC, State
from opendive_daemon.state import uid

from .support import emit, session
from .test_harness import mock, sse, supply, tool

pytestmark = pytest.mark.anyio


async def start(**options):
    requests = []

    def handler(request):
        requests.append(json.loads(request.content))
        if requests[-1]["messages"][-1]["content"][0]["text"].startswith(
            "Observe the result"
        ):
            outcome = json.loads(requests[-1]["messages"][-2]["content"])
            reply = (
                tool(0, '{"text":"Unable to save."}', "speak")
                if outcome["status"] == "error"
                else tool(0, '{"summary":"Saved."}', "task_complete")
            )
            return httpx.Response(
                200,
                content=sse(reply) + sse(usage={"cost": 0.01}),
            )
        call = tool(
            0,
            '{"keys":["cmd","s"],"reason":"Save event","risk_level":"medium"}',
            "key_press",
        )
        return httpx.Response(200, content=sse(call) + sse(usage={"cost": 0.01}))

    s = await session(mock(handler), openrouter_api_key="test-key", **options)
    s.voice.warm(True)
    await s.voice.loading
    return s, requests


async def speak(s, *, moving=False):
    chunks = 11 if s.state in (State.ACTING, State.THINKING) else 6
    for i in range(chunks):
        await s.binary(MIC, int(i == chunks - 1), i, b"\x00\x10" * 512)
        if moving:
            await emit(s, "user.override", kind="mouse_move")


async def dispatch(s):
    await s.ws.wait("perception.request_frame")
    assert s.state == State.THINKING
    await supply(s)
    batch = await s.ws.wait("action.execute")
    assert batch["actions"][0]["tool"] == "key_press"
    assert s.state == State.ACTING
    assert not s.ws.get("safety.prompt")
    return batch["actions"][0]["action_id"]


async def finish(s, key, status):
    task = s.task
    await emit(
        s,
        "action.result",
        action_id=key,
        status=status,
        completed_count=int(status == "ok"),
        elapsed_ms=1,
    )
    await asyncio.wait_for(task, 2)
    assert s.state == State.LISTENING
    assert s.task is s.prompt is s.batch is None
    assert not s.voice.endpoint.audio and s.voice.reset_vad


@pytest.mark.parametrize("source", ["voice", "text"])
@pytest.mark.parametrize("takeover", ["mouse_move", "mouse_click", "pause"])
async def test_takeover_recovers_with_new_command(source, takeover):
    s, requests = await start()
    try:
        await emit(s, "user.text_input", text="open Calendar and check the window")
        old = await dispatch(s)
        previous = s.task
        if takeover == "pause":
            await emit(s, "session.pause", reason="tap")
        else:
            await emit(s, "user.override", kind=takeover)
        assert previous.cancelled() and s.ws.get("action.cancel_batch")
        assert (
            s.state == State.PAUSED_USER_TAKEOVER
            and s.task is s.prompt is s.batch is None
        )
        s.ws.events.clear()
        if source == "voice":
            recognizing = asyncio.Event()
            release = asyncio.Event()

            async def recognize(data):
                assert len(data) == 6144
                recognizing.set()
                await release.wait()
                return b"Create an event"

            s.voice.models["stt"].infer = recognize
            await speak(s, moving=True)
            await asyncio.wait_for(recognizing.wait(), 2)
            await emit(s, "user.override", kind="mouse_click")
            assert s.state == State.PAUSED_USER_TAKEOVER
            assert s.ws.get("audio.level")
            release.set()
        else:
            await emit(s, "user.text_input", text="Create an event")
        new = await dispatch(s)
        assert new != old and len(requests) == 2
        assert "Create an event" in str(requests[-1]["messages"][-1])
        assert s.ws.get("state.changed")[0]["previous"] == "PAUSED_USER_TAKEOVER"
        assert s.ws.get("state.changed")[0]["state"] == "THINKING"
        await emit(
            s,
            "action.result",
            action_id=old,
            status="ok",
            completed_count=1,
            elapsed_ms=1,
        )
        await emit(s, "user.confirmation_response", request_id=uid(), decision="deny")
        assert s.state == State.ACTING and not s.batch[-1].done()
        await finish(s, new, "aborted")
    finally:
        await s.close()


@pytest.mark.parametrize("status", ["ok", "aborted", "error", "blocked_guide_mode"])
async def test_voice_after_turn(status):
    s, requests = await start()
    try:

        async def recognize(data):
            return b"Next command"

        s.voice.models["stt"].infer = recognize
        await emit(s, "user.text_input", text="first")
        key = await dispatch(s)
        if status in ("ok", "error"):
            # Complete the model's follow-up after the post-action frame.
            s.ws.events.clear()
            task = s.task
            await emit(
                s,
                "action.result",
                action_id=key,
                status=status,
                completed_count=int(status == "ok"),
                error="event creation failed" if status == "error" else None,
                elapsed_ms=1,
            )
            await s.ws.wait("perception.request_frame")
            await supply(s)
            await asyncio.wait_for(task, 2)
            expected = "Saved." if status == "ok" else "Unable to save."
            assert any(m["text"] == expected for m in s.ws.get("transcript.append"))
            assert s.state == State.LISTENING and s.task is s.prompt is s.batch is None
        else:
            await finish(s, key, status)
        s.ws.events.clear()
        s.voice.playback_until = -float("inf")
        await speak(s)
        new = await dispatch(s)
        assert s.voice.models["vad"].inputs[0] == b""
        assert "Next command" in str(requests[-1]["messages"][-1])
        await finish(s, new, "aborted")
    finally:
        await s.close()


async def test_barge_in_preserves_utterance_that_cancelled_batch():
    s, requests = await start()
    try:

        async def recognize(data):
            assert len(data) == 15 * 1024
            return b"Use tomorrow instead"

        s.voice.models["stt"].infer = recognize
        await emit(s, "user.text_input", text="create event")
        await dispatch(s)
        s.ws.events.clear()
        for i in range(11):
            await s.binary(MIC, 0, i, bytes(1024))
        await s.ws.wait("action.cancel_batch")
        for i in range(11, 15):
            await s.binary(MIC, int(i == 14), i, bytes(1024))
        key = await dispatch(s)
        assert "Use tomorrow instead" in str(requests[-1]["messages"][-1])
        await finish(s, key, "aborted")
    finally:
        await s.close()


async def test_pause_respects_mute_spend_cap_and_kill():
    s, requests = await start(spend_cap_usd=0)
    try:

        async def recognize(data):
            return b"Create an event"

        s.voice.models["stt"].infer = recognize
        await emit(s, "user.override", kind="mouse_move")
        await emit(s, "session.config_update", mic_muted=True)
        await speak(s)
        assert s.voice.listener is None
        await emit(s, "session.config_update", mic_muted=False)
        await speak(s)
        async with asyncio.timeout(2):
            while not any(e["final"] for e in s.ws.get("audio.stt_transcript")):
                await asyncio.sleep(0.001)
        await emit(s, "user.text_input", text="create event")
        assert s.state == State.PAUSED_USER_TAKEOVER and s.task is None
        assert not requests and not s.ws.get("perception.request_frame")
        await emit(s, "user.override", kind="esc_esc")
        assert s.state == State.IDLE
        await speak(s)
        await emit(s, "user.text_input", text="still idle")
        assert s.voice.listener is None and not requests
    finally:
        await s.close()


async def test_esc_esc_during_action_stays_idle():
    s, requests = await start()
    try:
        await emit(s, "user.text_input", text="Create event")
        old = await dispatch(s)
        await emit(s, "user.override", kind="esc_esc")
        assert s.ws.get("action.cancel_batch")[-1]["reason"] == "session_stop"
        assert s.ws.get("overlay.command")[-1]["op"] == "clear"
        await emit(
            s,
            "action.result",
            action_id=old,
            status="ok",
            completed_count=1,
            elapsed_ms=2,
        )
        await speak(s)
        await emit(s, "user.text_input", text="ignored")
        assert len(requests) == 1 and s.state == State.IDLE
        assert s.prompt is s.batch is s.task is None
    finally:
        await s.close()


async def test_model_failure_then_text_recovery():
    calls = 0

    def handler(req):
        nonlocal calls
        calls += 1
        if calls == 1:
            return httpx.Response(503)
        return httpx.Response(
            200,
            content=sse(tool(0, '{"summary":"Recovered."}', "task_complete"))
            + sse(usage={"cost": 0.01}),
        )

    s = await session(mock(handler), openrouter_api_key="mock")
    try:
        for text in ("first", "second"):
            s.ws.events.clear()
            await emit(s, "user.text_input", text=text)
            await s.ws.wait("perception.request_frame")
            await supply(s)
            await asyncio.wait_for(s.task, 2)
            assert s.state == State.LISTENING and s.prompt is s.batch is s.task is None
        assert any(m["text"] == "Recovered." for m in s.ws.get("transcript.append"))
    finally:
        await s.close()

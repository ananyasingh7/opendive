import asyncio
import json
from unittest.mock import AsyncMock, Mock

import httpx
import pytest

from opendive_daemon.decisions import QUESTIONS, URL, Decisions
from opendive_daemon.voice import HEARD, clean_transcript

from .support import START, emit, session
from .test_observation import DONE, ack, response, scripted

pytestmark = pytest.mark.anyio


def decision(route="screen_gui", prob=0.5, insert=0.2):
    return httpx.Response(
        200,
        json={
            "answers": {
                "addressed_to_assistant": {"type": "noul", "noul": prob},
                "route": {"type": "choice", "choice": route},
                "needs_screen_context": {"type": "noul", "noul": 0.1},
                "insert_into_active_app": {"type": "noul", "noul": insert},
            },
            "usage": {"cost": 0.00001},
        },
    )


def client(handler):
    return httpx.AsyncClient(transport=httpx.MockTransport(handler))


async def start(handler, router=None, **flags):
    s = await session(router, openrouter_api_key="test", local_text_log=False)
    await emit(
        s,
        "session.start",
        **START,
        capabilities=["hermes_bridge", "turn_outcomes"],
        hermes_enabled=False,
        **flags,
    )
    await s.decisions.close()
    s.decisions.client = client(handler)
    return s


@pytest.mark.parametrize(
    ("gate", "p", "route"),
    [
        (True, 0.49, "ambient_rejected"),
        (True, 0.5, "screen_gui"),
        (False, 0.01, "screen_gui"),
    ],
)
async def test_single_call(gate, p, route, monkeypatch):
    seen = []
    monkeypatch.setenv("OPENDIVE_DECISION_MODEL", "google/gemini-decision-1")

    def reply(req):
        assert str(req.url) == URL and req.headers["Authorization"] == "Bearer test"
        body = json.loads(req.content)
        seen.append(body)
        assert body["model"] == "google/gemini-decision-1"
        assert set(body["questions"]) == set(QUESTIONS) - (
            {"addressed_to_assistant"} if not gate else set()
        )
        assert req.extensions["timeout"]["read"] == 0.4
        return decision(prob=p)

    d = Decisions(client=client(reply))
    recorder = Mock()
    state = {"utterance": "scroll down", "active_hermes_jobs": []}
    r = await d.decide("test", state, gate=gate, recorder=recorder)
    assert len(seen) == 1 and json.loads(seen[0]["state"]) == state
    assert r.route == route and not r.fallback_used and r.cost == 0.00001
    assert recorder.event.call_args.kwargs["route"] == route
    await d.close()


@pytest.mark.parametrize(
    "case", ["timeout", "unknown", "invalid", "offline", "key", "429"]
)
async def test_fail_closed(case):
    async def handler(req):
        if case == "timeout":
            await asyncio.sleep(10)
        if case == "key":
            pytest.fail("missing key must skip HTTP")
        if case == "offline":
            raise httpx.ConnectError("offline")
        if case == "429":
            return httpx.Response(429)
        return decision("other") if case == "unknown" else decision(insert=True)

    d = Decisions(client=client(handler), timeout=0.005)
    async with asyncio.timeout(0.2):
        for gate in [True, False]:
            r = await d.decide(
                "" if case == "key" else "test",
                {"utterance": "open Notes", "active_hermes_jobs": []},
                gate=gate,
                recorder=Mock(),
            )
            assert r.fallback_used and r.route == (
                "ambient_rejected" if gate else "screen_gui"
            )
    await d.close()


@pytest.mark.parametrize("stop", ["Stop!", "cancel", "Never mind.", "halt", "Quiet"])
async def test_ambient_never_interrupts_but_stop_does(stop):
    s = await start(lambda req: decision(prob=0.1))
    try:
        await s.utterance("Open Notes")
        action = await s.ws.wait("action.execute")
        turn = s.task
        await s.utterance("open Safari", hands_free=True)
        await s.routing
        assert s.task is turn and not turn.done()
        assert not s.ws.get("action.cancel_batch")
        assert len(s.ws.get("action.execute")) == 1
        await s.utterance(stop, hands_free=True)
        assert turn.done() and s.locked_out
        assert s.ws.get("action.cancel_batch")[0]["batch_id"] == action["batch_id"]
        assert s.ws.get("state.changed")[-1]["lockout_until_ms"]
    finally:
        await s.close()


async def test_presence_and_local_fast_path():
    s = await start(lambda req: pytest.fail("unexpected routing"))
    try:
        await emit(s, "presence.update", screen_locked=True, hid_idle_s=150)
        await emit(s, "presence.update", display_asleep=False)
        await s.utterance("Open Notes")
        assert s.presence.screen_locked and not s.task
        await emit(
            s, "presence.update", screen_locked=False, listening_window_expired=True
        )
        await s.utterance("Open Notes", hands_free=True)
        assert not s.task
        await s.utterance("Hey OpenDive, open Notes", hands_free=True)
        task = s.task
        await ack(s, await s.ws.wait("action.execute"))
        await task
        assert s.ws.get("turn.outcome")[-1]["route"] == "instant"
    finally:
        await s.close()


async def test_quick_answer_no_screenshot():
    router, requests = scripted(response(DONE))
    s = await start(lambda req: decision("quick_answer"), router)
    try:
        await s.utterance("what is 2 plus 2")
        await s.routing
        outcome = await s.ws.wait("turn.outcome")
        assert outcome["route"] == "quick_answer" and outcome["code"] == "ok"
        assert not s.ws.get("perception.request_frame") and "image_url" not in str(
            requests
        )
    finally:
        await s.close()


async def test_heard_floor_and_tags():
    assert clean_transcript("[BLANK_AUDIO] (coughing) ♪") == ""
    assert clean_transcript("♪ open [music] Notes") == "open Notes"
    s = await start(lambda req: pytest.fail("noise"))
    try:
        s.voice.models["stt"].infer = AsyncMock()
        await s.voice.transcribe(bytes(1024), signal=(HEARD / 2, 100, 0.95))
        s.voice.models["stt"].infer.assert_not_called()
        assert not s.routing
    finally:
        await s.close()


async def test_pending_router_cannot_wake_after_takeover():
    started = asyncio.Event()

    async def delayed(req):
        started.set()
        await asyncio.sleep(1)
        return decision()

    s = await start(delayed)
    try:
        await s.utterance("open Notes", hands_free=True)
        routing = s.routing
        await started.wait()
        await emit(s, "user.override", kind="mouse_move")
        await asyncio.gather(routing, return_exceptions=True)
        assert s.locked_out and not s.task and not s.ws.get("action.execute")
    finally:
        await s.close()


async def test_hands_free_onset_and_final_only(monkeypatch):
    import struct

    s = await start(lambda r: decision(prob=0.01))
    try:
        s.voice.warm(True)
        await s.voice.loading
        s.voice.models["vad"].infer = AsyncMock(return_value=struct.pack("!f", 0.49))
        await s.utterance("Open Notes")
        await s.ws.wait("action.execute")
        task = s.task
        for i in range(16):
            await s.binary(1, 0, i, b"\x00\x10" * 512)
        await asyncio.sleep(0.02)
        assert not s.voice.endpoint.audio
        s.voice.models["vad"].infer.return_value = struct.pack("!f", 0.51)
        for i in range(16, 30):
            await s.binary(1, 0, i, b"\x00\x10" * 512)
        await s.ws.wait("audio.stt_transcript")
        assert s.voice.endpoint.audio and s.task is task and not task.done()
        assert not s.ws.get("action.cancel_batch")
    finally:
        await s.close()

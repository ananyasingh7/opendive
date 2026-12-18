"""Terminal IPC is complete and idempotent even across transport and takeover races."""

import asyncio
import ssl
from unittest.mock import AsyncMock

import httpx
import pytest

from opendive_daemon import state
from opendive_daemon.outcomes import FAILURES, Outcome
from opendive_daemon.state import uid

from .support import START, emit, session
from .test_harness import mock
from .test_observation import CLICK, DONE, ack, capture, response, scripted

pytestmark = pytest.mark.anyio


async def start(router, **cfg):
    s = await session(router, openrouter_api_key="secret-credential", **cfg)
    await emit(s, "session.start", **START, capabilities=["turn_outcomes"])
    return s


def assert_terminal(s, code):
    [out] = s.ws.get("turn.outcome")
    change = s.ws.get("state.changed")[-1]
    assert out["code"] == code
    assert (
        out["message"] == change["message"] == s.ws.get("transcript.append")[-1]["text"]
    )
    assert change["needs_input"] == (out["status"] == "needs_input")
    assert "secret-credential" not in str(s.ws.events)
    return out


@pytest.mark.parametrize("reason", FAILURES)
async def test_one_terminal_payload(reason):
    turn = Outcome(uid())
    result = turn.finish(reason, 1, ())
    assert result.message and result.code == FAILURES[reason][0]
    assert not turn.finish(reason, 1, ())


@pytest.mark.parametrize("err", [ssl.SSLError, OSError, httpx.ReadError])
@pytest.mark.parametrize("recover", [False, True])
async def test_transport_retry_once(err, recover):
    calls = []

    def handler(req):
        calls.append(req)
        if len(calls) == 1 or not recover:
            raise err("secret-credential")
        return httpx.Response(200, content=response(DONE))

    s = await start(mock(handler), tts_enabled=False)
    try:
        await s.utterance("Check the window")
        task = s.task
        await capture(s, 1)
        await task
        assert len(calls) == 2
        assert_terminal(s, "ok" if recover else "network_error")
        assert not s.ws.audio
    finally:
        await s.close()


async def test_interrupted_stream_never_redispatches():
    class Broken(httpx.AsyncByteStream):
        async def __aiter__(self):
            yield response(CLICK).split(b"data: [DONE]")[0]
            raise ssl.SSLError()

    calls = []

    def handle(req):
        calls.append(req)
        if len(calls) == 1:
            return httpx.Response(200, stream=Broken())
        return httpx.Response(200, content=response(DONE))

    s = await start(mock(handle))
    try:
        await s.utterance("Check the window")
        task = s.task
        await capture(s, 1)
        await ack(s, await s.ws.wait("action.execute"))
        await capture(s, 2)
        await task
        assert len(calls) == 2 and len(s.ws.get("action.execute")) == 1
        assert_terminal(s, "ok")
    finally:
        await s.close()


@pytest.mark.parametrize("why", ["barge_in", "mouse_move", "stop_button"])
async def test_immediate_cancel_is_visible_and_silent(why):
    s = await start(scripted(response(CLICK))[0])
    try:
        s.voice.warm(True)
        await s.voice.loading
        await s.utterance("Check the window")
        await capture(s, 1)
        await s.ws.wait("action.execute")
        if why == "barge_in":
            await s.barge()
        else:
            await emit(s, "user.override", kind=why)
        assert_terminal(s, "barge_in" if why == "barge_in" else "user_override")
        assert s.ws.get("action.cancel_batch")
        assert not s.ws.audio and not s.voice.speaker
    finally:
        await s.close()


@pytest.mark.parametrize(
    "kind",
    [
        "question",
        "cap",
        "unexpected",
        "instant",
        "deadline",
        "no_frame",
        "unauthorized",
    ],
)
async def test_terminal_paths(kind, monkeypatch):
    router = scripted(response(("speak", {"text": "Which document?"})))[0]
    if kind == "unauthorized":
        router = mock(lambda _: httpx.Response(401))
    s = await start(router, spend_cap_usd=0 if kind == "cap" else None)
    try:
        if kind == "unexpected":
            s.run_turn = AsyncMock(side_effect=ArithmeticError("secret-credential"))
        if kind == "deadline":
            monkeypatch.setattr(state, "TURN_SECONDS", 0.02)
        if kind == "no_frame":
            monkeypatch.setattr(state, "FRAME_TIMEOUT", 0.01)
        await s.utterance("scroll down" if kind == "instant" else "Check my work")
        task = s.task
        if kind in {"question", "unauthorized"}:
            await capture(s, 1)
        if kind == "instant":
            await ack(s, await s.ws.wait("action.execute"))
        if task:
            await asyncio.wait_for(task, 1)
        assert_terminal(
            s,
            {
                "question": "needs_input",
                "cap": "spend_cap",
                "unexpected": "unexpected_error",
                "instant": "ok",
                "deadline": "no_progress",
                "no_frame": "missing_frame",
                "unauthorized": "model_error",
            }[kind],
        )
    finally:
        await s.close()


async def test_legacy_and_new_goal_isolation():
    router, requests = scripted(response(DONE), response(DONE))
    s = await session(router, openrouter_api_key="mock")
    try:
        for goal in ("Build a US map", "Build a clock"):
            s.ws.events.clear()
            await s.utterance(goal)
            task = s.task
            await capture(s, 1)
            await task
            assert not s.ws.get("turn.outcome")
            assert "message" not in s.ws.get("state.changed")[-1]
        assert "US map" not in str(requests[-1])
    finally:
        await s.close()


async def test_retry_replaces_production_pool(monkeypatch):
    def fail(req):
        raise ssl.SSLError("connection lost")

    router = mock(fail)
    original = router.client
    replacement = httpx.AsyncClient(
        transport=httpx.MockTransport(
            lambda req: httpx.Response(200, content=response(DONE))
        )
    )
    s = await start(router)
    try:
        monkeypatch.setattr(router, "network_client", True)
        monkeypatch.setattr(router, "new_client", lambda: replacement)
        await s.utterance("Check this window")
        task = s.task
        await capture(s, 1)
        await task
        assert_terminal(s, "ok")
        assert original.is_closed and router.client is replacement
    finally:
        await s.close()


async def test_barge_during_terminal_publish_preserves_outcome(monkeypatch):
    s = await start(scripted(response(DONE))[0])
    entered, release = asyncio.Event(), asyncio.Event()
    send = s.send

    async def hold(event, **payload):
        if event == "turn.outcome":
            entered.set()
            await release.wait()
        await send(event, **payload)

    monkeypatch.setattr(s, "send", hold)
    try:
        await s.utterance("Check my window")
        await capture(s, 1)
        await asyncio.wait_for(entered.wait(), 1)
        interrupt = asyncio.create_task(s.barge())
        await asyncio.sleep(0)
        release.set()
        await asyncio.wait_for(interrupt, 1)
        assert_terminal(s, "ok")
        assert not s.voice.speaker
    finally:
        release.set()
        await s.close()


async def test_model_failure_after_input_reports_accepted_action():
    responses = iter(
        [httpx.Response(200, content=response(CLICK)), httpx.Response(403)]
    )
    s = await start(mock(lambda req: next(responses)))
    try:
        await s.utterance("Check my work")
        task = s.task
        await capture(s, 1)
        await ack(s, await s.ws.wait("action.execute"))
        await capture(s, 2)
        await task
        out = assert_terminal(s, "model_error")
        assert "accepted 1 input" in out["message"] and "unverified" in out["message"]
    finally:
        await s.close()

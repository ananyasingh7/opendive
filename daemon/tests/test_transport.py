import asyncio
import json

import httpx
import pytest

from opendive_daemon import harness
from opendive_daemon.protocol import Settings

from .support import session
from .test_harness import mock, sse, tool


@pytest.mark.anyio
@pytest.mark.parametrize("stall", [True, False])
async def test_terminal_tail_is_drained_bounded_and_never_executed(stall, monkeypatch):
    monkeypatch.setattr(harness, "DRAIN_TIMEOUT", 0.02)

    class Tail(httpx.AsyncByteStream):
        drained = closed = False

        async def __aiter__(self):
            yield sse(usage={"cost": 0}) + b"data: [DONE]\n\n"
            if stall:
                await asyncio.Event().wait()
            yield sse(tool(0, "{}", "wait"))
            self.drained = True

        async def aclose(self):
            self.closed = True

    stream = Tail()

    def respond(req):
        assert req.headers["content-type"] == "application/json"
        assert json.loads(req.content)["stream"]
        return httpx.Response(200, stream=stream)

    router = mock(respond)
    try:
        async with asyncio.timeout(1):
            assert [k async for k, _ in router.stream(Settings(), [])] == ["usage"]
        assert stream.closed and stream.drained != stall
    finally:
        await router.close()


@pytest.mark.anyio
async def test_session_warms_in_background(monkeypatch):
    started = asyncio.Event()

    async def warm(self):
        started.set()
        await asyncio.Event().wait()

    monkeypatch.setattr(harness.Router, "preconnect", warm)
    s = await session(openrouter_api_key="fixture")
    await asyncio.wait_for(started.wait(), 1)
    await s.close()
    assert s.router.warmup.cancelled()


def test_fallback_serialization(monkeypatch):
    body = harness.request(Settings(), [{"content": "héllo"}])
    fast = harness.serialize(body)
    monkeypatch.setattr(harness, "orjson", None)
    assert harness.serialize(body) == fast

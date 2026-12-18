"""Real SSE parser, ordered dispatch queue and ACKs with an in-memory socket."""

import asyncio
import json

import httpx
import pytest

from opendive_daemon.batch import Scanner
from opendive_daemon.protocol import State
from opendive_daemon.state import uid

from .support import START, emit, session
from .test_harness import mock, sse, tool
from .test_observation import DONE, ack, nth, response, tool_results
from .test_v11 import pair

TEXT = 'braces }], {"actions":[ and escaped \\"quotes"\\\n☕'
PASTE = {"tool": "type_text", "args": {"text": TEXT, "reason": "Fill field"}}
KEY = {"tool": "key_press", "args": {"keys": ["return"], "reason": "Confirm"}}
CLICK = {"tool": "mouse_click", "args": {"element_id": "e1", "reason": "Select field"}}
PREFIX = '{"stop_on_ui_change":false,"actions":['


def test_scanner_every_boundary():
    raw = PREFIX + json.dumps([CLICK, PASTE, KEY], ensure_ascii=False)[1:] + "}"
    scanner = Scanner()
    parts = []
    for i in range(1, len(raw) + 1):
        parts.extend(scanner.scan("a", raw[:i]))
    assert [p.action for p in parts] == [CLICK, PASTE, KEY]
    assert all(p.id == "a" and not p.stop for p in parts)
    assert not list(scanner.scan("a", raw))


@pytest.mark.parametrize(
    "prefix",
    [
        '{"extra":{"actions":[',
        '{"actions":[],"actions":[',
        '{"stop_on_ui_change":"no","actions":[',
        '{"actions":[,',
        '{"other":[',
        '{"actions":[{"tool":"key_press","tool":"mouse_click"}',
    ],
)
def test_reject_bad_prefix(prefix):
    with pytest.raises(ValueError):
        list(Scanner().scan("key", prefix + json.dumps(CLICK)))


class Split(httpx.AsyncByteStream):
    def __init__(self, *tail, parallel=False, broken=False):
        self.tail = tail
        self.release = asyncio.Event()
        self.waiting = asyncio.Event()
        self.closed = asyncio.Event()
        self.parallel = parallel
        self.broken = broken

    async def __aiter__(self):
        yield sse(tool(0, PREFIX + json.dumps(CLICK), "batch_actions"))
        self.waiting.set()
        await self.release.wait()
        if self.broken:
            yield sse(tool(0, ',{"tool":"type_text"'))
            return
        if self.parallel:
            yield sse(tool(1, json.dumps({"summary": "Early."}), "task_complete"))
        for item in self.tail:
            text = "," + json.dumps(item, ensure_ascii=False)
            # Split even inside escapes and quotes.
            for i in range(0, len(text), 4):
                yield sse(tool(0, text[i : i + 4]))
        yield sse(tool(0, "]}"))
        yield sse(usage={"cost": 0.001})
        yield b"data: [DONE]\n\n"

    async def aclose(self):
        self.closed.set()


async def begin(stream, mode="act", budget=0):
    requests = []

    def handler(req):
        requests.append(json.loads(req.content))
        if len(requests) == 1:
            return httpx.Response(200, stream=stream)
        return httpx.Response(200, content=response(DONE))

    s = await session(mock(handler), openrouter_api_key="mock")
    await emit(
        s,
        "session.start",
        **(START | {"mode": mode}),
        capabilities=["post_action_push"],
    )
    await s.utterance("Fill the form and confirm")
    s.progress.dispatched = budget
    await nth(s, "perception.request_frame", 1)
    await pair(s, "on_demand")
    return s, requests


async def pushed(s, b):
    await pair(
        s, batch_id=b["batch_id"], observation_id=b["capture_after"]["observation_id"]
    )


@pytest.mark.anyio
async def test_early_dispatch_order_correlation_and_no_replay():
    stream = Split(PASTE, KEY, parallel=True)
    s, requests = await begin(stream)
    try:
        task = s.task
        first = await nth(s, "action.execute", 1)
        await asyncio.wait_for(stream.waiting.wait(), 1)
        assert not stream.release.is_set()
        assert first["actions"][0]["tool"] == "mouse_click"
        stream.release.set()
        await asyncio.wait_for(stream.closed.wait(), 1)
        assert len(s.ws.get("action.execute")) == 1
        await ack(s, first)
        second = await nth(s, "action.execute", 2)
        assert second["actions"][0]["args"]["text"] == TEXT
        await ack(s, first)
        await emit(
            s,
            "action.result",
            action_id=second["actions"][0]["action_id"],
            batch_id=uid(),
            status="ok",
            completed_count=1,
            elapsed_ms=1,
        )
        assert len(s.ws.get("action.execute")) == 2 and not s.batch[-1].done()
        await ack(s, second)
        third = await nth(s, "action.execute", 3)
        assert third["actions"][0]["tool"] == "key_press"
        await ack(s, third)
        await pushed(s, first)
        await pushed(s, second)
        assert not s.push.ready.is_set()
        await pushed(s, third)
        await asyncio.wait_for(task, 1)
        wire = s.ws.get("action.execute")
        assert len(wire) == len({b["batch_id"] for b in wire}) == 3
        assert all(not b["stop_on_ui_change"] and len(b["actions"]) == 1 for b in wire)
        assert len(requests) == 2
        results = tool_results(requests[1])
        assert [r["tool_call_id"] for r in results] == ["call-0", "call-1"]
        summary = json.loads(results[0]["content"])
        assert summary["completed_count"] == 3
        assert [r["batch_id"] for r in summary["results"]] == [
            b["batch_id"] for b in wire
        ]
        assert "Deferred" in results[1]["content"]
        assert s.state == State.LISTENING
    finally:
        await s.close()


@pytest.mark.anyio
@pytest.mark.parametrize(
    "refusal",
    [
        {"tool": "key_press", "args": {"keys": ["cmd", "m"], "reason": "Hide"}},
        {"tool": "key_press", "args": {"keys": ["cmd", "q"], "reason": "Quit"}},
        {"tool": "key_press", "args": {"keys": ["a", "b"], "reason": "Type"}},
        {"tool": "mouse_click", "args": {"x": -1, "y": 5, "reason": "Bad position"}},
        {
            "tool": "key_press",
            "args": {"keys": ["right"], "repeat": 18, "reason": "Over budget"},
        },
        {"tool": "mouse_click", "args": {"element_id": "e8", "reason": "Stale"}},
    ],
)
async def test_mid_batch_refusal_stops_even_buffered_suffix(refusal):
    stream = Split(refusal, PASTE)
    s, requests = await begin(stream)
    try:
        task = s.task
        b = await nth(s, "action.execute", 1)
        stream.release.set()
        await ack(s, b)
        await pushed(s, b)
        await asyncio.wait_for(task, 1)
        assert stream.closed.is_set() and len(s.ws.get("action.execute")) == 1
        summary = json.loads(tool_results(requests[1])[0]["content"])
        assert summary["completed_count"] == 1 and summary["error"]
        assert summary["status"] == "error"
    finally:
        await s.close()


@pytest.mark.anyio
@pytest.mark.parametrize(
    "status,error", [("error", "field locked"), ("ok", "stopped_on_ui_change")]
)
async def test_native_refusal_closes_producer_without_waiting_for_next_delta(
    status, error
):
    stream = Split(PASTE)
    s, requests = await begin(stream)
    try:
        task = s.task
        b = await nth(s, "action.execute", 1)
        await ack(s, b, status, error, int(status == "ok"))
        await pushed(s, b)
        await asyncio.wait_for(task, 1)
        assert stream.closed.is_set() and not stream.release.is_set()
        assert json.loads(tool_results(requests[1])[0]["content"])["error"] == error
        assert len(s.ws.get("action.execute")) == 1
    finally:
        await s.close()


@pytest.mark.anyio
async def test_override_cancels_inflight_only_and_drops_tail():
    stream = Split(PASTE, KEY)
    s, _ = await begin(stream)
    try:
        first = await nth(s, "action.execute", 1)
        stream.release.set()
        await ack(s, first)
        second = await nth(s, "action.execute", 2)
        await emit(s, "user.override", kind="mouse_move")
        await ack(s, second)
        assert s.ws.get("action.cancel_batch") == [
            {"batch_id": second["batch_id"], "reason": "user_override"}
        ]
        assert s.state == State.PAUSED_USER_TAKEOVER and s.batch is None
        assert len(s.ws.get("action.execute")) == 2
    finally:
        await s.close()


@pytest.mark.anyio
async def test_guide_never_dispatches_even_first_item():
    stream = Split(PASTE)
    s, _ = await begin(stream, mode="guide")
    try:
        await asyncio.wait_for(stream.closed.wait(), 1)
        assert not s.ws.get("action.execute")
    finally:
        await s.close()


@pytest.mark.anyio
async def test_truncated_suffix_preserves_completed_prefix():
    stream = Split(broken=True)
    s, requests = await begin(stream)
    try:
        task = s.task
        b = await nth(s, "action.execute", 1)
        await ack(s, b)
        await pushed(s, b)
        stream.release.set()
        await asyncio.wait_for(task, 1)
        summary = json.loads(tool_results(requests[1])[0]["content"])
        assert summary["completed_count"] == 1 and "interrupted" in summary["error"]
        assert len(s.ws.get("action.execute")) == 1
    finally:
        await s.close()


@pytest.mark.anyio
async def test_budget_exhausted_between_steps():
    stream = Split(PASTE)
    s, requests = await begin(stream, budget=17)
    try:
        task = s.task
        b = await nth(s, "action.execute", 1)
        await ack(s, b)
        await pushed(s, b)
        stream.release.set()
        await asyncio.wait_for(task, 1)
        assert len(requests) == 2 and len(s.ws.get("action.execute")) == 1
        assert [t["function"]["name"] for t in requests[-1]["tools"]] == ["review"]
        assert s.ws.get("state.changed")[-1]["reason"] == "action_limit"
    finally:
        await s.close()


@pytest.mark.anyio
@pytest.mark.parametrize(
    "tail", ['],"extra":1}', '],"stop_on_ui_change":true}', '],"actions":[]}']
)
async def test_invalid_trailing_metadata_cannot_replay_prefix(tail):
    class Invalid(Split):
        async def __aiter__(self):
            yield sse(tool(0, PREFIX + json.dumps(CLICK), "batch_actions"))
            yield sse(tool(0, "," + json.dumps(KEY) + tail))

    s, requests = await begin(Invalid())
    try:
        task = s.task
        b = await nth(s, "action.execute", 1)
        await ack(s, b)
        await pushed(s, b)
        await asyncio.wait_for(task, 1)
        summary = json.loads(tool_results(requests[1])[0]["content"])
        assert summary["status"] == "error" and summary["completed_count"] == 1
        assert len(s.ws.get("action.execute")) == 1
    finally:
        await s.close()


@pytest.mark.anyio
async def test_empty_tool_delta_after_batch_does_not_restart_scanner():
    class EmptyDelta(Split):
        async def __aiter__(self):
            yield sse(tool(0, PREFIX + json.dumps(CLICK), "batch_actions"))
            yield sse(tool(0, "]}"))
            yield sse(tool(0, ""))
            yield sse(tool(1, json.dumps({"summary": "Deferred."}), "task_complete"))
            yield sse(usage={"cost": 0.001})

    s, requests = await begin(EmptyDelta())
    try:
        task = s.task
        b = await nth(s, "action.execute", 1)
        await ack(s, b)
        await pushed(s, b)
        await asyncio.wait_for(task, 1)
        assert len(s.ws.get("action.execute")) == 1
        assert len(tool_results(requests[1])) == 2
    finally:
        await s.close()

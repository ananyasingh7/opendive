import asyncio
import json

import httpx
import pytest

from opendive_daemon.harness import Context, Router, request
from opendive_daemon.protocol import MODEL, Settings, State, screen, unpack

from .support import emit, frame, session


@pytest.mark.anyio
async def test_context():
    c = Context()
    for n in range(21):
        await c.add(
            "goal" if not n else f"instruction {n}", (frame(), b"image"), "clicked"
        )
        if n == 11:
            assert sum(bool(t.image) for t in c.turns) == 1
            assert "Frame #1 omitted" in c.turns[0].placeholder
    assert len(c.turns) == 12 and len(c.summary) == 9
    assert c.goal == "instruction 20" and c.turns[0].text.startswith("instruction 9")
    msg = c.messages(Settings(mode="guide"), {"key": "button"})
    assert str(msg).count("data:image") == 1
    assert str(msg).count("AX:") == 1
    tail = msg[-1]["content"][-1]["text"]
    assert tail.startswith("<session_state>") and tail.endswith("</session_state>")
    assert '"active_goal": "instruction 20"' in tail
    assert all(x in tail for x in ["button", "guide", "constraints"])
    assert "<session_state>" not in str(msg[:-1])
    assert "request_confirmation" not in str(msg)
    assert "risk gates" not in tail


def test_profiles():
    normal = request(Settings(), [])
    assert normal["model"] == MODEL and normal["provider"] == {
        "sort": "latency",
        "require_parameters": True,
    }
    assert normal["reasoning"] == {"enabled": False}
    assert len(normal["tools"]) == 11
    assert "risk_level" not in str(normal["tools"])
    assert "request_confirmation" not in str(normal["tools"])
    fast = request(Settings(mode="guide", speed="fastest", zdr_only=True), [])
    assert fast["provider"]["zdr"] and fast["reasoning"] == {"enabled": False}
    assert all(
        t["function"]["name"] not in ("mouse_click", "batch_actions")
        for t in fast["tools"]
    )


def sse(delta=None, **kw):
    obj = dict(id="gen-1", choices=[{"delta": delta}] if delta else [], **kw)
    return ("data: " + json.dumps(obj) + "\n\n").encode()


def tool(index, args, name=None):
    item = {"index": index, "function": {"arguments": args}}
    if name:
        item["function"]["name"] = name
        item["id"] = "call-" + str(index)
    return {"tool_calls": [item]}


class Stream(httpx.AsyncByteStream):
    def __init__(self):
        self.done = asyncio.Event()
        self.closed = False

    async def __aiter__(self):
        yield b": comment\n\n"
        yield sse(tool(0, '{"app_name":"Sa', "focus_app"))
        yield sse(tool(1, '{"text":"he', "speak"))
        yield sse(tool(0, 'fari","reason":"open"}'))
        await self.done.wait()
        yield sse(tool(1, 'llo"}'))
        yield sse(
            usage={
                "prompt_tokens": 8,
                "completion_tokens": 2,
                "prompt_tokens_details": {"cached_tokens": 3},
                "cost": 0.01,
            }
        )
        yield b"data: [DONE]\n\n"

    async def aclose(self):
        self.closed = True


def mock(handler):
    return Router(httpx.AsyncClient(transport=httpx.MockTransport(handler)))


async def supply(s):
    m = frame(trigger="on_demand")
    await s.handle("perception.frame_meta", m)
    await s.binary(*unpack(screen(0, m.frame_id, b"image")))


@pytest.mark.anyio
async def test_dispatch_before_stream_end_and_followup():
    stream = Stream()
    requests = []

    def handler(req):
        assert req.headers["Authorization"] == "Bearer test-key"
        assert req.headers["X-Title"] == "OpenDive"
        requests.append(json.loads(req.content))
        if len(requests) == 1:
            return httpx.Response(200, stream=stream)
        return httpx.Response(
            200,
            content=sse(tool(0, '{"summary":"Done."}', "task_complete"))
            + sse(usage={"cost": 0.02}),
        )

    s = await session(mock(handler), openrouter_api_key="test-key")
    await emit(s, "user.text_input", text="open")
    assert await s.ws.wait("perception.request_frame") == {
        "reason": "turn_start",
        "max_edge": 1024,
        "quality": 65,
    }
    await supply(s)
    batch = await s.ws.wait("action.execute")
    assert not stream.done.is_set()
    assert batch["actions"][0]["args"] == {"app_name": "Safari"}
    await emit(
        s,
        "action.result",
        batch_id=batch["batch_id"],
        action_id=batch["actions"][0]["action_id"],
        completed_count=1,
        status="ok",
        elapsed_ms=12,
    )
    stream.done.set()
    async with asyncio.timeout(2):
        while len(s.ws.get("perception.request_frame")) < 2:
            await asyncio.sleep(0.01)
    assert s.ws.get("perception.request_frame")[-1]["reason"] == "post_action"
    await supply(s)
    await asyncio.wait_for(s.task, 2)
    assert s.state == State.LISTENING and stream.closed
    assert [m["role"] for m in requests[-1]["messages"]] == [
        "system",
        "user",
        "assistant",
        "tool",
        "tool",
        "user",
    ]
    totals = s.router.totals
    assert (
        totals.prompt_tokens,
        totals.completion_tokens,
        totals.cached_tokens,
        totals.session_cost_usd,
    ) == (8, 2, 3, 0.03)
    await s.close()


@pytest.mark.anyio
@pytest.mark.parametrize(
    "event,params,target",
    [
        ("user.override", {"kind": "mouse_click"}, State.PAUSED_USER_TAKEOVER),
        ("session.config_update", {"mode": "guide"}, State.LISTENING),
        ("session.stop", {"reason": "stop"}, State.IDLE),
        ("barge", {}, State.LISTENING),
    ],
)
async def test_abort(event, params, target):
    stream = Stream()
    s = await session(
        mock(lambda req: httpx.Response(200, stream=stream)), openrouter_api_key="key"
    )
    await s.utterance("open")
    await s.ws.wait("perception.request_frame")
    await supply(s)
    batch = await s.ws.wait("action.execute")
    task = s.task
    if event == "barge":
        await s.barge()
    else:
        await emit(s, event, **params)
    assert task.cancelled() and stream.closed and s.state == target
    assert s.ws.get("action.cancel_batch")[-1]["batch_id"] == batch["batch_id"]
    assert s.ws.get("audio.stop_playback")
    await s.close()


@pytest.mark.anyio
async def test_fallback_and_cap():
    def handler(req):
        if req.method == "GET":
            assert req.url.params["id"] == "gen-1"
            return httpx.Response(200, json={"data": {"total_cost": 0.4}})
        return httpx.Response(
            200, content=sse({"content": "Hello"}) + sse(usage={"prompt_tokens": 20})
        )

    s = await session(mock(handler), spend_cap_usd=0.4, openrouter_api_key="key")
    await s.utterance("test")
    await s.ws.wait("perception.request_frame")
    await supply(s)
    await s.task
    assert s.state == State.PAUSED_USER_TAKEOVER
    await emit(s, "session.resume", reason="tap")
    assert s.capped() and s.state == State.PAUSED_USER_TAKEOVER
    await emit(s, "session.config_update", spend_cap_usd=0.9)
    await emit(s, "session.resume", reason="tap")
    assert s.state == State.LISTENING and not s.capped()
    await s.close()


@pytest.mark.anyio
async def test_private_log(monkeypatch, tmp_path):
    monkeypatch.setenv("HOME", str(tmp_path))
    s = await session(openrouter_api_key="secret", local_text_log=False)
    await s.entry("user", "off-only-text")
    assert not list(tmp_path.rglob("*.jsonl"))
    await emit(s, "session.config_update", local_text_log=True)
    for text in ("hello", "secret", "[SECURE_FIELD]", "data:image/webp;base64,test"):
        await s.entry("user", text)
    await s.close()
    [file] = tmp_path.rglob("daemon.jsonl")
    logs = file.read_text()
    assert "hello" in logs and "<redacted>" in logs
    assert all(v not in logs for v in ("off-only-text", "secret", "data:image"))
    assert file.stat().st_mode & 0o777 == 0o600


@pytest.mark.anyio
async def test_telemetry_during_action():
    content = sse(tool(0, '{"element_id":"e1","reason":"Send"}', "mouse_click")) + sse(
        usage={"cost": 0.3}
    )
    s = await session(
        mock(lambda req: httpx.Response(200, content=content)),
        openrouter_api_key="test",
    )
    await s.utterance("submit")
    await s.ws.wait("perception.request_frame")
    await supply(s)
    batch = await s.ws.wait("action.execute")
    async with asyncio.timeout(1):
        while s.router.totals.session_cost_usd != 0.3:
            await asyncio.sleep(0.001)
    assert s.state == State.ACTING and not s.ws.get("safety.prompt")
    await emit(
        s,
        "action.result",
        action_id=batch["actions"][0]["action_id"],
        status="aborted",
        completed_count=0,
        elapsed_ms=12,
    )
    await s.task
    assert s.state == State.LISTENING and s.prompt is s.batch is s.task is None
    await s.close()

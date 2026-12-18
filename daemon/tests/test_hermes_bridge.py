import asyncio
import json
from unittest.mock import AsyncMock

import httpx
import pytest

from opendive_daemon.harness import Router
from opendive_daemon.hermes_client import HermesClient, loopback
from opendive_daemon.tools import catalog

from .support import START, emit, frame, session
from .test_decisions import client, decision
from .test_observation import DONE, ack, nth, response, scripted

pytestmark = pytest.mark.anyio


class Gateway:
    def __init__(self):
        self.calls = []
        self.finish = asyncio.Event()
        self.retry = False
        self.cancelled = False
        self.offline = False
        self.unsafe = False
        self.reconnect = False

    def paths(self):
        return [r.url.path for r in self.calls]

    async def __call__(self, req):
        self.calls.append(req)
        path = req.url.path
        if self.offline:
            raise httpx.ConnectError("offline")
        if path == "/v1/capabilities":
            return httpx.Response(200, json={"model": "profile/default"})
        if path == "/v1/toolsets":
            return httpx.Response(
                200, json={"data": [{"name": "computer_use", "enabled": self.unsafe}]}
            )
        if path == "/v1/runs":
            if self.retry:
                self.retry = False
                raise httpx.ReadError("lost")
            return httpx.Response(202, json={"run_id": "run_123"})
        if path == "/v1/runs/run_123/events":
            sse = ': keepalive\n\nid: 1\ndata: {"event":"tool.started","tool":"web_search","seq":1}\n\n'
            if not self.reconnect:
                await self.finish.wait()
                sse += (
                    "event: run.cancelled\ndata: {}\n\n"
                    if self.cancelled
                    else 'data: {"event":"run.completed","output":"A short draft"}\n\n'
                )
            return httpx.Response(200, text=sse)
        if path == "/v1/runs/run_123":
            return httpx.Response(
                200, json={"status": "completed", "output": "Recovered"}
            )
        if path.endswith("/steer"):
            return httpx.Response(200, json={"status": "running"})
        if path.endswith("/stop"):
            self.cancelled = True
            self.finish.set()
            return httpx.Response(200, json={"status": "stopping"})
        pytest.fail(path)


async def setup(monkeypatch, gw, handler, router=None):
    from opendive_daemon import state

    real = HermesClient(client=client(gw), secrets=("testcredential",))
    monkeypatch.setattr(state, "HermesClient", lambda *a, **kw: real)
    s = await session(router, openrouter_api_key="testcredential", local_text_log=False)
    await emit(
        s, "session.start", **START, capabilities=["turn_outcomes", "hermes_bridge"]
    )
    await s.decisions.close()
    s.decisions.client = client(handler)
    await s.ws.wait("hermes.status")
    return s


@pytest.mark.parametrize(
    "url",
    [
        "https://evil.test",
        "http://user:pass@localhost",
        "file:///tmp/x",
        "http://localhost:99?foo",
        "http://127.0.0.1.evil.test",
        "http://127.0.0.1:99/other",
    ],
)
async def test_loopback_only(url):
    with pytest.raises(ValueError):
        loopback(url)


async def test_idempotent_private_submit_and_reconcile():
    gw = Gateway()
    gw.retry = gw.reconnect = True
    c = HermesClient(client=client(gw), secrets=("testcredential",))
    try:
        assert await c.health() and await c.health()
        assert gw.paths() == ["/v1/capabilities", "/v1/toolsets"]
        rid = await c.submit_run(
            "Task testcredential", idempotency_key="stable", screen="password: abc123"
        )
        a, b = gw.calls[-2:]
        assert a.headers["Idempotency-Key"] == b.headers["Idempotency-Key"] == "stable"
        assert (
            a.content == b.content
            and b"testcredential" not in a.content
            and b"abc123" not in a.content
        )
        body = json.loads(a.content)
        assert "model" not in body and body["metadata"] == {
            "origin_chain": ["opendive"],
            "hop_count": 1,
        }
        assert [e async for e, _ in c.stream_events(rid)] == [
            "tool.started",
            "run.completed",
        ]
        assert gw.paths()[-1] == "/v1/runs/run_123"
    finally:
        await c.close()


@pytest.mark.parametrize("reason", ["offline", "unsafe"])
async def test_offline_and_unisolated_fail_safely(monkeypatch, reason):
    gw = Gateway()
    setattr(gw, reason, True)
    s = await setup(monkeypatch, gw, lambda req: decision("hermes_background"))
    try:
        assert not s.ws.get("hermes.status")[-1]["available"]
        assert await s.tool("delegate_to_hermes", '{"task":"test"}') == "Unknown tool"
        await s.utterance("Research docks")
        result = await s.ws.wait("turn.outcome")
        assert result["status"] == "failed" and result["job_id"]
        assert (
            s.ws.get("job.update")[-1]["status"] == "failed"
            and "/v1/runs" not in gw.paths()
        )
        await s.utterance("Open Notes")
        await ack(s, await s.ws.wait("action.execute"))
        assert (await nth(s, "turn.outcome", 2))["route"] == "instant"
    finally:
        await s.close()


@pytest.mark.parametrize("spoken", [False, True])
async def test_foreground_and_controls(monkeypatch, spoken):
    gw = Gateway()
    answers = iter(["hermes_background", "steer_active_job", "cancel_active_job"])
    s = await setup(monkeypatch, gw, lambda r: decision(next(answers)))
    try:
        await s.utterance("Compare three docks")
        result = await s.ws.wait("turn.outcome")
        job = s.jobs.active[result["job_id"]]
        assert job.status == "running" and not job.task.done()
        await s.utterance("Open Notes")
        await ack(s, await s.ws.wait("action.execute"))
        await nth(s, "turn.outcome", 2)
        assert job.id in s.jobs.active
        if spoken:
            await s.utterance("Focus only on TB5", hands_free=True)
            await s.routing
        else:
            await emit(s, "job.steer", job_id=job.id, instruction="Focus only on TB5")
        assert (await nth(s, "job.update", 3))["status"] == "steering"
        assert json.loads(gw.calls[-1].content) == {"input": "Focus only on TB5"}
        if spoken:
            await s.utterance("Cancel that", hands_free=True)
            await s.routing
        else:
            await emit(s, "job.cancel", job_id=job.id)
        await asyncio.wait_for(job.task, 1)
        assert gw.cancelled and not s.jobs.active
        assert s.ws.get("job.update")[-1]["status"] == "cancelled"
    finally:
        await s.close()


@pytest.mark.parametrize(
    ("insert", "changed"), [(0.64, False), (0.65, True), (0.9, False)]
)
async def test_hybrid_verify_before_type(monkeypatch, insert, changed):
    gw = Gateway()
    gw.finish.set()
    s = await setup(
        monkeypatch, gw, lambda r: decision("hybrid_screen_to_hermes", insert=insert)
    )
    first = frame()
    second = frame()
    if changed:
        second.frontmost_app.window_title = "Another draft"
    s.capture = AsyncMock(
        side_effect=[(first, b"raw"), (second, b"raw"), (frame(), b"post")]
    )

    async def update(reason):
        s.frame = await s.capture_mock(reason)
        return s.frame

    s.capture_mock = s.capture
    s.capture = update
    try:
        await s.utterance("Draft a reply in this app")
        if not changed and insert >= 0.65:
            batch = await s.ws.wait("action.execute")
            step = batch["actions"][0]
            assert (
                step["tool"] == "type_text"
                and step["args"]["text"] == "A short draft"
                and not step["args"]["submit"]
            )
            await ack(s, batch)
        result = await s.ws.wait("turn.outcome")
        assert result["status"] == ("needs_input" if changed else "completed")
        assert len(s.ws.get("action.execute")) == int(not changed and insert >= 0.65)
        body = next(r.content for r in gw.calls if r.url.path == "/v1/runs")
        assert b"Send" in body and b"raw" not in body
    finally:
        await s.close()


async def test_dynamic_delegation(monkeypatch):
    gw = Gateway()
    gw.finish.set()
    route, requests = scripted(
        response(("delegate_to_hermes", {"task": "read expenses"})), response(DONE)
    )
    s = await setup(monkeypatch, gw, lambda r: decision(), route)
    s.capture = AsyncMock(return_value=(frame(), b"frame"))
    try:
        await s.utterance("Check local documents")
        await s.ws.wait("turn.outcome")
        assert "delegate_to_hermes" in str(requests[0]["tools"])
        assert "A short draft" in str(requests[1]["messages"])
        assert not s.jobs.active
        assert "delegate_to_hermes" not in str(
            catalog(False, frozenset({"hermes_bridge"}))
        )
    finally:
        await s.close()


async def test_429_prioritizes_screen(monkeypatch):
    gw = Gateway()
    router = Router(
        client(lambda req: httpx.Response(429, headers={"retry-after": "3"}))
    )
    s = await setup(monkeypatch, gw, lambda r: decision(), router)
    s.capture = AsyncMock(return_value=(frame(), b"frame"))
    try:
        await s.utterance("click the button")
        await s.ws.wait("turn.outcome")
        assert s.ws.get("hermes.status")[-1]["rate_limited"]
        job = s.jobs.start("background", "turn")
        await asyncio.sleep(0.01)
        assert "/v1/runs" not in gw.paths() and job.status == "queued"
        await emit(s, "job.cancel", job_id=job.id)
        await asyncio.wait_for(job.task, 0.2)
        assert job.status == "cancelled" and "/v1/runs" not in gw.paths()
    finally:
        await s.close()


async def test_auth_isolated_and_redirects_refused():
    async def redirect(req):
        assert req.url.host == "127.0.0.1"
        assert req.headers["Authorization"] == "Bearer only-local"
        return httpx.Response(302, headers={"location": "https://example.org"})

    c = HermesClient(client=client(redirect), api_key="only-local")
    try:
        assert not await c.health()
        assert "only-local" not in c.detail
    finally:
        await c.close()


async def test_restore_verified_window_before_draft(monkeypatch):
    gw = Gateway()
    gw.finish.set()
    s = await setup(
        monkeypatch, gw, lambda r: decision("hybrid_screen_to_hermes", insert=0.8)
    )
    frames = iter(
        [
            frame(),
            frame(frontmost_app={"name": "Finder", "bundle_id": "com.apple.finder"}),
            frame(),
            frame(),
        ]
    )

    async def fresh(reason):
        s.frame = (next(frames), b"view")
        return s.frame

    s.capture = fresh
    try:
        await s.utterance("Draft a response and insert it here")
        focus = await s.ws.wait("action.execute")
        assert focus["actions"][0]["tool"] == "focus_app"
        assert focus["actions"][0]["args"]["app_name"] == "Safari"
        await ack(s, focus)
        insert = await nth(s, "action.execute", 2)
        assert insert["actions"][0]["tool"] == "type_text"
        await ack(s, insert)
        assert (await s.ws.wait("turn.outcome"))["actions"] == 2
    finally:
        await s.close()


async def test_interruption_cancels_wait_without_late_typing(monkeypatch):
    gw = Gateway()
    s = await setup(
        monkeypatch, gw, lambda r: decision("hybrid_screen_to_hermes", insert=0.9)
    )
    s.capture = AsyncMock(return_value=(frame(), b"raw"))
    try:
        await s.utterance("Draft and insert this")
        await nth(s, "job.update", 2)
        assert s.jobs.waiting
        job = next(iter(s.jobs.active.values()))
        await emit(s, "user.override", kind="esc_esc")
        await asyncio.wait_for(job.task, 1)
        assert gw.cancelled and not s.ws.get("action.execute")
        assert s.ws.get("turn.outcome")[-1]["status"] == "cancelled"
    finally:
        await s.close()

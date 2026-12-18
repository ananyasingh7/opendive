"""v1.4 live transports, synthetic desktop and local model/gateway peers only.

The app and HTTP fixtures share an ephemeral loopback port. Each test owns a
fresh server, a real authenticated WebSocket, and its own Unix socket. Barriers
at action acknowledgements and SSE boundaries make interleavings repeatable.
"""

import asyncio
import json
import socket
import sys
from collections import deque
from contextlib import asynccontextmanager
from pathlib import Path
from statistics import median
from time import perf_counter_ns

import pytest
import uvicorn
import websockets
from fastapi import Request, Response
from fastapi.responses import StreamingResponse

from opendive_daemon import decisions, harness, instant
from opendive_daemon.hermes_client import now_ms
from opendive_daemon.main import Launch, create_app
from opendive_daemon.protocol import CAPABILITIES, MIC, pack, screen
from opendive_daemon.state import Session

from .support import AUTH, DISPLAY, START, TOKEN, envelope, frame, voice
from .test_observation import CLICK, DONE, response

pytestmark = pytest.mark.anyio
GATEWAY = "gateway-synthetic-only"
CLOUD = "cloud-synthetic-only"
RESEARCH = "Research top 3 TB5 docks"
DRAFT = "Use this email and draft my reply here"
ROUTES = {
    RESEARCH: "hermes_background",
    DRAFT: "hybrid_screen_to_hermes",
    "Focus on 140W": "steer_active_job",
    "Cancel that": "cancel_active_job",
}
MAIL = {"name": "Mail", "bundle_id": "com.apple.mail", "window_title": "Re: Dinner"}


class Peers:
    def __init__(self):
        self.requests = []
        self.models = deque()
        self.toolsets = [
            {"name": "web", "enabled": True, "tools": ["web_search"]},
            {
                "name": "computer_use",
                "enabled": False,
                "configured": True,
                "tools": ["computer_use"],
            },
        ]
        self.events = asyncio.Queue()
        self.headers_ok = True
        self.run_count = 0
        self.accepted = {}
        self.reconciled = asyncio.Event()
        self.stopped = asyncio.Event()
        self.poll_result = {"status": "running"}

    def bodies(self, path):
        return [b for p, b in self.requests if p == path]

    async def emit(self, event, **data):
        await self.events.put({"event": event, **data})

    async def stream(self):
        yield b": connected\n\n"
        seq = 0
        while True:
            data = await self.events.get()
            if data is None:
                return
            seq += 1
            packet = f"id: {seq}\ndata: {json.dumps(data | {'seq': seq, 'run_id': 'run_1'})}\n\n"
            if data["event"] == "run.cancelled":
                # A stale completion is already buffered in the same TCP read.
                late = {
                    "event": "run.completed",
                    "run_id": "run_1",
                    "seq": seq + 1,
                    "output": "late",
                }
                packet += f"id: {seq + 1}\ndata: {json.dumps(late)}\n\n"
            yield packet.encode()
            if data["event"] in {"run.completed", "run.failed", "run.cancelled"}:
                return

    async def http(self, path: str, request: Request):
        cloud = path in {"decisions", "chat/completions"}
        key = CLOUD if cloud else GATEWAY
        if request.headers.get("authorization") != "Bearer " + key:
            self.headers_ok = False
            return Response(status_code=401)
        body = json.loads(await request.body() or b"{}")
        self.requests.append((path, body))
        if path == "decisions":
            text = json.loads(body["state"])["utterance"]
            return {
                "answers": {
                    "addressed_to_assistant": {
                        "type": "noul",
                        "noul": 0.08 if text.startswith("TV ") else 0.99,
                    },
                    "route": {
                        "type": "choice",
                        "choice": ROUTES.get(text, "screen_gui"),
                    },
                    "needs_screen_context": {
                        "type": "noul",
                        "noul": float(text == DRAFT),
                    },
                    "insert_into_active_app": {
                        "type": "noul",
                        "noul": 0.95 if text == DRAFT else 0,
                    },
                },
                "usage": {"cost": 0.00001},
            }
        if path == "chat/completions":
            if not self.models:
                return Response(status_code=400)
            reply = self.models.popleft()
            if reply == 429:
                return Response(status_code=429, headers={"Retry-After": "1"})
            return Response(response(*reply), media_type="text/event-stream")
        if path == "capabilities":
            return {
                "platform": "hermes-agent",
                "model": "profile-default",
                "features": {"run_submission": True},
            }
        if path == "toolsets":
            return {"object": "list", "platform": "api_server", "data": self.toolsets}
        if path == "runs":
            key = request.headers.get("Idempotency-Key")
            if not key or key in self.accepted and self.accepted[key] != body:
                return Response(status_code=409)
            if key not in self.accepted:
                self.run_count += 1
                self.accepted[key] = body
            return Response(b'{"run_id":"run_1","status":"started"}', status_code=202)
        if path == "runs/run_1/events":
            return StreamingResponse(self.stream(), media_type="text/event-stream")
        if path == "runs/run_1":
            self.reconciled.set()
            return self.poll_result
        if path == "runs/run_1/steer":
            return {"status": "running"}
        if path == "runs/run_1/stop":
            self.stopped.set()
            return {"status": "stopping"}
        return Response(status_code=404)


class Lab:
    def __init__(self, peers, app, url, ws):
        self.peer = peers
        self.s = app.state.session
        self.url = url
        self.ws = ws
        self.window = MAIL.copy()
        self.frames = []
        self.changed = asyncio.Event()
        self.events = []
        self.ax_error = None
        self.secure = False
        self.settled = True
        self.children = set()
        self.wake_display = True
        self.pump = asyncio.create_task(self.receive())

    async def send(self, event, **payload):
        await self.ws.send(envelope(event, **payload))

    async def receive(self):
        async for raw in self.ws:
            assert isinstance(raw, str)
            message = json.loads(raw)
            event, p = message["type"], message["payload"]
            self.events.append((event, p))
            self.changed.set()
            if (
                event == "state.changed"
                and p["previous"] == "IDLE"
                and p["state"] == "THINKING"
                and self.wake_display
            ):
                await self.send("session.config_update", display=DISPLAY)
            if event == "perception.request_frame":
                await self.picture(
                    "post_action" if p["reason"] == "post_action" else "on_demand"
                )
            if event == "introspect.request":
                if self.ax_error and p["kind"] == "ax_subtree":
                    await self.send(
                        "introspect.result",
                        request_id=p["request_id"],
                        kind=p["kind"],
                        status="error",
                        complete=False,
                        items=[],
                        elapsed_ms=1,
                        error=self.ax_error,
                    )
                    continue
                items = [
                    {"role": "AXTextArea", "label": "Body", "value": "Meet at seven?"}
                ]
                if self.secure:
                    items.append(
                        {"role": "AXSecureTextField", "value": "sensitive-value"}
                    )
                if p["kind"] == "visual_ocr":
                    items = [{"text": "Dinner tonight"}]
                await self.send(
                    "introspect.result",
                    request_id=p["request_id"],
                    kind=p["kind"],
                    app=self.window,
                    complete=True,
                    status="ok",
                    items=items,
                    elapsed_ms=2,
                )

    async def picture(self, trigger, **extra):
        m = frame(
            trigger=trigger, frontmost_app=self.window, settled=self.settled, **extra
        )
        m.ax_elements[0].label = "Meet at seven?"
        if self.secure:
            m.ax_elements.append(
                m.ax_elements[0].model_copy(
                    update={
                        "id": "e2",
                        "secure": True,
                        "value": "private-value",
                        "bounds": [0, 0, 2, 2],
                    }
                )
            )
        self.frames.append(m.frame_id)
        await self.send("perception.frame_meta", **m.model_dump())
        await self.ws.send(
            screen(
                len(self.frames),
                m.frame_id,
                b"fixture" + str(len(self.frames)).encode(),
            )
        )

    def seen(self, event, **filters):
        return [
            p
            for t, p in self.events
            if t == event and all(p.get(k) == v for k, v in filters.items())
        ]

    async def wait(self, event, n=1, **filters):
        async with asyncio.timeout(3):
            while True:
                matches = self.seen(event, **filters)
                if len(matches) >= n:
                    return matches[n - 1]
                if self.pump.done():
                    self.pump.result()
                    pytest.fail("WebSocket closed early")
                self.changed.clear()
                await self.changed.wait()

    async def start(self, gateway=None):
        await self.send(
            "session.start",
            **START,
            tts_enabled=False,
            capabilities=CAPABILITIES,
            hermes_url=gateway or self.url,
        )
        await self.wait("state.changed", state="LISTENING")
        return await self.wait("hermes.status")

    async def command(self, text):
        await self.send("user.text_input", text=text)

    async def spoken(self, text):
        # Boundary just after local Whisper. No production voice weights.
        await self.s.utterance(text, hands_free=True)
        if self.s.routing:
            await self.s.routing

    async def acknowledge(self, batch):
        await self.send(
            "action.result",
            batch_id=batch["batch_id"],
            action_id=batch["actions"][-1]["action_id"],
            status="ok",
            completed_count=len(batch["actions"]),
            elapsed_ms=2,
        )
        if after := batch.get("capture_after"):
            await self.picture(
                "post_action",
                batch_id=batch["batch_id"],
                observation_id=after["observation_id"],
            )

    async def rpc(
        self, method, *, source="hermes_cli", hop=0, chain=(), error=None, **args
    ):
        env = {
            "OPENDIVE_MCP_SOCKET": str(self.s.broker.path),
            "OPENDIVE_MCP_SOURCE": source,
            "OPENDIVE_HOP_COUNT": str(hop),
            "OPENDIVE_ORIGIN_CHAIN": json.dumps(chain),
        }
        exe = Path(sys.executable).with_name("opendive-mcp")
        self.children.add(
            proc := await asyncio.create_subprocess_exec(
                str(exe), env=env, stdin=-1, stdout=-1, stderr=-1
            )
        )
        line = json.dumps(
            {
                "id": 1,
                "jsonrpc": "2.0",
                "method": "tools/call",
                "params": {"name": method, "arguments": args},
            }
        )
        stdout, stderr = await asyncio.wait_for(
            proc.communicate((line + "\n").encode()), 5
        )
        self.children.remove(proc)
        assert proc.returncode == 0 and not stderr
        result = json.loads(stdout)["result"]
        text = result["content"][0]["text"]
        if error:
            assert result["isError"] and text.startswith(error + ":")
            return None
        assert not result["isError"], text
        return json.loads(text)

    async def close(self):
        self.pump.cancel()
        await asyncio.gather(self.pump, return_exceptions=True)
        for proc in self.children:
            if proc.returncode is None:
                proc.kill()
                await proc.wait()


@asynccontextmanager
async def loopback(monkeypatch, *, launch_key=GATEWAY):
    peers = Peers()
    launch = Launch.model_validate(
        {"token": TOKEN, "openrouter_api_key": CLOUD, "hermes_api_key": launch_key}
    )
    assert GATEWAY not in repr(launch)
    monkeypatch.setenv(
        "OPENDIVE_HERMES_API_KEY", "wrong-fallback" if launch_key else GATEWAY
    )
    app = create_app(
        launch.token,
        launch.openrouter_api_key,
        lambda ws, cfg: Session(ws, cfg, voice=voice),
        hermes_api_key=launch.hermes_api_key,
    )
    app.add_api_route("/v1/{path:path}", peers.http, methods=["GET", "POST"])
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        url = f"http://127.0.0.1:{sock.getsockname()[1]}"
        monkeypatch.setattr(harness, "API", url + "/v1")
        monkeypatch.setattr(decisions, "URL", url + "/v1/decisions")
        config = uvicorn.Config(
            app,
            log_config=None,
            access_log=False,
            ws="wsproto",
            lifespan="off",
            timeout_graceful_shutdown=1,
        )
        server = uvicorn.Server(config)
        task = asyncio.create_task(server.serve(sockets=[sock]))
        try:
            async with asyncio.timeout(3):
                while not server.started:
                    if task.done():
                        await task
                    await asyncio.sleep(0.001)
            async with websockets.connect(
                url.replace("http:", "ws:") + "/ws", additional_headers=AUTH, proxy=None
            ) as ws:
                lab = Lab(peers, app, url, ws)
                try:
                    yield lab
                    assert peers.headers_ok
                finally:
                    await lab.close()
        finally:
            server.should_exit = True
            await task


@pytest.fixture
async def lab(monkeypatch):
    async with loopback(monkeypatch) as environment:
        yield environment


@pytest.mark.parametrize("launch_key", [GATEWAY, ""])
async def test_s1_parser_and_instant_burst(monkeypatch, launch_key, isolated_recorder):
    assert Launch(token=TOKEN, openrouter_api_key=CLOUD).hermes_api_key == ""
    async with loopback(monkeypatch, launch_key=launch_key) as lab:
        assert (await lab.start())["available"]
        samples = []
        for i in range(500):
            start = perf_counter_ns()
            command = instant.parse(("Scroll down", "Open Notes")[i % 2], None)
            samples.append(perf_counter_ns() - start)
            assert command
        assert median(samples) < 1_000_000
        for n in range(1, 21):
            await lab.command("Open Notes" if n % 2 else "Scroll down")
            batch = await lab.wait("action.execute", n)
            assert batch["actions"][0]["tool"] == ("focus_app" if n % 2 else "scroll")
            await lab.acknowledge(batch)
            assert (await lab.wait("turn.outcome", n))["route"] == "instant"
        assert {p for p, _ in lab.peer.requests} == {"capabilities", "toolsets"}
        assert not lab.frames
    for f in isolated_recorder.rglob("*.jsonl"):
        assert GATEWAY.encode() not in f.read_bytes()


@pytest.mark.parametrize("stop", ["stop", "cancel"])
async def test_s2_ambient_during_action(lab, stop):
    await lab.start()
    await lab.command("Open Notes")
    batch = await lab.wait("action.execute")
    for _ in range(5):
        await lab.spoken("TV says click here")
    assert len(lab.peer.bodies("decisions")) == 5
    assert not lab.seen("action.cancel_batch") and lab.s.batch[0] == batch["batch_id"]
    await lab.spoken(stop)
    assert (await lab.wait("action.cancel_batch"))["batch_id"] == batch["batch_id"]
    assert len(lab.peer.bodies("decisions")) == 5 and lab.s.locked_out
    await lab.acknowledge(batch)
    await lab.send("ping")
    await lab.wait("pong")
    assert len(lab.seen("turn.outcome")) == 1


@pytest.mark.parametrize(
    ("app", "goal", "settled"),
    [
        ("Calendar", "Select the 16th", True),
        ("Calculator", "Compute the total", False),
        ("TextEdit", "Save as Budget.txt", False),
        ("Calculator", "Compute the total", True),
    ],
)
async def test_s3_fresh_readback(lab, app, goal, settled):
    await lab.start()
    lab.window = {"name": app, "bundle_id": "com.apple." + app, "window_title": "Test"}
    lab.peer.models.extend([(CLICK, DONE), (DONE,)])
    await lab.command(goal)
    batch = await lab.wait("action.execute")
    lab.settled = settled
    await lab.acknowledge(batch)
    result = await lab.wait("turn.outcome")
    assert result["route"] == "screen_gui" and result["actions"] == 1
    assert result["code"] == ("ok" if settled else "missing_frame")
    assert len(set(lab.frames)) == 2 and len(lab.peer.bodies("chat/completions")) == 2
    assert len(lab.seen("action.execute")) == 1


async def research(lab):
    await lab.command(RESEARCH)
    job = await lab.wait("job.update", status="running")
    assert (await lab.wait("turn.outcome", route="hermes_background"))["job_id"] == job[
        "job_id"
    ]
    return job["job_id"]


async def test_s4_job_stream_and_idempotency(lab):
    await lab.start()
    job = await research(lab)
    assert lab.peer.accepted[job]["input"] == RESEARCH
    assert "model" not in lab.peer.accepted[job]
    assert await lab.s.jobs.client.submit_run(RESEARCH, idempotency_key=job) == "run_1"
    assert lab.peer.run_count == 1 and len(lab.peer.bodies("runs")) == 2
    await lab.peer.emit("tool.started", tool="web_search")
    await lab.wait("job.update", detail="web_search")
    await lab.peer.emit("run.progress", progress_pct=75)
    await lab.wait("job.update", progress_pct=75)
    await lab.peer.emit(
        "run.completed", output="Three docks", artifact_paths=["/tmp/docks.md"]
    )
    result = await lab.wait("job.update", status="completed")
    assert (
        result["artifact_paths"] == ["/tmp/docks.md"]
        and result["summary"] == "Three docks"
    )
    assert not lab.s.jobs.active and not lab.seen("action.execute")


@pytest.mark.parametrize("voice_control", [True, False])
async def test_s5_job_controls_during_live_input(lab, voice_control):
    await lab.start()
    job = await research(lab)
    await lab.command("Open Notes")
    batch = await lab.wait("action.execute")
    if voice_control:
        await lab.spoken("Focus on 140W")
    else:
        await lab.send("job.steer", job_id=job, instruction="Focus on 140W")
    await lab.wait("job.update", status="steering")
    assert lab.peer.bodies("runs/run_1/steer") == [{"input": "Focus on 140W"}]
    if voice_control:
        await lab.spoken("Cancel that")
    else:
        await lab.send("job.cancel", job_id=job)
    await lab.wait("job.update", detail="Cancellation requested.")
    assert lab.peer.stopped.is_set()
    for _ in range(24):
        await lab.peer.emit("tool.started", tool="late")
    await lab.peer.emit("run.cancelled")
    await lab.wait("job.update", status="cancelled")
    assert not lab.seen("job.update", detail="late") and not lab.seen(
        "job.update", status="completed"
    )
    assert not lab.seen("action.cancel_batch")
    await lab.acknowledge(batch)
    assert (await lab.wait("turn.outcome", route="instant"))["code"] == "ok"


@pytest.mark.parametrize("changed", [False, True])
async def test_s6_draft_destination(lab, changed):
    await lab.start()
    await lab.command(DRAFT)
    await lab.wait("job.update", status="running")
    body = lab.peer.bodies("runs")[0]["input"]
    assert "Meet at seven?" in body and "data:image" not in body
    if changed:
        lab.window["window_title"] = "An unrelated conversation"
    await lab.peer.emit("run.completed", output="Seven works.")
    if not changed:
        batch = await lab.wait("action.execute")
        assert len(batch["actions"]) == 1
        step = batch["actions"][0]
        assert step["tool"] == "type_text" and step["args"]["text"] == "Seven works."
        assert not step["args"]["submit"]
        await lab.acknowledge(batch)
    result = await lab.wait("turn.outcome")
    assert result["status"] == ("needs_input" if changed else "completed")
    assert lab.seen("job.update", status="completed")[0]["summary"] == "Seven works."
    assert len(lab.seen("action.execute")) == int(not changed)


DELEGATE = (
    "delegate_to_hermes",
    {"task": "Read local receipt totals", "wait_for_result": True},
)


async def test_s7_expense_form_escalation(lab):
    await lab.start()
    lab.peer.models.extend(
        [
            (DELEGATE,),
            (("type_text", {"text": "42.70", "reason": "Fill amount"}),),
            (DONE,),
        ]
    )
    await lab.command("Fill in the expense amount using the receipt")
    await lab.wait("job.update", status="running")
    assert lab.s.jobs.waiting and not lab.seen("action.execute")
    await lab.peer.emit("run.completed", output='{"amount":"42.70"}')
    batch = await lab.wait("action.execute")
    models = lab.peer.bodies("chat/completions")
    assert "delegate_to_hermes" in str(models[0]["tools"]) and "42.70" in str(
        models[1]["messages"]
    )
    assert batch["actions"][0]["args"]["text"] == "42.70"
    await lab.acknowledge(batch)
    assert (await lab.wait("turn.outcome"))["actions"] == 1
    assert lab.peer.run_count == 1 and len(models) == 2


async def standby(lab, lockout=False):
    status = await lab.rpc("desktop_status")
    assert status["connected"] and status["state"] == "IDLE"
    assert status["input_lease_owner"] is None and status["lockout_active"] is lockout
    assert lab.s.broker.path.stat().st_mode & 0o777 == 0o600
    assert not lab.s.voice.loading and not any(
        m.inputs for m in lab.s.voice.models.values()
    )
    assert not lab.seen("audio.level") and not lab.seen("models.status")


@pytest.mark.parametrize(
    "failure",
    [
        "no frame has been sent yet",
        "frontmost app changed since the last frame",
        "app is redacted (sensitive app)",
    ],
)
async def test_s8_swift_introspection_without_frame_basis(lab, failure):
    lab.ax_error = failure
    if "redacted" in failure:
        await lab.rpc("desktop_observe", include_ocr=True, error="lockout_active")
        assert not lab.frames
    else:
        result = await lab.rpc("desktop_observe", include_ocr=True)
        assert len(lab.frames) == 1 and result["observation_id"] == lab.frames[0]
        assert "Meet at seven?" in result["ax_summary"]
        assert result["ocr_text"] == "Dinner tonight"
        assert "screenshot_b64" not in result
    assert not lab.seen("state.changed") and lab.s.frame is None
    await standby(lab)


@pytest.mark.parametrize("wake_display", [False, True])
async def test_s8_real_stdio_autonomous_cycle(lab, wake_display):
    lab.wake_display = wake_display
    await standby(lab)
    assert not lab.events and not lab.peer.requests
    view = await lab.rpc("desktop_observe", include_ocr=True)
    assert (
        view["active_app"] == "Mail"
        and view["ocr_text"] == "Dinner tonight"
        and "Meet at seven?" in view["ax_summary"]
    )
    assert not lab.frames
    lab.secure = True
    view = await lab.rpc("desktop_observe", include_ocr=True)
    assert "sensitive-value" not in str(view) and "ocr_text" not in view
    view = await lab.rpc("desktop_observe", include_screenshot=True)
    assert "private-value" not in str(view) and "screenshot_b64" not in view
    lab.secure = False
    assert (await lab.rpc("desktop_observe", include_screenshot=True))["screenshot_b64"]
    await standby(lab)
    lab.peer.models.extend(
        [
            (CLICK,),
            (
                (
                    "annotate_highlight",
                    {"element_id": "e1", "shape": "box", "label": "Here"},
                ),
                ("task_complete", {"summary": "Here.", "keep_annotations": True}),
            ),
        ]
    )
    reply = await lab.rpc(
        "desktop_annotate", goal="Show me the button", source="hermes_webui"
    )
    assert reply["annotations_added"] == 1 and lab.seen("overlay.command", op="add")
    assert not lab.seen("action.execute")
    assert lab.seen("state.changed", state="THINKING", source="hermes_webui")
    assert "mouse_click" not in str(lab.peer.bodies("chat/completions")[0]["tools"])
    await standby(lab)
    lab.peer.models.extend([(CLICK,), (DONE,)])
    goal = asyncio.create_task(
        lab.rpc("desktop_run_goal", goal="Click the button in Mail")
    )
    batch = await lab.wait("action.execute")
    assert lab.seen(
        "state.changed", source="hermes_cli", state="THINKING", previous="IDLE"
    )
    await lab.ws.send(pack(MIC, 1, 0, b"\x00\x10" * 512))
    await lab.acknowledge(batch)
    result = await goal
    assert result["actions_taken"] == 1 and result["outcome"] == "ok"
    assert (await lab.wait("turn.outcome", source="hermes_cli"))["route"] == "mcp_goal"
    assert len(lab.seen("state.changed", state="IDLE")) == 2
    await standby(lab)
    await lab.send("ping")
    await lab.wait("pong")


@pytest.mark.parametrize("kind", ["esc_esc", "mouse_move", "stop_button"])
async def test_s9_cron_takeover_lockout_and_recovery(lab, kind):
    cron = asyncio.create_task(
        lab.rpc(
            "desktop_run_goal",
            goal="Open Notes",
            source="hermes_cron",
            error="cancelled_by_user",
        )
    )
    batch = await lab.wait("action.execute")
    assert lab.seen("state.changed", source="hermes_cron", state="ACTING")
    start = now_ms()
    await lab.send("user.override", kind=kind)
    await cron
    idle = await lab.wait("state.changed", state="IDLE")
    assert start + 8000 <= idle["lockout_until_ms"] <= now_ms() + 8000
    assert lab.seen("action.cancel_batch", batch_id=batch["batch_id"])
    await lab.acknowledge(batch)  # late app acknowledgement
    await lab.rpc("desktop_run_goal", goal="Open Calendar", error="lockout_active")
    await standby(lab, True)
    assert len(lab.seen("action.execute")) == 1
    await lab.command("Open Calendar")
    fresh = await lab.wait("action.execute", 2)
    assert not lab.s.locked_out and fresh["batch_id"] != batch["batch_id"]
    await lab.acknowledge(fresh)
    assert (await lab.wait("turn.outcome", source="user"))["code"] == "ok"


async def test_s10a_refused_connect_does_not_disable_desktop(lab):
    # Bound but not listening prevents another process from claiming this port.
    with socket.socket() as unavailable:
        unavailable.bind(("127.0.0.1", 0))
        status = await lab.start(f"http://127.0.0.1:{unavailable.getsockname()[1]}")
        assert not status["available"] and "offline" in status["detail"]
        await lab.command(RESEARCH)
        await lab.wait("job.update", status="failed")
        await lab.wait("turn.outcome", status="failed")
        lab.peer.models.extend([(CLICK,), (DONE,)])
        await lab.command("Click this field")
        await lab.acknowledge(await lab.wait("action.execute"))
        assert (await lab.wait("turn.outcome", route="screen_gui"))["code"] == "ok"
        assert "delegate_to_hermes" not in str(
            lab.peer.bodies("chat/completions")[0]["tools"]
        )


async def test_s10b_429_preempts_retry_and_recovers(lab):
    await lab.start()
    await research(lab)
    await lab.peer.emit("tool.started", tool="web_search")
    await lab.wait("job.update", detail="web_search")
    lab.peer.models.extend([429, (CLICK,), (DONE,)])
    await lab.command("Click help")
    await lab.wait("hermes.status", rate_limited=True)
    await lab.wait("turn.outcome", code="model_error")
    lab.peer.poll_result = {
        "status": "completed",
        "output": "Recovered by reconciliation",
    }
    await lab.peer.events.put(None)
    await lab.command("Click help again")
    batch = await lab.wait("action.execute")
    await lab.acknowledge(batch)
    assert (await lab.wait("turn.outcome", route="screen_gui", n=2))["code"] == "ok"
    assert not lab.peer.reconciled.is_set() and lab.s.jobs.client.priority.limited
    assert (await lab.wait("job.update", status="completed"))[
        "summary"
    ] == "Recovered by reconciliation"
    assert lab.peer.run_count == 1


async def test_s10c_guards_and_contention(lab):
    await lab.start()
    await lab.rpc(
        "desktop_run_goal", goal="Open Notes", hop=1, error="loop_guard_exceeded"
    )
    await lab.rpc(
        "desktop_run_goal",
        goal="Open Notes",
        chain=["opendive"],
        error="loop_guard_exceeded",
    )
    lab.peer.models.extend([(DELEGATE,), (DONE,)])
    await lab.command("Check expense documents")
    await lab.wait("job.update", status="running")
    await lab.rpc("desktop_run_goal", goal="Open Notes", error="loop_guard_exceeded")
    await lab.peer.emit("run.completed", output="Done")
    await lab.wait("turn.outcome")
    winner = asyncio.create_task(lab.rpc("desktop_run_goal", goal="Open Notes"))
    batch = await lab.wait("action.execute")
    async with asyncio.TaskGroup() as group:
        for _ in range(6):
            group.create_task(
                lab.rpc("desktop_run_goal", goal="Open Calendar", error="lease_busy")
            )
    assert len(lab.seen("action.execute")) == 1
    await lab.acknowledge(batch)
    assert (await winner)["actions_taken"] == 1


@pytest.mark.parametrize(
    ("name", "tools"),
    [
        ("computer_use", []),
        ("cua-driver", []),
        ("opendive", []),
        ("mcp-opendive", []),
        ("opendive-mcp", []),
        ("plugin", ["mcp_opendive_desktop_run_goal"]),
        ("plugin", ["MCP-OpenDive.desktop_observe"]),
        ("plugin", ["computer_use"]),
    ],
)
async def test_s10c_unsafe_profile(lab, name, tools):
    lab.peer.toolsets = [
        {"name": name, "tools": tools, "enabled": True, "configured": False}
    ]
    status = await lab.start()
    assert not status["available"] and "Disable" in status["detail"]
    await lab.command(RESEARCH)
    await lab.wait("job.update", status="failed")
    assert not lab.peer.bodies("runs")


async def swift_standby(lab):
    count = len(lab.seen("state.changed", reason="standby_negotiate"))
    await lab.send(
        "session.start",
        **(START | {"ptt_enabled": True}),
        capabilities=CAPABILITIES,
        hermes_url=lab.url,
    )
    await lab.send("session.stop", reason="standby_negotiate")
    return await lab.wait("state.changed", count + 1, reason="standby_negotiate")


async def test_s8_swift_standby_negotiation_and_new_user_session(lab):
    idle = await swift_standby(lab)
    assert idle["state"] == "IDLE" and idle["lockout_until_ms"] is None
    await standby(lab)
    assert (await lab.wait("hermes.status"))["available"]
    observation = await lab.rpc("desktop_observe", include_ocr=True)
    assert "Meet at seven?" in observation["ax_summary"]
    assert observation["ocr_text"] == "Dinner tonight"
    assert not lab.seen("state.changed", state="THINKING")
    lab.peer.models.extend([(CLICK,), (DONE,)])
    task = asyncio.create_task(lab.rpc("desktop_run_goal", goal="Click this button"))
    await lab.acknowledge(await lab.wait("action.execute"))
    assert (await task)["outcome"] == "ok"
    await standby(lab)
    await lab.start()
    await lab.command("Open Notes")
    await lab.acknowledge(await lab.wait("action.execute", 2))
    assert (await lab.wait("turn.outcome", source="user"))["route"] == "instant"
    assert (await lab.wait("state.changed", reason="instant_complete"))[
        "state"
    ] == "LISTENING"


async def test_s9_repeated_handshake_cannot_erase_user_lockout(lab):
    await swift_standby(lab)
    task = asyncio.create_task(
        lab.rpc("desktop_run_goal", goal="Open Notes", error="cancelled_by_user")
    )
    await lab.wait("action.execute")
    await lab.send("session.stop", reason="esc_esc")
    await task
    deadline = lab.s.lockout_until_ms
    assert deadline > now_ms()
    assert (await swift_standby(lab))["lockout_until_ms"] == deadline
    await lab.rpc("desktop_run_goal", goal="Open Notes", error="lockout_active")
    await standby(lab, True)


async def test_s5_background_run_survives_standby_and_resume(lab):
    await lab.start()
    job = await research(lab)
    await lab.send("session.stop", reason="stop_button")
    await lab.wait("state.changed", state="IDLE")
    await swift_standby(lab)
    await lab.start()
    await lab.peer.emit("run.completed", output="Finished while asleep")
    assert (await lab.wait("job.update", status="completed"))["job_id"] == job
    assert lab.peer.run_count == 1


async def test_packaged_daemon_launch_key_and_standby_eof(lab, tmp_path):
    path = lab.s.broker.path.with_name("launch.sock")
    proc = await asyncio.create_subprocess_exec(
        str(Path(sys.executable).with_name("opendive-daemon")),
        "--token-stdin",
        "--port",
        "0",
        cwd=tmp_path,
        env={
            "OPENDIVE_MCP_SOCKET": str(path),
            "OPENDIVE_LOG_DIR": str(tmp_path / "launch"),
            "OPENDIVE_HERMES_API_KEY": "wrong-fallback",
        },
        stdin=-1,
        stdout=-1,
        stderr=-1,
    )
    try:
        async with asyncio.timeout(10):
            launch = Launch(token=TOKEN, openrouter_api_key="", hermes_api_key=GATEWAY)
            proc.stdin.write(launch.model_dump_json().encode() + b"\n")
            ready = await proc.stdout.readline()
            assert ready.startswith(b"OPENDIVE_READY ") and path.exists()
            port = json.loads(ready.split(b" ", 1)[1])["port"]
            async with websockets.connect(
                f"ws://127.0.0.1:{port}/ws", additional_headers=AUTH, proxy=None
            ) as ws:
                await ws.send(
                    envelope(
                        "session.start",
                        **(START | {"ptt_enabled": True}),
                        capabilities=CAPABILITIES,
                        hermes_url=lab.url,
                    )
                )
                await ws.send(envelope("session.stop", reason="standby_negotiate"))
                idle = available = False
                while not (idle and available):
                    msg = json.loads(await ws.recv())
                    p = msg["payload"]
                    if msg["type"] == "hermes.status":
                        assert p["available"]
                        available = True
                    if msg["type"] == "state.changed" and p["state"] == "IDLE":
                        assert p["lockout_until_ms"] is None
                        idle = True
                proc.stdin.close()
                assert await proc.wait() == 0
            assert not path.exists()
            output = ready + await proc.stdout.read() + await proc.stderr.read()
            for file in (tmp_path / "launch").rglob("*.jsonl"):
                output += file.read_bytes()
            assert all(
                secret.encode() not in output
                for secret in (TOKEN, GATEWAY, "wrong-fallback")
            )
    finally:
        if proc.returncode is None:
            proc.kill()
            await proc.wait()

"""CPU and loopback measurements using the production codec, Session and ASGI route."""

import asyncio
import base64
import json
import os
import secrets
import socket
import tempfile
import time
import zlib
from pathlib import Path
from statistics import median, quantiles
from uuid import uuid4

import httpx
import orjson
import uvicorn
import websockets

from benchmarks.fixtures import fixture, payload
from opendive_daemon.harness import (
    PROFILES,
    Call,
    Context,
    Router,
    grouped_ax,
    request,
    serialize,
)
from opendive_daemon.main import create_app
from opendive_daemon.protocol import (
    Settings,
    encode,
    parse,
    screen,
    screen_parts,
    unpack,
)
from opendive_daemon.recorder import Recorder
from opendive_daemon.state import Session
from opendive_daemon.tools import Click, catalog
from tests.support import START, envelope, voice


def now():
    return time.perf_counter_ns() / 1e6


def stats(times):
    return {
        "n": len(times),
        "median": round(median(times), 6),
        "p95": round(quantiles(times, n=20, method="inclusive")[-1], 6),
    }


def cpu(fn, n=300):
    t = []
    for _ in range(n + 5):
        start = now()
        fn()
        t.append(now() - start)
    return stats(t[5:])


def dump(obj):
    return json.dumps(obj, ensure_ascii=False, separators=(",", ":")).encode()


ARGS = '{"element_id":"e33","reason":"Select date"}'


def sse(call_id="a", finish=False):
    name = "task_complete" if finish else "mouse_click"
    args = '{"summary":"Selected."}' if finish else ARGS
    chunks = [
        {
            "index": 0,
            "id": call_id,
            "type": "function",
            "function": {"name": name, "arguments": ""},
        }
    ]
    chunks.extend(
        {"index": 0, "function": {"arguments": s}} for s in (args[:15], args[15:])
    )
    return [
        dump({"id": "a", "choices": [{"delta": {"tool_calls": [chunk]}}]})
        for chunk in chunks
    ]


def mock_turn(i):
    data = sse(str(i), i > 10) + [b'{"usage":{"cost":0}}', b"[DONE]"]
    return httpx.Response(
        200, content=b"".join(b"data: " + line + b"\n\n" for line in data)
    )


async def loopback(speed, logging, push=False):
    prof = PROFILES[speed]
    goal, (meta, raw), _ = fixture(width=prof.edge, q=prof.quality)
    frames = [
        meta.model_copy(
            update={
                "frame_id": str(uuid4()),
                "trigger": "post_action" if i else "on_demand",
            }
        )
        for i in range(11)
    ]
    packets = [
        (
            envelope("perception.frame_meta", **m.model_dump()),
            screen(i, m.frame_id, raw),
        )
        for i, m in enumerate(frames)
    ]
    calls = 0

    def reply(req):
        nonlocal calls
        calls += 1
        return mock_turn(calls)

    requests = []
    captured = []
    entries = []
    arrivals = []

    class Timed(Session):
        async def open(self):
            # Voice startup and model inference are measured in benchmarks.voice.
            pass

        async def request_frame(self, reason):
            requests.append(now())
            return await super().request_frame(reason)

        async def capture(self, reason):
            entries.append(now())
            result = await super().capture(reason)
            captured.append(now())
            return result

    def factory(ws, cfg):
        cfg.local_text_log = logging
        return Timed(
            ws,
            cfg,
            Router(httpx.AsyncClient(transport=httpx.MockTransport(reply))),
            voice,
        )

    token = secrets.token_hex(32)
    app = create_app(token, "fixture", factory)
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        sock.listen()
        server = uvicorn.Server(
            uvicorn.Config(
                app, ws="wsproto", access_log=False, log_level="error", lifespan="off"
            )
        )
        task = asyncio.create_task(server.serve(sockets=[sock]))
        try:
            while not server.started:
                await asyncio.sleep(0.005)
            uri = f"ws://127.0.0.1:{sock.getsockname()[1]}/ws"
            wire = {}
            async with websockets.connect(
                uri,
                additional_headers={"Authorization": "Bearer " + token},
                compression=None,
                proxy=None,
            ) as ws:
                await ws.send(
                    envelope(
                        "session.start",
                        **(
                            START
                            | {
                                "speed": speed,
                                **(
                                    {"capabilities": ["post_action_push"]}
                                    if push
                                    else {}
                                ),
                            }
                        ),
                    )
                )
                await ws.send(envelope("user.text_input", text=goal))
                i = 0
                replies = []
                while True:
                    msg = await ws.recv()
                    t = now()
                    e = json.loads(msg)
                    kind, p = e["type"], e["payload"]
                    wire[kind] = len(msg.encode())
                    if kind == "perception.request_frame":
                        arrivals.append(t)
                        a, b = packets[i]
                        i += 1
                        await ws.send(a)
                        await ws.send(b)
                        wire.update(metadata=len(a.encode()), screen=len(b))
                    if kind == "action.execute":
                        ack = envelope(
                            "action.result",
                            batch_id=p["batch_id"],
                            action_id=p["actions"][0]["action_id"],
                            status="ok",
                            completed_count=1,
                            elapsed_ms=0,
                        )
                        wire["result"] = len(ack.encode())
                        replies.append(now())
                        await ws.send(ack)
                        if push:
                            assert len(requests) == 1
                            m = frames[i].model_copy(
                                update={
                                    "batch_id": p["batch_id"],
                                    "observation_id": p["capture_after"][
                                        "observation_id"
                                    ],
                                    "settle_ms": 0.0,
                                    "settled": True,
                                }
                            )
                            await ws.send(
                                envelope("perception.frame_meta", **m.model_dump())
                            )
                            await ws.send(packets[i][1])
                            i += 1
                    if kind == "state.changed" and p["reason"] == "task_complete":
                        break
            assert len(captured) == 11 and len(replies) == 10
        finally:
            server.should_exit = True
            await task

    def diff(a, b):
        if push and len(a) != len(b):
            return None
        if len(a) < 2:
            return None
        return stats([x - y for x, y in zip(a[1:], b[1:], strict=True)])

    return {
        "wire": wire,
        "settle": diff(requests, entries),
        "outbound": diff(arrivals, requests),
        "roundtrip": diff(captured, requests),
        "capture": diff(captured, entries),
        "ack_to_capture": diff(captured, [0] + replies),
        "mock_planning_to_ack": stats(
            [x - y for x, y in zip(replies, captured[:-1], strict=True)]
        ),
    }


async def main(root):
    os.environ["OPENDIVE_LOG_DIR"] = root
    goal, (m, raw), _ = fixture()
    body, *_ = await payload()
    cfg = Settings()
    meta = envelope("perception.frame_meta", **m.model_dump())
    binary = screen(1, m.frame_id, raw)
    chunks = sse()

    def decode(loads):
        call = Call()
        for line in chunks:
            call.merge(loads(line)["choices"][0]["delta"]["tool_calls"][0])
        return Click.model_validate_json(call.arguments)

    def pack_json():
        return httpx.Request("POST", "https://localhost/", json=body).content

    assert orjson.dumps(body) == pack_json()
    start = now()
    additions = []
    histories = {}
    for mode in ("act", "guide"):
        ctx = Context()
        cases = {}
        for i in range(1, 23):
            start = now()
            await ctx.add(
                goal if i == 1 else "", (m, raw), "" if i == 1 else "mouse_click"
            )
            msgs = ctx.messages(Settings(mode=mode), {})
            additions.append(now() - start)
            if i in (1, 3, 10, 20, 21, 22):
                cases[i] = {
                    "images": dump(msgs).count(b"data:image/"),
                    "ax": dump(msgs).count(b"AX:"),
                    "held": sum(t.image is not None for t in ctx.turns),
                    "request_bytes": len(dump(request(Settings(mode=mode), msgs))),
                }
            ctx.turns[-1].history.extend(
                [
                    {
                        "role": "assistant",
                        "content": None,
                        "tool_calls": [Call(str(i), "mouse_click", ARGS).wire()],
                    },
                    {
                        "role": "tool",
                        "tool_call_id": str(i),
                        "content": '{"status":"ok","completed_count":1}',
                    },
                ]
            )
        histories[mode] = cases
    b64 = base64.b64encode(raw)
    ax = body["messages"][1]["content"][0]["text"].split("\nAX:")[1]
    data = {
        "history": histories,
        "bytes": {
            "jpeg": len(raw),
            "binary": len(binary),
            "base64": len(b64),
            "meta": len(meta.encode()),
            "ax": len(ax.encode()),
            "system": len(body["messages"][0]["content"].encode()),
            "tools": len(dump(body["tools"])),
            "pin": len(body["messages"][1]["content"][-1]["text"].encode()),
            "request": len(pack_json()),
        },
    }
    ax_raw = dump(m.model_dump()["ax_elements"])
    ax_zip = zlib.compress(ax_raw, 1)
    assert zlib.decompress(ax_zip) == ax_raw
    data["bytes"].update(
        ax_ipc=len(ax_raw),
        ax_zlib=len(ax_zip),
        ax_zlib_b64=len(base64.b64encode(ax_zip)),
    )
    data["ms"] = {
        "ax_compress": cpu(lambda: zlib.compress(ax_raw, 1)),
        "ax_decompress": cpu(lambda: zlib.decompress(ax_zip)),
        "grouped_ax": cpu(lambda: grouped_ax(m.ax_elements)),
        "serializer": cpu(lambda: serialize(body)),
        "ax_dump": cpu(
            lambda: dump(
                {
                    e.id: [e.role, e.label or "", e.value or "", e.bounds]
                    for e in m.ax_elements
                }
            )
        ),
        "catalog_cold": cpu(lambda: (catalog.cache_clear(), catalog(False)), n=10),
        "context_add_messages": stats(additions),
        "b64": cpu(lambda: base64.b64encode(raw).decode()),
        "meta_parse": cpu(lambda: parse(meta)),
        "binary": cpu(lambda: screen_parts(unpack(binary)[3])),
        "tools_cached": cpu(lambda: catalog(False)),
        "request": cpu(lambda: request(cfg, body["messages"])),
        "httpx_build": cpu(pack_json),
        "json": cpu(lambda: dump(body)),
        "orjson": cpu(lambda: orjson.dumps(body)),
        "json_sse": cpu(lambda: decode(json.loads)),
        "orjson_sse": cpu(lambda: decode(orjson.loads)),
        "encode": cpu(
            lambda: encode(
                "perception.request_frame",
                reason="post_action",
                max_edge=1280,
                quality=75,
            )
        ),
    }
    rec = Recorder()
    rec.start(uuid4(), True)
    await rec.flush()
    samples = []
    t = now()
    for _ in range(40):
        start = now()
        rec.inbound("perception.frame_meta", m, meta)
        rec.frame(m, raw)
        rec.event("llm.request", **body)
        samples.append(now() - start)
    await rec.close()
    data["ms"]["recorder_avg_including_drain"] = (now() - t) / 40
    data["ms"]["recorder_enqueue"] = stats(samples)
    assert not rec.dropped
    data["bytes"]["recording_per_triplet"] = (
        sum(p.stat().st_size for p in Path(root).rglob("*") if p.is_file()) / 40
    )
    data["profile_history"] = {}
    for speed, prof in PROFILES.items():
        goal, frame, _ = fixture(width=prof.edge, q=prof.quality)
        ctx = Context()
        cfg = Settings(mode="guide", speed=speed)
        for i in range(1, 21):
            await ctx.add(
                goal if i == 1 else "", frame, "" if i == 1 else "mouse_click"
            )
            if i == 20:
                data["profile_history"][speed] = len(
                    serialize(
                        request(
                            cfg,
                            ctx.messages(cfg, {}),
                            capabilities=frozenset({"roi_capture"}),
                        )
                    )
                )
                break
            ctx.turns[-1].history.extend(
                [
                    {
                        "role": "assistant",
                        "content": None,
                        "tool_calls": [Call(str(i), "mouse_click", ARGS).wire()],
                    },
                    {
                        "role": "tool",
                        "tool_call_id": str(i),
                        "content": '{"status":"ok","completed_count":1}',
                    },
                ]
            )
    data["loopback"] = {}
    for speed in PROFILES:
        data["loopback"][speed + "_push"] = await asyncio.wait_for(
            loopback(speed, True, True), 10
        )
        for enabled in [False, True]:
            data["loopback"][f"{speed}_{enabled}"] = await asyncio.wait_for(
                loopback(speed, enabled), 10
            )
    return data


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir=Path(__file__).parent) as root:
        print(json.dumps(asyncio.run(main(root)), indent=2))

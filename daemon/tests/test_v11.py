import asyncio
import json
from time import monotonic

import pytest

from opendive_daemon.protocol import screen, unpack
from opendive_daemon.state import uid

from .support import START, emit, frame, session
from .test_observation import ack, nth


async def negotiated(*caps, **changes):
    s = await session()
    await emit(s, "session.start", **(START | changes), capabilities=list(caps))
    return s


async def pair(s, trigger="post_action", **kwargs):
    m = frame(trigger=trigger, **kwargs)
    await s.handle("perception.frame_meta", m)
    await s.binary(*unpack(screen(1, m.frame_id, b"new")))
    return m


@pytest.mark.anyio
@pytest.mark.parametrize("fallback", [None, "push", "pull"])
async def test_push(fallback):
    s = await negotiated("post_action_push", "frame_timing", "future", speed="fastest")
    try:
        t = asyncio.create_task(
            s.tool("focus_app", json.dumps({"app_name": "Calendar", "reason": "open"}))
        )
        batch = await nth(s, "action.execute", 1)
        opt = batch["capture_after"]
        oid = opt["observation_id"]
        assert opt == {
            "observation_id": oid,
            "max_edge": 768,
            "quality": 65,
            "include_ax": True,
            "settle_ms_max": 70,
        }
        ids = {"observation_id": oid, "batch_id": batch["batch_id"]}
        await pair(s, **ids)
        start = monotonic()
        await ack(s, batch)
        await pair(s, **(ids | {"batch_id": uid()}))
        await pair(s, **(ids | {"observation_id": uid()}))
        assert not s.push.frame
        await t
        task = asyncio.create_task(s.capture("post_action"))
        if fallback:
            req = await nth(s, "perception.request_frame", 1)
            assert monotonic() - start >= 0.145 and req["request_id"] == oid
            if fallback == "pull":
                ids.pop("batch_id")
        good = await pair(
            s, **ids, settled=True, settle_ms=12.5, timing={"ax_ms": 3.4, "bytes": 3}
        )
        await pair(s, **ids)
        assert (await asyncio.wait_for(task, 0.1))[0] == good
        assert len(s.ws.get("perception.request_frame")) == int(bool(fallback))
        await pair(s, **ids)
        assert s.frame[0] == good
    finally:
        await s.close()


@pytest.mark.anyio
async def test_v1_reset():
    s = await negotiated("post_action_push")
    await emit(s, "session.start", **START)
    assert not s.capabilities
    t = asyncio.create_task(s.tool("wait", '{"ms":100,"reason":"wait"}'))
    batch = await nth(s, "action.execute", 1)
    assert "capture_after" not in batch
    await ack(s, batch)
    await t
    await s.close()


@pytest.mark.anyio
async def test_roi_to_click():
    from .test_observation import DONE, capture, response, scripted

    router, requests = scripted(
        response(
            ("inspect_region", {"x1": 200, "y1": 100, "x2": 600, "y2": 900}), DONE
        ),
        response(("mouse_click", {"x": 250, "y": 500, "reason": "select"})),
        response(DONE),
    )
    s = await session(router, openrouter_api_key="test")
    try:
        await emit(s, "session.start", **START, capabilities=["roi_capture"])
        await s.utterance("inspect then click")
        task = s.task
        m = await capture(s, 1)
        req = await nth(s, "perception.request_frame", 2)
        assert req == {
            "request_id": req["request_id"],
            "reason": "roi",
            "include_ax": False,
            "basis_frame_id": m.frame_id,
            "max_edge": 1024,
            "quality": 75,
            "roi": [200, 100, 600, 900],
        }
        await pair(
            s,
            "roi",
            observation_id=uid(),
            basis_frame_id=m.frame_id,
            roi=req["roi"],
            ax_elements=[],
        )
        await pair(
            s,
            "roi",
            observation_id=req["request_id"],
            basis_frame_id=m.frame_id,
            roi=req["roi"],
            ax_elements=[],
        )
        batch = await nth(s, "action.execute", 1)
        assert [batch["actions"][0]["args"][k] for k in ("x", "y")] == [300, 500]
        assert "CROP" in str(requests[1]) and "inspect_region" in str(
            requests[0]["tools"]
        )
        await ack(s, batch)
        await capture(s, 3)
        await task
        assert "CROP" not in requests[-1]["messages"][-1]["content"][0]["text"]
    finally:
        await s.close()


def test_grouped_ambiguous():
    from opendive_daemon.harness import grouped_ax
    from opendive_daemon.protocol import Element

    rows = grouped_ax(
        [
            Element(id=f"e{i}", label=l, role="AXButton", bounds=[1, 2, 3, 4])
            for i, l in enumerate(["Open", "Open", "", "New"])
        ]
    )
    assert rows.count("AXButton") == 1 and rows.count("[1,2,3,4]") == 3
    assert all(f"e{i}=" in rows for i in range(4))


@pytest.mark.anyio
async def test_numbered_ax_keeps_sparse_ids_and_forgets_old_matches():
    from opendive_daemon.harness import Context
    from opendive_daemon.protocol import Settings

    ctx = Context()
    rows = [
        {
            "id": eid,
            "label": f"Meeting {n}",
            "role": "AXButton",
            "bounds": [0, 10, 20, 30],
        }
        for n, eid in [(6, "e67"), (12, "e3"), (9, "e009")]
    ]
    await ctx.add("Select meeting 12", (frame(ax_elements=rows), b"one"))
    msg = ctx.messages(Settings(), {})[-1]["content"]
    assert 'AXButton "Meeting #" e67=6 e3=12 e009=9' in msg[0]["text"]
    assert '"e3": "Meeting 12"' in msg[-1]["text"]
    await ctx.add("", (frame(ax_elements=[]), b"two"))
    history = ctx.messages(Settings(mode="guide"), {})
    assert "e3=" not in str(history)
    assert "matching_AX_IDs" not in history[-1]["content"][-1]["text"]


@pytest.mark.anyio
async def test_crop_batch_and_guide_overlay_mapping():
    s = await negotiated("roi_capture")
    try:
        s.observed = frame(trigger="roi", roi=[100, 200, 500, 800], ax_elements=[])
        args = {
            "actions": [
                {
                    "tool": "mouse_drag",
                    "args": {
                        "from_x": 0,
                        "from_y": 0,
                        "to_x": 1000,
                        "to_y": 1000,
                        "reason": "drag",
                    },
                },
                {
                    "tool": "scroll",
                    "args": {
                        "x": 500,
                        "y": 500,
                        "dx": 0,
                        "dy": -10,
                        "reason": "scroll",
                    },
                },
            ]
        }
        task = asyncio.create_task(s.tool("batch_actions", json.dumps(args)))
        batch = await nth(s, "action.execute", 1)
        assert batch["actions"][0]["args"] == {
            "from_x": 100,
            "from_y": 200,
            "to_x": 500,
            "to_y": 800,
        }
        assert batch["actions"][1]["args"] == {"x": 300, "y": 500, "dx": 0, "dy": -10}
        await ack(s, batch, count=2)
        await task
        s.cfg.mode = "guide"
        await s.tool(
            "annotate_draw",
            json.dumps({"strokes": [{"points": [[0, 0], [500, 500], [1000, 1000]]}]}),
        )
        data = s.ws.get("overlay.command")[-1]["annotation"]["data"]
        assert data["strokes"][0]["points"] == [[100, 200], [300, 500], [500, 800]]
    finally:
        await s.close()


@pytest.mark.anyio
async def test_push_metadata_must_follow_ack():
    s = await negotiated("post_action_push")
    try:
        t = asyncio.create_task(s.tool("wait", '{"ms":100,"reason":"wait"}'))
        b = await nth(s, "action.execute", 1)
        ids = {
            "observation_id": b["capture_after"]["observation_id"],
            "batch_id": b["batch_id"],
        }
        stale = frame(trigger="post_action", **ids)
        await s.handle("perception.frame_meta", stale)
        await ack(s, b)
        await s.binary(*unpack(screen(1, stale.frame_id, b"stale")))
        await t
        assert not s.push.frame
        fresh = await pair(s, **ids)
        assert (await s.capture("post_action"))[0] == fresh
    finally:
        await s.close()

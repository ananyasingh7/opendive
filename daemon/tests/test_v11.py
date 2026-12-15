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

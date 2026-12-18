"""Proposal 27. Only planner fields with pixel units change coordinates."""

import asyncio
import json

import pytest

from opendive_daemon import clock_face
from opendive_daemon.coordinates import PixelError, normalized
from opendive_daemon.harness import Context, request, serialize
from opendive_daemon.protocol import CAPABILITIES, Settings
from opendive_daemon.tools import catalog

from .support import START, emit, frame, session
from .test_harness import sse, tool
from .test_observation import DONE, ack, nth, response, scripted
from .test_v11 import pair

pytestmark = pytest.mark.anyio
CAPS = frozenset(CAPABILITIES)
DRAG = {
    "reason": "resize",
    "from_x_px": 585,
    "from_y_px": 403,
    "to_x_px": 840,
    "to_y_px": 403,
}


@pytest.mark.parametrize(
    "height,y,expected",
    [
        (730, 403, 552),
        (730, 335, 459),
        (730, 467, 640),
        (730, 472, 647),
        (576, 326, 566),
        (576, 258, 448),
        (576, 395, 686),
    ],
)
async def test_axes_are_independent(height, y, expected):
    args = normalized("mouse_drag", DRAG | {"from_y_px": y}, (1024, height))
    assert args["from_x"] == 571 and args["from_y"] == expected
    assert not any(k.endswith("_px") for k in args)
    assert normalized("mouse_drag", args, (1024, height)) == args
    assert normalized("mouse_path", {"points_px": [[585, y], [0, 0]]}, (1024, height))[
        "points"
    ][0] == [571, expected]


@pytest.mark.parametrize(
    "bad",
    [
        {"x_px": 0},
        {"x_px": -1, "y_px": 4},
        {"x_px": 1024, "y_px": 4},
        {"x_px": True, "y_px": 4},
        {"x_px": 1, "y_px": 730},
        {"x": 2, "x_px": 1, "y_px": 5},
        {"element_id": "e1", "x_px": 1, "y_px": 4},
    ],
)
async def test_ambiguous_or_outside(bad):
    with pytest.raises(PixelError):
        normalized("mouse_click", bad, (1024, 730))


async def test_ordinary_catalog_is_unchanged():
    c = Context()
    cfg = Settings()
    screen = (frame(width=1024, height=730), b"test")

    async def build(goal):
        await c.add(goal, screen)
        return request(cfg, c.messages(cfg, {}), capabilities=CAPS)

    normal = await build("Click Save")
    original = serialize(normal["tools"])
    assert b"from_x_px" not in serialize(normal)
    for goal in (
        "Insert one wide blue rectangle with a solid fill.",
        "Insert a single diagonal line sloping down.",
        "Build a clock",
    ):
        payload = await build(goal)
        assert b"from_x_px" in serialize(payload) and b"points_px" in serialize(payload)
        assert "mouse_px_size_wh" in str(payload)
        assert "Never copy pixels" not in str(payload)
    assert (
        serialize(normal["tools"])
        == original
        == serialize((await build("Click Save"))["tools"])
    )
    assert serialize(catalog(False, CAPS, pixels=False)) == serialize(
        catalog(False, CAPS)
    )
    assert b"from_x_px" not in serialize(
        await build("Click the blue circle on the canvas")
    )
    cfg.mode = "guide"
    assert b"from_x_px" not in serialize(await build("Draw an arrow"))


async def test_pixel_path_maps_crop_once_and_fails_when_stale():
    s = await session()
    try:
        s.capabilities = CAPS
        full = frame()
        s.frame = full, b"full"
        s.observed = frame(
            roi=[250, 100, 750, 900],
            basis_frame_id=full.frame_id,
            width=1024,
            height=576,
        )
        await s.context.add("Drag endpoint", (s.observed, b"crop"))
        raw = json.dumps({"points_px": [[0, 0], [512, 288]], "modifiers": ["shift"]})
        call = asyncio.create_task(s.tool("mouse_path", raw))
        b = await s.ws.wait("action.execute")
        args = b["actions"][0]["args"]
        assert args["points"] == [[250, 100], [500, 500]] and "points_px" not in args
        await ack(s, b)
        await call
        s.observed = frame(width=1024, height=730)
        assert "Changed" in await s.tool("mouse_path", raw)
        assert len(s.ws.get("action.execute")) == 1
    finally:
        await s.close()


async def test_streamed_pixel_batch_is_validated_and_normalized_once():
    first = {"tool": "mouse_drag", "args": DRAG}
    second = {
        "tool": "mouse_click",
        "args": {"x_px": 512, "y_px": 365, "reason": "deselect"},
    }
    raw = (
        sse(tool(0, '{"actions":[' + json.dumps(first), "batch_actions"))
        + sse(tool(0, "," + json.dumps(second) + "]}"))
        + sse(usage={"cost": 0})
        + b"data: [DONE]\n\n"
    )
    router, reqs = scripted(raw, response(DONE))
    s = await session(router, openrouter_api_key="mock")
    try:
        await emit(s, "session.start", **START, capabilities=CAPABILITIES[:7])
        await s.utterance("Resize the selection")
        task = s.task
        await nth(s, "perception.request_frame", 1)
        await pair(s, "on_demand", width=1024, height=730)
        for i in (1, 2):
            b = await nth(s, "action.execute", i)
            args = b["actions"][0]["args"]
            assert "_px" not in str(b)
            if i == 1:
                assert args["from_y"] == 552
            else:
                assert args["y"] == 500
            await ack(s, b)
        await pair(
            s,
            batch_id=b["batch_id"],
            observation_id=b["capture_after"]["observation_id"],
        )
        await task
        assert "Batch stream interrupted" not in str(reqs[1])
        assert len(s.ws.get("action.execute")) == 2
    finally:
        await s.close()


DIAL = [510, 360, 100, 565, 360, 510, 280]


@pytest.mark.parametrize(
    "dial,ok",
    [
        (DIAL, True),
        ([], False),
        ([510, 360, 100, 510, 310, 510, 280], False),
        ([510, 360, 100, 455, 360, 510, 280], False),
        ([510, 360, 100, 565, 360, 510, 740], False),
    ],
)
async def test_review_clock_geometric_requirements(dial, ok):
    assert (clock_face.missing("Clock at 3:00", dial, (1024, 730)) is None) == ok
    assert clock_face.angles("Show 10:10") == (305, 60)


@pytest.mark.parametrize(
    "goal",
    [
        "Draw an analog clock with a circular face and two dark hands.",
        "Draw a clear analog clock showing 3:00, with a circular face and two contrasting hands.",
    ],
)
async def test_circle_alone_cannot_finish_clock(goal):
    def review(dial):
        return response(
            (
                "review",
                {
                    "summary": "The clock is complete.",
                    "completed": ["Dial", "Hour hand", "Minute hand"],
                    "remaining": [],
                    "dial_px": dial,
                },
            )
        )

    def hand(x, y):
        return response(("mouse_path", {"points_px": [[510, 360], [x, y]]}))

    router, requests = scripted(
        response(("mouse_click", {"element_id": "e1", "reason": "insert circle"})),
        response(DONE),
        review([]),
        hand(565, 360),
        hand(510, 280),
        response(DONE),
        review(DIAL),
    )
    s = await session(router, openrouter_api_key="mock")
    try:
        await emit(s, "session.start", **START, capabilities=CAPABILITIES[:7])
        await s.utterance(goal)
        task = s.task

        async def observe(n):
            await nth(s, "perception.request_frame", n)
            await pair(s, "on_demand", width=1024, height=730)

        await observe(1)
        for i in (1, 2, 3):
            b = await nth(s, "action.execute", i)
            assert not s.ws.get("turn.outcome")
            await ack(s, b)
            await pair(
                s,
                batch_id=b["batch_id"],
                observation_id=b["capture_after"]["observation_id"],
                width=1024,
                height=730,
            )
            if i == 1:
                await observe(2)
        await asyncio.wait_for(task, 1)
        assert "Completion rejected" in str(requests[3]["messages"])
        for req in (requests[2], requests[-1]):
            assert [t["function"]["name"] for t in req["tools"]] == ["review"]
            assert "dial_px" in str(req["tools"])
            assert "Calendar is visible" not in str(req["messages"])
        [out] = s.ws.get("turn.outcome")
        assert out["code"] == "ok" and out["actions"] == 3
        assert out["completed"] == ["Dial", "Hour hand", "Minute hand"]
    finally:
        await s.close()

"""Reproduce the Freeform toolbar misses with synthetic frames and native replies."""

import asyncio
import json

import pytest

from opendive_daemon.harness import Context
from opendive_daemon.protocol import Settings
from opendive_daemon.tools import catalog

from .support import frame, session
from .test_live_regressions import wait_audio
from .test_observation import ack, nth, response, scripted
from .test_v11 import pair

pytestmark = pytest.mark.anyio


async def test_normalized_frame_and_pointer_tools():
    ctx = Context()
    await ctx.add("Build a globe", (frame(width=1024, height=576), b"image"))
    messages = ctx.messages(Settings(), {})
    header = messages[-1]["content"][0]["text"].split("\nAX:")[1].splitlines()[0]
    assert json.loads(header)["coords"] == "0..1000"
    assert not any(k in header for k in ("width", "height", "pixels", "1024", "576"))
    assert "never guess coordinates" in messages[0]["content"]
    hints = {
        t["function"]["name"]: t["function"]["description"]
        for t in catalog(False, frozenset({"roi_capture"}))
    }
    for name in ("mouse_click", "mouse_move", "mouse_drag", "inspect_region"):
        assert "0..1000 normalized" in hints[name]


@pytest.mark.parametrize(
    "tool,args,field",
    [
        ("inspect_region", {"x1": 500, "y1": 90, "x2": 1024, "y2": 200}, "x2=1024"),
        (
            "batch_actions",
            {
                "actions": [
                    {
                        "tool": "mouse_click",
                        "args": {"x": 480, "y": -1, "reason": "style"},
                    }
                ]
            },
            "y=-1",
        ),
    ],
)
async def test_invalid_coordinate_recovery(tool, args, field):
    s = await session()
    try:
        s.capabilities = frozenset({"roi_capture"})
        error = await s.tool(tool, json.dumps(args))
        assert all(k in error for k in (field, "0..1000", "normalized", "never pixels"))
        assert not s.ws.get("action.execute")
        assert not s.ws.get("perception.request_frame")
    finally:
        await s.close()


@pytest.mark.parametrize(
    "outcomes",
    [
        ["Rex", "refocus", "Chrome"],
        ["Rex", "Rex"],
        ["refused", "refused", "refused"],
        ["both", "refocus", "Chrome"],
        ["refused", "Freeform", "refused", "Freeform", "refused"],
        ["refused", "Rex"],
    ],
)
async def test_stop_after_two_focus_misses_or_three_refusals(outcomes):
    focus = ("focus_app", {"app_name": "Freeform", "reason": "Recover"})

    def click(i):
        x, y = (766, 228) if not i else (480, 94)
        return "mouse_click", {"x": x, "y": y, "reason": "Style"}

    router, requests = scripted(
        *(
            response(focus if app == "refocus" else click(i))
            for i, app in enumerate(outcomes)
        )
    )
    s = await session(router, openrouter_api_key="mock")
    try:
        s.capabilities = frozenset({"post_action_push"})
        s.voice.warm(True)
        await s.voice.loading
        await s.utterance("Build me a globe in Freeform")
        task = s.task
        await nth(s, "perception.request_frame", 1)
        await pair(s, "on_demand", frontmost_app={"name": "Freeform"})
        for i, app in enumerate(outcomes, 1):
            batch = await nth(s, "action.execute", i)
            if app == "both":
                # A native error and a focus change describe one click.
                await ack(s, batch, "error", "off_target: wrong window", 1)
                app = "Rex"
            elif app == "refused":
                await ack(s, batch, "error", "off_target: outside observed app", 0)
            else:
                await ack(s, batch)
            await pair(
                s,
                batch_id=batch["batch_id"],
                observation_id=batch["capture_after"]["observation_id"],
                frontmost_app={
                    "name": "Freeform" if app in ("refocus", "refused") else app
                },
            )
        await asyncio.wait_for(task, 1)
        hint = requests[1]["messages"][-1]["content"][0]["text"]
        assert "normalized 0..1000" in hint and "focus_app" in hint
        assert len(s.ws.get("action.execute")) == len(requests) == len(outcomes)
        assert s.ws.get("state.changed")[-1]["reason"] == "off_target_limit"
        assert any(
            e["role"] == "assistant" and "locate the control" in e["text"]
            for e in s.ws.get("transcript.append")
        )
        await wait_audio(s, 1)
    finally:
        await s.close()

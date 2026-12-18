"""Replays of the self-focus, checkpoint and palette failures."""

import asyncio
import json

import pytest

from opendive_daemon import canvas
from opendive_daemon.outcomes import Outcome
from opendive_daemon.progress import Progress
from opendive_daemon.protocol import CAPABILITIES
from opendive_daemon.state import uid
from opendive_daemon.tools import Click, MousePath, public_speech, review_text

from .support import START, emit, frame, session
from .test_harness import sse, tool
from .test_observation import DONE, FOCUS, ack, nth, response, scripted
from .test_v11 import pair

pytestmark = pytest.mark.anyio


def button(key, label, bounds=(520, 890, 545, 930)):
    return {"id": key, "label": label, "role": "AXButton", "bounds": list(bounds)}


def action(name, **args):
    return {"tool": name, "args": args | {"reason": "draw"}}


@pytest.mark.parametrize(
    "name",
    ["OpenDive", "com.opendive.app", "  oPeN Dive.APP ", "/Applications/OpenDive.app"],
)
@pytest.mark.parametrize("batch", [False, True])
async def test_self_focus_cannot_reopen_assistant(name, batch):
    s = await session()
    try:
        focus = action("focus_app", app_name=name)
        if batch:
            result = await s.tool(
                "batch_actions",
                json.dumps({"actions": [action("mouse_click", x=1, y=1), focus]}),
            )
        else:
            result = await s.tool("focus_app", json.dumps(focus["args"]))
        assert "target app" in result and "fresh frame" in result
        assert not s.ws.get("action.execute") and s.progress.dispatched == 0
    finally:
        await s.close()


async def test_self_focus_recovers_on_new_observation():
    router, requests = scripted(
        response(("focus_app", {"app_name": "OpenDive", "reason": "focus board"})),
        response(FOCUS),
        response(DONE),
    )
    s = await session(router, openrouter_api_key="mock")
    try:
        await emit(s, "session.start", **START, capabilities=CAPABILITIES[:7])
        await s.utterance("Check the Calendar window")
        task = s.task
        for i in (1, 2):
            await nth(s, "perception.request_frame", i)
            await pair(s, "on_demand", frontmost_app={"name": "OpenDive"})
        batch = await s.ws.wait("action.execute")
        assert batch["actions"][0]["args"]["app_name"] == "Calendar"
        assert "Cannot focus OpenDive" in str(requests[1]["messages"])
        await ack(s, batch)
        await pair(
            s,
            batch_id=batch["batch_id"],
            observation_id=batch["capture_after"]["observation_id"],
            frontmost_app={"name": "Calendar"},
        )
        await task
        assert s.ws.get("turn.outcome")[0]["actions"] == 1
    finally:
        await s.close()


@pytest.mark.parametrize(
    "done,summary",
    [
        (
            ["The board has a solid circular face but no hands. ".ljust(130, "x")],
            "No hands visible.",
        ),
        ([], "Only one solid circle is visible. " + "y" * 310),
    ],
)
async def test_review_lengths_do_not_discard_missing_parts(done, summary):
    left = [
        "Add the hour hand",
        "Add a contrasting minute hand",
        "Verify the requested time " + "z" * 120,
    ]
    assert len(done[0] if done else summary) == (130 if done else 344)
    router, _ = scripted(
        response(
            (
                "review",
                {
                    "completed": done,
                    "remaining": left,
                    "summary": summary,
                    "dial_px": [],
                },
            )
        )
    )
    s = await session(router, openrouter_api_key="mock")
    try:
        s.outcome = Outcome(uid())
        snapshot = frame(), b"image"
        await s.context.add("Draw a clock showing 2:20", snapshot)
        assert await s.review(snapshot)
        assert s.outcome.remaining[:2] == left[:2]
        assert len(s.outcome.remaining[2]) == 96
        assert len(s.outcome.message) == min(320, len(summary))
        assert [len(i) for i in s.outcome.completed] == ([96] if done else [])
        assert "inconclusive" not in s.context.turns[-1].text
    finally:
        await s.close()


async def test_review_preserves_privacy_filter():
    assert not review_text("The user is asking for a clock." + "x" * 350, 320)
    assert review_text("  Goal   needs \n  a title  ", 96) == "Goal needs a title"
    assert not public_speech("x" * 321)


async def test_palette_changes_never_grant_another_window():
    p = Progress(ceiling=54, dispatched=18)
    p.visual_edits.add("face")
    assert p.checkpoint((frame(), b"face"), visual=True)
    assert p.grant == "verified_visual_edit"
    p.dispatched = 36
    for i in range(6):
        base = frame(ax_elements=[button("e18", f"rgb {i} 1 1 1")])
        new = frame(
            ax_elements=[
                *base.ax_elements,
                {
                    "id": "e2",
                    "label": f"Swatch {i}",
                    "role": "AXStaticText",
                    "bounds": [10, 10, 40, 40],
                },
            ]
        )
        p.track(
            [("mouse_click", Click(x=533, y=910, reason="pick"))],
            base,
            new,
            True,
            (b"old", bytes([i])),
        )
    assert p.effects >= 4
    assert not p.checkpoint((new, b"swatch"), visual=True)
    assert p.budget == 36 and p.grant is None
    added = frame(
        ax_elements=[
            {
                "role": "AXLayoutItem",
                "id": "e2",
                "label": "Connector",
                "bounds": [10, 10, 40, 40],
            }
        ]
    )
    p.track([("mouse_path", MousePath(points=[[1, 2], [5, 8]]))], base, added, True)
    assert p.checkpoint((added, b"line"))
    assert p.grant == "persistent_ax_content" and p.budget == 54


async def test_palette_cycle_mixed_targets_and_recycled_ids():
    p = Progress()
    for i in range(6):
        key = f"e{i + 11}"
        label = "rgb 1 1 1 1" if i % 2 else "Choose a color"
        before = frame(ax_elements=[button(key, label)])
        arg = {"element_id": key} if i % 3 else {"x": 529 + i, "y": 910}
        p.pending = [("mouse_click", Click(**arg, reason="change color"))]
        hint = p.observe((before, b"before"), (frame(), bytes([i])))
    assert "Stop repeating" in hint
    assert p.would_repeat(
        [("mouse_click", Click(x=534, y=910, reason="retry"))],
        frame(ax_elements=[button("e22", "Choose a color")]),
    )
    assert not p.would_repeat(
        [("mouse_click", Click(element_id=key, reason="insert"))],
        frame(ax_elements=[button(key, "Insert Line")]),
    )


@pytest.mark.parametrize(
    "surface",
    [
        [{"role": "AXPopover", "id": "e1", "bounds": [200, 300, 500, 700]}],
        [button(f"e{i}", f"rgb {i} 0 1 1") for i in range(6)],
    ],
)
async def test_popover_prevents_stroke_and_false_completion(surface):
    s = await session()
    try:
        s.capabilities = frozenset(CAPABILITIES)
        s.observed = frame(ax_elements=surface)
        s.frame = (s.observed, b"image")
        await s.context.add("Place three circles in a row", s.frame)
        assert s.context.precision
        assert (
            await s.tool("mouse_path", '{"points":[[100,200],[300,400]]}')
            == canvas.CLOSE
        )
        assert await s.tool("task_complete", '{"summary":"Done."}') == canvas.CLOSE
        assert not s.ws.get("action.execute")
        assert not any(p["text"] == "Done." for p in s.ws.get("transcript.append"))
    finally:
        await s.close()


async def test_obstructed_and_unchanged_strokes_switch_strategy():
    path = MousePath(points=[[500, 553], [500, 499]])
    blocked = frame(
        ax_elements=[button("e4", "Stroke Color Inspector", [490, 543, 511, 575])]
    )
    assert "control" in canvas.stroke_error("mouse_path", path, blocked, False)
    assert "Selection" in canvas.stroke_error("mouse_path", path, frame(), True)
    p = Progress()
    p.pending = [("mouse_path", path)]
    same = (frame(), b"same")
    assert canvas.SWITCH in p.observe(same, same)
    assert p.would_repeat([("mouse_path", path)], same[0])


@pytest.mark.parametrize("streamed", [True, False])
async def test_palette_and_stroke_never_run_on_same_observation(streamed):
    pick = action("mouse_click", element_id="e18")
    stroke = action("mouse_path", points=[[500, 553], [500, 499]])
    if streamed:
        raw = (
            sse(tool(0, '{"actions":[' + json.dumps(pick), "batch_actions"))
            + sse(tool(0, "," + json.dumps(stroke) + "]}"))
            + sse(usage={"cost": 0})
            + b"data: [DONE]\n\n"
        )
    else:
        raw = response(("batch_actions", {"actions": [pick, stroke]}))
    router, reqs = scripted(raw, response(DONE))
    s = await session(router, openrouter_api_key="mock")
    try:
        await emit(s, "session.start", **START, capabilities=CAPABILITIES[:7])
        await s.utterance("Draw a line")
        task = s.task
        await nth(s, "perception.request_frame", 1)
        await pair(s, "on_demand", ax_elements=[button("e18", "Choose a color")])
        if streamed:
            b = await s.ws.wait("action.execute")
            await ack(s, b)
            await pair(
                s,
                batch_id=b["batch_id"],
                observation_id=b["capture_after"]["observation_id"],
            )
        else:
            await nth(s, "perception.request_frame", 2)
            await pair(s, "on_demand")
        await asyncio.wait_for(task, 1)
        assert [
            a["tool"] for b in s.ws.get("action.execute") for a in b["actions"]
        ] == (["mouse_click"] if streamed else [])
        assert canvas.SEPARATE in str(reqs[-1]["messages"])
        assert canvas.GUIDANCE in reqs[0]["messages"][0]["content"]
    finally:
        await s.close()

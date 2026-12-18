import asyncio
from types import SimpleNamespace

import pytest

from opendive_daemon.progress import Progress, budget_ceiling
from opendive_daemon.tools import Click, TypeText

from .support import START, emit, frame, session
from .test_observation import CLICK, ack, nth, response, scripted
from .test_v11 import pair

pytestmark = pytest.mark.anyio


def controls(opened):
    return [
        {
            "id": "e13" if opened else "e18",
            "role": "AXButton",
            "label": "rgb 0 0 0 1" if opened else "Choose a color",
            "value": None if opened else "white",
            "bounds": [3, 5, 23, 26],
        }
    ]


async def test_palette_cycle_changes_strategy_before_action_seven():
    steps = [
        ("mouse_click", {"element_id": "e13" if i % 2 else "e18", "reason": "color"})
        for i in range(7)
    ]
    router, requests = scripted(*(response(step) for step in steps))
    s = await session(router, openrouter_api_key="mock")
    try:
        await emit(
            s,
            "session.start",
            **START,
            capabilities=["post_action_push", "turn_outcomes"],
        )
        await s.utterance("Build a clock")
        task = s.task
        await nth(s, "perception.request_frame", 1)
        await pair(s, "on_demand", ax_elements=controls(False))
        for i in range(6):
            b = await nth(s, "action.execute", i + 1)
            await ack(s, b)
            await pair(
                s,
                batch_id=b["batch_id"],
                observation_id=b["capture_after"]["observation_id"],
                ax_elements=controls(i % 2 == 0),
            )
        await asyncio.wait_for(task, 1)
        assert "Stop repeating this control" in str(requests[-1])
        assert len(s.ws.get("action.execute")) == 6
        assert s.ws.get("turn.outcome")[-1]["code"] == "loop_detected"
    finally:
        await s.close()


async def test_refusal_refunds_only_suffix():
    p = Progress()
    steps = [("mouse_click", Click(x=1, y=5, reason="select"))] * 3
    p.dispatch(steps)
    p.acknowledge(
        steps,
        SimpleNamespace(
            status="error", completed_count=1, error="off_target: bad coordinates"
        ),
    )
    assert p.dispatched == 1 and p.refused_count == 2 and p.misses == 1


@pytest.mark.parametrize(
    "goal,ceiling",
    [("Click Save", 18), ("Type details and then rename", 36), ("Build a chart", 54)],
)
async def test_repeated_checkpoints_need_distinct_persistent_content(goal, ceiling):
    p = Progress(ceiling=budget_ceiling(goal))
    assert p.ceiling == ceiling
    f = frame()
    for i in range(3):
        p.dispatched = p.budget
        assert not p.checkpoint((f, b"changed"))
        updated = frame(
            ax_elements=[
                *f.ax_elements,
                *[
                    {
                        "id": f"e{10 + i * 2 + j}",
                        "label": f"item {i}-{j}",
                        "role": "AXTextField",
                        "bounds": [1, 1, 2, 2],
                    }
                    for j in range(2)
                ],
            ]
        )
        p.track([("type_text", TypeText(text="item", reason="add"))], f, updated, True)
        assert p.checkpoint((updated, b"image")) == (18 * (i + 1) < ceiling)
        f = updated
    assert p.budget == ceiling


@pytest.mark.parametrize("action", ["review", "mouse_click", "batch_actions"])
async def test_limit_verifies_fresh_frame_without_input(action):
    review = {
        "completed": ["Face"],
        "remaining": ["Hands"],
        "summary": "The face is ready but the hands are missing.",
    }
    batch = {"actions": [{"tool": CLICK[0], "args": CLICK[1]}]}
    args = {"review": review, "mouse_click": CLICK[1], "batch_actions": batch}
    router, requests = scripted(response(CLICK), response((action, args[action])))
    s = await session(router, openrouter_api_key="mock")
    try:
        await emit(
            s,
            "session.start",
            **START,
            capabilities=["turn_outcomes", "post_action_push"],
        )
        await s.utterance("Build a clock")
        task = s.task
        s.progress.dispatched = 17
        await nth(s, "perception.request_frame", 1)
        await pair(s, "on_demand")
        b = await s.ws.wait("action.execute")
        await ack(s, b)
        await pair(
            s,
            batch_id=b["batch_id"],
            observation_id=b["capture_after"]["observation_id"],
            ax_elements=controls(True),
        )
        await asyncio.wait_for(task, 1)
        assert len(s.ws.get("action.execute")) == 1
        assert len(requests) == 2
        assert "rgb 0 0 0 1" in str(requests[-1]["messages"][-1])
        assert [f["function"]["name"] for f in requests[-1]["tools"]] == ["review"]
        [out] = s.ws.get("turn.outcome")
        assert out["code"] == "action_limit"
        if action == "review":
            assert (
                out["status"] == "partial"
                and out["completed"] == ["Face"]
                and out["remaining"] == ["Hands"]
            )
    finally:
        await s.close()


async def test_unknown_tool_round_cap(monkeypatch):
    monkeypatch.setattr("opendive_daemon.state.MAX_ROUNDS", 2)
    router, requests = scripted(*[response(("unknown", {}))] * 3)
    s = await session(router, openrouter_api_key="mock")
    try:
        await emit(s, "session.start", **START, capabilities=["turn_outcomes"])
        await s.utterance("Fix this")
        task = s.task
        for i in range(3):
            await nth(s, "perception.request_frame", i + 1)
            await pair(s, "on_demand")
        await task
        assert (
            len(requests) == 2 and s.ws.get("turn.outcome")[-1]["code"] == "no_progress"
        )
    finally:
        await s.close()


async def test_checkpoint_allows_verified_progress_then_completes():
    review = {
        "completed": ["Heading", "Introduction"],
        "remaining": ["Conclusion"],
        "summary": "The heading and introduction are visible.",
    }

    def edit(i):
        return response(
            ("type_text", {"text": f"section {i}", "reason": "add section"})
        )

    router, requests = scripted(
        *(edit(i) for i in range(18)),
        response(("review", review)),
        edit(18),
        response(("task_complete", {"summary": "All three sections are present."})),
    )
    s = await session(router, openrouter_api_key="mock")
    try:
        await emit(
            s,
            "session.start",
            **START,
            capabilities=["turn_outcomes", "post_action_push"],
        )
        await s.utterance("Write a heading and introduction then add the conclusion")
        task = s.task
        await nth(s, "perception.request_frame", 1)
        await pair(s, "on_demand")
        elements = []
        for i in range(19):
            b = await nth(s, "action.execute", i + 1)
            await ack(s, b)
            elements.append(
                {
                    "id": f"e{i + 2}",
                    "label": f"section {i}",
                    "role": "AXStaticText",
                    "bounds": [10, i, 20, i + 1],
                }
            )
            await pair(
                s,
                batch_id=b["batch_id"],
                observation_id=b["capture_after"]["observation_id"],
                ax_elements=elements,
            )
        await asyncio.wait_for(task, 1)
        assert requests[18]["tools"][0]["function"]["name"] == "review"
        assert "Call review only" not in str(requests[19]["messages"])
        [out] = s.ws.get("turn.outcome")
        assert out["actions"] == 19 and out["code"] == "ok" and not out["remaining"]
    finally:
        await s.close()


async def test_visual_only_cycle_uses_rendered_state_not_frame_ids():
    p = Progress(ceiling=54)
    step = ("mouse_click", Click(x=110, y=920, reason="toggle"))
    a = frame(ax_elements=[])
    # The fifth click repeats the A→B transition for the third time.
    for i in range(5):
        b = frame(ax_elements=[])
        p.pending = [step]
        hint = p.observe((a, bytes([i % 2])), (b, bytes([(i + 1) % 2])))
        a = b
        assert ("Stop repeating" in hint) == (i == 4)
    assert p.would_repeat([step], a)
    assert p.failed_window

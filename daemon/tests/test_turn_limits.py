"""Window controls, action budgets and planning after unexpected observations."""

import asyncio
import json

import pytest

from opendive_daemon.harness import SYSTEM, calendar_grid
from opendive_daemon.protocol import Settings, State
from opendive_daemon.tools import KEY_ERROR

from .support import frame, session
from .test_harness import supply
from .test_observation import (
    DONE,
    FOCUS,
    ack,
    capture,
    nth,
    response,
    scripted,
    tool_results,
)

pytestmark = pytest.mark.anyio


def keys(parts, repeat=1):
    return {"keys": parts, "repeat": repeat, "reason": "Minimize all windows"}


@pytest.mark.parametrize(
    "chord,request_text",
    [
        (["cmd", "option", "m"], "Minimize all Calendar windows"),
        (["cmd", "m"], "Minimize the window"),
        (["command", "h"], "Hide Calendar"),
        (["OPT", "CMD", "H"], "Please hide other windows"),
        (["⌘", "q"], "Quit Messages"),
        (["cmd", "alt", "w"], "Close all open windows"),
    ],
)
async def test_window_shortcuts_require_current_matching_instruction(
    chord, request_text
):
    s = await session()
    raw = json.dumps(keys(chord))
    try:
        for instruction in (
            "Text Casey saying hi",
            "Don't quit or minimize or hide or close windows",
            "Text Casey saying quit hide minimize close",
        ):
            s.context.goal = instruction
            assert "Blocked" in await s.tool("key_press", raw)
        assert not s.ws.get("action.execute")
        s.context.goal = request_text
        s.task = asyncio.create_task(s.tool("key_press", raw))
        await ack(s, await s.ws.wait("action.execute"))
        assert json.loads(await s.task)["status"] == "ok"
    finally:
        await s.close()


@pytest.mark.parametrize(
    "parts",
    [
        ["right", "right", "down"],
        ["right+right+right+right+down+down+down"],
        "right+right+down",
        ["cmd", "s", "return"],
        ["ctrl", "cmd"],
        ["cmd", "cmd", "m"],
    ],
)
async def test_one_chord_only(parts):
    s = await session()
    try:
        for tool, args in [
            ("key_press", keys(parts)),
            (
                "batch_actions",
                {"actions": [{"tool": "key_press", "args": keys(parts)}]},
            ),
        ]:
            assert await s.tool(tool, json.dumps(args)) == KEY_ERROR
        assert "repeat" in KEY_ERROR and "separate key_press" in KEY_ERROR
        assert not s.ws.get("action.execute")
    finally:
        await s.close()


async def test_bad_batch_never_partially_dispatched_and_model_recovers():
    batch = (
        "batch_actions",
        {
            "actions": [
                {"tool": "key_press", "args": keys(["cmd", "n"])},
                {"tool": "key_press", "args": keys(["cmd", "option", "m"])},
            ]
        },
    )
    router, requests = scripted(response(batch), response(FOCUS), response(DONE))
    s = await session(router, openrouter_api_key="mock")
    try:
        await s.utterance("Open Calendar and check the window")
        task = s.task
        await capture(s, 1)
        assert (await nth(s, "perception.request_frame", 2))["reason"] == "observe"
        assert not s.ws.get("action.execute")
        await supply(s)
        action = await s.ws.wait("action.execute")
        assert "Blocked" in tool_results(requests[1])[0]["content"]
        assert [a["tool"] for a in action["actions"]] == ["focus_app"]
        await ack(s, action)
        await capture(s, 3, "Calendar")
        await task
        assert s.state == State.LISTENING
        assert not s.ws.get("safety.prompt")
    finally:
        await s.close()


async def test_turn_budget_counts_batches_and_resets():
    batch = (
        "batch_actions",
        {"actions": [{"tool": "wait", "args": {"ms": 100, "reason": "animation"}}] * 3},
    )
    router, requests = scripted(*[response(batch)] * 6, response(FOCUS), response(DONE))
    s = await session(router, openrouter_api_key="mock")
    try:
        await s.utterance("Check Calendar")
        task = s.task
        for i in range(1, 7):
            await capture(s, i, "Calendar")
            await ack(s, await nth(s, "action.execute", i), count=3)
        await capture(s, 7, "Calendar")
        await asyncio.wait_for(task, 2)
        assert len(requests) == 6
        assert sum(len(b["actions"]) for b in s.ws.get("action.execute")) == 18
        assert s.ws.get("state.changed")[-1]["reason"] == "action_limit"
        assert (
            "18-action limit in Calendar" in s.ws.get("transcript.append")[-1]["text"]
        )
        assert s.state == State.LISTENING
        s.ws.events.clear()
        await s.utterance("Open Calendar and check the window")
        task = s.task
        await capture(s, 1)
        await ack(s, await s.ws.wait("action.execute"))
        await capture(s, 2, "Calendar")
        await task
        assert s.ws.get("state.changed")[-1]["reason"] == "task_complete"
    finally:
        await s.close()


async def test_repeat_does_not_bypass_remaining_budget():
    s = await session()
    try:
        s.progress.dispatched = 17
        assert "Only 1" in await s.tool("key_press", json.dumps(keys(["right"], 2)))
        assert not s.ws.get("action.execute")
    finally:
        await s.close()


@pytest.mark.parametrize(
    "target,other",
    [("Calendar", "Google Chrome"), ("Messages", "Rex"), ("Finder", "Safari")],
)
async def test_focus_loss_injects_recovery(target, other):
    router, requests = scripted(
        response(("mouse_click", {"reason": "Select field", "x": 80, "y": 30})),
        response(("focus_app", {"app_name": target, "reason": "Recover"})),
        response(DONE),
    )
    s = await session(router, openrouter_api_key="mock")
    try:
        await s.utterance("Work in " + target)
        task = s.task
        await capture(s, 1, target)
        await ack(s, await s.ws.wait("action.execute"))
        await capture(s, 2, other)
        await ack(s, await nth(s, "action.execute", 2))
        await capture(s, 3, target)
        await task
        hint = requests[1]["messages"][-1]["content"][0]["text"]
        assert f"outside {target} on {other}" in hint and f"Refocus {target}" in hint
        assert "outside" not in requests[2]["messages"][-1]["content"][0]["text"]
    finally:
        await s.close()


@pytest.mark.parametrize("tool", ["mouse_click", "type_text"])
async def test_repeated_ineffective_actions_hint(tool):
    streams = [
        response(
            (
                tool,
                (
                    {"x": 175 + i, "y": 274 - i}
                    if tool == "mouse_click"
                    else {"text": "hi"}
                )
                | {"reason": "Select"},
            )
        )
        for i in range(3)
    ]
    router, requests = scripted(
        *streams, response(("speak", {"text": "Which contact?"}))
    )
    s = await session(router, openrouter_api_key="mock")
    try:
        await s.utterance("Text Casey saying hi")
        task = s.task
        for i in range(1, 4):
            await capture(s, i, "Messages")
            await ack(s, await nth(s, "action.execute", i))
        await capture(s, 4, "Messages")
        await task
        hints = [req["messages"][-1]["content"][0]["text"] for req in requests]
        assert all("Change strategy" not in h for h in hints[:3])
        assert "3 similar actions" in hints[-1] and "Change strategy" in hints[-1]
    finally:
        await s.close()


async def test_calendar_grid_only_and_app_guidance():
    goal = "Create an event on Thursday the 17th"
    meta = frame(frontmost_app={"name": "Calendar"}, ax_elements=[])
    assert calendar_grid(Settings(), goal, meta)
    assert not calendar_grid(Settings(speed="fastest"), goal, meta)
    assert not calendar_grid(
        Settings(), goal, frame(frontmost_app={"name": "Messages"})
    )
    inspector = frame(
        frontmost_app={"name": "Calendar"},
        ax_elements=[{"id": "e2", "role": "AXDateTimeArea", "bounds": [2, 4, 30, 80]}],
    )
    assert not calendar_grid(Settings(), goal, inspector)
    for term in (
        "New Event or Reminder",
        "weekday column",
        "active thread",
        "Cmd+F",
        "cmd+option+m",
        "traffic-light",
    ):
        assert term in SYSTEM


async def test_interleaved_batch_stalls_reset_on_real_change():
    from types import SimpleNamespace

    from opendive_daemon.progress import Progress
    from opendive_daemon.tools import Click, TypeText

    progress = Progress()
    before = (frame(frontmost_app={"name": "Messages"}), b"inbox")
    steps = [
        ("mouse_click", Click(x=80, y=120, reason="Select input")),
        ("type_text", TypeText(text="hi", reason="Type message")),
    ]
    for i in range(3):
        progress.dispatch(steps)
        progress.acknowledge(steps, SimpleNamespace(status="ok", error=None))
        hint = progress.observe(before, before)
        assert ("Change strategy" in hint) == (i == 2)
    after = (
        frame(frontmost_app={"name": "Messages", "window_title": "Casey"}),
        b"new thread",
    )
    progress.dispatch(steps)
    progress.acknowledge(steps, SimpleNamespace(status="ok", error=None))
    assert not progress.observe(before, after)
    assert progress.repeats == 0


async def test_low_effort_grid_response_ignores_reasoning():
    from .test_harness import sse

    hidden = "The user is saying create an event"
    router, requests = scripted(
        sse(
            {
                "reasoning": hidden,
                "reasoning_details": [{"text": hidden}],
                "content": hidden,
            }
        )
        + response(DONE)
    )
    s = await session(router, openrouter_api_key="mock")
    try:
        await s.utterance("Show Thursday December 17th")
        task = s.task
        await capture(s, 1, "Calendar")
        await task
        assert requests[0]["reasoning"] == {"effort": "minimal"}
        assert hidden not in str(s.ws.events) + str(s.context.turns)
    finally:
        await s.close()

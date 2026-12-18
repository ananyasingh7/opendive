# ABOUTME: Round 2 hill-climb tests: malformed streamed batches recover, read-only inspection is not stalling,
# ABOUTME: multi-part budgets extend on real progress only, and the general app-understanding prompt guidance.
import json
from types import SimpleNamespace

import pytest

from opendive_daemon import progress as progress_mod
from opendive_daemon.harness import SYSTEM
from opendive_daemon.protocol import CAPABILITIES, State
from opendive_daemon.tools import DESCRIPTIONS

from .support import START, emit, frame, session
from .test_harness import sse, tool
from .test_introspection_tools import MENU, inspected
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

# Two actions merged into one object: the model dropped the "},{" between them. A real reply seen live.
MANGLED = (
    '{"actions": [{"tool": "mouse_click", "args": {"element_id": "e23", "reason": "Focus"}, '
    '"tool": "key_press", "args": {"keys": ["cmd", "a"], "reason": "Select"}, '
    '"tool": "type_text", "args": {"text": "Elm pending", "reason": "Type"}}]}'
)


def mangled_stream(chunk=None):
    parts = (
        [MANGLED]
        if not chunk
        else [MANGLED[i : i + chunk] for i in range(0, len(MANGLED), chunk)]
    )
    body = sse(tool(0, parts[0], "batch_actions"))
    body += b"".join(sse(tool(0, part)) for part in parts[1:])
    return body + sse(usage={"cost": 0.001}) + b"data: [DONE]\n\n"


@pytest.mark.parametrize("chunk", [None, 7, 1])
async def test_merged_actions_are_rejected_with_a_hint_and_the_turn_continues(chunk):
    router, requests = scripted(mangled_stream(chunk), response(FOCUS), response(DONE))
    s = await session(router, openrouter_api_key="mock")
    try:
        await s.utterance("Replace the text in the document")
        task = s.task
        await capture(s, 1)
        # The next round is requested without anything having run.
        assert (await nth(s, "perception.request_frame", 2))["reason"] == "observe"
        assert not s.ws.get("action.execute")
        from .test_harness import supply

        await supply(s)
        action = await s.ws.wait("action.execute")
        error = tool_results(requests[1])[0]["content"]
        assert "Duplicate batch field 'tool'" in error and "its own object" in error
        assert [a["tool"] for a in action["actions"]] == ["focus_app"]
        await ack(s, action)
        await capture(s, 3, "Calendar")
        await task
        # Never ran the collapsed (last-key-wins) action, and the turn did not die as model_error.
        assert len(s.ws.get("action.execute")) == 1
        assert s.state == State.LISTENING
    finally:
        await s.close()


async def test_duplicate_keys_are_never_collapsed_by_the_plain_tool_path():
    s = await session()
    try:
        out = await s.tool("batch_actions", MANGLED)
        assert "Duplicate batch field 'tool', 'args'" in out
        assert not s.ws.get("action.execute")
    finally:
        await s.close()


async def test_unparseable_stream_error_is_retried_not_fatal():
    router, requests = scripted(response(FOCUS), response(DONE))
    original = router.stream
    calls = []

    async def flaky(cfg, messages, **options):
        calls.append(1)
        if len(calls) == 1:
            raise ValueError("Changed streaming tool name")
        async for item in original(cfg, messages, **options):
            yield item

    router.stream = flaky
    s = await session(router, openrouter_api_key="mock")
    try:
        await s.utterance("Replace the text in the document")
        task = s.task
        await capture(s, 1)
        assert (await nth(s, "perception.request_frame", 2))["reason"] == "observe"
        from .test_harness import supply

        await supply(s)
        action = await s.ws.wait("action.execute")
        assert "could not be parsed" in json.dumps(requests[0]["messages"])
        await ack(s, action)
        await capture(s, 3, "Calendar")
        await task
        assert s.stream_faults == 0  # cleared with the turn
        assert len(calls) >= 2
    finally:
        await s.close()


async def test_stream_faults_are_bounded():
    s = await session()
    try:
        history = []
        assert [s.stream_fault(ValueError("x"), history) for _ in range(4)] == [
            True,
            True,
            True,
            False,
        ]
        assert len(history) == 3 and "could not be parsed" in history[0]["content"]
        assert s.stream_retry
    finally:
        await s.close()


async def test_read_only_rounds_are_nudged_not_killed():
    discover = ("discover_commands", {})
    router, requests = scripted(
        *[response(discover)] * 6, response(FOCUS), response(DONE)
    )
    s = await session(router, openrouter_api_key="mock")
    try:
        await emit(s, "session.start", **START, capabilities=CAPABILITIES[4:7])
        await s.utterance("Insert a shape from the menu")
        task = s.task
        await capture(s, 1)
        for n in range(1, 7):
            await inspected(s, await nth(s, "introspect.request", n), [MENU])
        batch = await s.ws.wait("action.execute")
        # The old rule ended the turn as no_progress on the sixth read-only round.
        assert len(requests) == 7 and [a["tool"] for a in batch["actions"]] == [
            "focus_app"
        ]
        text = json.dumps(requests[4]["messages"][-4:])
        assert "gathered enough UI context" in text
        assert "gathered enough UI context" not in json.dumps(
            requests[3]["messages"][-4:]
        )
        await ack(s, batch)
        await capture(s, 2)
        await task
        assert s.state == State.LISTENING
    finally:
        await s.close()


async def test_endless_read_only_rounds_still_stop():
    discover = ("discover_commands", {})
    router, requests = scripted(*[response(discover)] * 14)
    s = await session(router, openrouter_api_key="mock")
    try:
        await emit(s, "session.start", **START, capabilities=CAPABILITIES[4:7])
        await s.utterance("Insert a shape from the menu")
        task = s.task
        await capture(s, 1)
        for n in range(1, 13):
            await inspected(s, await nth(s, "introspect.request", n), [MENU])
        await task
        assert s.ws.get("turn.outcome")[-1]["code"] == "no_progress"
        assert len(requests) == 12
    finally:
        await s.close()


def meta(**kw):
    return frame(**kw)


def click(element="e1"):
    return [("mouse_click", SimpleNamespace(element_id=element))]


def stalled(ceiling=54, dispatched=18):
    p = progress_mod.Progress(ceiling=ceiling)
    p.dispatched = dispatched
    return p


def test_checkpoint_extends_on_one_verified_visual_component():
    p = stalled()
    p.visual_edits.add("f1")
    assert p.checkpoint((meta(), b"x"), visual=True)
    assert p.budget == 36
    # Visual evidence without an edit, or an edit never verified, is not progress.
    q = stalled()
    assert not q.checkpoint((meta(), b"x"), visual=True)
    q.visual_edits.add("f1")
    assert not q.checkpoint((meta(), b"x"), visual=False)


def test_checkpoint_counts_distinct_new_screens_but_not_revisits():
    old = meta(frontmost_app={"name": "Safari", "window_title": "Closed"})
    new = meta(frontmost_app={"name": "Safari", "window_title": "Open"})
    p = stalled()
    for i in range(
        6
    ):  # a popover opening and closing: two states, however often it flips
        before, after = (old, new) if i % 2 == 0 else (new, old)
        p.track(
            click(),
            before,
            after,
            True,
            (b"old", b"new") if i % 2 == 0 else (b"new", b"old"),
        )
    assert p.effects == 2 and not p.checkpoint((meta(), b"x"))
    q = stalled()
    for i in range(4):  # four different screens in a row
        q.track(
            click(f"e{i}"),
            meta(),
            meta(),
            True,
            (f"s{i}".encode(), f"s{i + 1}".encode()),
        )
    # Screen churn is diagnostic only. An extension needs a persistent edit.
    assert q.effects >= 4 and not q.checkpoint((meta(), b"x"))
    assert q.budget == 18 and q.grant is None


def test_recent_loop_withholds_the_extension_but_an_old_one_does_not():
    p = stalled()
    p.visual_edits.add("f1")
    p.dispatched = 18
    p.loop_at = 15
    assert not p.checkpoint((meta(), b"x"), visual=True)
    p.loop_at = 18 - progress_mod.LOOP_COOLDOWN
    assert p.checkpoint((meta(), b"x"), visual=True)


def test_extension_never_passes_the_ceiling_or_a_lost_focus():
    p = stalled(ceiling=36, dispatched=36)
    p.budget = 36
    p.visual_edits.add("f1")
    assert not p.checkpoint((meta(), b"x"), visual=True)
    q = stalled()
    q.visual_edits.add("f1")
    q.focus_lost = "Calendar"
    assert not q.checkpoint((meta(), b"x"), visual=True)
    assert not stalled().checkpoint(None, visual=True)


def test_creative_and_multi_part_requests_have_higher_ceilings():
    assert progress_mod.budget_ceiling("Build me a clock on the board") == 54
    assert progress_mod.budget_ceiling("Draw a flowchart of the signup process") == 54
    assert progress_mod.budget_ceiling("Sort the files, then rename each one") == 36
    assert progress_mod.budget_ceiling("Open Calendar") == 18


@pytest.mark.parametrize(
    "phrase",
    [
        "discover_commands, then menu_select",
        "Cmd+Shift+G",
        "type the folder path",
        "Pen/Pencil/Marker",
        "inspect_region",
        "mouse_path",
        "ax_action set_value",
        "What's New",
        "never task_complete while a part is unverified",
    ],
)
def test_prompt_teaches_general_app_workflows(phrase):
    assert phrase in SYSTEM


def test_guidance_names_no_application():
    lowered = SYSTEM.lower()
    for app in ("freeform", "textedit", "finder", "preview", "pages", "keynote"):
        assert app not in lowered
    assert len(SYSTEM) < 9000  # the prompt is a cached prefix: keep it tight


def test_native_tool_descriptions_carry_the_workflow_hints():
    assert "discover_commands" in DESCRIPTIONS["menu_select"]
    assert "set_value" in DESCRIPTIONS["ax_action"]
    assert (
        "handles" in DESCRIPTIONS["mouse_path"]
        and len(DESCRIPTIONS["mouse_path"].split()) <= 6
    )

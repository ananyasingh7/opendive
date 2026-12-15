"""First-turn planner regression checks. All inputs are local data."""

import json

import pytest

from benchmarks.reactive_plan import AREA, MODES, SAMPLE, plans, score
from opendive_daemon.harness import SYSTEM, Context, grounding
from opendive_daemon.protocol import Settings

from .support import frame


def element(key, label, box, role="AXButton", **fields):
    return {"id": key, "role": role, "label": label, "bounds": box, **fields}


def state(ctx, mode="act"):
    tail = ctx.messages(Settings(mode=mode), {})[-1]["content"][-1]["text"]
    return json.loads(
        tail.removeprefix("<session_state>").removesuffix("</session_state>")
    )


@pytest.mark.anyio
async def test_finder_rename_requires_both_steps():
    goal = "Select budget.txt and press Return to start renaming."
    row = element("e3", "budget.txt", [80, 240, 870, 350], "AXRow")
    ctx = Context()
    meta = frame(frontmost_app={"name": "Finder"}, ax_elements=[row])
    await ctx.add(goal, (meta, b"mock"))
    hint = state(ctx)["batch_actions"]
    assert "mouse_click e3" in hint and "key_press [return]" in hint
    assert "batch_actions" not in state(ctx, "guide")
    select = {"tool": "mouse_click", "args": {"element_id": "e3", "reason": "select"}}
    enter = {"tool": "key_press", "args": {"keys": ["return"], "reason": "rename"}}
    assert not score("rename", [[select["tool"], select["args"]]], meta)
    assert score("rename", [["batch_actions", {"actions": [select, enter]}]], meta)
    assert not score(
        "rename", [["batch_actions", {"actions": [select, enter, enter]}]], meta
    )
    await ctx.add("", (meta, b"new"))
    assert "batch_actions" not in state(ctx)
    for command in [
        "Select budget.txt",
        "Select budget.txt but don't press Return to start renaming.",
    ]:
        await ctx.add(command, (meta, b"mock"))
        assert "batch_actions" not in state(ctx)
    for other in [
        frame(ax_elements=[row]),
        meta.model_copy(update={"ax_elements": meta.ax_elements * 2}),
    ]:
        await ctx.add(goal, (other, b"mock"))
        assert "batch_actions" not in state(ctx)


@pytest.mark.anyio
async def test_guide_marks_share_current_centers_only():
    ctx = Context()
    goal = "Draw an arrow from Reset to Export with a callout saying Export here."
    meta = frame(
        ax_elements=[
            element("e1", "Reset", [120, 420, 320, 492]),
            element("e2", "Export", [600, 420, 800, 492]),
            element("e3", "here", [100, 100, 110, 110], secure=True),
        ]
    )
    await ctx.add(goal, (meta, b"mock"))
    assert state(ctx, "guide")["AX_centers"] == {"e1": [220, 456], "e2": [700, 456]}
    assert "AX_centers" not in state(ctx)
    jobs = await plans({"guide_arrow": (goal, (meta, b"mock"), "")}, 1, 1)
    label, body = jobs[0]
    assert label["mode"] == "guide"
    names = {t["function"]["name"] for t in body["tools"]}
    assert {"annotate_arrow", "annotate_callout", "annotate_highlight"} <= names
    assert not {"mouse_click", "reactive_click", "batch_actions"} & names
    arrow = ["annotate_arrow", {"from_x": 220, "from_y": 456, "to_x": 700, "to_y": 456}]
    callout = ["annotate_callout", {"x": 700, "y": 520, "text": "Export here"}]
    assert score("guide_arrow", [arrow, callout], meta)
    assert not score("guide_arrow", [arrow], meta)
    assert not score(
        "guide_arrow", [arrow, callout, ["task_complete", {"summary": "Done"}]], meta
    )
    assert not score(
        "guide_arrow",
        [arrow, callout, ["mouse_click", {"reason": "oops", "element_id": "e2"}]],
        meta,
    )
    highlight = ["annotate_highlight", {"shape": "box", "element_id": "e2"}]
    assert score("guide_highlight", [highlight], meta)
    await ctx.add("", (frame(ax_elements=[]), b"next"))
    assert "AX_centers" not in state(ctx, "guide")
    assert not score("guide_highlight", [highlight], frame(ax_elements=[]))


@pytest.mark.parametrize(
    "name,signature",
    [
        ("color_blob", {"rgb": [0, 122, 255]}),
        ("diff_centroid", {"diff_threshold": 28}),
        ("template_match", {"template_roi": SAMPLE}),
        ("text_match", {"text": "Continue"}),
        ("ax_appear", {"ax_role": "AXButton", "ax_label": "Continue"}),
    ],
)
def test_first_turn_reflex_scoring(name, signature):
    count, timeout = MODES[name]
    roi = [0, 0, 1000, 1000] if name in ("color_blob", "ax_appear") else AREA
    plan = {
        "mode": name,
        "signature": signature,
        "action": {"tool": "mouse_click"},
        "roi": roi,
        "max_actions": count,
        "max_cpm": 500,
        "timeout_ms": timeout,
        "stop_on": {"count": count},
    }
    assert score(name, [["reactive_click", plan]], frame())
    for invalid in [
        {"roi": SAMPLE},
        {"signature": {}},
        {"max_actions": count + 1},
        {"timeout_ms": timeout + 1},
        {"stop_on": {}},
        {"action": {"tool": "mouse_click", "button": "right"}},
    ]:
        assert not score(name, [["reactive_click", plan | invalid]], frame())
    for case in ("static_date", "static_button"):
        assert not score(case, [["reactive_click", plan]], frame())


def test_one_shot_and_template_planning_are_distinct():
    assert "mouse_click, NEVER reactive_click" in SYSTEM
    assert not grounding("Click the sample icon once.", [], {})
    assert not grounding("Watch for copies of this icon, but never click it.", [], {})
    hint = grounding("Click each exact copy of this sample icon as it appears.", [], {})
    assert (
        "template_match" in hint["visual_match"]
        and "signature.template_roi" in hint["visual_match"]
    )
    assert score(
        "static_date",
        [["mouse_click", {"reason": "select", "element_id": "e33"}]],
        frame(),
    )


@pytest.mark.parametrize(
    "area",
    [
        "[90, 100, 550,900] px",
        "[0,0,1100,900]",
        "[150,200,100,900]",
        "[50,80,600,700] and region [1,2,3,4]",
    ],
)
def test_ambiguous_or_invalid_rectangle_not_pinned(area):
    assert not grounding(f"Watch the region {area} and click each change.", [], {})


def test_supplied_search_rectangle_and_single_toggle():
    hint = grounding(
        "Watch the region [90, 100, 550,900] and click each change.", [], {}
    )
    assert hint == {"normalized_roi": [90, 100, 550, 900]}
    target = frame(
        ax_elements=[element("e4", "Show badges", [40, 60, 180, 210], "AXCheckBox")]
    )
    assert (
        "e4 alone"
        in grounding("Turn on Show badges.", target.ax_elements, {"e4": "Show badges"})[
            "toggle"
        ]
    )
    assert not grounding("Turn on both settings.", target.ax_elements, {})


def test_explicit_target_counts_and_button_labels():
    assert (
        grounding("Click Try Again once when it appears.", [], {})["button_label"]
        == "Try Again"
    )
    assert not grounding("Click Try Again once.", [], {})
    assert not grounding(
        "Click each button as it appears. Stop after 301 hits.", [], {}
    )
    hint = grounding(
        "Whenever a region [10,20,300,400] changes click its center. Stop after 11 clicks.",
        [],
        {},
    )
    assert hint == {
        "reactive_click": {"max_actions": 11, "stop_on": {"count": 11}},
        "normalized_roi": [10, 20, 300, 400],
    }


def test_message_hints_require_explicit_intent():
    assert (
        "submit false"
        in grounding("Draft a note. Do not send.", [], {}, "Messages")["draft"]
    )
    assert not grounding("Send later, not now. Field focused.", [], {}, "Messages")
    assert not grounding("Send this in the focused thread.", [], {}, "Notes")
    assert (
        "recipient and focus verified"
        in grounding("Send this in the focused thread.", [], {}, "Messages")["focus"]
    )


@pytest.mark.anyio
async def test_recovery_hint_expires_after_new_evidence():
    ctx = Context()
    await ctx.add("Apply", (frame(), b"mock"), hint="UI unchanged")
    assert "skip focus_app" in state(ctx)["recovery"]
    assert "recovery" not in state(ctx, "guide")
    await ctx.add("", (frame(), b"new"))
    assert "recovery" not in state(ctx)

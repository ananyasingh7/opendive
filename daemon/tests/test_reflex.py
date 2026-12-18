import base64
import json

import pytest
from pydantic import ValidationError

from opendive_daemon.harness import request
from opendive_daemon.protocol import CAPABILITIES, ReactiveClick, Settings, State
from opendive_daemon.state import uid

from .support import START, emit, session
from .test_observation import (
    CLICK,
    DONE,
    capture,
    nth,
    response,
    scripted,
    tool_results,
)
from .test_v11 import negotiated, pair

PLAN = {
    "roi": [120, 120, 950, 950],
    "mode": "color_blob",
    "signature": {
        "rgb": [0, 122, 255],
        "tolerance": 45,
        "min_area_px": 100,
        "max_area_px": 50000,
    },
    "action": {
        "tool": "mouse_click",
        "button": "left",
        "keys": None,
        "offset_x": 0,
        "offset_y": 0,
    },
    "cooldown_ms": 30,
    "stable_frames": 1,
    "max_actions": 50,
    "max_cpm": 600,
    "timeout_ms": 15000,
    "stop_on": {"signature_absent_ms": 2500, "count": 50},
}
END = {
    "reason": "count_reached",
    "actions": 50,
    "misses": 1,
    "stale_rejected": 3,
    "elapsed_ms": 6200.5,
    "clicks_per_min": 483.8,
    "reaction_mean_ms": 22.1,
    "reaction_p50_ms": 21.3,
    "reaction_p95_ms": 28.9,
    "error": None,
}


@pytest.mark.parametrize(
    "mode,signature",
    [
        ("color_blob", {"rgb": [0, 255, 0]}),
        ("diff_centroid", {"diff_threshold": 28}),
        ("template_match", {"template_roi": [1, 2, 3, 4]}),
        ("text_match", {"text": "Continue"}),
        ("ax_appear", {"ax_role": "AXButton", "ax_label": "Continue"}),
    ],
)
def test_modes(mode, signature):
    plan = ReactiveClick(
        **(
            PLAN
            | {
                "mode": mode,
                "signature": signature,
                "max_actions": 300,
                "timeout_ms": 60000,
            }
        )
    )
    assert plan.mode == mode
    with pytest.raises(ValidationError):
        ReactiveClick(**(PLAN | {"mode": mode, "signature": {}}))


@pytest.mark.parametrize(
    "invalid",
    [
        {"timeout_ms": 60001},
        {"max_actions": 301},
        {"max_cpm": 0},
        {"max_actions": 0},
        {"roi": [1000, 10, 0, 20]},
        {"signature": {"rgb": [256, 0, 0]}},
        {"action": {"tool": "key_press"}},
        {"action": {"tool": "type_text"}},
        {"signature": {"rgb": [1, 2, 3], "min_area_px": 100, "max_area_px": 2}},
    ],
)
def test_caps(invalid):
    with pytest.raises(ValidationError):
        ReactiveClick(**(PLAN | invalid))


def test_capability_catalog():
    for mode in ["act", "guide"]:
        for caps in [frozenset(), frozenset(CAPABILITIES)]:
            names = {
                t["function"]["name"]
                for t in request(Settings(mode=mode), [], capabilities=caps)["tools"]
            }
            assert ("inspect_region" in names) == bool(caps)
            assert ("reactive_click" in names) == (mode == "act" and bool(caps))


async def begin(plan=PLAN):
    router, reqs = scripted(
        response(("reactive_click", plan), CLICK, DONE), response(DONE)
    )
    s = await session(router, openrouter_api_key="fixture")
    await emit(s, "session.start", **START, capabilities=CAPABILITIES[:7])
    await s.utterance("Click each blue target")
    task = s.task
    m = await capture(s, 1)
    start = await nth(s, "reactive.start", 1)
    rid = start["reactive_id"]
    assert start == plan | {
        "reactive_id": rid,
        "display_id": 1,
        "basis_frame_id": m.frame_id,
    }
    assert s.state == State.ACTING
    return s, task, rid, reqs


@pytest.mark.anyio
async def test_reflex_observation_and_recorder(isolated_recorder):
    s, task, rid, reqs = await begin()
    try:
        await pair(s, "reactive_end")
        await emit(s, "reactive.ended", reactive_id=uid(), **END)
        assert not s.reflex.frame.done() and not s.reflex.ended.done()
        await emit(
            s,
            "reactive.event",
            reactive_id=rid,
            actions=12,
            last_reaction_ms=21.4,
            stale_rejected=1,
        )
        assert s.reflex.actions == 12
        await emit(s, "reactive.ended", reactive_id=rid.upper(), **END)
        await pair(s, "diff")
        await pair(s, "reactive_end", display_id=2)
        assert not s.reflex.frame.done()
        await pair(s, "reactive_end")
        await task
        assert len(reqs) == 2
        assert len(s.ws.get("perception.request_frame")) == 1
        assert not s.ws.get("action.execute") and not s.ws.get("reactive.cancel")
        assert s.state == State.LISTENING and s.reflex is None
        assert json.loads(tool_results(reqs[1])[0]["content"])["actions"] == 50
        assert base64.b64encode(b"new").decode() in str(reqs[1]["messages"][-1])
        assert s.ws.get("state.changed")[-1]["reason"] == "task_complete"
    finally:
        await s.close()
    rows = [
        json.loads(l)
        for l in (isolated_recorder / "latest-daemon" / "daemon.jsonl")
        .read_text()
        .splitlines()
    ]
    results = [r["payload"] for r in rows if r["event"] == "reactive.ended"]
    assert [r["matched"] for r in results] == [False, True]
    assert END.items() <= results[1].items()


@pytest.mark.anyio
@pytest.mark.parametrize(
    "event,fields,reason,state",
    [
        ("barge", {}, "barge_in", State.LISTENING),
        (
            "user.override",
            {"kind": "mouse_move"},
            "user_override",
            State.PAUSED_USER_TAKEOVER,
        ),
        ("user.override", {"kind": "esc_esc"}, "user_override", State.IDLE),
        ("session.stop", {"reason": "stop"}, "session_stop", State.IDLE),
        ("session.config_update", {"mode": "guide"}, "daemon_cancel", State.LISTENING),
        (
            "session.config_update",
            {"display": START["display"] | {"id": 2}},
            "daemon_cancel",
            State.LISTENING,
        ),
    ],
)
async def test_cancel(event, fields, reason, state):
    s, task, rid, reqs = await begin()
    try:
        if event == "barge":
            await s.barge()
        else:
            await emit(s, event, **fields)
        assert s.ws.get("reactive.cancel") == [{"reactive_id": rid, "reason": reason}]
        assert task.done() and s.state == state
        await emit(s, "reactive.ended", reactive_id=rid, **END)
        assert len(reqs) == 1
    finally:
        await s.close()


@pytest.mark.anyio
async def test_timeout(monkeypatch):
    monkeypatch.setattr("opendive_daemon.state.REACTIVE_GRACE", 0.02)
    s, task, rid, reqs = await begin(PLAN | {"timeout_ms": 1})
    try:
        await task
        assert s.ws.get("reactive.cancel") == [
            {"reactive_id": rid, "reason": "daemon_cancel"}
        ]
        assert s.state == State.LISTENING and len(reqs) == 1
    finally:
        await s.close()


@pytest.mark.anyio
async def test_missing_verification(monkeypatch):
    s, task, rid, reqs = await begin()
    try:
        monkeypatch.setattr("opendive_daemon.state.FRAME_TIMEOUT", 0.02)
        await emit(s, "reactive.ended", reactive_id=rid, **END)
        await task
        assert s.ws.get("state.changed")[-1]["reason"] == "missing_reactive_frame"
        assert len(reqs) == 1
    finally:
        await s.close()


@pytest.mark.anyio
async def test_direct_guard():
    s = await negotiated("reactive_reflex", mode="guide")
    try:

        async def invoke(plan):
            return await s.tool("reactive_click", json.dumps(plan))

        assert await invoke(PLAN) == "blocked_guide_mode"
        await emit(s, "session.config_update", mode="act")
        s.observed = await pair(s, "on_demand")
        for keys, error in [(["cmd", "m"], "Blocked"), (["x", "y"], "Invalid")]:
            assert error in await invoke(
                PLAN | {"action": {"tool": "key_press", "keys": keys}}
            )
        s.observed = await pair(
            s,
            "on_demand",
            redacted_regions=[{"reason": "private", "bounds": [130, 130, 500, 800]}],
        )
        assert "secure" in await invoke(PLAN)
        await emit(s, "session.start", **START)
        assert await invoke(PLAN) == "Unknown tool"
        assert not s.ws.get("reactive.start")
    finally:
        await s.close()

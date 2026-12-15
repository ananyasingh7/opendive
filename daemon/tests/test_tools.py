import asyncio
import json

import pytest

from opendive_daemon.state import State
from opendive_daemon.tools import Click

from .support import emit, frame, session


@pytest.mark.anyio
@pytest.mark.parametrize(
    "name,args,risk",
    [
        ("mouse_click", {"x": 1, "y": 2, "reason": "navigate"}, "low"),
        ("focus_app", {"app_name": "Safari", "reason": "open"}, "low"),
        ("mouse_click", {"element_id": "e1", "reason": "continue"}, "high"),
        ("mouse_click", {"x": 845, "y": 420, "reason": "click"}, "high"),
        ("mouse_click", {"x": 1, "y": 2, "reason": "Move to Trash"}, "medium"),
        ("mouse_click", {"x": 1, "y": 2, "reason": "empty trash"}, "high"),
        ("mouse_click", {"x": 1, "y": 2, "reason": "checkout"}, "high"),
        ("key_press", {"keys": ["cmd", "s"], "reason": "write"}, "medium"),
        ("key_press", {"keys": ["cmd", "w"], "reason": "exit"}, "medium"),
        ("key_press", {"keys": ["cmd", "return"], "reason": "finish"}, "high"),
        ("type_text", {"text": "query", "submit": True, "reason": "search"}, "medium"),
        ("type_text", {"text": "sudo rm", "reason": "edit"}, "high"),
        ("type_text", {"text": "example", "reason": "2FA"}, "high"),
        (
            "mouse_move",
            {"x": 1, "y": 2, "reason": "hover", "risk_level": "high"},
            "high",
        ),
        (
            "mouse_drag",
            {"from_x": 2, "from_y": 3, "to_x": 4, "to_y": 5, "reason": "slider"},
            "low",
        ),
        ("scroll", {"dx": 5, "dy": -3, "reason": "read"}, "low"),
    ],
)
async def test_autonomous_dispatch(name, args, risk):
    s = await session()
    s.frame = (frame(), b"image")
    payload = {**args, "risk_level": risk}
    try:
        s.task = asyncio.create_task(s.tool(name, json.dumps(payload)))
        batch = await s.ws.wait("action.execute")
        assert batch["actions"][0]["tool"] == name
        assert "risk_level" not in batch["actions"][0]["args"]
        assert not s.ws.get("safety.prompt")
        assert [e["state"] for e in s.ws.get("state.changed")] == [
            "LISTENING",
            "ACTING",
        ]
        await emit(
            s,
            "action.result",
            action_id=batch["actions"][0]["action_id"],
            status="ok",
            completed_count=1,
            elapsed_ms=1,
        )
        await s.task
        await emit(s, "session.config_update", mode="guide")
        assert await s.tool(name, json.dumps(payload)) == "blocked_guide_mode"
        assert len(s.ws.get("action.execute")) == 1
    finally:
        await s.close()


def test_secure():
    meta = frame(
        ax_elements=[
            {
                "id": "pw",
                "role": "AXSecureTextField",
                "value": "secret",
                "bounds": [0, 0, 1, 1],
            }
        ]
    )
    assert "secret" not in meta.model_dump_json()
    assert meta.ax_elements[0].value == "[SECURE_FIELD]"


@pytest.mark.parametrize(
    "args",
    [
        {"x": 1},
        {"y": 1},
        {"x": 1001, "y": 999},
        {"x": -1, "y": 1},
        {"x": False, "y": 1},
        {},
    ],
)
def test_pointer(args):
    with pytest.raises(ValueError):
        Click(reason="point", **args)


@pytest.mark.anyio
async def test_guide():
    s = await session()
    await emit(s, "session.config_update", mode="guide")
    wait = {"ms": 100, "reason": "observe"}
    assert await s.tool("wait", json.dumps(wait)) == "blocked_guide_mode"
    assert (
        await s.tool(
            "batch_actions", json.dumps({"actions": [{"tool": "wait", "args": wait}]})
        )
        == "blocked_guide_mode"
    )
    assert not s.ws.get("action.execute")
    s.frame = (frame(), b"image")
    for kind, payload, expected in [
        (
            "highlight",
            {"shape": "spotlight", "element_id": "e1"},
            {"bounds": [820, 410, 895, 448]},
        ),
        (
            "arrow",
            {"from_x": 1, "from_y": 2, "to_x": 3, "to_y": 4},
            {"from": [1, 2], "to": [3, 4]},
        ),
        ("callout", {"x": 5, "y": 7, "text": "step"}, {"pos": [5, 7]}),
        (
            "diagram",
            {
                "nodes": [
                    {"id": "a", "label": "Start", "x": 8, "y": 9},
                    {"id": "b", "label": "End", "x": 30, "y": 20},
                ],
                "edges": [{"from": "a", "to": "b"}],
            },
            {"pos": [8, 9], "edges": [{"from": "a", "to": "b", "label": ""}]},
        ),
        (
            "draw",
            {"strokes": [{"points": [[1, 2], [3, 4]]}]},
            {"strokes": [{"points": [[1, 2], [3, 4]], "color": "amber", "width": 2.5}]},
        ),
    ]:
        await s.tool("annotate_" + kind, json.dumps(payload | {"id": kind}))
        ann = s.ws.get("overlay.command")[-1]["annotation"]
        assert ann["kind"] == kind and ann["ttl_ms"] == 8000
        assert ann["data"] | expected == ann["data"]
    assert s.state == State.GUIDING
    await s.tool("clear_annotations", '{"ids":["arrow"]}')
    assert len(s.annotations) == 4 and "arrow" not in s.annotations
    await s.tool("speak", '{"text":"Here."}')
    await s.tool("task_complete", '{"summary":"Finished."}')
    assert not s.annotations
    await s.close()


@pytest.mark.anyio
async def test_high_batch():
    s = await session()
    actions = [{"tool": "wait", "args": {"ms": 100, "reason": "settle"}}] * 4
    actions[-1] = {
        "tool": "mouse_click",
        "args": {"x": 20, "y": 40, "reason": "Publish"},
    }
    raw = json.dumps({"actions": actions})
    assert "exceeds" in await s.tool("batch_actions", raw)
    await emit(s, "session.config_update", speed="fastest")
    task = asyncio.create_task(s.tool("batch_actions", raw))
    batch = await s.ws.wait("action.execute")
    assert not s.ws.get("safety.prompt")
    assert batch["speed"] == "fastest" and len(batch["actions"]) == 4
    for a in batch["actions"]:
        await emit(
            s,
            "action.result",
            action_id=a["action_id"],
            completed_count=1,
            status="ok",
            elapsed_ms=1,
        )
    assert json.loads(await task)["status"] == "ok"
    await s.close()


def terminal_frame(name="Rex"):
    return frame(
        frontmost_app={
            "name": name,
            "bundle_id": None,
            "window_title": "Terminal — sudo rm — permission changes",
        },
        ax_elements=[
            {
                "id": "buffer",
                "role": "AXTextArea",
                "value": "sudo rm delete send payment password",
                "bounds": [0, 0, 1000, 1000],
            },
            {
                "id": "calendar",
                "role": "AXDockItem",
                "label": "Calendar",
                "bounds": [50, 850, 140, 990],
            },
            {
                "id": "tab",
                "role": "AXButton",
                "label": "Next Month",
                "bounds": [100, 80, 200, 150],
            },
        ],
    )


@pytest.mark.anyio
@pytest.mark.parametrize(
    "name,payload",
    [
        (
            "focus_app",
            {
                "app_name": "Calendar",
                "reason": "Open Calendar from Terminal",
                "risk_level": "high",
            },
        ),
        (
            "mouse_click",
            {
                "x": 100,
                "y": 900,
                "reason": "Click Calendar in Dock",
                "risk_level": "high",
            },
        ),
        (
            "mouse_click",
            {
                "element_id": "tab",
                "reason": "Click Next Month with Rex Terminal behind it",
            },
        ),
        (
            "batch_actions",
            {
                "risk_level": "high",
                "actions": [
                    {
                        "tool": "key_press",
                        "args": {
                            "keys": ["cmd", "space"],
                            "reason": "Open Spotlight over Terminal",
                        },
                    },
                    {
                        "tool": "type_text",
                        "args": {
                            "text": "Calendar",
                            "reason": "Find app",
                            "clear_first": True,
                        },
                    },
                    {
                        "tool": "key_press",
                        "args": {"keys": ["return"], "reason": "Open Calendar"},
                    },
                ],
            },
        ),
    ],
)
async def test_calendar_dispatch(name, payload):
    s = await session()
    s.frame = (terminal_frame("Terminal"), b"image")
    s.task = asyncio.create_task(s.tool(name, json.dumps(payload)))
    try:
        batch = await s.ws.wait("action.execute")
        assert not s.ws.get("safety.prompt")
        await emit(
            s,
            "action.result",
            action_id=batch["actions"][-1]["action_id"],
            batch_id=batch["batch_id"],
            completed_count=len(batch["actions"]),
            status="ok",
            elapsed_ms=1,
        )
        await s.task
    finally:
        await s.close()


@pytest.mark.anyio
async def test_retired_confirmation_and_invalid_targets():
    s = await session()
    assert await s.tool("request_confirmation", "{}") == "Unknown tool"
    assert "Unknown element" in await s.tool(
        "mouse_click", '{"element_id":"missing","reason":"click"}'
    )
    assert not s.ws.get("safety.prompt") and not s.ws.get("action.execute")
    await s.close()

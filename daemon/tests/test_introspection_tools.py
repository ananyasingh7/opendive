import asyncio
import json

import pytest

from opendive_daemon.harness import Context, request
from opendive_daemon.protocol import CAPABILITIES, Settings
from opendive_daemon.state import uid
from opendive_daemon.tools import DISCOVERY, NATIVE, catalog

from .support import START, emit, frame, session
from .test_observation import DONE, ack, capture, response, scripted, tool_results

pytestmark = pytest.mark.anyio
MENU = {
    "id": "m1",
    "path": ["Insert", "Shape"],
    "enabled": True,
    "shortcut": "⌘G",
    "marked": False,
}


async def inspected(s, req, items, **overrides):
    await emit(
        s,
        "introspect.result",
        **(
            {
                "request_id": req["request_id"],
                "kind": req["kind"],
                "status": "ok",
                "complete": True,
                "elapsed_ms": 10.5,
                "items": items,
                "app": s.frame[0].frontmost_app.model_dump(),
            }
            | overrides
        ),
    )


async def test_negotiated_schemas_and_simple_path():
    for guide in [True, False]:
        basic = catalog(guide)
        names = {t["function"]["name"] for t in basic}
        assert not names & (NATIVE.keys() | DISCOVERY.keys())
        names = {t["function"]["name"] for t in catalog(guide, frozenset(CAPABILITIES))}
        assert DISCOVERY.keys() <= names
        assert (NATIVE.keys() <= names) == (not guide)
        cfg = Settings(mode="guide" if guide else "act")
        c = Context()
        await c.add("Click Send", (frame(), b"frame"))
        messages = c.messages(cfg, {})
        assert request(cfg, messages, capabilities=frozenset(CAPABILITIES)) == request(
            cfg, messages, capabilities=frozenset(CAPABILITIES[:4])
        )
        await c.add("Inspect the menu bar", (frame(), b"frame"))
        p = request(cfg, c.messages(cfg, {}), capabilities=frozenset(CAPABILITIES))
        assert "discover_commands" in p["messages"][0]["content"]
        assert "Drawing Tools" not in str(p)


@pytest.mark.parametrize(
    "name,args,kind,items,action,wire",
    [
        (
            "discover_commands",
            {"query": "shape", "path_prefix": ["Insert"]},
            "menu_bar",
            [MENU],
            "menu_select",
            {"menu_id": "m1"},
        ),
        (
            "inspect_ui",
            {"element_id": "e1", "all_roles": True},
            "ax_subtree",
            [{"id": "x2", "role": "AXGroup", "selected": True, "actions": ["press"]}],
            "ax_action",
            {"element_id": "x2", "action": "press"},
        ),
        (
            "inspect_ui",
            {},
            "ax_subtree",
            [{"id": "x2", "role": "AXImage"}],
            "mouse_click",
            {"element_id": "x2"},
        ),
        (
            "read_screen_text",
            {"roi": [100, 200, 300, 400]},
            "visual_ocr",
            [{"bounds": [110, 230, 150, 260], "confidence": 0.93, "text": "A"}],
            "mouse_path",
            {
                "points": [[123, 230], [300, 400], [1000, 1000]],
                "modifiers": ["shift"],
                "duration_ms": 120,
            },
        ),
    ],
)
async def test_read_then_act_same_frame(name, args, kind, items, action, wire):
    router, requests = scripted(
        response((name, args)),
        response((action, wire | {"reason": "Edit"})),
        response(DONE),
    )
    s = await session(router, openrouter_api_key="mock")
    try:
        await emit(
            s,
            "session.start",
            **START,
            capabilities=["native_commands", "app_introspection"],
        )
        await s.utterance("Inspect the selection and edit it")
        task = s.task
        await capture(s, 1)
        req = await s.ws.wait("introspect.request")
        assert req["kind"] == kind and args.items() <= req.items()
        await inspected(s, req, [], request_id=uid())
        await inspected(
            s, req, [], kind="menu_bar" if kind != "menu_bar" else "ax_subtree"
        )
        assert not s.ws.get("action.execute")
        await inspected(s, req, items)
        batch = await s.ws.wait("action.execute")
        assert json.loads(tool_results(requests[1])[0]["content"])["items"] == items
        assert len(s.ws.get("perception.request_frame")) == 1
        [step] = batch["actions"]
        assert step["tool"] == action and wire.items() <= step["args"].items()
        assert "reason" not in step["args"]
        await ack(s, batch)
        await capture(s, 2)
        await task
        assert s.ws.get("state.changed")[-1]["reason"] == "task_complete"
    finally:
        await s.close()


async def test_guide_read_redaction_and_stale_targets():
    s = await session()
    try:
        await emit(
            s,
            "session.start",
            **(START | {"mode": "guide"}),
            capabilities=CAPABILITIES[:7],
        )
        s.observed = frame()
        s.frame = (s.observed, b"frame")
        read = asyncio.create_task(s.tool("inspect_ui", "{}"))
        req = await s.ws.wait("introspect.request")
        await inspected(
            s,
            req,
            [
                {"id": "x1", "secure": True, "value": "private"},
                {"id": "x2", "role": "AXGroup"},
            ],
        )
        result = await read
        assert "private" not in result and "x2" in result
        raw = json.dumps({"element_id": "x2", "action": "press"})
        assert await s.tool("ax_action", raw) == "blocked_guide_mode"
        s.cfg.mode = "act"
        s.observed = frame()
        s.frame = (s.observed, b"changed")
        assert "Unknown" in await s.tool("ax_action", raw)
        assert "Blocked" in await s.tool(
            "menu_select", '{"path":["Window","Minimize All"]}'
        )
        assert not s.ws.get("action.execute")
    finally:
        await s.close()


@pytest.mark.parametrize(
    "tool,args",
    [
        ("menu_select", {}),
        ("menu_select", {"menu_id": "m2", "path": ["A"]}),
        ("ax_action", {"element_id": "e1", "action": "set_value"}),
        ("mouse_path", {"points": [[0, 0], [0, 1001]]}),
        ("mouse_path", {"points": [[0, 0]]}),
        ("read_screen_text", {"roi": [100, 200, 3, 4]}),
    ],
)
async def test_invalid_and_unnegotiated(tool, args):
    s = await session()
    try:
        assert await s.tool(tool, json.dumps(args)) == "Unknown tool"
        assert (
            await s.tool(
                "batch_actions",
                json.dumps(
                    {
                        "actions": [
                            {
                                "tool": "menu_select",
                                "args": {"path": ["Insert", "Line"]},
                            }
                        ]
                    }
                ),
            )
            == "Unknown tool"
        )
        s.capabilities = frozenset(CAPABILITIES)
        assert "Invalid" in await s.tool(tool, json.dumps(args))
        assert not s.ws.get("action.execute")
    finally:
        await s.close()


async def test_inspection_requires_a_decision_before_input():
    menu = ("menu_select", {"menu_id": "m1"})
    router, requests = scripted(
        response(("discover_commands", {}), menu), response(menu), response(DONE)
    )
    s = await session(router, openrouter_api_key="mock")
    try:
        await emit(s, "session.start", **START, capabilities=CAPABILITIES[4:7])
        await s.utterance("Insert a shape from the menu")
        task = s.task
        await capture(s, 1)
        req = await s.ws.wait("introspect.request")
        await inspected(s, req, [MENU])
        batch = await s.ws.wait("action.execute")
        assert len(requests) == 2
        assert "Review inspection results" in str(requests[-1]["messages"])
        await ack(s, batch)
        await capture(s, 2)
        await task
        assert len(s.ws.get("action.execute")) == 1
    finally:
        await s.close()


async def test_masked_targets_and_disabled_menu_fail_closed():
    s = await session()
    try:
        await emit(s, "session.start", **START, capabilities=CAPABILITIES[:7])
        s.observed = frame(
            redacted_regions=[
                {"reason": "secure_field", "bounds": [800, 400, 900, 450]}
            ]
        )
        s.frame = (s.observed, b"frame")
        assert "blocked" in await s.tool(
            "ax_action", '{"element_id":"e1","action":"press"}'
        )
        assert "secure" in await s.tool("inspect_ui", '{"element_id":"e1"}')
        assert "protected" in await s.tool(
            "mouse_path", '{"points":[[799,399],[910,500]]}'
        )
        s.observed = frame()
        s.frame = (s.observed, b"frame")
        read = asyncio.create_task(s.tool("discover_commands", "{}"))
        req = await s.ws.wait("introspect.request")
        await inspected(s, req, [MENU | {"enabled": False}])
        assert json.loads(await read)["items"][0]["enabled"] is False
        assert "disabled" in await s.tool("menu_select", '{"menu_id":"m1"}')
        assert not s.ws.get("action.execute")
    finally:
        await s.close()

"""Round-trip real outbound envelopes through the app's Swift Codable action types."""

import asyncio
import json
import os
import shutil
import subprocess
import tempfile
from pathlib import Path

import pytest

from opendive_daemon.protocol import encode
from opendive_daemon.state import uid

from .support import emit, frame, session
from .test_reflex import PLAN

DAEMON = Path(__file__).resolve().parents[1]
MESSAGES = DAEMON.parent / "app/Sources/OpenDiveCore/IPC/Messages.swift"
CASES = {
    "focus_app": {"app_name": "Calendar"},
    "mouse_click": {
        "element_id": "e1",
        "x": 500,
        "y": 335,
        "button": "right",
        "clicks": 2,
        "modifiers": ["cmd", "shift"],
    },
    "mouse_move": {"x": 0, "y": 1000},
    "mouse_drag": {
        "from_x": 1,
        "from_y": 200,
        "to_x": 99,
        "to_y": 900,
        "duration_ms": 350,
    },
    "scroll": {"x": 0, "y": 1000, "dx": -18, "dy": 72},
    "type_text": {"text": "Lunch at 1 ☕", "submit": True, "clear_first": True},
    "key_press": {"keys": ["cmd", "space"], "repeat": 2},
    "wait": {"ms": 150},
}


async def serialized_batches():
    s = await session()
    s.frame = (frame(), b"image")
    await emit(s, "session.config_update", speed="fastest")
    steps = [
        {
            "tool": tool,
            "args": {**args, "reason": "Check Swift arguments", "risk_level": "high"},
        }
        for tool, args in CASES.items()
    ]
    payloads = []
    try:
        for spec in [
            *steps,
            {
                "tool": "batch_actions",
                "args": {"actions": steps, "stop_on_ui_change": False},
            },
        ]:
            s.action_count = 0
            s.ws.events.clear()
            s.task = asyncio.create_task(s.tool(spec["tool"], json.dumps(spec["args"])))
            batch = await s.ws.wait("action.execute")
            payloads.append(batch)
            expected = (
                list(CASES) if spec["tool"] == "batch_actions" else [spec["tool"]]
            )
            assert set(batch) == {"batch_id", "actions", "speed", "stop_on_ui_change"}
            assert batch["speed"] == "fastest" and batch["stop_on_ui_change"] == (
                len(expected) == 1
            )
            assert [a["tool"] for a in batch["actions"]] == expected
            assert len({a["action_id"] for a in batch["actions"]}) == len(expected)
            for a in batch["actions"]:
                assert set(a) == {"action_id", "tool", "args"}
                assert a["args"] == CASES[a["tool"]]
            await emit(
                s,
                "action.result",
                action_id=batch["actions"][-1]["action_id"],
                batch_id=batch["batch_id"],
                status="ok",
                completed_count=len(expected),
                elapsed_ms=25,
            )
            await s.task
        return payloads
    finally:
        await s.close()


@pytest.mark.anyio
async def test_all_single_actions_and_batch():
    assert len(await serialized_batches()) == 9


@pytest.mark.skipif(
    not MESSAGES.exists() or not shutil.which("swiftc"),
    reason="requires the Swift project and toolchain",
)
def test_swift_codable_round_trip():
    batches = asyncio.run(serialized_batches())
    has_extensions = MESSAGES.with_name("MessagesV11.swift").exists()
    payloads = {"batches": batches}
    if has_extensions:
        key = uid()
        batches.append(
            batches[0]
            | {
                "capture_after": {
                    "observation_id": key,
                    "max_edge": 1024,
                    "quality": 65,
                    "settle_ms_max": 140,
                    "include_ax": True,
                }
            }
        )
        payloads["roi"] = json.loads(
            encode(
                "perception.request_frame",
                request_id=key,
                basis_frame_id=uid(),
                reason="roi",
                roi=[10, 10, 150, 150],
                max_edge=1024,
                quality=75,
                include_ax=False,
            )
        )["payload"]
        payloads["start"] = json.loads(
            encode(
                "reactive.start",
                reactive_id=key,
                basis_frame_id=uid(),
                display_id=1,
                **PLAN,
            )
        )["payload"]
        payloads["cancel"] = json.loads(
            encode("reactive.cancel", reactive_id=key, reason="barge_in")
        )["payload"]
        # Swift omits nil optionals during re-encoding.
        payloads["start"]["action"].pop("keys")
    # These independent types are used by state/overlay payloads elsewhere
    # in Messages.swift. The action definitions themselves are compiled unchanged.
    harness = """
import Foundation
public typealias SessionState = String
public enum MessageType {}
public typealias JSONValue = String
struct Commands: Codable {
    let batches: [ActionExecutePayload]
    #if V11
    let roi: RequestFramePayload
    let start: ReactiveStartPayload
    let cancel: ReactiveCancelPayload
    #endif
}
let input = FileHandle.standardInput.readDataToEndOfFile()
let commands = try JSONDecoder().decode(Commands.self, from: input)
FileHandle.standardOutput.write(try JSONEncoder().encode(commands))
"""
    with tempfile.TemporaryDirectory(dir=DAEMON) as directory:
        work = Path(directory)
        main = work / "main.swift"
        extensions = MESSAGES.with_name("MessagesV11.swift")
        main.write_text(harness)
        binary = work / "decode"
        subprocess.run(
            [
                "swiftc",
                "-module-cache-path",
                str(work / "modules"),
                str(MESSAGES),
                *map(str, sorted(MESSAGES.parent.glob("MessagesV1[34].swift"))),
                *(["-D", "V11", str(extensions)] if has_extensions else []),
                str(main),
                "-o",
                str(binary),
            ],
            check=True,
            cwd=work,
            env={**os.environ, "TMPDIR": directory},
            timeout=90,
        )
        decoded = subprocess.check_output(
            [str(binary)], input=json.dumps(payloads).encode(), timeout=10
        )
    # Optional properties silently decode as nil on a spelling mismatch.
    assert json.loads(decoded) == payloads

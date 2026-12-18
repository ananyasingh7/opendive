# ABOUTME: Exports the daemon IPC models as a canonical JSON Schema and guards drift.
# ABOUTME: Run this file as a script with --write to regenerate docs/ipc-schema.v1.json.
"""The schema is derived from ``opendive_daemon.protocol`` so the Pydantic models
stay the single source of truth. ``docs/IPC_CONTRACT.md`` remains the human contract;
this file is the machine-readable twin that Swift fixtures and reviewers can diff.
It covers v1 plus the negotiated extensions: v1.1 (post_action_push, roi_capture,
frame_timing, reactive_reflex), v1.3 (turn_outcomes, app_introspection,
native_commands), and v1.4 (hermes_bridge, mcp_broker).

While ``opendive_daemon.protocol`` is still at v1.3 (Batch 0 contract lock before
daemon implementation), the v1.4 Pydantic overlay below supplies the new fields and
messages so ``docs/ipc-schema.v1.json`` is canonical and Pydantic-identical. Once
``opendive_daemon.protocol`` implements v1.4, ``_protocol_has_v14()`` becomes True
and every drift test validates strictly against live ``protocol.py`` alone.

Regenerate after any intentional protocol change (and update IPC_CONTRACT.md first)::

    cd daemon && uv run python tests/test_ipc_schema.py --write
"""

import json
import re
import struct
import sys
from pathlib import Path
from typing import Annotated, Literal
from uuid import uuid4

from pydantic import Field, create_model
from pydantic.json_schema import models_json_schema

from opendive_daemon import protocol

SCHEMA_PATH = Path(__file__).resolve().parents[2] / "docs" / "ipc-schema.v1.json"
CONTRACT_PATH = SCHEMA_PATH.with_name("IPC_CONTRACT.md")
REGEN_HINT = (
    "docs/ipc-schema.v1.json is out of date with opendive_daemon.protocol.\n"
    "If the protocol change is intentional: update docs/IPC_CONTRACT.md (Orchestrator "
    "owns it), then run\n"
    "    cd daemon && uv run python tests/test_ipc_schema.py --write\n"
    "and review the diff. If you did not touch protocol.py, a Pydantic upgrade may "
    "have changed schema formatting: regenerate and confirm only formatting moved."
)
DEFS = "#/$defs/"

V11 = ["post_action_push", "roi_capture", "frame_timing", "reactive_reflex"]
V13 = ["turn_outcomes", "app_introspection", "native_commands"]
V14 = ["hermes_bridge", "mcp_broker"]
V14_INCOMING = {"job.cancel", "job.steer", "presence.update"}
V14_OUTGOING = {"job.update", "hermes.status"}

TaskSource = Literal["user", "hermes_cli", "hermes_webui", "hermes_cron", "mcp"]
TurnRoute = Literal[
    "instant",
    "screen_gui",
    "hermes_background",
    "hybrid_screen_to_hermes",
    "steer_active_job",
    "cancel_active_job",
    "quick_answer",
    "ambient_rejected",
    "mcp_goal",
]
JobStatus = Literal[
    "queued",
    "running",
    "progress",
    "steering",
    "needs_input",
    "completed",
    "failed",
    "cancelled",
]
JobSource = Literal["opendive", "hermes_cli", "hermes_webui", "hermes_cron"]
ProgressPct = Annotated[float, Field(ge=0, le=100)]
NonNegativeInt = Annotated[int, Field(ge=0)]
NonNegativeFloat = Annotated[float, Field(ge=0)]


def _protocol_has_v14():
    return (
        bool(set(V14) & set(protocol.CAPABILITIES))
        or bool(V14_INCOMING & set(protocol.Incoming))
        or bool(V14_OUTGOING & set(protocol.Outgoing))
    )


# Batch 0 v1.4 contract overlay (used only while protocol.py is still at v1.3).
_V14_START = create_model(
    "Start",
    __base__=protocol.Schema,
    mode=(protocol.Mode, ...),
    speed=(protocol.Speed, ...),
    display=(protocol.Display, ...),
    ptt_enabled=(bool, ...),
    tts_enabled=(bool, True),
    capabilities=(list[str], []),
    hermes_enabled=(bool, True),
    hermes_url=(str, "http://127.0.0.1:8642"),
    decision_enabled=(bool, True),
    decision_model=(str, "typesafe/jev-1.16"),
    ambient_gate_enabled=(bool, True),
    listening_window_s=(NonNegativeInt, 45),
)

_V14_CHANGE = create_model(
    "Change",
    __base__=protocol.Schema,
    state=(protocol.State, ...),
    previous=(protocol.State, ...),
    reason=(str, ...),
    message=(str | None, None),
    needs_input=(bool, False),
    source=(TaskSource | None, None),
    active_job_id=(str | None, None),
    lockout_until_ms=(int | None, None),
)


class _V14TurnOutcome(protocol.TurnOutcome):
    route: TurnRoute | None = None
    job_id: str | None = None
    source: TaskSource | None = None


_V14TurnOutcome.__name__ = "TurnOutcome"


class JobUpdate(protocol.Schema):
    job_id: protocol.Name
    status: JobStatus
    title: protocol.Name
    origin_turn_id: str | None = None
    detail: str | None = None
    progress_pct: ProgressPct | None = None
    summary: str | None = None
    artifact_paths: list[str] = Field(
        default_factory=list, json_schema_extra={"default": []}
    )
    can_steer: bool = True
    can_cancel: bool = True
    source: JobSource | None = None
    error: str | None = None
    ts_ms: int | None = None


class JobCancel(protocol.Schema):
    job_id: protocol.Name
    reason: str | None = None


class JobSteer(protocol.Schema):
    job_id: protocol.Name
    instruction: protocol.Name


class HermesStatus(protocol.Schema):
    available: bool
    url: str | None = None
    model: str | None = None
    mcp_active: bool | None = None
    rate_limited: bool | None = None
    detail: str | None = None
    ts_ms: int | None = None


class PresenceUpdate(protocol.Schema):
    screen_locked: bool | None = None
    display_asleep: bool | None = None
    other_mic_active: bool | None = None
    hid_idle_s: NonNegativeFloat | None = None
    listening_window_expired: bool | None = None
    ts_ms: int | None = None


def _tables():
    incoming = dict(protocol.Incoming)
    outgoing = dict(protocol.Outgoing)
    capabilities = list(protocol.CAPABILITIES)
    if not _protocol_has_v14():
        incoming["session.start"] = _V14_START
        incoming["job.cancel"] = JobCancel
        incoming["job.steer"] = JobSteer
        incoming["presence.update"] = PresenceUpdate
        outgoing["state.changed"] = _V14_CHANGE
        outgoing["turn.outcome"] = _V14TurnOutcome
        outgoing["job.update"] = JobUpdate
        outgoing["hermes.status"] = HermesStatus
        capabilities = V11 + V13 + V14
    return incoming, outgoing, capabilities


def canonical(schema):
    """Deterministic text: sorted keys, two-space indent, trailing newline."""
    return json.dumps(schema, indent=2, sort_keys=True, ensure_ascii=False) + "\n"


def envelope_schema(message_type, payload_ref, envelope_props):
    return {
        "type": "object",
        "additionalProperties": False,
        "required": ["id", "payload", "ts", "type"],
        "properties": {
            "type": {"const": message_type},
            "id": envelope_props["id"],
            "ts": envelope_props["ts"],
            "payload": payload_ref,
        },
    }


def build_schema():
    """Build the whole IPC schema from the live protocol module (plus v1.4 overlay in Batch 0)."""
    incoming, outgoing, capabilities = _tables()
    tables = {"incoming": incoming, "outgoing": outgoing}
    models = []
    for table in tables.values():
        for model in table.values():
            if model not in models:
                models.append(model)
    refs, shared = models_json_schema(
        [(model, "validation") for model in models], ref_template=DEFS + "{model}"
    )
    defs = dict(shared.get("$defs", {}))
    props = protocol.Envelope.model_json_schema()["properties"]
    envelope_props = {key: props[key] for key in ("id", "ts")}
    directions = {}
    for direction, table in tables.items():
        variants = []
        for message_type in sorted(table):
            name = f"{direction}.{message_type}"
            defs[name] = envelope_schema(
                message_type, refs[(table[message_type], "validation")], envelope_props
            )
            variants.append({"$ref": DEFS + name})
        directions[direction] = variants
    defs["IncomingMessage"] = {"oneOf": directions["incoming"]}
    defs["OutgoingMessage"] = {"oneOf": directions["outgoing"]}
    header = protocol.HEADER
    return {
        "$schema": "https://json-schema.org/draft/2020-12/schema",
        "$id": "urn:opendive:ipc-schema:v1",
        "title": "OpenDive local IPC v1 with negotiated v1.1, v1.3, and v1.4 extensions",
        "description": (
            "Generated from opendive_daemon.protocol by "
            "daemon/tests/test_ipc_schema.py. Cross-field validators "
            "(for example ReactiveClick signature checks and secure-field "
            "redaction) are enforced by the daemon but cannot be expressed here."
        ),
        "anyOf": [
            {"$ref": DEFS + "IncomingMessage"},
            {"$ref": DEFS + "OutgoingMessage"},
        ],
        "$defs": defs,
        "x-protocol": {
            "version": 1,
            "revision": "1.4",
            "capabilities": capabilities,
            "model": protocol.MODEL,
            "incoming_types": sorted(incoming),
            "outgoing_types": sorted(outgoing),
            "binary": {
                "header_format": header.format
                if isinstance(header.format, str)
                else header.format.decode(),
                "header_bytes": header.size,
                "channels": {
                    "mic_pcm": protocol.MIC,
                    "tts_pcm": protocol.TTS,
                    "screen_frame": protocol.SCREEN,
                },
            },
        },
    }


# One valid payload per message type. Adding a message to protocol.py without a
# sample here fails test_every_message_has_a_conformance_sample on purpose.
FRAME = str(uuid4())
BATCH = str(uuid4())
DISPLAY = {"id": 1, "name": "Studio", "width": 2560, "height": 1440, "scale": 2.0}
BLOB = {
    "mode": "color_blob",
    "roi": [0, 0, 1000, 1000],
    "signature": {"rgb": [255, 0, 255], "tolerance": 24},
    "action": {"tool": "mouse_click"},
    "max_actions": 3,
    "max_cpm": 600,
    "timeout_ms": 1500,
}
SAMPLES = {
    "reactive.event": {"reactive_id": FRAME, "actions": 1, "stale_rejected": 0},
    "reactive.ended": {
        "reactive_id": FRAME,
        "reason": "session_stop",
        "actions": 1,
        "misses": 0,
        "stale_rejected": 0,
        "elapsed_ms": 1500.0,
        "clicks_per_min": 40.0,
    },
    "ping": {},
    "session.start": {
        "mode": "act",
        "speed": "normal",
        "display": DISPLAY,
        "ptt_enabled": False,
        "tts_enabled": False,
        "capabilities": V11 + V13 + V14,
        "hermes_enabled": True,
        "hermes_url": "http://127.0.0.1:8642",
        "decision_enabled": True,
        "decision_model": "typesafe/jev-1.16",
        "ambient_gate_enabled": True,
        "listening_window_s": 45,
    },
    "session.stop": {"reason": "user_hotkey"},
    "session.pause": {"reason": "user_hotkey"},
    "session.resume": {"reason": "voice_command"},
    "session.config_update": {"speed": "fastest", "tts_enabled": False},
    "audio.interrupt": {"reason": "user_barge_in"},
    "user.text_input": {"text": "open Calendar"},
    "user.override": {"kind": "esc_esc"},
    "user.confirmation_response": {"request_id": FRAME, "decision": "approve"},
    "perception.frame_meta": {
        "frame_id": FRAME,
        "mime_type": "image/jpeg",
        "display_id": 1,
        "width": 1024,
        "height": 576,
        "trigger": "post_action",
        "batch_id": BATCH,
        "settled": True,
        "settle_ms": 21.4,
        "timing": {"captured_at_ms": 1.0, "frame_age_ms": 4.2, "bytes": 74210},
        "ax_elements": [],
        "redacted_regions": [],
    },
    "action.result": {
        "action_id": FRAME,
        "batch_id": BATCH,
        "status": "ok",
        "completed_count": 1,
        "elapsed_ms": 9,
    },
    "models.status_request": {},
    "models.download_request": {},
    "job.cancel": {"job_id": "job-1", "reason": "user_cancel"},
    "job.steer": {"job_id": "job-1", "instruction": "Focus on 140W docks only."},
    "presence.update": {
        "screen_locked": False,
        "display_asleep": False,
        "other_mic_active": False,
        "hid_idle_s": 12.4,
        "listening_window_expired": False,
        "ts_ms": 1_797_280_000_000,
    },
    "reactive.start": {"reactive_id": FRAME, "display_id": 1, **BLOB},
    "reactive.cancel": {"reactive_id": FRAME, "reason": "barge_in"},
    "pong": {},
    "state.changed": {
        "state": "LISTENING",
        "previous": "THINKING",
        "reason": "action_limit",
        "message": "I reached the action limit. Check the result before continuing.",
        "needs_input": False,
        "source": "user",
        "active_job_id": "job-1",
        "lockout_until_ms": 1_797_280_008_000,
    },
    "turn.outcome": {
        "turn_id": FRAME,
        "status": "partial",
        "code": "action_limit",
        "message": "The clock face is ready, but I couldn't finish both hands.",
        "completed": ["Clock face"],
        "remaining": ["Two hands"],
        "retryable": True,
        "actions": 18,
        "elapsed_ms": 14268,
        "route": "screen_gui",
        "job_id": None,
        "source": "user",
    },
    "job.update": {
        "job_id": "job-1",
        "status": "progress",
        "title": "Compare Thunderbolt 5 docks",
        "origin_turn_id": FRAME,
        "detail": "Checking 140W charging specs",
        "progress_pct": 45.0,
        "summary": None,
        "artifact_paths": ["/tmp/docks.md"],
        "can_steer": True,
        "can_cancel": True,
        "source": "opendive",
        "error": None,
        "ts_ms": 1_797_280_000_000,
    },
    "hermes.status": {
        "available": True,
        "url": "http://127.0.0.1:8642",
        "model": "deepseek/deepseek-v4.1-flash-1214",
        "mcp_active": True,
        "rate_limited": False,
        "detail": None,
        "ts_ms": 1_797_280_000_000,
    },
    "introspect.request": {
        "request_id": FRAME,
        "kind": "menu_bar",
        "query": "shape",
        "path_prefix": ["Insert"],
        "roi": [0, 0, 1000, 1000],
        "depth": 5,
        "all_roles": True,
        "max_items": 40,
    },
    "introspect.result": {
        "request_id": FRAME,
        "kind": "menu_bar",
        "status": "ok",
        "app": {
            "name": "Freeform",
            "bundle_id": "com.apple.freeform",
            "window_title": "Untitled 4",
        },
        "complete": True,
        "elapsed_ms": 28.4,
        "items": [
            {
                "id": "m1",
                "path": ["Insert", "Shape", "Oval"],
                "enabled": True,
                "marked": False,
                "shortcut": None,
            }
        ],
        "error": None,
    },
    "perception.request_frame": {
        "reason": "roi",
        "request_id": FRAME,
        "include_ax": False,
        "roi": [250, 250, 750, 750],
        "basis_frame_id": BATCH,
        "max_edge": 1024,
        "quality": 75,
    },
    "audio.level": {"rms": 0.1, "speech_prob": 0.5, "is_speaking": True},
    "audio.stop_playback": {"reason": "barge_in"},
    "audio.stt_transcript": {"text": "hi", "final": True, "latency_ms": 5},
    "transcript.append": {"entry_id": FRAME, "role": "user", "text": "hi"},
    "transcript.delta": {"entry_id": FRAME, "role": "assistant", "text": "ok"},
    "action.execute": {
        "batch_id": BATCH,
        "speed": "fastest",
        "stop_on_ui_change": True,
        "capture_after": {
            "observation_id": FRAME,
            "max_edge": 768,
            "quality": 65,
            "include_ax": True,
            "settle_ms_max": 70,
        },
        "actions": [
            {"action_id": FRAME, "tool": "wait", "args": {"ms": 120}},
            {
                "action_id": BATCH,
                "tool": "menu_select",
                "args": {"path": ["Insert", "Shape", "Oval"]},
            },
            {
                "action_id": FRAME,
                "tool": "ax_action",
                "args": {"element_id": "e15", "action": "press"},
            },
            {
                "action_id": BATCH,
                "tool": "mouse_path",
                "args": {
                    "points": [[500, 500], [560, 440]],
                    "duration_ms": 320,
                    "modifiers": [],
                },
            },
        ],
    },
    "action.cancel_batch": {"batch_id": BATCH, "reason": "barge_in"},
    "overlay.command": {
        "op": "add",
        "ids": ["a"],
        "annotation": {
            "id": "a",
            "kind": "highlight",
            "ttl_ms": 1000,
            "data": {
                "shape": "box",
                "bounds": [0, 0, 10, 10],
                "color": "amber",
                "label": "",
                "pulse": False,
            },
        },
    },
    "safety.prompt": {
        "request_id": FRAME,
        "risk_level": "high",
        "title": "t",
        "description": "d",
        "action_summary": "s",
        "anchor_bounds": [0, 0, 1, 1],
        "countdown_ms": 3000,
    },
    "models.status": {
        "stt_ready": True,
        "tts_ready": True,
        "vad_ready": True,
        "downloading": False,
        "progress": 0.0,
        "detail": "",
    },
}


# Minimal legacy payloads proving v1.0-v1.3 compatibility with the v1.4 schema.
LEGACY_SAMPLES = [
    (
        "IncomingMessage",
        "session.start",
        {
            "mode": "act",
            "speed": "normal",
            "display": DISPLAY,
            "ptt_enabled": False,
        },
    ),
    (
        "IncomingMessage",
        "session.start",
        {
            "mode": "guide",
            "speed": "fastest",
            "display": DISPLAY,
            "ptt_enabled": True,
            "tts_enabled": False,
            "capabilities": V11 + V13,
        },
    ),
    (
        "IncomingMessage",
        "perception.frame_meta",
        {
            "frame_id": FRAME,
            "mime_type": "image/webp",
            "display_id": 1,
            "width": 1024,
            "height": 576,
            "trigger": "on_demand",
            "ax_elements": [],
            "redacted_regions": [],
        },
    ),
    (
        "OutgoingMessage",
        "state.changed",
        {"state": "IDLE", "previous": "IDLE", "reason": "session_started"},
    ),
    (
        "OutgoingMessage",
        "state.changed",
        {
            "state": "LISTENING",
            "previous": "THINKING",
            "reason": "done",
            "message": "Done.",
            "needs_input": False,
        },
    ),
    (
        "OutgoingMessage",
        "turn.outcome",
        {
            "turn_id": FRAME,
            "status": "completed",
            "code": "ok",
            "message": "Opened Calendar.",
            "completed": ["Calendar"],
            "remaining": [],
            "retryable": False,
            "actions": 1,
            "elapsed_ms": 420,
        },
    ),
]


def wire(message_type, payload):
    return {
        "type": message_type,
        "id": str(uuid4()),
        "ts": 1_797_280_000_000,
        "payload": payload,
    }


def python_payload(message_type):
    """Payload as the daemon passes it to encode(): strict mode wants real enums."""
    payload = dict(SAMPLES[message_type])
    if message_type == "state.changed":
        payload["state"] = protocol.State(payload["state"])
        payload["previous"] = protocol.State(payload["previous"])
    return payload


def definitions(schema):
    return schema["$defs"]


def payload_def(schema, direction, message_type):
    """Resolve a message's payload to its object schema."""
    ref = definitions(schema)[f"{direction}.{message_type}"]["properties"]["payload"]
    return definitions(schema)[ref["$ref"].removeprefix(DEFS)]


def validator(schema, direction):
    from jsonschema import Draft202012Validator

    root = {"$ref": DEFS + direction, "$defs": schema["$defs"]}
    return Draft202012Validator(root)


def committed():
    return json.loads(SCHEMA_PATH.read_text())


def contract_text():
    return CONTRACT_PATH.read_text()


def contract_enum(heading_marker, key):
    """The ``a | b | c`` list on the contract line that starts with ``"key": "``, after a marker."""
    text = contract_text()
    start = text.index(heading_marker)
    match = re.search(rf'"{key}":\s*"([^"]+)"', text[start:])
    assert match, f"{key} not found after {heading_marker!r}"
    return [part.strip() for part in match[1].split("|")]


def nullable_enum(prop):
    """Extract the enum list from a nullable ``anyOf: [{enum: [...]}, {type: null}]`` field."""
    for branch in prop["anyOf"]:
        if "enum" in branch:
            return branch["enum"]
    raise AssertionError(f"no enum branch in {prop!r}")


def test_committed_schema_matches_protocol_byte_for_byte():
    assert SCHEMA_PATH.exists(), REGEN_HINT
    generated = canonical(build_schema())
    assert SCHEMA_PATH.read_text() == generated, REGEN_HINT


def test_generation_is_deterministic_and_canonical():
    assert canonical(build_schema()) == canonical(build_schema())
    text = SCHEMA_PATH.read_text()
    assert text.endswith("}\n")
    assert canonical(json.loads(text)) == text


def test_schema_is_valid_draft_2020_12_with_resolvable_refs():
    from jsonschema import Draft202012Validator

    schema = committed()
    Draft202012Validator.check_schema(schema)
    assert schema["$schema"] == "https://json-schema.org/draft/2020-12/schema"
    defs = definitions(schema)

    def walk(node):
        if isinstance(node, dict):
            ref = node.get("$ref")
            if ref:
                assert ref.startswith(DEFS), ref
                assert ref.removeprefix(DEFS) in defs, f"dangling {ref}"
            for value in node.values():
                walk(value)
        elif isinstance(node, list):
            for value in node:
                walk(value)

    walk(schema)


def test_every_message_type_is_exported_in_both_directions():
    schema = committed()
    incoming, outgoing, _ = _tables()
    meta = schema["x-protocol"]
    assert meta["incoming_types"] == sorted(incoming)
    assert meta["outgoing_types"] == sorted(outgoing)
    for direction, table in (("incoming", incoming), ("outgoing", outgoing)):
        variants = definitions(schema)[f"{direction.capitalize()}Message"]["oneOf"]
        assert len(variants) == len(table)
        for message_type in table:
            envelope = definitions(schema)[f"{direction}.{message_type}"]
            assert envelope["properties"]["type"] == {"const": message_type}
            assert envelope["additionalProperties"] is False
            assert envelope["required"] == ["id", "payload", "ts", "type"]
    assert not set(incoming) & set(outgoing)


def test_payload_objects_forbid_unknown_fields():
    for name, node in definitions(committed()).items():
        if node.get("type") == "object" and "properties" in node:
            if name.startswith(("incoming.", "outgoing.")):
                continue
            assert node.get("additionalProperties") is False, name


def test_wave_one_voice_fields_are_exported():
    schema = committed()
    start = payload_def(schema, "incoming", "session.start")["properties"]
    config = payload_def(schema, "incoming", "session.config_update")["properties"]
    assert start["tts_enabled"]["type"] == "boolean"
    assert start["tts_enabled"]["default"] is True
    assert config["tts_enabled"]["type"] == "boolean"
    interrupt = payload_def(schema, "incoming", "audio.interrupt")["properties"]
    assert interrupt["reason"]["enum"] == [
        "user_click",
        "user_hotkey",
        "tts_muted",
        "user_barge_in",
    ]
    stop = payload_def(schema, "outgoing", "audio.stop_playback")["properties"]
    assert "user_interrupt" in stop["reason"]["enum"]


def test_v11_capabilities_and_fields_are_exported():
    schema = committed()
    assert schema["x-protocol"]["capabilities"][: len(V11)] == V11
    start = payload_def(schema, "incoming", "session.start")["properties"]
    assert start["capabilities"]["type"] == "array"

    execute = payload_def(schema, "outgoing", "action.execute")["properties"]
    assert "capture_after" in execute
    after = definitions(schema)["CaptureAfter"]
    assert {"observation_id", "settle_ms_max", "include_ax"} <= set(after["required"])
    meta = payload_def(schema, "incoming", "perception.frame_meta")["properties"]
    triggers = meta["trigger"]["enum"]
    assert {"post_action", "roi", "reactive_end"} <= set(triggers)
    assert {"settled", "settle_ms", "batch_id", "observation_id"} <= set(meta)

    request = payload_def(schema, "outgoing", "perception.request_frame")["properties"]
    assert {"roi", "include_ax", "basis_frame_id", "request_id"} <= set(request)
    assert "roi" in request["reason"]["enum"]

    timing = definitions(schema)["Timing"]["properties"]
    assert set(timing) == {
        "captured_at_ms",
        "frame_age_ms",
        "compose_ms",
        "ax_ms",
        "bytes",
    }

    outgoing = set(schema["x-protocol"]["outgoing_types"])
    incoming = set(schema["x-protocol"]["incoming_types"])
    assert {"reactive.start", "reactive.cancel"} <= outgoing
    assert {"reactive.event", "reactive.ended"} <= incoming
    start_props = payload_def(schema, "outgoing", "reactive.start")["properties"]
    assert set(start_props["mode"]["enum"]) == {
        "color_blob",
        "diff_centroid",
        "template_match",
        "text_match",
        "ax_appear",
    }
    ended = payload_def(schema, "incoming", "reactive.ended")["properties"]
    assert "session_stop" in ended["reason"]["enum"]


def test_v13_capabilities_match_the_contract_ready_line_and_schema():
    ready = re.search(r"OPENDIVE_READY (\{.*\})", contract_text())
    advertised = json.loads(ready[1])["capabilities"]
    assert advertised == V11 + V13 + V14
    assert committed()["x-protocol"]["capabilities"] == advertised
    assert committed()["x-protocol"]["revision"] == "1.4"
    if _protocol_has_v14():
        assert protocol.CAPABILITIES == advertised
    else:
        assert protocol.CAPABILITIES == V11 + V13


def test_v13_new_messages_exist_with_the_documented_direction():
    meta = committed()["x-protocol"]
    assert "turn.outcome" in meta["outgoing_types"]
    assert "introspect.request" in meta["outgoing_types"]
    assert "introspect.result" in meta["incoming_types"]
    assert "turn.outcome" not in meta["incoming_types"]


def test_v14_new_messages_exist_with_the_documented_direction():
    meta = committed()["x-protocol"]
    assert V14_OUTGOING <= set(meta["outgoing_types"])
    assert V14_INCOMING <= set(meta["incoming_types"])
    assert not (V14_OUTGOING & set(meta["incoming_types"]))
    assert not (V14_INCOMING & set(meta["outgoing_types"]))


def test_turn_outcome_enums_and_fields_match_the_contract():
    schema = committed()
    props = payload_def(schema, "outgoing", "turn.outcome")
    assert props["properties"]["status"]["enum"] == contract_enum(
        "#### `turn.outcome`", "status"
    )
    assert props["properties"]["code"]["enum"] == contract_enum(
        "#### `turn.outcome`", "code"
    )
    assert nullable_enum(props["properties"]["route"]) == contract_enum(
        "#### `turn.outcome`", "route"
    )
    assert nullable_enum(props["properties"]["source"]) == contract_enum(
        "#### `turn.outcome`", "source"
    )
    assert "job_id" in props["properties"]
    assert set(props["required"]) == {
        "turn_id",
        "status",
        "code",
        "message",
        "completed",
        "remaining",
        "retryable",
        "actions",
        "elapsed_ms",
    }
    assert props["properties"]["actions"]["minimum"] == 0
    assert props["properties"]["elapsed_ms"]["minimum"] == 0
    assert props["properties"]["message"]["minLength"] == 1


def test_state_changed_carries_optional_v13_and_v14_fields():
    props = payload_def(committed(), "outgoing", "state.changed")
    assert set(props["properties"]) == {
        "state",
        "previous",
        "reason",
        "message",
        "needs_input",
        "source",
        "active_job_id",
        "lockout_until_ms",
    }
    assert set(props["required"]) == {"state", "previous", "reason"}
    assert props["properties"]["needs_input"]["default"] is False
    assert props["properties"]["message"]["default"] is None
    assert nullable_enum(props["properties"]["source"]) == contract_enum(
        "#### `state.changed`", "source"
    )
    assert props["properties"]["active_job_id"]["default"] is None
    assert props["properties"]["lockout_until_ms"]["default"] is None


def test_session_start_v14_optional_fields_and_defaults():
    import pytest
    from jsonschema import ValidationError

    schema = committed()
    start = payload_def(schema, "incoming", "session.start")
    assert set(start["required"]) == {"mode", "speed", "display", "ptt_enabled"}
    props = start["properties"]
    assert props["hermes_enabled"]["default"] is True
    assert props["hermes_url"]["default"] == "http://127.0.0.1:8642"
    assert props["decision_enabled"]["default"] is True
    assert props["decision_model"]["default"] == "typesafe/jev-1.16"
    assert props["ambient_gate_enabled"]["default"] is True
    assert props["listening_window_s"]["default"] == 45
    assert props["listening_window_s"]["minimum"] == 0

    check = validator(schema, "IncomingMessage")
    # 0 disables the hands-free listening window.
    check.validate(
        wire(
            "session.start",
            {**SAMPLES["session.start"], "listening_window_s": 0},
        )
    )
    with pytest.raises(ValidationError):
        check.validate(
            wire(
                "session.start",
                {**SAMPLES["session.start"], "listening_window_s": -1},
            )
        )


def test_v14_job_messages_match_contract_and_validate():
    import pytest
    from jsonschema import ValidationError

    schema = committed()
    update = payload_def(schema, "outgoing", "job.update")
    assert set(update["required"]) == {"job_id", "status", "title"}
    assert update["properties"]["status"]["enum"] == contract_enum(
        "#### `job.update`", "status"
    )
    assert nullable_enum(update["properties"]["source"]) == contract_enum(
        "#### `job.update`", "source"
    )
    assert update["properties"]["can_steer"]["default"] is True
    assert update["properties"]["can_cancel"]["default"] is True
    assert update["properties"]["artifact_paths"]["default"] == []

    out_check = validator(schema, "OutgoingMessage")
    out_check.validate(
        wire(
            "job.update",
            {"job_id": "job-min", "status": "queued", "title": "Minimal job"},
        )
    )
    for status in update["properties"]["status"]["enum"]:
        out_check.validate(
            wire("job.update", {**SAMPLES["job.update"], "status": status})
        )
    for pct in (0, 0.0, 50.5, 100, None):
        out_check.validate(
            wire("job.update", {**SAMPLES["job.update"], "progress_pct": pct})
        )
    for bad in (
        {**SAMPLES["job.update"], "progress_pct": -0.1},
        {**SAMPLES["job.update"], "progress_pct": 100.1},
        {**SAMPLES["job.update"], "status": "paused"},
        {**SAMPLES["job.update"], "source": "mcp"},
        {"job_id": "", "status": "queued", "title": "Empty ID"},
    ):
        with pytest.raises(ValidationError):
            out_check.validate(wire("job.update", bad))

    in_check = validator(schema, "IncomingMessage")
    cancel = payload_def(schema, "incoming", "job.cancel")
    assert set(cancel["required"]) == {"job_id"}
    in_check.validate(wire("job.cancel", {"job_id": "job-1"}))
    with pytest.raises(ValidationError):
        in_check.validate(wire("job.cancel", {"reason": "missing_id"}))

    steer = payload_def(schema, "incoming", "job.steer")
    assert set(steer["required"]) == {"job_id", "instruction"}
    in_check.validate(
        wire("job.steer", {"job_id": "job-1", "instruction": "Summarize as bullets"})
    )
    with pytest.raises(ValidationError):
        in_check.validate(wire("job.steer", {"job_id": "job-1"}))


def test_v14_hermes_status_and_presence_update_validate():
    import pytest
    from jsonschema import ValidationError

    schema = committed()
    hermes = payload_def(schema, "outgoing", "hermes.status")
    assert set(hermes["required"]) == {"available"}
    out_check = validator(schema, "OutgoingMessage")
    out_check.validate(wire("hermes.status", {"available": False}))
    out_check.validate(wire("hermes.status", SAMPLES["hermes.status"]))
    with pytest.raises(ValidationError):
        out_check.validate(wire("hermes.status", {"url": "http://127.0.0.1:8642"}))

    presence = payload_def(schema, "incoming", "presence.update")
    assert not presence.get("required")
    in_check = validator(schema, "IncomingMessage")
    in_check.validate(wire("presence.update", {}))
    in_check.validate(wire("presence.update", SAMPLES["presence.update"]))
    with pytest.raises(ValidationError):
        in_check.validate(wire("presence.update", {"hid_idle_s": -5.0}))


def test_v14_mcp_broker_contract_is_documented():
    text = contract_text()
    for token in (
        "~/Library/Application Support/OpenDive/mcp-broker.sock",
        "OPENDIVE_MCP_SOCKET",
        "0600",
        "NDJSON",
        "max_hops = 1",
        "desktop_observe",
        "desktop_annotate",
        "desktop_run_goal",
        "desktop_status",
        "desktop_cancel",
        "loop_guard_exceeded",
        "lease_busy",
        "app_disconnected",
        "cancelled_by_user",
        "lockout_active",
        "invalid_params",
        "timeout",
    ):
        assert token in text, f"missing MCP broker contract detail: {token}"


def test_v10_v13_fixtures_remain_valid_against_v14_schema():
    schema = committed()
    for direction, message_type, payload in LEGACY_SAMPLES:
        validator(schema, direction).validate(wire(message_type, payload))
        if direction == "IncomingMessage":
            assert protocol.parse(json.dumps(wire(message_type, payload)))[0] == (
                message_type
            )
        else:
            state_payload = dict(payload)
            if message_type == "state.changed":
                state_payload["state"] = protocol.State(state_payload["state"])
                state_payload["previous"] = protocol.State(state_payload["previous"])
            sent = protocol.encode(message_type, **state_payload)
            validator(schema, direction).validate(json.loads(sent))


def test_introspection_messages_match_the_contract():
    schema = committed()
    kinds = contract_enum("#### `introspect.request`", "kind")
    request = payload_def(schema, "outgoing", "introspect.request")
    result = payload_def(schema, "incoming", "introspect.result")
    assert (
        request["properties"]["kind"]["enum"]
        == kinds
        == ["menu_bar", "ax_subtree", "visual_ocr"]
    )
    assert result["properties"]["kind"]["enum"] == kinds
    assert set(request["required"]) == {"kind", "request_id"}
    assert {
        "query",
        "path_prefix",
        "element_id",
        "roi",
        "depth",
        "all_roles",
        "max_items",
    } <= set(request["properties"])
    roi = request["properties"]["roi"]["anyOf"]
    assert any(v.get("type") == "array" and v["minItems"] == 4 for v in roi)
    assert result["properties"]["status"]["enum"] == contract_enum(
        "#### `introspect.result`", "status"
    )
    assert {"request_id", "kind", "status", "complete", "elapsed_ms", "items"} <= set(
        result["required"]
    )


def test_native_command_tools_are_exported_on_action_execute():
    schema = committed()
    action = definitions(schema)["Action"]["properties"]["tool"]
    tools = contract_enum("#### `action.execute`", "tool")
    assert set(action["enum"]) == set(tools)
    assert {"menu_select", "ax_action", "mouse_path"} <= set(action["enum"])
    assert definitions(schema)["Action"]["properties"]["args"]["type"] == "object"


def test_native_command_args_from_the_contract_validate_in_the_daemon():
    from opendive_daemon import tools

    native = getattr(tools, "NATIVE", None)
    if native is None:
        import pytest

        pytest.skip("tools.NATIVE not present")
    examples = {
        "menu_select": [{"path": ["Insert", "Shape", "Oval"]}, {"menu_id": "m7"}],
        "ax_action": [
            {"element_id": "e15", "action": "press"},
            {"element_id": "e15", "action": "set_value", "value": "0.5"},
        ],
        "mouse_path": [
            {"points": [[500, 500], [560, 440]], "duration_ms": 320, "modifiers": []}
        ],
    }
    assert set(examples) == set(native)
    for tool, payloads in examples.items():
        for payload in payloads:
            native[tool].model_validate(payload)


def test_binary_channel_constants_match_the_contract():
    binary = committed()["x-protocol"]["binary"]
    assert binary["header_format"] == ">BBH"
    assert binary["header_bytes"] == struct.calcsize(">BBH") == 4
    assert binary["channels"] == {"mic_pcm": 1, "tts_pcm": 2, "screen_frame": 3}


def test_every_message_is_named_in_the_human_contract():
    contract = CONTRACT_PATH.read_text()
    incoming, outgoing, _ = _tables()
    missing = [
        t
        for t in (*incoming, *outgoing)
        if f"`{t}`" not in contract and f'"{t}"' not in contract
    ]
    assert not missing, f"IPC_CONTRACT.md does not document: {missing}"


def test_every_message_has_a_conformance_sample():
    incoming, outgoing, _ = _tables()
    assert set(SAMPLES) == set(incoming) | set(outgoing)


def test_samples_conform_to_both_pydantic_and_the_exported_schema():
    schema = committed()
    incoming, outgoing, _ = _tables()
    has_v14 = _protocol_has_v14()
    for direction, table in (
        ("IncomingMessage", incoming),
        ("OutgoingMessage", outgoing),
    ):
        check = validator(schema, direction)
        live_table = (
            protocol.Incoming if direction == "IncomingMessage" else protocol.Outgoing
        )
        for message_type, model in table.items():
            message = wire(message_type, SAMPLES[message_type])
            check.validate(message)
            raw = json.dumps(message)
            if has_v14 or (
                message_type in live_table
                and message_type
                not in {"session.start", "state.changed", "turn.outcome"}
            ):
                if direction == "IncomingMessage":
                    assert protocol.parse(raw)[0] == message_type
                else:
                    sent = protocol.encode(message_type, **python_payload(message_type))
                    check.validate(json.loads(sent))
            else:
                model.model_validate_json(json.dumps(python_payload(message_type)))


def test_unknown_payload_fields_are_rejected_by_both_sides():
    import pytest
    from jsonschema import ValidationError
    from pydantic import ValidationError as PydanticValidationError

    schema = committed()
    incoming, outgoing, _ = _tables()
    has_v14 = _protocol_has_v14()
    for direction, table in (
        ("IncomingMessage", incoming),
        ("OutgoingMessage", outgoing),
    ):
        check = validator(schema, direction)
        live_table = (
            protocol.Incoming if direction == "IncomingMessage" else protocol.Outgoing
        )
        for message_type, model in table.items():
            payload = {**SAMPLES[message_type], "unexpected_field": 1}
            with pytest.raises(ValidationError):
                check.validate(wire(message_type, payload))
            if has_v14 or message_type in live_table:
                if direction == "IncomingMessage":
                    with pytest.raises(ValueError):
                        protocol.parse(json.dumps(wire(message_type, payload)))
                else:
                    with pytest.raises(ValueError):
                        protocol.encode(
                            message_type,
                            **{**python_payload(message_type), "unexpected_field": 1},
                        )
            else:
                with pytest.raises(PydanticValidationError):
                    model.model_validate(payload)


def test_envelope_extra_or_wrong_type_is_rejected_by_the_schema():
    import pytest
    from jsonschema import ValidationError

    check = validator(committed(), "IncomingMessage")
    good = wire("ping", {})
    check.validate(good)
    for bad in (
        {**good, "extra": 1},
        {**good, "type": "not.a.message"},
        {k: v for k, v in good.items() if k != "ts"},
    ):
        with pytest.raises(ValidationError):
            check.validate(bad)


if __name__ == "__main__":
    if "--write" not in sys.argv[1:]:
        sys.exit("usage: python tests/test_ipc_schema.py --write")
    SCHEMA_PATH.write_text(canonical(build_schema()))
    print(f"wrote {SCHEMA_PATH}")

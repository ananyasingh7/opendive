# ABOUTME: Exports the daemon IPC models as a canonical JSON Schema and guards drift.
# ABOUTME: Run this file as a script with --write to regenerate docs/ipc-schema.v1.json.
"""The schema is derived only from ``opendive_daemon.protocol`` so the Pydantic models
stay the single source of truth. ``docs/IPC_CONTRACT.md`` remains the human contract;
this file is the machine-readable twin that Swift fixtures and reviewers can diff.

Regenerate after any intentional protocol change (and update IPC_CONTRACT.md first)::

    cd daemon && uv run python tests/test_ipc_schema.py --write
"""

import json
import struct
import sys
from pathlib import Path
from uuid import uuid4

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
    """Build the whole IPC schema from the live protocol module."""
    tables = {"incoming": protocol.Incoming, "outgoing": protocol.Outgoing}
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
        "title": "OpenDive local IPC v1 with negotiated v1.1 extensions",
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
            "capabilities": list(protocol.CAPABILITIES),
            "model": protocol.MODEL,
            "incoming_types": sorted(protocol.Incoming),
            "outgoing_types": sorted(protocol.Outgoing),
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
        "capabilities": list(protocol.CAPABILITIES),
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
    "reactive.start": {"reactive_id": FRAME, "display_id": 1, **BLOB},
    "reactive.cancel": {"reactive_id": FRAME, "reason": "barge_in"},
    "pong": {},
    "state.changed": {"state": "ACTING", "previous": "THINKING", "reason": "tool"},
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
        "actions": [{"action_id": FRAME, "tool": "wait", "args": {"ms": 120}}],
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
    meta = schema["x-protocol"]
    assert meta["incoming_types"] == sorted(protocol.Incoming)
    assert meta["outgoing_types"] == sorted(protocol.Outgoing)
    for direction, table in (
        ("incoming", protocol.Incoming),
        ("outgoing", protocol.Outgoing),
    ):
        variants = definitions(schema)[f"{direction.capitalize()}Message"]["oneOf"]
        assert len(variants) == len(table)
        for message_type in table:
            envelope = definitions(schema)[f"{direction}.{message_type}"]
            assert envelope["properties"]["type"] == {"const": message_type}
            assert envelope["additionalProperties"] is False
            assert envelope["required"] == ["id", "payload", "ts", "type"]
    assert not set(protocol.Incoming) & set(protocol.Outgoing)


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
    caps = ["post_action_push", "roi_capture", "frame_timing", "reactive_reflex"]
    assert schema["x-protocol"]["capabilities"] == caps
    start = payload_def(schema, "incoming", "session.start")["properties"]
    assert start["capabilities"]["type"] == "array"

    # post_action_push: capture_after on action.execute, post_action frames back.
    execute = payload_def(schema, "outgoing", "action.execute")["properties"]
    assert "capture_after" in execute
    after = definitions(schema)["CaptureAfter"]
    assert {"observation_id", "settle_ms_max", "include_ax"} <= set(after["required"])
    meta = payload_def(schema, "incoming", "perception.frame_meta")["properties"]
    triggers = meta["trigger"]["enum"]
    assert {"post_action", "roi", "reactive_end"} <= set(triggers)
    assert {"settled", "settle_ms", "batch_id", "observation_id"} <= set(meta)

    # roi_capture: request_frame roi, include_ax and basis_frame_id.
    request = payload_def(schema, "outgoing", "perception.request_frame")["properties"]
    assert {"roi", "include_ax", "basis_frame_id", "request_id"} <= set(request)
    assert "roi" in request["reason"]["enum"]

    # frame_timing: the Timing object on frame_meta.
    timing = definitions(schema)["Timing"]["properties"]
    assert set(timing) == {
        "captured_at_ms",
        "frame_age_ms",
        "compose_ms",
        "ax_ms",
        "bytes",
    }

    # reactive_reflex: start/cancel out, event/ended in, all five modes, session_stop.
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


def test_binary_channel_constants_match_the_contract():
    binary = committed()["x-protocol"]["binary"]
    assert binary["header_format"] == ">BBH"
    assert binary["header_bytes"] == struct.calcsize(">BBH") == 4
    assert binary["channels"] == {"mic_pcm": 1, "tts_pcm": 2, "screen_frame": 3}


def test_every_message_is_named_in_the_human_contract():
    contract = CONTRACT_PATH.read_text()
    missing = [
        t
        for t in (*protocol.Incoming, *protocol.Outgoing)
        if f"`{t}`" not in contract and f'"{t}"' not in contract
    ]
    assert not missing, f"IPC_CONTRACT.md does not document: {missing}"


def test_every_message_has_a_conformance_sample():
    assert set(SAMPLES) == set(protocol.Incoming) | set(protocol.Outgoing)


def test_samples_conform_to_both_pydantic_and_the_exported_schema():
    schema = committed()
    for direction, table in (
        ("IncomingMessage", protocol.Incoming),
        ("OutgoingMessage", protocol.Outgoing),
    ):
        check = validator(schema, direction)
        for message_type in table:
            message = wire(message_type, SAMPLES[message_type])
            check.validate(message)
            raw = json.dumps(message)
            if direction == "IncomingMessage":
                assert protocol.parse(raw)[0] == message_type
            else:
                sent = protocol.encode(message_type, **python_payload(message_type))
                check.validate(json.loads(sent))


def test_unknown_payload_fields_are_rejected_by_both_sides():
    import pytest
    from jsonschema import ValidationError

    schema = committed()
    for direction, table in (
        ("IncomingMessage", protocol.Incoming),
        ("OutgoingMessage", protocol.Outgoing),
    ):
        check = validator(schema, direction)
        for message_type in table:
            payload = {**SAMPLES[message_type], "unexpected_field": 1}
            with pytest.raises(ValidationError):
                check.validate(wire(message_type, payload))
            if direction == "IncomingMessage":
                with pytest.raises(ValueError):
                    protocol.parse(json.dumps(wire(message_type, payload)))
            else:
                with pytest.raises(ValueError):
                    protocol.encode(
                        message_type,
                        **{**python_payload(message_type), "unexpected_field": 1},
                    )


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

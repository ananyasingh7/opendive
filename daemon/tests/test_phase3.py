import asyncio
import json
import struct
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock

import pytest
from pydantic import ValidationError

from benchmarks.cross_app import correct
from benchmarks.diet import CAPS, OLD, paired
from opendive_daemon.harness import Context, serialize
from opendive_daemon.protocol import Settings, unpack
from opendive_daemon.tools import ACTIONS, DISCOVERY, NATIVE, TOOLS, Batch, catalog
from opendive_daemon.voice import Worker
from opendive_daemon.worker import clauses

from .support import frame, session
from .test_voice import wait_final


@pytest.mark.parametrize("caps", [frozenset(), CAPS])
def test_catalog_separation(caps):
    modes = []
    for guide in (False, True):
        schemas = catalog(guide, caps)
        assert serialize(schemas) == serialize(
            catalog(guide, frozenset(sorted(caps, reverse=True)))
        )
        names = set()
        for entry in schemas:
            f = entry["function"]
            name = f["name"]
            names.add(name)
            assert 3 <= len(f["description"].split()) <= 6
            if name in TOOLS:
                assert set(f["parameters"]["properties"]) == set(
                    TOOLS[name].model_fields
                ) - {"risk_level"}
        modes.append(names)
    act, guide = modes
    assert act & guide == {"speak", "task_complete"} | (
        {"inspect_region", *DISCOVERY} if caps else set()
    )
    assert act - guide == set(ACTIONS) | {"batch_actions"} | (
        {"reactive_click", *NATIVE} if caps else set()
    )
    assert guide - act == {
        x for x in TOOLS if x.startswith("annotate_") or x == "clear_annotations"
    }


def test_slim_projection_preserves_strict_batch_validation():
    schemas = catalog(False, CAPS)
    batch = next(
        t["function"] for t in schemas if t["function"]["name"] == "batch_actions"
    )
    assert b"$defs" not in serialize(schemas)
    assert (
        len(serialize(catalog(False, CAPS - {"native_commands", "app_introspection"})))
        < len(serialize(OLD["tools"])) * 0.4
    )
    assert len(serialize(schemas)) < len(serialize(OLD["tools"])) * 0.55
    step = batch["parameters"]["properties"]["actions"]["items"]
    assert set(step["properties"]["tool"]["enum"]) == set(ACTIONS) | set(NATIVE)
    assert step["properties"]["args"] == {"type": "object"}
    with pytest.raises(ValidationError):
        Batch(actions=[{"tool": "mouse_click", "args": {"x": 20, "reason": "bad"}}])
    with pytest.raises(ValidationError):
        Batch(
            actions=[
                {
                    "tool": "type_text",
                    "args": {"text": "Hi", "submit": "yes", "reason": "bad"},
                }
            ]
        )


@pytest.mark.anyio
async def test_row_grounding_and_static_prefix():
    rows = [
        {"id": f"e{i}", "label": label, "role": role, "bounds": [x, y, x + 80, y + 30]}
        for i, (label, role, x, y) in enumerate(
            [
                ("Team A", "AXStaticText", 10, 120),
                ("Edit", "AXButton", 100, 120),
                ("Team B", "AXStaticText", 10, 220),
                ("Edit", "AXButton", 100, 220),
            ]
        )
    ]
    rows[3]["id"] = "e7"
    meta = frame(ax_elements=rows)
    ctx = Context()
    goal = "Click Edit on Team B"
    await ctx.add(goal, (meta, b"img"))
    assert ctx.grounding["click_target"] == {"element_id": "e7"}
    assert correct(
        "edit", [["mouse_click", {"reason": "Edit", "element_id": "e7"}]], meta
    )
    assert not correct(
        "edit", [["mouse_click", {"reason": "Edit", "element_id": "e1"}]], meta
    )
    await ctx.add("", (meta, b"new"))
    assert not ctx.grounding
    await ctx.add("Click Edit", (meta, b"new"))
    assert not ctx.grounding
    await ctx.add("Click Edit but not Team B", (meta, b"new"))
    assert not ctx.grounding
    await ctx.add("Scroll down", (meta, b"new"))
    assert ctx.grounding["scroll_example"]["dy"] > 0
    cases = {name: (name, (meta, b"img"), "") for name in [goal, "Scroll up"]}
    jobs = await paired(cases, 2, 12)
    prefixes = {
        serialize([body["tools"], body["messages"][0]])
        for tag, body in jobs
        if tag["variant"] == "after"
    }
    assert len(prefixes) == 1
    assert all(
        "click_target" not in str(body)
        for tag, body in jobs
        if tag["variant"] == "before"
    )
    assert ctx.messages(Settings(), {})[0]["role"] == "system"
    guide = ctx.messages(Settings(mode="guide"), {})[0]["content"]
    assert "keep_annotations" in guide
    assert not any(
        name in guide for name in (*ACTIONS, "batch_actions", "reactive_click")
    )


def test_cross_app_score_rejects_extra_inputs_and_draft_sends():
    click = {"tool": "mouse_click", "args": {"element_id": "e4", "reason": "focus"}}
    text = {"tool": "type_text", "args": {"text": "Hi", "reason": "fill"}}
    calls = [["batch_actions", {"actions": [click, text]}]]
    assert correct("draft", calls, frame())
    assert not correct("draft", calls * 2, frame())
    text["args"]["submit"] = True
    assert not correct("draft", calls, frame())
    assert correct("send", [["type_text", text["args"]]], frame())
    assert not correct("batch", calls, frame())
    assert not correct("react", [["reactive_click", {"mode": "color_blob"}]], frame())


QUIET = bytes(1024)
SPEECH = b"\x00\x30" * 512


async def send_frames(voice, chunk, count):
    async def vad(data):
        return struct.pack("!f", 0.95 if data == SPEECH else 0.01)

    voice.models["vad"].infer = vad
    for _ in range(count):
        voice.mic(chunk, False)
    async with asyncio.timeout(1):
        while not voice.queue.empty():
            await asyncio.sleep(0.001)
    await asyncio.sleep(0)


@pytest.mark.anyio
@pytest.mark.parametrize("inflight", [True, False])
async def test_preview_only_published_at_endpoint(inflight):
    s = await session()
    try:
        v = s.voice
        v.warm(True)
        await v.loading
        release = asyncio.Event()

        async def decode(audio):
            if inflight:
                await release.wait()
            return b"Open Calendar."

        stt = v.models["stt"]
        stt.infer = AsyncMock(side_effect=decode)
        await send_frames(v, SPEECH, 12)
        await send_frames(v, QUIET, 12)
        assert not stt.infer.called
        await send_frames(v, QUIET, 27)
        assert stt.infer.await_count == 1
        assert not any(p["final"] for p in s.ws.get("audio.stt_transcript"))
        await send_frames(v, QUIET, 1)
        release.set()
        await wait_final(s)
        assert stt.infer.await_count == 1
        assert s.ws.get("audio.stt_transcript")[-1]["text"] == "Open Calendar."
    finally:
        await s.close()


@pytest.mark.anyio
@pytest.mark.parametrize("inflight", [True, False])
async def test_resuming_voice_invalidates_preview(inflight):
    s = await session()
    try:
        v = s.voice
        v.warm(True)
        await v.loading

        async def decode(data):
            if len(data) == 25 * 1024:
                if inflight:
                    await asyncio.sleep(10)
                return b"Create an event"
            assert data == SPEECH * 12 + QUIET * 27 + SPEECH * 10 + QUIET * 13
            return b"Create an event on Thursday the 17th."

        v.models["stt"].infer = AsyncMock(side_effect=decode)
        await send_frames(v, SPEECH, 12)
        await send_frames(v, QUIET, 27)
        stale = v.preview
        await send_frames(v, SPEECH, 10)
        assert v.preview is None and stale.done()
        await send_frames(v, QUIET, 40)
        await wait_final(s)
        assert [p["text"] for p in s.ws.get("audio.stt_transcript") if p["final"]] == [
            "Create an event on Thursday the 17th."
        ]
        assert v.models["stt"].infer.await_count == 2
    finally:
        await s.close()


@pytest.mark.anyio
async def test_reset_drops_preview_and_empty_preview_falls_back():
    s = await session()
    try:
        v = s.voice
        v.warm(True)
        await v.loading
        m = v.models["stt"]
        m.infer = AsyncMock(side_effect=[b"stale", b"", b"Open Notes."])
        await send_frames(v, SPEECH, 8)
        await send_frames(v, QUIET, 13)
        v.reset()
        assert v.preview is None
        await send_frames(v, SPEECH, 8)
        await send_frames(v, QUIET, 40)
        await wait_final(s)
        assert s.ws.get("audio.stt_transcript")[-1]["text"] == "Open Notes."
        assert len(m.infer.await_args.args[0]) == 48 * 1024
    finally:
        await s.close()


@pytest.mark.anyio
async def test_stream_sends_first_chunk_before_final_synthesis():
    s = await session()
    try:
        v = s.voice
        v.warm(True)
        await v.loading
        release = asyncio.Event()
        waiting = asyncio.Event()
        text = "Calendar is open, and the new event is scheduled."
        assert list(clauses(text)) == [
            "Calendar is open,",
            "and the new event is scheduled.",
        ]
        assert list(clauses("It costs 12,000 dollars.")) == ["It costs 12,000 dollars."]

        async def stream(data):
            assert json.loads(data)[1] == text
            yield bytes(12000)
            waiting.set()
            await release.wait()
            yield bytes(4000)

        v.models["tts"].stream = stream
        v.say(text, True)
        await asyncio.wait_for(waiting.wait(), 1)
        assert len(s.ws.audio) == 2
        release.set()
        async with asyncio.timeout(1):
            while len(s.ws.audio) < 3:
                await asyncio.sleep(0.001)
        assert [unpack(b)[1:3] for b in s.ws.audio] == [(0, 0), (1, 1), (1, 2)]
        assert len(v.spoken) == 1
    finally:
        await s.close()


@pytest.mark.anyio
async def test_cancelled_worker_drains_all_tts_frames():
    w = Worker("tts")
    reader = asyncio.StreamReader()
    w.proc = SimpleNamespace(stdout=reader, stdin=Mock())

    def reply(data):
        reader.feed_data(struct.pack("!I", len(data)) + data)

    first = w.stream(b"one")
    reply(b"first")
    assert await anext(first) == b"first"
    await first.aclose()
    second = asyncio.create_task(w.infer(b"two"))
    await asyncio.sleep(0)
    assert w.proc.stdin.write.call_count == 1
    for data in [b"discard", b"", b"second", b""]:
        reply(data)
    assert await asyncio.wait_for(second, 1) == b"second"


@pytest.mark.anyio
async def test_fastest_dangling_phrase_waits_for_resumption():
    s = await session()
    try:
        s.cfg.speed = "fastest"
        v = s.voice
        v.warm(True)
        await v.loading
        stt = v.models["stt"]
        stt.infer = AsyncMock(
            side_effect=[
                b"Create an event on.",
                b"Create an event on Thursday the 17th.",
            ]
        )
        await send_frames(v, SPEECH, 12)
        await send_frames(v, QUIET, 12)
        assert stt.infer.await_count == 1
        await send_frames(v, QUIET, 15)
        assert not any(m["final"] for m in s.ws.get("audio.stt_transcript"))
        first = v.recognition
        await send_frames(v, SPEECH, 10)
        assert first.cancelled()
        await send_frames(v, QUIET, 24)
        await wait_final(s)
        assert (
            stt.infer.await_args.args[0]
            == SPEECH * 12 + QUIET * 27 + SPEECH * 10 + QUIET * 12
        )
        assert [m["text"] for m in s.ws.get("audio.stt_transcript") if m["final"]] == [
            "Create an event on Thursday the 17th."
        ]
    finally:
        await s.close()

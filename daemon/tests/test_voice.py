import asyncio
import json

import pytest

from opendive_daemon.protocol import State, unpack
from opendive_daemon.voice import Endpoint

from .support import emit, session


async def wait_final(s):
    async with asyncio.timeout(2):
        while not any(m["final"] for m in s.ws.get("audio.stt_transcript")):
            await asyncio.sleep(0.001)


@pytest.mark.anyio
async def test_voice():
    s = await session()
    await emit(s, "models.download_request")
    await s.voice.loading
    statuses = s.ws.get("models.status")
    assert statuses[0]["downloading"] and statuses[-1]["progress"] == 1
    s.voice.say("First. Sec")
    s.voice.say("ond, last", True)
    async with asyncio.timeout(1):
        while len(s.ws.audio) < 4:
            await asyncio.sleep(0.001)
    assert [json.loads(data) for data in s.voice.models["tts"].inputs] == [
        ["af_heart", "First."],
        ["af_heart", "Second, last"],
    ]
    for i, raw in enumerate(s.ws.audio):
        assert unpack(raw)[:3] == (2, i % 2, i)
    s.voice.playback_until = -float("inf")
    await s.change(State.THINKING, "test")
    s.task = asyncio.create_task(asyncio.sleep(10))
    task = s.task
    for _ in range(10):
        await s.binary(1, 0, 0, b"\0\x40" * 512)
    assert (await s.ws.wait("audio.level"))["rms"] == 0.5
    assert not task.done()
    await s.binary(1, 1, 10, b"\0\x40" * 512)
    await wait_final(s)
    assert task.cancelled() and s.cfg.speed == "fastest"
    assert len(s.voice.models["stt"].inputs[0]) == 11264
    assert s.ws.get("audio.stop_playback")[0]["reason"] == "barge_in"
    await s.close()


@pytest.mark.anyio
async def test_ptt_mute():
    s = await session()
    s.voice.warm(True)
    await s.voice.loading
    await emit(s, "session.config_update", ptt_enabled=True)
    await s.binary(1, 0, 0, bytes(1024))
    assert s.voice.listener is None
    await emit(s, "session.config_update", ptt_active=True)
    await s.binary(1, 0, 1, bytes(1024))
    await emit(s, "session.config_update", ptt_active=False)
    await wait_final(s)
    assert s.voice.models["stt"].inputs == [bytes(1024)]
    await emit(s, "session.config_update", mic_muted=True, ptt_enabled=False)
    await s.binary(1, 1, 2, bytes(1024))
    assert s.voice.listener is None
    await s.close()


@pytest.mark.parametrize(
    "speed, voiced, chunks",
    [
        ("normal", 6, 40),
        ("normal", 49, 40),
        ("normal", 50, 30),
        ("fastest", 6, 24),
        ("fastest", 60, 24),
    ],
)
def test_endpoint(speed, voiced, chunks):
    e = Endpoint()
    for i in range(voiced):
        assert e.feed(b"a", 0.9, 0.8, False, False, speed=speed)[0] == (i == 5)
    for _ in range(chunks - 1):
        assert not e.feed(b"b", 0, 0, False, False, speed=speed)[1]
    assert (
        e.feed(b"b", 0, 0, False, False, speed=speed)[1]
        == b"a" * voiced + b"b" * chunks
    )


@pytest.mark.anyio
async def test_empty_worker_transcript():
    from types import SimpleNamespace

    from opendive_daemon.voice import Worker

    w = Worker("stt")
    reader = asyncio.StreamReader()
    reader.feed_data(bytes(4) + b"\xff" * 4)
    w.proc = SimpleNamespace(stdout=reader)
    assert await w.read() == b""
    with pytest.raises(RuntimeError):
        await w.read()


@pytest.mark.anyio
async def test_quiet_onset_and_repeat():
    import struct
    from unittest.mock import AsyncMock

    s = await session()
    s.voice.warm(True)
    await s.voice.loading
    from .test_observation import ack

    await emit(s, "session.config_update", tts_enabled=False)
    vad = s.voice.models["vad"]
    stt = s.voice.models["stt"]
    stt.infer = AsyncMock(return_value=b"Open the calendar app.")
    probabilities = iter([0.01] * 14 + [0.38, 0.40, 0.05, 0.38, 0.37, 0.04, 0.40, 0.45])

    async def detect(pcm):
        vad.inputs.append(pcm)
        return struct.pack("!f", next(probabilities, 0.9))

    vad.infer = detect
    for i in range(22):
        await s.binary(1, int(i == 21), i, b"\x10\x00" * 512)
    await wait_final(s)
    assert len(stt.infer.await_args.args[0]) == 22 * 1024
    messages = s.ws.get("audio.stt_transcript")
    assert [(m["text"], m["final"]) for m in messages] == [
        ("Listening…", False),
        ("Transcribing…", False),
        ("Open the calendar app.", True),
    ]
    assert [
        m["text"] for m in s.ws.get("transcript.append") if m["role"] == "user"
    ] == ["Open the calendar app."]
    idx = s.ws.events.index(("audio.stt_transcript", messages[-1]))
    assert s.ws.events[idx + 1][1]["role"] == "user"
    task = s.task
    await ack(s, await s.ws.wait("action.execute"))
    await task
    s.ws.events.clear()
    for i in range(6):
        await s.binary(1, int(i == 5), 22 + i, bytes(1024))
    await wait_final(s)
    assert vad.inputs[22] == b""
    assert stt.infer.await_count == 2
    await s.close()


@pytest.mark.anyio
async def test_cold_start_mic():
    s = await session()
    release = asyncio.Event()

    async def slow(download, voice):
        await release.wait()
        s.voice.models["stt"].ready = True

    s.voice.models["stt"].start = slow
    s.voice.warm(True)
    for i in range(6):
        await s.binary(1, int(i == 5), i, bytes(1024))
    async with asyncio.timeout(2):
        while len(s.ws.get("audio.stt_transcript")) < 2:
            await asyncio.sleep(0.001)
    assert s.ws.get("audio.stt_transcript")[-1]["text"] == "Transcribing…"
    release.set()
    await wait_final(s)
    assert len(s.voice.models["stt"].inputs[0]) == 6 * 1024
    await s.close()


@pytest.mark.anyio
@pytest.mark.parametrize(
    "kind,name", [("vad", "Silero"), ("stt", "Whisper"), ("tts", "Kokoro")]
)
async def test_model_start_failure_and_retry(kind, name):
    from unittest.mock import AsyncMock

    s = await session()
    m = s.voice.models[kind]
    start = m.start
    m.start = AsyncMock(side_effect=RuntimeError("private sample text"))
    s.voice.warm()
    await s.voice.loading
    assert name in s.ws.get("models.status")[-1]["detail"]
    assert any(
        name in m["text"] and m["role"] == "safety"
        for m in s.ws.get("transcript.append")
    )
    assert "private sample text" not in str(s.ws.events)
    m.start = start
    await emit(s, "models.download_request")
    await s.voice.loading
    assert s.ws.get("models.status")[-1]["detail"] == "Ready"
    await s.close()


@pytest.mark.anyio
@pytest.mark.parametrize("broken", [False, True])
async def test_empty_or_failed_transcription(broken):
    from unittest.mock import AsyncMock

    s = await session()
    m = s.voice.models["stt"]
    m.ready = True
    m.infer = AsyncMock(return_value=b"", side_effect=EOFError() if broken else None)
    await s.voice.transcribe(bytes(1024))
    assert all(not m["final"] for m in s.ws.get("audio.stt_transcript"))
    assert "Whisper" in s.ws.get("transcript.append")[-1]["text"]
    if broken:
        assert not s.ws.get("models.status")[-1]["stt_ready"]
    await s.close()


def test_voice_feedback_over_websocket():
    from fastapi.testclient import TestClient

    from opendive_daemon.main import create_app
    from opendive_daemon.protocol import MIC, pack
    from opendive_daemon.state import Session

    from .support import AUTH, START, TOKEN, envelope, voice

    def factory(ws, cfg):
        return Session(ws, cfg, voice=voice)

    with (
        TestClient(create_app(TOKEN, session_factory=factory)) as client,
        client.websocket_connect("/ws", headers=AUTH.copy()) as ws,
    ):
        ws.send_text(envelope("models.download_request"))
        for _ in range(20):
            message = ws.receive_json()
            if (
                message["type"] == "models.status"
                and message["payload"]["progress"] == 1
            ):
                break
        ws.send_text(envelope("session.start", **START))
        for seq in range(6):
            ws.send_bytes(pack(MIC, int(seq == 5), seq, b"\x10\x00" * 512))
        heard = []
        for _ in range(30):
            message = ws.receive_json()
            if message["type"] == "audio.stt_transcript":
                payload = message["payload"]
                heard.append((payload["text"], payload["final"]))
                assert payload["latency_ms"] >= 0
                if payload["final"]:
                    break
        assert heard == [
            ("Listening…", False),
            ("Transcribing…", False),
            ("switch to fastest mode", True),
        ]
        message = ws.receive_json()
        assert message["type"] == "transcript.append"
        assert message["payload"]["role"] == "user"
        assert message["payload"]["text"] == heard[-1][0]


def test_natural_pause_and_quiet_preroll():
    e = Endpoint()
    for _ in range(33):
        e.feed(b"q", 0.2, 0.01, False, False)
    for _ in range(8):
        e.feed(b"a", 0.31, 0.02, False, False)
    for _ in range(36):
        assert e.feed(b" ", 0, 0, False, False)[1] is None
    _, audio = e.feed(b"b", 0.9, 0.08, True, False)
    assert audio == b"q" * 33 + b"a" * 8 + b" " * 36 + b"b"


@pytest.mark.anyio
@pytest.mark.parametrize("status", [State.THINKING, State.ACTING])
async def test_breath_does_not_cancel_then_sustained_speech_does(status):
    s = await session()
    try:
        s.voice.warm(True)
        await s.voice.loading
        await s.change(status, "test")
        s.task = asyncio.create_task(asyncio.sleep(10))
        task = s.task
        for i in range(10):
            await s.binary(1, 0, i, bytes(1024))
        async with asyncio.timeout(1):
            while len(s.voice.models["vad"].inputs) < 10:
                await asyncio.sleep(0.001)
        assert not task.done() and not s.ws.get("audio.stop_playback")
        await s.binary(1, 1, 10, bytes(1024))
        await wait_final(s)
        assert task.cancelled() and len(s.voice.models["stt"].inputs[0]) == 11264
    finally:
        await s.close()


@pytest.mark.anyio
@pytest.mark.parametrize(
    "continuation,expected",
    [
        ("Thursday the 17th.", "Create an event on Thursday the 17th."),
        ("No, open iMessage.", "No, open iMessage."),
    ],
)
async def test_early_voice_continuation_uses_merged_goal(continuation, expected):
    from unittest.mock import AsyncMock

    from .test_harness import supply
    from .test_observation import DONE, nth, response, scripted

    router, requests = scripted(response(DONE))
    s = await session(router, openrouter_api_key="mock")
    try:
        s.voice.warm(True)
        await s.voice.loading
        s.voice.models["stt"].infer = AsyncMock(
            side_effect=[b"Create an event on.", continuation.encode()]
        )
        for i in range(6):
            await s.binary(1, int(i == 5), i, bytes(1024))
        await nth(s, "perception.request_frame", 1)
        first = s.task
        for i in range(11):
            await s.binary(1, int(i == 10), i, bytes(1024))
        await nth(s, "perception.request_frame", 2)
        assert first.cancelled()
        assert s.ws.get("audio.stt_transcript")[-1]["text"] == expected
        assert [
            m["text"] for m in s.ws.get("transcript.append") if m["role"] == "user"
        ][-1] == expected
        task = s.task
        await supply(s)
        await task
        assert requests[0]["messages"][-1]["content"][0]["text"].startswith(expected)
        assert s.context.goal == expected
    finally:
        await s.close()


@pytest.mark.anyio
async def test_continuation_excludes_old_or_dispatched_turns():
    s = await session(openrouter_api_key="test")
    try:
        await s.utterance("First", reported=True, hands_free=True)
        started, _ = s.voice_command
        assert s.continuation(started + 1.7) == "First"
        assert not s.continuation(started + 1.81)
        s.progress.dispatched = 1
        s.action_count = 0
        assert not s.continuation(started + 1)
        await emit(s, "user.text_input", text="Typed")
        assert not s.continuation(started + 1)
    finally:
        await s.close()


@pytest.mark.anyio
async def test_voice_resumed_during_whisper_preserves_both_segments():
    s = await session()
    try:
        s.voice.warm(True)
        await s.voice.loading
        pending = asyncio.Event()
        first = b"a" * 6144
        second = b"b" * 6144

        async def infer(pcm):
            if not pending.is_set():
                assert pcm == first
                pending.set()
                await asyncio.sleep(10)
            assert pcm == first + second
            return b"Create an event on Thursday"

        s.voice.models["stt"].infer = infer
        for segment in (first, second):
            for i in range(6):
                await s.binary(1, int(i == 5), i, segment[:1024])
            await asyncio.wait_for(pending.wait(), 1)
        await wait_final(s)
        assert [m["text"] for m in s.ws.get("audio.stt_transcript") if m["final"]] == [
            "Create an event on Thursday"
        ]
    finally:
        await s.close()

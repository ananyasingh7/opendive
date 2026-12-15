"""v0.0.2 regressions. Synthetic frames and PCM only."""

import asyncio
import json
from time import monotonic
from unittest.mock import AsyncMock

import numpy as np
import pytest
from fastapi.testclient import TestClient
from pydantic import ValidationError

from opendive_daemon.main import create_app
from opendive_daemon.progress import Progress
from opendive_daemon.protocol import Incoming, Settings, State, parse, unpack
from opendive_daemon.state import Session
from opendive_daemon.tools import Keys, TypeText, public_speech, spoken_reply
from opendive_daemon.voice import merge_command

from .support import AUTH, START, TOKEN, emit, envelope, session, voice
from .test_live_regressions import wait_audio
from .test_observation import ack, nth, response, scripted, tool_results
from .test_v11 import pair
from .test_voice import wait_final

URL = "https://www.google.com/finance/markets/indexes"
REQUEST = "Show me the stock market right now."
NAVIGATE = ("type_text", {"text": URL, "submit": True, "reason": "Show indexes"})
CHROME = ("focus_app", {"app_name": "Google Chrome", "reason": "Focus browser"})
ZOOM = ("inspect_region", {"x1": 340, "y1": 250, "x2": 670, "y2": 380})
DONE = ("task_complete", {"summary": "Google Finance is open."})


@pytest.mark.anyio
async def test_single_whisper_final_two_model_url_submits_across_crops():
    # 20261215_145503, turn 5406a3a9. Distinct tool calls 8,885 ms apart,
    # with two intervening crops whose title and AX were both empty.
    steps = [
        CHROME,
        ("key_press", {"keys": ["cmd", "t"], "reason": "New tab"}),
        NAVIGATE,
        ("wait", {"ms": 3000, "reason": "Load"}),
        ZOOM,
        CHROME,
        ZOOM,
        ("key_press", {"keys": ["cmd", "l"], "reason": "Location"}),
        NAVIGATE,
        DONE,
    ]
    router, requests = scripted(*(response(step) for step in steps))
    s = await session(router, openrouter_api_key="mock")
    try:
        await emit(
            s,
            "session.start",
            **START,
            capabilities=["post_action_push", "roi_capture"],
        )
        s.voice.warm(True)
        await s.voice.loading
        stt = s.voice.models["stt"]
        stt.infer = AsyncMock(return_value=REQUEST.encode())
        await s.voice.transcribe(bytes(1024), segment=s.voice.capture_epoch)
        task = s.task
        await nth(s, "perception.request_frame", 1)
        await pair(s, "on_demand")
        batches = 0
        frames = 1
        for i, (name, _) in enumerate(steps[:8]):
            if name == "inspect_region":
                frames += 1
                req = await nth(s, "perception.request_frame", frames)
                await pair(
                    s,
                    "roi",
                    roi=req["roi"],
                    basis_frame_id=req["basis_frame_id"],
                    observation_id=req["request_id"],
                    frontmost_app={"name": "Google Chrome"},
                    ax_elements=[],
                )
                continue
            batches += 1
            batch = await nth(s, "action.execute", batches)
            assert batch["actions"][0]["tool"] == name
            await ack(s, batch)
            await pair(
                s,
                batch_id=batch["batch_id"],
                observation_id=batch["capture_after"]["observation_id"],
                frontmost_app={
                    "name": "Google Chrome",
                    "window_title": "New Tab"
                    if i < 3
                    else "Google Finance - Stock Market Prices",
                },
            )
        req = await nth(s, "perception.request_frame", frames + 1)
        assert req["reason"] == "observe"
        await pair(
            s,
            "on_demand",
            frontmost_app={"name": "Google Chrome", "window_title": "Google Finance"},
        )
        await asyncio.wait_for(task, 1)
        assert stt.infer.await_count == 1
        assert len([p for p in s.ws.get("audio.stt_transcript") if p["final"]]) == 1
        assert (
            len([e for e in s.ws.get("state.changed") if e["reason"] == "user_input"])
            == 1
        )
        assert (
            sum(
                a["tool"] == "type_text"
                for b in s.ws.get("action.execute")
                for a in b["actions"]
            )
            == 1
        )
        assert "URL already submitted" in tool_results(requests[-1])[-1]["content"]
        for i in (5, 7):
            latest = requests[i]["messages"][-1]["content"][0]["text"]
            assert "Google Finance" in latest and "Don't renavigate" in latest
        assert "15 words" in requests[-1]["messages"][0]["content"]
        assert s.ws.get("state.changed")[-1]["reason"] == "task_complete"
    finally:
        await s.close()


def test_url_guard_covers_batch_and_split_return_but_permits_real_retries():
    p = Progress()
    app = "Google Chrome"
    submit = ("type_text", TypeText(**NAVIGATE[1]))
    paste = ("type_text", TypeText(text=URL, reason="Paste"))
    enter = ("key_press", Keys(keys=["return"], reason="Go"))
    assert p.navigation([submit, submit], app)
    assert not p.navigation([submit], app)
    p.acknowledge(
        [submit],
        Incoming["action.result"](
            action_id="00000000-0000-0000-0000-000000000001",
            status="error",
            completed_count=0,
            elapsed_ms=2,
        ),
        app,
    )
    assert not p.navigation([submit], app)
    p.navigation([paste], app, commit=True)
    p.navigation([enter], app, commit=True)
    assert p.navigation([paste, enter], app)
    assert p.navigation([submit], app)
    assert not p.navigation([submit], "Messages")
    assert not Progress().navigation([submit], app)
    assert not p.navigation(
        [("type_text", TypeText(text="hello", reason="Type", submit=True))] * 2, app
    )


@pytest.mark.anyio
async def test_duplicate_final_replayed_envelope_and_stale_decode():
    s = await session(openrouter_api_key="mock")
    try:
        v = s.voice
        v.warm(True)
        await v.loading
        v.models["stt"].infer = AsyncMock(return_value=REQUEST.encode())
        await asyncio.gather(
            *(v.transcribe(bytes(1024), segment=v.capture_epoch) for _ in range(2))
        )
        first = s.task
        assert first and len(s.ws.get("audio.stt_transcript")) == 1
        old = v.capture_epoch
        raw = envelope("user.text_input", text="New request")
        for _ in range(2):
            await s.handle(*parse(raw), raw=raw)
        await v.transcribe(bytes(1024), segment=old)
        assert first.cancelled()
        assert [
            e["text"] for e in s.ws.get("transcript.append") if e["role"] == "user"
        ] == [REQUEST, "New request"]
        assert merge_command(REQUEST, REQUEST) == REQUEST
    finally:
        await s.close()


@pytest.mark.parametrize(
    "reason,expected",
    [
        ("user_click", "user_interrupt"),
        ("user_hotkey", "user_interrupt"),
        ("tts_muted", "tts_muted"),
        ("user_barge_in", "barge_in"),
    ],
)
def test_interrupt_over_authenticated_socket(reason, expected):
    def factory(ws, cfg):
        return Session(ws, cfg, voice=voice)

    with (
        TestClient(create_app(TOKEN, session_factory=factory)) as client,
        client.websocket_connect("/ws", headers=AUTH.copy()) as ws,
    ):
        ws.send_text(envelope("session.start", **START, tts_enabled=False))
        ws.send_text(envelope("audio.interrupt", reason=reason))
        while (event := ws.receive_json())["type"] != "audio.stop_playback":
            pass
        assert event["payload"] == {"reason": expected}
        ws.send_text(envelope("ping"))
        while ws.receive_json()["type"] != "pong":
            pass


def test_strict_new_fields():
    assert Settings().tts_enabled and Incoming["session.start"](**START).tts_enabled
    with pytest.raises(ValidationError):
        Incoming["session.config_update"](tts_enabled="false")
    with pytest.raises(ValidationError):
        Incoming["audio.interrupt"](reason="unknown")


@pytest.mark.anyio
async def test_muted_does_not_synthesize_but_keeps_text_and_recognition():
    s = await session()
    try:
        await emit(s, "session.start", **START, tts_enabled=False)
        s.voice.warm(True)
        await s.voice.loading
        await s.tool("task_complete", json.dumps(DONE[1]))
        assert s.ws.get("transcript.append")[-1]["text"] == DONE[1]["summary"]
        s.voice.say("No audio.", True)
        assert (
            not s.voice.speaker and not s.voice.models["tts"].inputs and not s.ws.audio
        )
        await s.voice.transcribe(bytes(1024))
        assert s.cfg.speed == "fastest"
        await emit(s, "session.config_update", tts_enabled=True)
        await s.reply("Ready.")
        await wait_audio(s, 2)
        assert len(s.voice.models["tts"].inputs) == 1
    finally:
        await s.close()


@pytest.mark.anyio
@pytest.mark.parametrize("source", ["toggle", "click", "text", "speech"])
async def test_immediate_stop_drops_late_worker_audio_and_queued_sentences(source):
    s = await session()
    try:
        v = s.voice
        v.warm(True)
        await v.loading
        started = asyncio.Event()
        delayed = asyncio.Event()
        model = v.models["tts"]
        sent = []

        async def stream(data):
            text = json.loads(data)[1]
            sent.append(text)
            if text == "First.":
                yield bytes(96000)
                started.set()
                try:
                    await asyncio.sleep(30)
                except asyncio.CancelledError:
                    # An already running native inference can finish late.
                    await delayed.wait()
                    yield b"x" * 9600
            else:
                yield b"n" * 9600

        model.stream = stream
        v.say("First. Must never run.", True)
        await asyncio.wait_for(started.wait(), 1)
        old = v.speaker
        epoch = v.tts_epoch
        assert len(s.ws.audio) == 10
        if source == "toggle":
            await emit(s, "session.config_update", tts_enabled=False)
        elif source == "click":
            await emit(s, "audio.interrupt", reason="user_click")
        elif source == "text":
            await emit(s, "user.text_input", text="Switch to fastest mode")
        else:
            pcm = (np.sin(np.arange(512) * 0.1) * 5000).astype("<i2").tobytes()
            for _ in range(6):
                v.mic(pcm, False)
            await asyncio.wait_for(s.ws.wait("audio.stop_playback"), 0.3)
            assert not v.models["stt"].inputs
            v.mic(pcm, True)
            await wait_final(s)
        assert s.ws.get("audio.stop_playback")[0]["reason"] == {
            "toggle": "tts_muted",
            "click": "user_interrupt",
        }.get(source, "barge_in")
        assert v.tts_epoch > epoch and v.speaker is None
        assert v.playback_until <= monotonic() and v.phrases.empty()
        await emit(s, "session.config_update", tts_enabled=True)
        await s.binary_out(b"stale", epoch)
        delayed.set()
        await asyncio.wait_for(old, 1)
        assert len(s.ws.audio) == 10
        v.say("New.", True)
        await wait_audio(s, 11)
        assert sent == ["First.", "New."]
        assert unpack(s.ws.audio[-1])[3] == b"n" * 9600
    finally:
        await s.close()


@pytest.mark.anyio
async def test_acoustic_loopback_rejected_while_other_speech_can_barge_in():
    s = await session()
    try:
        v = s.voice
        v.warm(True)
        await v.loading
        wave = np.sin(np.arange(24000) * 0.12).astype("<f4") * 0.35
        v.models["tts"].infer = AsyncMock(return_value=wave.tobytes())
        v.say("OpenDive is ready.", True)
        await wait_audio(s, 10)
        echo = (np.sin(np.arange(512) * 0.18) * 4200).astype("<i2").tobytes()
        for _ in range(9):
            v.mic(echo, False)
        assert v.suppressed == 9 and not s.ws.get("audio.stop_playback")
        other = (np.sin(np.arange(512) * 0.42) * 4200).astype("<i2").tobytes()
        for _ in range(6):
            v.mic(other, False)
        assert (await s.ws.wait("audio.stop_playback"))["reason"] == "barge_in"
        assert v.endpoint.audio == other * 6
    finally:
        await s.close()


def test_verbose_market_and_sketchpad_summaries():
    market = "ADP (Automatic Data Processing Inc, NASDAQ: ADP) is at $301.89 USD, down $6.51 (−2.11%) today. (You asked for ADP, not EDP — searched correctly.)"
    assert spoken_reply(market, REQUEST) == "ADP is at $301.89 USD."
    summary = 'Opened a new blank Freeform board ("Untitled 2") — Apple\'s built-in sketchpad. An app literally named "Sketchpad" isn\'t installed, so I used Freeform instead.'
    assert (
        spoken_reply(summary, "Open me a sketchpad.") == summary.split(" — ")[0] + "."
    )
    assert spoken_reply(summary, "Please explain the result.") == summary
    assert len(spoken_reply("long " * 45, "Open an app").split()) <= 15
    assert not public_speech("I will now open Calendar.")
    assert not public_speech("I'll now press the button.")
    assert not public_speech("User is asking for a sketchpad.")


@pytest.mark.anyio
async def test_audio_interrupt_leaves_action_and_mic_alive():
    s = await session()
    try:
        s.task = asyncio.create_task(s.tool("focus_app", json.dumps(CHROME[1])))
        batch = await s.ws.wait("action.execute")
        task = s.task
        await emit(s, "audio.interrupt", reason="user_barge_in")
        await emit(s, "session.config_update", tts_enabled=False)
        assert s.state == State.ACTING and s.task is task and not task.done()
        assert not s.cfg.mic_muted and not s.ws.get("action.cancel_batch")
        await ack(s, batch)
        assert json.loads(await task)["status"] == "ok"
    finally:
        await s.close()


@pytest.mark.anyio
async def test_unmute_during_deferred_model_start():
    s = await session()
    try:
        await emit(s, "session.config_update", tts_enabled=False)
        v = s.voice
        started = asyncio.Event()
        release = asyncio.Event()

        async def load(download, preset):
            started.set()
            await release.wait()
            v.models["vad"].ready = True

        async def load_tts(download, preset):
            v.models["tts"].ready = True

        v.models["vad"].start = load
        v.models["tts"].start = AsyncMock(side_effect=load_tts)
        v.warm()
        await started.wait()
        await asyncio.sleep(0)
        assert v.tts_deferred
        v.models["tts"].start.assert_not_awaited()
        await emit(s, "session.config_update", tts_enabled=True)
        release.set()
        async with asyncio.timeout(1):
            while v.loading:
                await v.loading
        v.models["tts"].start.assert_awaited_once()
        await s.reply("Ready.")
        await wait_audio(s, 2)
    finally:
        await s.close()


@pytest.mark.anyio
async def test_stop_while_pcm_waits_for_socket_lock():
    s = await session()
    try:
        epoch = s.voice.tts_epoch
        async with s.lock:
            stale = asyncio.create_task(s.binary_out(b"stale", epoch))
            await asyncio.sleep(0)
            stop = asyncio.create_task(emit(s, "audio.interrupt", reason="user_hotkey"))
            await asyncio.sleep(0)
            assert s.voice.tts_epoch > epoch
        await asyncio.gather(stale, stop)
        assert not s.ws.audio
        assert s.ws.get("audio.stop_playback") == [{"reason": "user_interrupt"}]
    finally:
        await s.close()


@pytest.mark.anyio
async def test_newest_input_wins_during_concurrent_turn_start():
    s = await session(openrouter_api_key="mock")
    try:
        async with s.lock:
            first = asyncio.create_task(s.utterance("Old request"))
            await asyncio.sleep(0)
            second = asyncio.create_task(s.utterance("Latest request"))
            await asyncio.sleep(0)
        await asyncio.gather(first, second)
        await nth(s, "perception.request_frame", 1)
        assert [
            e["text"] for e in s.ws.get("transcript.append") if e["role"] == "user"
        ] == ["Latest request"]
        assert len(s.ws.get("perception.request_frame")) == 1
    finally:
        await s.close()


@pytest.mark.anyio
async def test_late_decode_cannot_supersede_text_after_reset():
    s = await session()
    try:
        v = s.voice
        v.warm(True)
        await v.loading
        started = asyncio.Event()
        release = asyncio.Event()

        async def slow(audio):
            started.set()
            await release.wait()
            return REQUEST.encode()

        v.models["stt"].infer = slow
        task = asyncio.create_task(v.transcribe(bytes(1024), segment=v.capture_epoch))
        await started.wait()
        await emit(s, "user.text_input", text="Switch to fastest mode")
        release.set()
        await task
        assert s.cfg.speed == "fastest"
        assert not s.ws.get("audio.stt_transcript")
        assert REQUEST not in str(s.ws.events)
    finally:
        await s.close()

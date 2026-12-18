import asyncio
from unittest.mock import AsyncMock

import pytest

from opendive_daemon.voice import phantom

from .support import session

NOISE = "strengthen the creator of test Defiance Acadworksfaige gereal failed solution .. Charlotte Estevez relaygun Nick Fan eleven professor general registration yahoo"


@pytest.mark.parametrize(
    "text,peak,ms,prob,drop",
    [
        (NOISE, 0.0045009, 512, 0.8, True),
        (NOISE, 0.0045009, 2560, 1.0, True),
        ("Thanks for watching.", 0.006, 640, 0.9, True),
        ("words words words words words words", 0.008, 1600, 0.9, True),
        ("random fragment", 0.003, 192, 0.45, True),
        ("Open Calendar", 0.003, 192, 0.4, False),
        ("Create an event on Thursday", 0.008, 1300, 0.8, False),
        ("Thanks for watching.", 0.08, 512, 0.9, False),
    ],
)
def test_weak_evidence(text, peak, ms, prob, drop):
    assert phantom(text, peak, ms, prob) == drop


@pytest.mark.anyio
async def test_real_endpoint_phantom_never_dispatched():
    s = await session(openrouter_api_key="mock")
    try:
        s.voice.warm(True)
        await s.voice.loading
        s.voice.models["stt"].infer = AsyncMock(return_value=NOISE.encode())
        s.utterance = AsyncMock()
        for i in range(12):
            s.voice.mic(b"\x93\x00" * 512, i == 11)
        await asyncio.wait_for(s.ws.wait("transcript.append"), 1)
        assert "repeat" in s.ws.get("transcript.append")[-1]["text"]
        assert not any(m["final"] for m in s.ws.get("audio.stt_transcript"))
        s.utterance.assert_not_called()
        await s.voice.transcribe(bytes(1024), signal=(0.0045, 192, 0.4), ptt=True)
        s.utterance.assert_awaited_once()
    finally:
        await s.close()

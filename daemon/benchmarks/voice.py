"""Offline replay of real Kokoro → Silero → Whisper through the daemon Voice path."""

import argparse
import asyncio
import base64
import json
import re
from pathlib import Path
from statistics import median
from time import perf_counter
from types import SimpleNamespace

import numpy as np
from scipy.signal import resample_poly

from opendive_daemon.protocol import Settings, State
from opendive_daemon.voice import Voice, Worker

PHRASES = [
    "Open Calendar.",
    "Create an event on Thursday the seventeenth.",
    "Send a message to Alex.",
    "Calendar is open.",
    "Set an event for December twenty fifth.",
    "Create an event on |Thursday the seventeenth.",
]
CLAUSE = (
    "Calendar is open, and the new event is scheduled for Thursday the seventeenth."
)


def normalized(s):
    return " ".join(
        re.findall(
            r"\w+",
            s.lower().replace("seventeenth", "17th").replace("twenty fifth", "25th"),
        )
    )


def date_words(s):
    # Preserve the stricter ordinal comparison separately. Month/day dates
    # also permit a numeric day without its ordinal suffix.
    return re.sub(
        r"\b(january|february|march|april|may|june|july|august|september|october|november|december) (\d{1,2})(?:st|nd|rd|th)\b",
        r"\1 \2",
        normalized(s),
    )


def ms(t):
    return round((perf_counter() - t) * 1000, 3)


class Timed(Worker):
    async def start(self, *args):
        t = perf_counter()
        self.times = []
        await super().start(*args)
        self.start_ms = ms(t)

    async def infer(self, data):
        t = perf_counter()
        result = await super().infer(data)
        if data:
            self.times.append(ms(t))
        return result


class Session:
    enabled = False
    state = State.LISTENING
    progress = SimpleNamespace(dispatched=0)

    def __init__(self, speed):
        self.cfg = Settings(speed=speed)
        self.recorder = self
        self.voice = Voice(self, Timed)
        self.events = []
        self.finished = asyncio.Event()
        self.ttfa = None
        self.tts_done = asyncio.Event()

    def event(self, name, **data):
        self.events.append(name)
        if name == "tts.end":
            self.tts_done.set()

    def clip(self, *args, **kwargs):
        return "offline"

    def continuation(self, *args):
        return ""

    def safe(self, s):
        return s

    async def binary_out(self, data, epoch):
        if self.ttfa is None:
            self.ttfa = ms(self.start)

    async def send(self, event, **data):
        if event == "audio.stt_transcript":
            if data["text"] == "Transcribing…":
                self.endpoint = perf_counter()
            elif data["final"]:
                self.wait = ms(self.endpoint)

    async def entry(self, *args, **kwargs):
        pass

    async def barge(self):
        pass

    async def utterance(self, text, **kwargs):
        self.heard = text
        self.finished.set()


async def synthesize(worker, text):
    return await worker.infer(json.dumps(["af_heart", text]).encode())


async def make_clip(worker, text):
    parts = []
    for part in text.split("|"):
        raw = await synthesize(worker, part.strip())
        x = resample_poly(np.frombuffer(raw, "<f4"), 2, 3)
        if "|" in text:
            active = np.flatnonzero(abs(x) > 0.012)
            if parts:
                x = x[active[0] :]
            else:
                x = x[: active[-1] + 1]
        parts.append((np.clip(x, -1, 1) * 32767).astype("<i2").tobytes())
    return bytes(850 * 32).join(parts)


async def run(path, speed):
    s = Session(speed)
    v = s.voice
    clips = json.loads(path.read_text()) if path and path.exists() else {}
    try:
        v.warm()
        await v.loading
        if v.errors:
            raise RuntimeError(v.errors)
        report = {
            "speed": speed,
            "startup_ms": {k: w.start_ms for k, w in v.models.items()},
            "speech": [],
        }
        vad = v.models["vad"]
        for text in [*PHRASES, CLAUSE]:
            s.start = perf_counter()
            s.ttfa = None
            s.tts_done.clear()
            v.say(text, True)
            await asyncio.wait_for(s.tts_done.wait(), 10)
            row = {"text": text, "ttfa": s.ttfa, "tts_ms": ms(s.start)}
            if text == CLAUSE:
                report["clause"] = row
                break
            if text not in clips:
                clips[text] = base64.b64encode(
                    await make_clip(v.models["tts"], text)
                ).decode()
            pcm = base64.b64decode(clips[text])
            pcm += bytes(65536 - len(pcm) % 1024)
            v.silence()
            v.spoken.clear()
            v.reset()
            s.finished.clear()
            vad.times.clear()
            v.models["stt"].times.clear()
            s.events.clear()
            start = perf_counter()
            for offset in range(0, len(pcm), 1024):
                await asyncio.sleep(max(0, start + offset / 32000 - perf_counter()))
                v.mic(pcm[offset : offset + 1024], False)
                if s.finished.is_set():
                    break
            await asyncio.wait_for(s.finished.wait(), 10)
            row.update(
                transcript=s.heard,
                correct=normalized(s.heard) == normalized(text),
                date_equivalent=date_words(s.heard) == date_words(text),
                stt_ms=s.wait,
                whisper_ms=v.models["stt"].times.copy(),
                vad_first_ms=vad.times[0],
                vad_p50_ms=median(vad.times),
                events=[x for x in s.events if x.startswith("whisper")],
            )
            report["speech"].append(row)
        if path and not path.exists():
            path.write_text(json.dumps(clips))
        return report
    finally:
        await v.close()


async def interrupt_benchmark():
    """Use real local synthesis with an in-memory IPC sink. No device I/O."""
    from opendive_daemon.protocol import unpack
    from tests.support import emit, session

    s = await session(local_text_log=False)
    voice = s.voice
    tts = voice.models["tts"] = Worker("tts")
    results = {}
    try:
        await tts.start(False, s.cfg.voice)
        pid = tts.proc.pid
        expected = await synthesize(tts, "Ready.")
        for stage in ("synthesizing", "playing"):
            s.ws.audio.clear()
            pending = tts.pending
            voice.say(CLAUSE + " This should never play.", True)
            old = voice.speaker
            async with asyncio.timeout(10):
                while tts.pending is pending or (stage == "playing" and not s.ws.audio):
                    await asyncio.sleep(0)
                start = perf_counter()
                await emit(s, "audio.interrupt", reason="user_click")
                stop_ms = ms(start)
                sent = len(s.ws.audio)
                await asyncio.gather(old, return_exceptions=True)
                await tts.pending
                assert len(s.ws.audio) == sent and not voice.reference
                voice.say("Ready.", True)
                while len(s.ws.audio) == sent or not unpack(s.ws.audio[-1])[1]:
                    await asyncio.sleep(0.001)
                resumed = sum(len(unpack(p)[3]) for p in s.ws.audio[sent:])
                assert resumed == len(expected) and pid == tts.proc.pid
                results[stage] = {
                    "stop_ms": stop_ms,
                    "packets_before_stop": sent,
                    "resumed_bytes": resumed,
                }
                voice.silence()

        # Delayed, attenuated digital echo. Filter independently of the
        # production matcher. Equal-length noise is the negative control.
        ref = await synthesize(tts, CLAUSE)
        samples = resample_poly(np.frombuffer(ref, "<f4"), 2, 3)
        echo = (samples * 5000).astype("<i2").tobytes()
        noise = (
            np.random.default_rng(1234)
            .integers(-2000, 2000, len(samples), dtype="<i2")
            .tobytes()
        )
        for label, pcm in (("echo", echo), ("noise", noise)):
            voice.reference.clear()
            for i in range(0, len(ref), 9600):
                voice.reference.append((i / 96000, ref[i : i + 9600]))
            times = []
            hits = 0
            for i in range(0, len(pcm) - 1023, 1024):
                start = perf_counter()
                hits += voice.playback_echo(pcm[i : i + 1024], i / 32000 + 0.123)
                times.append(ms(start))
            results[label] = {
                "matches": hits,
                "packets": len(times),
                "median_ms": median(times),
            }
        return results
    finally:
        await s.close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument(
        "--clips", type=Path, help="Reuse synthetic 16 kHz test clips across runs"
    )
    parser.add_argument("--speed", choices=["normal", "fastest"], default="normal")
    parser.add_argument(
        "--interrupt",
        action="store_true",
        help="Check live local TTS cancellation and synthetic echo",
    )
    args = parser.parse_args()
    bench = interrupt_benchmark() if args.interrupt else run(args.clips, args.speed)
    print(json.dumps(asyncio.run(bench), indent=2))

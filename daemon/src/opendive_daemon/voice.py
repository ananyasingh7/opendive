import asyncio
import json
import logging
import math
import os
import re
import struct
import sys
from array import array
from collections import deque
from contextlib import aclosing
from difflib import SequenceMatcher
from time import monotonic

from .decisions import STOP
from .protocol import TTS, State, pack
from .worker import ERRORS, clauses

LOG = logging.getLogger(__name__)
MATCH_WINDOW = 3.0


def words(text):
    return " ".join(re.findall(r"\w+", text.casefold()))


def similar(text, spoken):
    if not text or not spoken:
        return False
    return text == spoken or (
        len(text) >= 10
        and (
            f" {text} " in f" {spoken} "
            or SequenceMatcher(None, text, spoken).ratio() >= 0.87
        )
    )


NAMES = {
    "vad": "Silero voice detection",
    "stt": "Whisper speech recognition",
    "tts": "Kokoro speech playback",
}
WORKER_FAILURES = (OSError, EOFError, RuntimeError, ValueError, struct.error)
THRESHOLD = 0.30
HANDS_FREE = 0.50
HEARD = 10 ** (-55 / 20)
NOISE = re.compile(
    r"(?i)[♪♫♬]+|[\[(]\s*(?:blank[_ ]audio|no speech|silence|background noise|noise|music|cough(?:ing|s)?|applause|laughter|inaudible)\s*[\])]"
)


def clean_transcript(text):
    return " ".join(NOISE.sub(" ", text).split())


BUFFER_CHUNKS = 320  # ~10 seconds of mono PCM during local warm-up.


class ModelError(RuntimeError):
    pass


class Worker:
    def __init__(self, kind):
        self.kind = kind
        self.proc = None
        self.lock = asyncio.Lock()
        self.pending = None
        self.ready = False

    async def read(self):
        reader = self.proc.stdout
        n = struct.unpack("!I", await reader.readexactly(4))[0]
        if n in ERRORS:
            raise ModelError(ERRORS[n])
        return await reader.readexactly(n)

    async def start(self, download, voice):
        await self.close()
        env = {
            k: v
            for k, v in os.environ.items()
            if k not in ("OPENROUTER_API_KEY", "OPENDIVE_IPC_TOKEN")
        }
        env.update(
            HF_HUB_OFFLINE="0" if download else "1",
            HF_HUB_DISABLE_TELEMETRY="1",
            HF_HUB_DISABLE_PROGRESS_BARS="1",
        )
        self.proc = await asyncio.create_subprocess_exec(
            sys.executable,
            "-m",
            "opendive_daemon.worker",
            self.kind,
            voice,
            env=env,
            stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.DEVNULL,
        )
        if self.kind == "tts":
            # Keep the first mic packet off the NumPy cold-import path even
            # with local recording disabled.
            await asyncio.to_thread(__import__, "numpy")
        self.ready = await self.read() == b"ready"

    async def stream(self, data):
        """Drain all TTS frames even when playback is cancelled mid-sentence."""
        queue = asyncio.Queue()

        discard = False

        async def receive():
            try:
                while chunk := await self.read():
                    if not discard:
                        queue.put_nowait(chunk)
            except WORKER_FAILURES as exc:
                queue.put_nowait(exc)
            finally:
                queue.put_nowait(None)

        async with self.lock:
            if self.pending:
                await asyncio.shield(self.pending)
            self.proc.stdin.write(struct.pack("!I", len(data)) + data)
            self.pending = asyncio.create_task(receive())
            try:
                while (chunk := await queue.get()) is not None:
                    if isinstance(chunk, Exception):
                        raise chunk
                    yield chunk
            finally:
                # Keep draining the framed pipe, without retaining cancelled PCM.
                discard = True
                while not queue.empty():
                    queue.get_nowait()

    async def synthesize(self, preset, text):
        # One request per clause. Cancellation never queues the remaining
        # clauses behind the MLX kernel currently in flight.
        for part in clauses(text):
            async with aclosing(
                self.stream(json.dumps([preset, part]).encode())
            ) as stream:
                async for chunk in stream:
                    yield chunk

    async def infer(self, data):
        if self.kind == "tts":
            return b"".join([chunk async for chunk in self.stream(data)])
        async with self.lock:
            # Drain a cancelled sentence before sending the next one.
            if self.pending:
                await asyncio.shield(self.pending)
            self.proc.stdin.write(struct.pack("!I", len(data)) + data)
            self.pending = asyncio.create_task(self.read())
            try:
                return await asyncio.shield(self.pending)
            finally:
                if self.pending.done():
                    self.pending = None

    async def close(self):
        self.ready = False
        if self.proc:
            if self.proc.returncode is None:
                try:
                    self.proc.kill()
                except ProcessLookupError:
                    pass
            if self.pending:
                await asyncio.gather(self.pending, return_exceptions=True)
            await self.proc.wait()
            self.proc = self.pending = None


def phantom(text, peak_rms, speech_ms, vad_peak):
    """Low level alone cannot distinguish a quiet speaker from room noise."""
    if peak_rms >= 0.009:
        return False
    phrase = words(text)
    tokens = phrase.split()
    if not tokens or phrase in {
        "thank you",
        "thanks for watching",
        "thank you for watching",
        "music",
        "applause",
        "silence",
        "subtitles",
        "you",
    }:
        return True
    if len(tokens) >= 6 and (
        len(tokens) > max(8, speech_ms / 150) or len(set(tokens)) * 2 <= len(tokens)
    ):
        return True
    return (
        speech_ms < 320
        and vad_peak < 0.55
        and not re.match(
            r"^(?:please|open|scroll|press|stop|cancel|continue|go|show|create|click|zoom|set|switch|next|previous|again|yes|no)\b",
            phrase,
        )
    )


class Endpoint:
    def __init__(self):
        self.pre = deque(maxlen=38)  # 1216 ms, including low-energy opening words.
        self.audio = bytearray()
        self.recent = deque(maxlen=13)
        self.onset = deque(maxlen=13)
        self.silence = 0
        self.speech_ms = 0
        self.peak_rms = self.vad_peak = 0.0
        self.last_signal = None

    def feed(
        self,
        pcm,
        prob,
        rms,
        end,
        ptt,
        *,
        active=False,
        speed="normal",
        threshold=THRESHOLD,
    ):
        # Allow brief dips, but require 352 ms of speech to interrupt an
        # active turn. Pre-roll and trailing silence do not count as speech.
        talking = prob >= threshold
        self.recent.append(talking)
        evidence = sum(self.recent) if active else sum(list(self.recent)[-8:])
        trigger = evidence >= (11 if active else 6) and not self.audio and not ptt
        if trigger:
            self.peak_rms = max((level for level, _ in self.onset), default=0.0)
            self.vad_peak = max((score for _, score in self.onset), default=0.0)
        if trigger or ptt:
            self.audio.extend(b"".join(self.pre))
            self.pre.clear()
        if self.audio or trigger or ptt:
            self.audio.extend(pcm)
            self.peak_rms = max(self.peak_rms, rms)
            self.vad_peak = max(self.vad_peak, prob)
            if talking:
                self.speech_ms += evidence * 32 if trigger else 32
                self.silence = 0
            else:
                self.silence += 32
        else:
            self.pre.append(pcm)
            self.onset.append((rms, prob))
        silence_ms = (
            750 if speed == "fastest" else 1250 if self.speech_ms < 1600 else 950
        )
        if (
            end
            or (not ptt and self.silence >= silence_ms)
            or len(self.audio) >= 32000 * 60
        ):
            data = bytes(self.audio)
            signal = (self.peak_rms, self.speech_ms, self.vad_peak)
            self.__init__()
            self.last_signal = signal
            return trigger, data
        return trigger, None


def merge_command(prefix, text):
    if (
        not prefix
        or words(prefix) == words(text)
        or re.match(
            r"^(?:no|stop|cancel|instead|actually|never mind)\b", text, re.IGNORECASE
        )
    ):
        return text
    return prefix.rstrip(" .,!?") + " " + text


class Voice:
    def __init__(self, session, factory=Worker):
        self.session = session
        self.recorder = session.recorder
        self.models = {k: factory(k) for k in ("vad", "stt", "tts")}
        self.loading = None
        self.tts_deferred = False
        self.download = False
        self.loaded = {kind: asyncio.Event() for kind in self.models}
        self.errors = {}
        self.warned = set()
        self.overflow = False
        self.endpoint = Endpoint()
        self.queue = asyncio.Queue(maxsize=BUFFER_CHUNKS)
        self.listener = self.speaker = self.recognition = None
        self.recognizing_audio = b""
        self.generation = 0
        self.capture_epoch = 0
        self.last_published = None
        self.tts_epoch = 0
        self.reference = deque(maxlen=600)  # At most 60 s of queued playback.
        self.preview = None
        self.phrases = asyncio.Queue()
        self.tail = ""
        self.seq = 0
        self.playback_until = -float("inf")
        self.spoken = deque(maxlen=8)
        self.suppressed = 0
        self.last_level = 0.0
        self.levels = []
        self.reset_vad = False

    async def status(self):
        ready = {k + "_ready": v.ready for k, v in self.models.items()}
        fraction = sum(ready.values()) / 3
        detail = (
            "Ready"
            if fraction == 1
            else "Loading local models"
            if self.loading
            else "Download required or model unavailable"
        )
        if self.tts_deferred and not self.loading:
            detail = "Voice playback muted"
        if self.errors:
            detail = " ".join(self.errors.values())
        await self.session.send(
            "models.status",
            **ready,
            downloading=self.download,
            progress=fraction,
            detail=detail,
        )

    def resume_tts(self):
        if self.session.cfg.tts_enabled and self.tts_deferred and not self.loading:
            self.warm()

    async def session_started(self):
        self.resume_tts()
        # Errors from offline warm-up may predate the transcript drawer.
        self.spoken.clear()
        self.suppressed = 0
        self.warned.clear()
        for kind in tuple(self.errors):
            await self.notify(kind)

    async def notify(self, kind):
        if kind == "tts" and not self.session.cfg.tts_enabled:
            return
        if kind in self.warned or self.session.state == State.IDLE:
            return
        self.warned.add(kind)
        await self.session.entry(
            "safety",
            self.errors.get(
                kind,
                f"{NAMES[kind]} unavailable. Download or retry local voice models.",
            ),
        )

    async def failure(self, kind, phase, exc):
        self.recorder.event(
            "voice.failure", kind=kind, phase=phase, error=type(exc).__name__
        )
        LOG.warning(
            "voice.failure kind=%s phase=%s type=%s", kind, phase, type(exc).__name__
        )
        await self.models[kind].close()
        detail = str(exc) if isinstance(exc, ModelError) else type(exc).__name__
        self.errors[kind] = (
            f"{NAMES[kind]} {phase} failed ({detail}). Download or retry local voice models."
        )
        await self.status()
        await self.notify(kind)

    def warm(self, download=False):
        self.download |= download
        if not self.loading:
            self.warned.clear()
            for kind, model in self.models.items():
                if not model.ready:
                    self.loaded[kind].clear()
                    self.errors.pop(kind, None)
            self.loading = asyncio.create_task(self.load())

    async def load_one(self, kind, model, download):
        if model.ready:
            return
        if kind == "tts":
            self.tts_deferred = not download and not self.session.cfg.tts_enabled
            if self.tts_deferred:
                return
        try:
            async with asyncio.timeout(600 if download else 60):
                await model.start(download, self.session.cfg.voice)
            if not model.ready:
                raise ModelError("weights unavailable")
            self.errors.pop(kind, None)
            self.warned.discard(kind)
        except WORKER_FAILURES as exc:
            if not download and self.download:
                await model.close()
                return
            await self.failure(kind, "download" if download else "startup", exc)
        self.loaded[kind].set()
        await self.status()

    async def load(self):
        try:
            await self.status()
            attempt = self.download
            await asyncio.gather(
                *(self.load_one(k, m, attempt) for k, m in self.models.items())
            )
            # A download request may arrive while offline startup is running.
            if not attempt and self.download:
                await asyncio.gather(
                    *(self.load_one(k, m, True) for k, m in self.models.items())
                )
        finally:
            self.loading = None
            self.download = False
            for event in self.loaded.values():
                event.set()
        self.resume_tts()
        await self.status()

    async def available(self, kind):
        if not self.models[kind].ready and self.loading:
            try:
                await asyncio.wait_for(self.loaded[kind].wait(), 10)
            except TimeoutError:
                await self.session.entry(
                    "safety",
                    f"{NAMES[kind]} is still loading. Please try again when ready.",
                )
                return False
        if not self.models[kind].ready:
            await self.notify(kind)
            return False
        return True

    async def interim(self, text):
        await self.session.send(
            "audio.stt_transcript", text=text, final=False, latency_ms=0
        )

    def playback_echo(self, pcm, now):
        """Match 32 ms mic packets to recent output despite acoustic delay."""
        import numpy as np

        mic = np.frombuffer(pcm, "<i2").astype(np.float32)
        mic -= mic.mean()
        norm = float(mic @ mic)
        if norm < 512 * 12**2:  # DC or digital silence
            return True
        # Compare only nearby 100 ms packets, independent of total queue size.
        while self.reference and self.reference[0][0] < now - 0.65:
            self.reference.popleft()
        nearby = []
        for start, packet in self.reference:
            if start > now + 0.1:
                break
            nearby.append(packet)
        if not nearby:
            return False
        # 24 kHz float output -> 16 kHz. Linear interpolation at 1.5 samples.
        raw = np.frombuffer(b"".join(nearby), "<f4")
        # Roll off high frequencies before decimation. This keeps unvoiced
        # consonants aligned with a filtered 16 kHz microphone signal.
        raw = np.convolve(raw, np.array([0.25, 0.5, 0.25], dtype=np.float32), "same")
        samples = raw[: len(raw) // 3 * 3].reshape(-1, 3)
        ref = np.empty(len(samples) * 2, np.float32)
        ref[::2] = samples[:, 0]
        ref[1::2] = (samples[:, 1] + samples[:, 2]) * 0.5
        if len(ref) < len(mic):
            return False
        corr = np.correlate(ref, mic)
        # Normalize every lag. A later loud vowel otherwise masks the
        # matching quiet consonant even for a perfect digital loopback.
        energy = np.empty(len(ref) + 1, dtype=np.float64)
        energy[0] = 0
        np.cumsum(ref * ref, dtype=np.float64, out=energy[1:])
        windows = energy[len(mic) :] - energy[: -len(mic)]
        return bool(np.any(corr * corr > 0.5**2 * norm * np.maximum(windows, 1e-10)))

    def mic(self, pcm, end):
        cfg = self.session.cfg
        if cfg.mic_muted or (cfg.ptt_enabled and not cfg.ptt_active):
            return
        now = monotonic()
        if (
            not cfg.ptt_enabled
            and now < self.playback_until
            and not self.endpoint.audio
            and self.playback_echo(pcm, now)
        ):
            if not self.suppressed:
                self.recorder.event("echo.suppressed", source="mic", reason="playback")
                LOG.info("echo.suppressed source=mic reason=playback")
            self.suppressed += 1
            return
        if self.suppressed:
            self.recorder.event("echo.resume", dropped_chunks=self.suppressed)
            LOG.info("echo.resume dropped_chunks=%d", self.suppressed)
            self.suppressed = 0
        self.enqueue((pcm, end, cfg.ptt_enabled))

    def enqueue(self, item):
        if self.queue.full():
            self.reset()
            self.recorder.event("mic.overflow", capacity=BUFFER_CHUNKS)
            self.overflow = True
        self.queue.put_nowait(item)
        if not self.listener or self.listener.done():
            self.listener = asyncio.create_task(self.listen())

    def invalidate_preview(self):
        self.generation += 1
        if self.preview:
            self.preview.cancel()
            self.preview = None
            self.recorder.event("whisper.discard", generation=self.generation - 1)

    async def speculate(self, audio, generation):
        # Only transcribe() can publish a result. A cancelled worker read
        # drains on its own before the next input is written.
        try:
            async with asyncio.timeout(30):
                text = await self.models["stt"].infer(audio)
            return text if generation == self.generation else None
        except WORKER_FAILURES:
            self.recorder.event("whisper.speculation_failed", generation=generation)
            return None

    async def listen(self):
        vad = self.models["vad"]
        onset = None
        prefix = ""
        pending_audio = b""
        while True:
            pcm, end, ptt = await self.queue.get()
            if self.overflow:
                self.overflow = False
                await self.session.entry(
                    "safety",
                    "Microphone buffer filled during processing. Please repeat your command.",
                )
            modern = self.session.v14
            threshold = HANDS_FREE if modern and not ptt else THRESHOLD
            prob = rms = 0.0
            if pcm:
                samples = array("h", pcm)
                rms = math.sqrt(sum(x * x for x in samples) / 512) / 32768
                if vad.ready or (not ptt and await self.available("vad")):
                    try:
                        if self.reset_vad:
                            await vad.infer(b"")
                            self.reset_vad = False
                        prob = struct.unpack("!f", await vad.infer(pcm))[0]
                    except WORKER_FAILURES as exc:
                        await self.failure("vad", "inference", exc)
                        self.invalidate_preview()
                        self.endpoint = Endpoint()
                now = monotonic()
                if self.recorder.enabled:
                    self.levels.append(rms)
                    if len(self.levels) >= 32 or end:
                        self.recorder.event(
                            "mic.summary",
                            chunks=len(self.levels),
                            peak_rms=max(self.levels),
                            rms=math.sqrt(
                                sum(x * x for x in self.levels) / len(self.levels)
                            ),
                        )
                        self.levels.clear()
                else:
                    self.levels.clear()
                if now - self.last_level >= 1 / 30:
                    await self.session.send(
                        "audio.level",
                        rms=rms,
                        speech_prob=prob,
                        is_speaking=prob >= threshold,
                    )
                    self.last_level = max(now - 1 / 30, self.last_level + 1 / 30)
            # Speech resumption invalidates even a completed preview. Be
            # conservative about quiet phonemes and noisy final syllables.
            if self.preview and (ptt or prob >= THRESHOLD / 2 or rms > 0.025):
                self.invalidate_preview()
            starting = not self.endpoint.audio
            active = self.session.state in (State.THINKING, State.ACTING)
            trigger, audio = self.endpoint.feed(
                pcm,
                prob,
                rms,
                end,
                ptt,
                active=active,
                speed=self.session.cfg.speed,
                threshold=threshold,
            )
            lead_ms = 384 if self.session.cfg.speed == "fastest" else 416
            if (
                not ptt
                and self.endpoint.silence == lead_ms
                and (not modern or self.endpoint.peak_rms >= HEARD)
                and self.models["stt"].ready
                and self.preview is None
                and prob < THRESHOLD / 2
                and rms <= 0.025
            ):
                snapshot = (pending_audio + bytes(self.endpoint.audio))[-32000 * 60 :]
                self.generation += 1
                self.recorder.event(
                    "whisper.speculate", generation=self.generation, silence_ms=lead_ms
                )
                self.preview = asyncio.create_task(
                    self.speculate(snapshot, self.generation)
                )
            if trigger or (ptt and starting and pcm):
                self.capture_epoch += 1
                onset = (
                    monotonic() - (0.352 if active else 0.192)
                    if trigger
                    else monotonic()
                )
                prefix = self.session.continuation(onset) if trigger else ""
                if self.recognition and not self.recognition.done():
                    # Speech resumed before the first segment finished STT.
                    # Re-decode the audio together rather than losing it.
                    if trigger:
                        pending_audio = self.recognizing_audio
                    self.recognition.cancel()
                self.recorder.event(
                    "vad.start",
                    ptt=ptt,
                    state=self.session.state,
                    rms=rms,
                    speech_prob=prob,
                    speed=self.session.cfg.speed,
                )
                LOG.info("vad.start ptt=%s state=%s", ptt, self.session.state)
                if trigger:
                    if modern:
                        self.recorder.event("barge.deferred", reason="directed_final")
                    elif active and 0 < rms < 0.009:
                        self.recorder.event("barge.deferred", reason="quiet_onset")
                    elif (
                        self.spoken and monotonic() < self.playback_until + MATCH_WINDOW
                    ):
                        # Stop audio at VAD onset. Only a distinct final may
                        # interrupt desktop work during the echo window.
                        if self.speaker or monotonic() < self.playback_until:
                            await self.session.stop_playback("barge_in")
                        # A delayed echo must not cancel a running action before
                        # Whisper can distinguish it from a real follow-up.
                        self.recorder.event("barge.deferred", reason="recent_playback")
                        LOG.info("barge.deferred reason=recent_playback")
                    else:
                        await self.session.barge()
                await self.interim("Listening…")
            if audio:
                clip = self.recorder.clip(
                    audio, "user", ptt=ptt, duration_ms=len(audio) // 32
                )
                LOG.info("vad.end audio_ms=%d", len(audio) // 32)
                self.reset_vad = True
                await self.interim("Transcribing…")
                if self.recognition:
                    self.recognition.cancel()
                self.recognizing_audio = (pending_audio + audio)[-32000 * 60 :]
                if pending_audio:
                    self.recorder.event(
                        "whisper.continuation",
                        pending_audio_ms=len(pending_audio) // 32,
                        path=clip,
                    )
                preview, self.preview = self.preview, None
                self.recognition = asyncio.create_task(
                    self.transcribe(
                        self.recognizing_audio,
                        ptt=ptt,
                        onset=onset,
                        prefix=prefix,
                        clip=clip,
                        preview=preview,
                        segment=self.capture_epoch,
                        signal=self.endpoint.last_signal,
                    )
                )
                self.recognition.add_done_callback(self.clear_audio)
                pending_audio = b""
                onset = None
                prefix = ""

    def clear_audio(self, task):
        if task is self.recognition:
            self.recognizing_audio = b""

    def stale_segment(self, epoch, segment):
        # A reset or new onset invalidates even a decoder that ignored
        # cancellation. One endpoint may claim publication only once.
        if epoch == self.capture_epoch and (
            segment is None or segment != self.last_published
        ):
            return False
        self.recorder.event("input.duplicate", source="whisper")
        return True

    async def transcribe(
        self,
        audio,
        *,
        ptt=False,
        onset=None,
        prefix="",
        clip=None,
        preview=None,
        segment=None,
        signal=None,
    ):
        epoch = self.capture_epoch if segment is None else segment
        if self.stale_segment(epoch, segment):
            return
        if self.session.v14 and signal and signal[0] < HEARD:
            self.recorder.event(
                "voice.gate", reason="below_noise_floor", peak_rms=signal[0]
            )
            await self.interim("")
            return
        if clip is None:
            clip = self.recorder.clip(
                audio, "user", ptt=ptt, duration_ms=len(audio) // 32
            )
        # Match by onset. A whole replay can last longer than MATCH_WINDOW.
        captured = monotonic() if onset is None else onset
        if not await self.available("stt"):
            await self.interim("Speech recognition unavailable. Check local models.")
            return
        start = monotonic()
        try:
            async with asyncio.timeout(30):
                result = await preview if preview is not None else None
                if result and result.strip():
                    self.recorder.event("whisper.reuse", generation=self.generation)
                else:
                    result = await self.models["stt"].infer(audio)
                text = clean_transcript(result.decode())
        except WORKER_FAILURES as exc:
            await self.failure("stt", "transcription", exc)
            await self.interim("Transcription failed. Retry local models.")
            return
        # Fastest can endpoint inside a natural pause. If the recognition
        # ends in a dangling phrase, retain the original audio through the
        # normal short-utterance window. A fresh onset cancels this task and
        # re-decodes both segments together before publishing anything.
        if not ptt and self.session.cfg.speed == "fastest" and text:
            fragment = re.search(
                r"\b(?:on|at|for|from|to|with|and|the|called|named|saying)$",
                words(text),
            )
            if fragment or any(self.endpoint.recent):
                hold = max(0, start + 0.512 - monotonic())
                self.recorder.event(
                    "whisper.hold",
                    delay_ms=round(hold * 1000),
                    reason="fragment" if fragment else "resumed",
                )
                await asyncio.sleep(hold)
        if self.stale_segment(epoch, segment):
            return
        latency = int((monotonic() - start) * 1000)
        self.recorder.event(
            "whisper.final", text=text, latency_ms=latency, path=clip, ptt=ptt
        )
        recent = [
            phrase for until, phrase in self.spoken if captured <= until + MATCH_WINDOW
        ]
        if (
            not ptt
            and recent
            and any(
                similar(words(text), phrase) for phrase in [*recent, " ".join(recent)]
            )
        ):
            self.recorder.event("barge.suppressed", reason="echo", path=clip)
            self.recorder.event(
                "echo.suppressed", source="whisper", latency_ms=latency, path=clip
            )
            LOG.info("echo.suppressed source=whisper latency_ms=%d", latency)
            await self.interim("")
            return
        LOG.info(
            "whisper.final latency_ms=%d text=%r",
            latency,
            self.session.safe(text),
        )
        if not text:
            message = (
                "Whisper heard no clear speech. Check the microphone and try again."
            )
            await self.interim(message)
            await self.session.entry("safety", message)
            return
        if (
            not ptt
            and signal
            and phantom(text, *signal)
            and not (self.session.v14 and STOP.fullmatch(text))
        ):
            self.recorder.event(
                "whisper.phantom",
                peak_rms=signal[0],
                speech_ms=signal[1],
                vad_peak=signal[2],
            )
            message = "I couldn't hear a clear command. Please repeat it."
            await self.interim(message)
            await self.session.entry("tool", message)
            return
        if segment is not None:
            self.last_published = segment
        if self.recognition is asyncio.current_task():
            self.recognizing_audio = b""
        if self.session.v14 and STOP.fullmatch(text):
            prefix = ""
        if prefix and not self.session.progress.dispatched:
            merged = merge_command(prefix, text)
            self.recorder.event(
                "whisper.continuation",
                prefix=prefix,
                continuation=text,
                merged=merged,
                path=clip,
            )
            if merged != text:
                LOG.info("whisper.continuation merged=true")
            text = merged
        if self.session.ambient_gate and not ptt:
            await self.session.utterance(text, hands_free=True, latency=latency)
            return
        await self.session.send(
            "audio.stt_transcript",
            text=text,
            final=True,
            latency_ms=latency,
        )
        await self.session.entry("user", text)
        await self.session.utterance(text, reported=True, hands_free=not ptt)

    def can_play(self, epoch):
        return epoch == self.tts_epoch and self.session.cfg.tts_enabled

    def say(self, text, flush=False):
        if not self.session.cfg.tts_enabled or not self.models["tts"].ready:
            return
        self.tail += text
        while match := re.search(r"[.!?。！？]+(?:\s+|$)|\n|(?<=.{160})\s", self.tail):
            self.phrases.put_nowait(self.tail[: match.end()].strip())
            self.tail = self.tail[match.end() :]
        if flush and self.tail:
            self.phrases.put_nowait(self.tail.strip())
            self.tail = ""
        if not self.speaker or self.speaker.done():
            self.speaker = asyncio.create_task(self.play(self.tts_epoch))

    async def chunks(self, model, text):
        preset = self.session.cfg.voice
        if hasattr(model, "synthesize"):
            stream = model.synthesize(preset, text)
        else:
            payload = json.dumps([preset, text]).encode()
            if not hasattr(model, "stream"):
                yield await model.infer(payload)
                return
            stream = model.stream(payload)
        async with aclosing(stream):
            async for data in stream:
                yield data

    async def play(self, epoch):
        model = self.models["tts"]
        while self.can_play(epoch):
            text = await self.phrases.get()
            if not text:
                continue
            start = monotonic()
            self.recorder.event("tts.start", text=text, voice=self.session.cfg.voice)
            LOG.info("tts.start text=%r", self.session.safe(text))
            audio = bytearray()
            first_ms = None
            skipped = False
            try:
                async with aclosing(self.chunks(model, text)) as stream:
                    async for chunk in stream:
                        if not self.can_play(epoch):
                            return
                        if not chunk:
                            continue
                        audio.extend(chunk)
                        if (
                            skipped
                            or self.endpoint.audio
                            or (self.recognition and not self.recognition.done())
                        ):
                            skipped = True
                            continue
                        if first_ms is None:
                            first_ms = round((monotonic() - start) * 1000, 3)
                            self.spoken.append((0, words(text)))
                        for i in range(0, len(chunk), 9600):
                            if not self.can_play(epoch):
                                return
                            packet = chunk[i : i + 9600]
                            start_at = max(monotonic(), self.playback_until)
                            self.reference.append((start_at, packet))
                            self.playback_until = start_at + len(packet) / 96000
                            self.spoken[-1] = (self.playback_until, words(text))
                            await self.session.binary_out(
                                pack(
                                    TTS, int(i + 9600 >= len(chunk)), self.seq, packet
                                ),
                                epoch,
                            )
                            self.seq = (self.seq + 1) % 65536
                            await asyncio.sleep(0)
            except WORKER_FAILURES as exc:
                if self.can_play(epoch):
                    await self.failure("tts", "synthesis", exc)
                return
            synthesis_ms = int((monotonic() - start) * 1000)
            if not audio:
                self.recorder.event("tts.empty", text=text, latency_ms=synthesis_ms)
                LOG.warning("tts.empty")
                await self.session.entry(
                    "safety",
                    "Voice playback was empty. See the transcript for the reply.",
                )
                continue
            data = bytes(audio)
            clip = self.recorder.clip(
                data,
                "tts",
                text=text,
                latency_ms=synthesis_ms,
                audio_ms=len(data) // 96,
            )
            if skipped:
                self.recorder.event("tts.skipped", reason="user_speaking", path=clip)
                continue
            self.recorder.event(
                "tts.end",
                ttfa_ms=first_ms,
                text=text,
                path=clip,
                latency_ms=synthesis_ms,
                audio_ms=len(data) // 96,
                queued_ms=max(0, int((self.playback_until - monotonic()) * 1000)),
            )
            LOG.info(
                "tts.end elapsed_ms=%d audio_ms=%d queued_ms=%d",
                int((monotonic() - start) * 1000),
                len(data) // 96,
                max(0, int((self.playback_until - monotonic()) * 1000)),
            )

    def silence(self):
        self.tts_epoch += 1
        self.reference.clear()
        self.recorder.event(
            "tts.stop",
            queued_ms=max(0, self.playback_until - monotonic()) * 1000,
            dropped_chunks=self.suppressed,
        )
        self.playback_until = min(self.playback_until, monotonic())
        # Cancelled playback must not suppress a real command for its former
        # full duration. Retain only the short delayed-echo matching window.
        self.spoken = deque(
            ((min(t, self.playback_until), text) for t, text in self.spoken), maxlen=8
        )
        if self.speaker:
            self.speaker.cancel()
        self.speaker = None
        self.phrases = asyncio.Queue()
        self.tail = ""

    def turn_finished(self):
        # Reset idle detection without dropping the speech that caused a
        # barge-in, or a new utterance starting as an action finishes.
        if not self.endpoint.audio and not any(self.endpoint.recent):
            self.reset_vad = True

    def reset(self):
        self.capture_epoch += 1
        self.invalidate_preview()
        self.levels.clear()
        self.reset_vad = True
        for task in (self.listener, self.recognition):
            if task and task != asyncio.current_task():
                task.cancel()
        self.listener = self.recognition = None
        self.recognizing_audio = b""
        self.endpoint = Endpoint()
        self.queue = asyncio.Queue(maxsize=BUFFER_CHUNKS)

    async def close(self):
        self.silence()
        self.reset()
        if self.loading:
            self.loading.cancel()
            await asyncio.gather(self.loading, return_exceptions=True)
        await asyncio.gather(*(m.close() for m in self.models.values()))

"""Offline workers using synthetic local speech. All intervals are ms."""

import asyncio
import json
import struct
from statistics import median, quantiles
from time import perf_counter

import numpy as np
from scipy.signal import resample_poly

from opendive_daemon.voice import Endpoint, Worker


def elapsed(t):
    return round((perf_counter() - t) * 1000, 3)


async def run():
    models = {k: Worker(k) for k in ("tts", "stt", "vad")}
    report = {"startup_ms": {}, "speech": []}

    async def load(k, w):
        start = perf_counter()
        await w.start(False, "af_heart")
        report["startup_ms"][k] = elapsed(start)

    try:
        await asyncio.gather(*(load(k, w) for k, w in models.items()))
        for text in [
            "Open Calendar.",
            "Create an event on Thursday the seventeenth.",
            "Send a message to Alex.",
            "Calendar is open.",
            "Set an event for December twenty fifth.",
        ]:
            start = perf_counter()
            raw = await models["tts"].infer(json.dumps(["af_heart", text]).encode())
            row = {
                "text": text,
                "tts_ms": elapsed(start),
                "audio_ms": len(raw) / 96,
                "tts_bytes": len(raw),
            }
            pcm = (
                (np.clip(resample_poly(np.frombuffer(raw, "<f4"), 2, 3), -1, 1) * 32767)
                .astype("<i2")
                .tobytes()
            )
            pcm += bytes(65536 - len(pcm) % 1024)
            await models["vad"].infer(b"")
            timings = []
            endpoints = {k: Endpoint() for k in ("normal", "fastest")}
            for offset in range(0, len(pcm), 1024):
                chunk = pcm[offset : offset + 1024]
                start = perf_counter()
                prob = struct.unpack("!f", await models["vad"].infer(chunk))[0]
                timings.append(elapsed(start))
                for k in list(endpoints):
                    onset, audio = endpoints[k].feed(
                        chunk, prob, 0, False, False, speed=k
                    )
                    if onset:
                        row[k + "_onset_ms"] = offset // 32 + 32
                    if audio:
                        row[k + "_end_ms"] = offset // 32 + 32
                        del endpoints[k]
                        if k == "normal":
                            start = perf_counter()
                            row["transcript"] = (
                                await models["stt"].infer(audio)
                            ).decode()
                            row["stt_ms"] = elapsed(start)
                if not endpoints:
                    break
            row.update(
                vad_frames=len(timings),
                vad_p50_ms=median(timings),
                vad_p95_ms=quantiles(timings, n=20, method="inclusive")[-1],
                vad_first_ms=timings[0],
            )
            report["speech"].append(row)
    finally:
        await asyncio.gather(*(m.close() for m in models.values()))
    return report


if __name__ == "__main__":
    print(json.dumps(asyncio.run(run()), indent=2))

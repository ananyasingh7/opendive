"""Opt-in paid diagnostic. Uses local voice models, synthetic screen/AX and a fake desktop.
Run from daemon with uv run --with pillow python -m tests.live_calendar --live. No native actions or mic access.
"""

import argparse
import asyncio
import io
import json
import logging
import os
import subprocess
from time import monotonic

import numpy as np
from PIL import Image, ImageDraw, ImageFont
from scipy.signal import resample_poly

from opendive_daemon.protocol import MIC, Settings, State, pack, screen, unpack
from opendive_daemon.state import Session

from .support import START, Sink, emit, frame


def synthetic_webp(index):
    # Generate a small deterministic, text-legible Calendar test fixture in memory.
    image = Image.new("RGB", (1280, 720), "white")
    draw = ImageDraw.Draw(image)
    font = ImageFont.load_default(size=21)
    draw.text(
        (20, 10),
        "Calendar    File    Edit    View    Window    Help"
        if index
        else "Finder    File    Edit    View",
        font=font,
        fill="black",
    )
    if index:
        draw.text(
            (20, 60),
            "+ Quick Event        December 2026                        Day    Week    Month    Year",
            font=font,
            fill="black",
        )
        for day in range(1, 32):
            row, col = divmod(day + 1, 7)
            x, y = col * 182, 110 + row * 120
            draw.rectangle((x, y, x + 182, y + 120), outline="gray")
            draw.text(
                (x + 10, y + 10),
                str(day),
                font=font,
                fill="red" if day == 14 else "black",
            )
            if day == 16 and index == 3:
                draw.rectangle((x + 2, y + 42, x + 180, y + 76), fill="lightblue")
                draw.text((x + 8, y + 45), "New Event", font=font, fill="black")
        if index == 2:
            draw.rectangle((10, 98, 540, 190), fill="white", outline="blue", width=3)
            draw.text(
                (30, 128),
                "| Enter details for your quick event",
                font=font,
                fill="gray",
            )
    data = io.BytesIO()
    image.save(data, format="WEBP", quality=75)
    return data.getvalue()


async def microphone(s, samples, *, realtime=False):
    pcm = (
        (np.clip(resample_poly(np.frombuffer(samples, "<f4"), 2, 3), -1, 1) * 32767)
        .astype("<i2")
        .tobytes()
    )
    pcm += bytes(49152 - len(pcm) % 1024)
    for i in range(0, len(pcm), 1024):
        await s.binary(*unpack(pack(MIC, 0, i // 1024, pcm[i : i + 1024])))
        await asyncio.sleep(0.032 if realtime else 0)


async def main():
    key = (
        os.getenv("OPENROUTER_API_KEY")
        or (
            await asyncio.to_thread(
                subprocess.check_output,
                [
                    "security",
                    "find-generic-password",
                    "-s",
                    "com.opendive.openrouter",
                    "-w",
                ],
                text=True,
            )
        ).strip()
    )
    sink = Sink()
    s = Session(sink, Settings(openrouter_api_key=key, spend_cap_usd=0.03))
    stage = 0
    events = 0
    try:
        await s.open()
        await s.voice.loading
        assert all(m.ready for m in s.voice.models.values())
        await emit(s, "session.start", **START)
        for n, phrase in enumerate(
            ["Open Calendar.", "Create an event on the sixteenth."], 1
        ):
            raw = await s.voice.models["tts"].infer(
                json.dumps(["af_heart", phrase]).encode()
            )
            await microphone(s, raw)
            done = False
            while not done:
                await asyncio.sleep(0.01)
                while events < len(sink.events):
                    event, p = sink.events[events]
                    events += 1
                    if event == "perception.request_frame":
                        assert len(sink.get(event)) <= 9
                        labels = [
                            "Desktop",
                            "Create Quick Event",
                            "Quick Event, enter event details",
                            "New Event, December 16, 2026, all day",
                        ]
                        meta = frame(
                            trigger="post_action"
                            if p["reason"] == "post_action"
                            else "on_demand",
                            width=1280,
                            height=720,
                            frontmost_app={
                                "name": "Calendar",
                                "window_title": "December 2026",
                            }
                            if stage
                            else {"name": "Finder"},
                            ax_elements=[
                                {
                                    "id": "e4",
                                    "role": [
                                        "AXGroup",
                                        "AXButton",
                                        "AXTextField",
                                        "AXStaticText",
                                    ][stage],
                                    "label": labels[stage],
                                    "bounds": [
                                        [0, 0, 1000, 1000],
                                        [12, 75, 112, 120],
                                        [12, 140, 410, 250],
                                        [430, 544, 563, 589],
                                    ][stage],
                                }
                            ],
                        )
                        await s.handle("perception.frame_meta", meta)
                        await s.binary(
                            *unpack(
                                screen(events, meta.frame_id, synthetic_webp(stage))
                            )
                        )
                    if event == "action.execute":
                        for action in p["actions"]:
                            tool, args = action["tool"], action["args"]
                            if tool == "wait":
                                await asyncio.sleep(args["ms"] / 1000)
                                continue
                            if (
                                stage == 0
                                and tool == "focus_app"
                                and "calendar" in args["app_name"].lower()
                            ):
                                stage = 1
                            elif stage == 1 and (
                                tool == "mouse_click"
                                and (
                                    args.get("element_id") == "e4"
                                    or (
                                        12 <= args.get("x", -1) <= 112
                                        and 75 <= args.get("y", -1) <= 120
                                    )
                                )
                            ):
                                stage = 2
                            elif (
                                stage == 2
                                and tool == "type_text"
                                and "16" in args["text"]
                                and args["submit"]
                            ):
                                stage = 3
                            else:
                                raise RuntimeError(
                                    f"Unexpected synthetic desktop action at stage {stage}"
                                )
                        await emit(
                            s,
                            "action.result",
                            status="ok",
                            action_id=p["actions"][-1]["action_id"],
                            batch_id=p["batch_id"],
                            elapsed_ms=20,
                            completed_count=len(p["actions"]),
                        )
                    if (
                        event == "state.changed"
                        and p["state"] == State.LISTENING
                        and p["previous"] != State.IDLE
                    ):
                        assert p["reason"] == "task_complete"
                        done = True
            assert stage == (1 if n == 1 else 3)
            while not sink.audio or not unpack(sink.audio[-1])[1]:
                await asyncio.sleep(0.01)
            assert sum(unpack(data)[1] for data in sink.audio) == 1
            output = b"".join(unpack(data)[3] for data in sink.audio)
            sink.audio.clear()
            await microphone(s, output)
            assert s.voice.suppressed
            await asyncio.sleep(max(0, s.voice.playback_until - monotonic()) + 0.55)
            # Replay late beyond the PCM gate, through real VAD and STT.
            await microphone(s, output, realtime=True)
            while not s.voice.queue.empty() or not s.voice.recognition:
                assert not s.voice.errors, s.voice.errors
                await asyncio.sleep(0.01)
            await s.voice.recognition
            assert len([m for m in sink.get("audio.stt_transcript") if m["final"]]) == n
            assert s.task is None
        print("Live diagnostic passed", s.router.totals)
    finally:
        await s.close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--live", action="store_true", required=True)
    parser.parse_args()
    logging.basicConfig(level=logging.WARNING)
    logging.getLogger("opendive_daemon").setLevel(logging.INFO)
    asyncio.run(asyncio.wait_for(main(), 100))

import asyncio
import json
import struct

from opendive_daemon.protocol import Envelope, FrameMeta, Incoming, Settings
from opendive_daemon.state import Session, uid
from opendive_daemon.voice import Voice

DISPLAY = {"id": 1, "name": "Studio", "width": 2560, "height": 1440, "scale": 2.0}
START = {"mode": "act", "speed": "normal", "display": DISPLAY, "ptt_enabled": False}
TOKEN = "a" * 64
AUTH = {"Authorization": "Bearer " + TOKEN}


def envelope(event, **payload):
    return Envelope(type=event, payload=payload).model_dump_json()


def frame(**updates):
    data = {
        "frame_id": uid(),
        "mime_type": "image/webp",
        "display_id": 1,
        "width": 1440,
        "height": 900,
        "trigger": "diff",
        "frontmost_app": {
            "name": "Safari",
            "bundle_id": "com.apple.Safari",
            "window_title": "Docs",
        },
        "ax_elements": [
            {
                "id": "e1",
                "role": "AXButton",
                "label": "Send",
                "value": None,
                "bounds": [820, 410, 895, 448],
                "secure": False,
            }
        ],
        "redacted_regions": [],
    }
    return FrameMeta(**(data | updates))


class Sink:
    def __init__(self):
        self.events = []
        self.audio = []

    async def send_text(self, raw):
        e = json.loads(raw)
        self.events.append((e["type"], e["payload"]))

    async def send_bytes(self, data):
        self.audio.append(data)

    def get(self, name):
        return [p for t, p in self.events if t == name]

    async def wait(self, name):
        async with asyncio.timeout(2):
            while not self.get(name):
                await asyncio.sleep(0.001)
        return self.get(name)[-1]


class Fake:
    def __init__(self, kind):
        self.kind = kind
        self.ready = False
        self.inputs = []

    async def start(self, download, voice):
        self.ready = download

    async def close(self):
        self.ready = False

    async def infer(self, data):
        self.inputs.append(data)
        if self.kind == "vad":
            return struct.pack("!f", 0.95)
        if self.kind == "stt":
            return b"switch to fastest mode"
        return bytes(12000)


def voice(session):
    return Voice(session, Fake)


async def emit(s, event, **kwargs):
    await s.handle(event, Incoming[event](**kwargs))


async def session(router=None, **kwargs):
    s = Session(Sink(), Settings(**kwargs), router, voice)
    await emit(s, "session.start", **START)
    return s

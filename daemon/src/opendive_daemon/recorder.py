"""One ordered writer per connection. Only its worker touches recording files."""

import asyncio
import io
import json
import logging
import os
import queue
import re
import shutil
import stat
import threading
import time
import wave
from collections import deque
from contextlib import contextmanager
from datetime import datetime
from pathlib import Path
from uuid import uuid4

from pydantic import BaseModel

LOG = logging.getLogger(__name__)
REDACTED = "<redacted>"
PRIVATE_KEYS = {
    "authorization",
    "proxy-authorization",
    "token",
    "ipc_token",
    "openrouter_api_key",
    "api_key",
}
CREDENTIAL = re.compile(
    r'(?i)\b(?:(?:authorization|openrouter_api_key|ipc_token)["\s]*[:=]["\s]*(?:(?:bearer|basic)\s+)?|bearer\s+)[^\s",}]+|sk-or-[\w-]+'
)
SESSION_DIR = re.compile(r"\d{8}_\d{6}_[\da-fA-F-]{36}")
DIR_FLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
NEW_FILE = os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_WRONLY
MAX_PENDING_BYTES = 64 * 1024 * 1024


class FrameURL(str):
    """Keep a local reference on a wire-compatible image URL."""

    frame_id: str


def clean_text(value, secrets):
    for secret in secrets:
        value = value.replace(secret, REDACTED)
    return CREDENTIAL.sub(REDACTED, value)


def sanitize(value, secrets, frames):
    if isinstance(value, BaseModel):
        value = value.model_dump(mode="json")
    if isinstance(value, dict):
        return {
            clean_text(str(k), secrets): (
                REDACTED
                if str(k).casefold() in PRIVATE_KEYS
                else sanitize(v, secrets, frames)
            )
            for k, v in value.items()
        }
    if isinstance(value, (list, tuple)):
        return [sanitize(v, secrets, frames) for v in value]
    if isinstance(value, str):
        if value.startswith("data:image/"):
            return {"frame_ref": frames.get(getattr(value, "frame_id", None))}
        return clean_text(value, secrets)
    return value


def wav_bytes(raw, tts):
    if tts:
        import numpy as np

        samples = np.frombuffer(raw, dtype="<f4")
        raw = (
            np.clip(np.nan_to_num(samples) * 32768, -32768, 32767)
            .astype("<i2")
            .tobytes()
        )
    buffer = io.BytesIO()
    with wave.open(buffer, "wb") as out:
        out.setnchannels(1)
        out.setsampwidth(2)
        out.setframerate(24000 if tts else 16000)
        out.writeframes(raw)
    return buffer.getvalue()


@contextmanager
def directory(name, parent=None):
    fd = os.open(name, DIR_FLAGS, dir_fd=parent)
    try:
        yield fd
    finally:
        os.close(fd)


def prune(root, current, keep):
    # Swift uses the same root. Never remove symlinks or unrelated folders.
    candidates = []
    for name in os.listdir(root):
        if name == current or not SESSION_DIR.fullmatch(name):
            continue
        try:
            if not stat.S_ISDIR(
                os.stat(name, dir_fd=root, follow_symlinks=False).st_mode
            ):
                continue
            with directory(name, root) as folder:
                marker = os.stat("daemon.jsonl", dir_fd=folder, follow_symlinks=False)
                if stat.S_ISREG(marker.st_mode):
                    candidates.append((name[:15], marker.st_ctime_ns, name))
        except FileNotFoundError:
            continue
    for _, _, name in sorted(candidates, reverse=True)[keep - 1 :]:
        shutil.rmtree(name, dir_fd=root)


class Files:
    """Worker-owned descriptors. All child lookups are relative to private directories."""

    def __init__(self):
        self.fd = self.log = None
        self.frames = {}

    def close(self):
        if self.log is not None:
            self.log.close()
            self.log = None
        if self.fd is not None:
            os.close(self.fd)
            self.fd = None
        self.frames.clear()

    def start(self, root_path, name, keep):
        self.close()
        root_path.mkdir(parents=True, exist_ok=True, mode=0o700)
        with directory(root_path) as root:
            if os.fstat(root).st_uid != os.getuid():
                raise PermissionError
            os.fchmod(root, 0o700)
            os.mkdir(name, 0o700, dir_fd=root)
            self.fd = os.open(name, DIR_FLAGS, dir_fd=root)
            for subdir in ("frames", "audio"):
                os.mkdir(subdir, 0o700, dir_fd=self.fd)
            self.log = os.fdopen(
                os.open("daemon.jsonl", NEW_FILE, 0o600, dir_fd=self.fd),
                "wb",
                buffering=0,
            )
            tmp = ".latest-daemon-" + str(uuid4())
            os.symlink(name, tmp, dir_fd=root)
            os.replace(tmp, "latest-daemon", src_dir_fd=root, dst_dir_fd=root)
            prune(root, name, keep)

    def save(self, path, raw):
        subdir, name = path.split("/")
        with (
            directory(subdir, self.fd) as folder,
            os.fdopen(os.open(name, NEW_FILE, 0o600, dir_fd=folder), "wb") as out,
        ):
            out.write(raw)

    def write(self, row, media, secrets):
        if self.log is None:
            return
        payload = row["payload"]
        event = row["event"]

        def encode(value):
            clean = sanitize(value, secrets, self.frames)
            return json.dumps(clean, ensure_ascii=False, separators=(",", ":")).encode(
                "utf-8"
            )

        if event == "ipc.in":
            raw, kind, model = payload
            if raw:
                env = json.loads(raw)
                # Preserve wire nulls and omitted fields. Never restore secure
                # AX values removed during protocol validation.
                if kind == "perception.frame_meta":
                    for element, validated in zip(
                        env["payload"]["ax_elements"], model.ax_elements, strict=True
                    ):
                        if validated.secure and "value" in element:
                            element["value"] = validated.value
            else:
                env = {
                    "type": kind,
                    "ts": row["ts"],
                    "id": str(uuid4()),
                    "payload": model.model_dump(mode="json", exclude_unset=True),
                }
            row["payload"] = env
        if event == "ipc.out":
            row["payload"] = json.loads(payload)
        if event == "llm.response":
            for field in ("content", "reasoning"):
                chunks = payload[field]
                if all(isinstance(chunk, str) for chunk in chunks):
                    payload[field] = "".join(chunks)
            # Providers can split credentials at arbitrary token boundaries.
            # Reassemble the text of each reasoning block before filtering.
            blocks = {}
            for chunk in payload["reasoning_details"]:
                for i, detail in enumerate(
                    chunk if isinstance(chunk, list) else [chunk]
                ):
                    if not isinstance(detail, dict):
                        detail = {"text": str(detail)}
                    index = detail.get("index", i)
                    block = blocks.setdefault((index, detail.get("type")), {})
                    for key, value in detail.items():
                        if key in ("text", "summary", "data") and isinstance(
                            value, str
                        ):
                            block[key] = block.get(key, "") + value
                        else:
                            block[key] = value
            payload["reasoning_details"] = list(blocks.values())
        if event in ("llm.response", "model.tool"):
            for call in payload.get("tool_calls", [payload]):
                try:
                    call["arguments"] = json.loads(call["arguments"])
                except ValueError:
                    pass
        if media is not None:
            meta, raw = media
            path = payload["path"]
            if meta is None:
                if event == "vad.end":
                    import numpy as np

                    samples = np.frombuffer(raw, dtype="<i2").astype(np.float32) / 32768
                    if len(samples):
                        blocks = np.add.reduceat(
                            samples**2, np.arange(0, len(samples), 512)
                        )
                        payload["peak_rms"] = float(np.sqrt(blocks.max() / 512))
                        payload["rms"] = float(np.sqrt(blocks.sum() / len(samples)))
                raw = wav_bytes(raw, path.endswith("_tts.wav"))
            # Fail closed for credentials embedded literally in a media file.
            lower = raw.lower()
            if any(s.encode() in raw for s in secrets) or any(
                token in lower for token in (b"authorization:", b"bearer ", b"sk-or-")
            ):
                payload["redacted"] = True
                payload["path"] = None
            else:
                self.save(path, raw)
                if meta is not None:
                    self.save(payload["meta_path"], encode(meta))
                    self.frames[meta.frame_id] = path
        self.log.write(encode(row) + b"\n")


class Recorder:
    def __init__(self, *, root=None, keep=25, enabled=True):
        self.root = Path(
            root
            or os.getenv("OPENDIVE_LOG_DIR")
            or Path.home() / ".local/share/opendive/logs"
        )
        self.keep = max(1, keep)
        self.secrets = ()
        self.enabled = False
        self.requested = enabled
        self.prelude = deque(maxlen=32)
        self.folder = None
        self.turn_id = None
        self.worker = None
        self.jobs = queue.Queue(maxsize=1024)
        self.dropped = 0
        self.queued_bytes = 0
        self.written_bytes = 0
        self.protect(os.getenv("OPENDIVE_IPC_TOKEN"), os.getenv("OPENROUTER_API_KEY"))

    def protect(self, *values):
        self.secrets = tuple(
            sorted(
                set(self.secrets).union(v for v in values if v), key=len, reverse=True
            )
        )

    def start(self, session_id, enabled):
        self.folder = datetime.now().strftime("%Y%m%d_%H%M%S_") + str(session_id)
        if not SESSION_DIR.fullmatch(self.folder):
            raise ValueError("invalid recording session ID")
        self.created = False
        self.turn_id = None
        self.frames = self.clips = 0
        self.configure(enabled)

    def finish(self):
        self.enabled = False
        self.folder = None
        self.turn_id = None

    def inbound(self, event, model, raw):
        if event != "ping":
            self.submit("ipc.in", (raw, event, model))

    def configure(self, enabled):
        self.requested = enabled
        if not enabled:
            self.prelude.clear()
        self.enabled = bool(enabled and self.folder)
        if self.enabled and not self.created:
            if not self.worker:
                self.worker = threading.Thread(
                    target=self._run, name="opendive-recorder", daemon=True
                )
                self.worker.start()
            self.created = True
            while self.prelude:
                self._enqueue(self.prelude.popleft(), None)
            self.event("recorder.start", folder=self.folder)

    def event(self, event, **payload):
        self.submit(event, payload)

    def submit(self, event, payload, media=None):
        if not self.enabled and not (
            self.requested and not self.folder and event in ("ipc.in", "ipc.out")
        ):
            return
        row = {
            "ts": time.time_ns() // 1_000_000,
            "mono_ms": time.monotonic_ns() // 1_000_000,
            "event": event,
            "turn_id": self.turn_id,
            "payload": payload,
        }
        if not self.enabled:
            self.prelude.append(row)
            return
        self._enqueue(row, media)

    def _enqueue(self, row, media):
        size = len(media[1]) if media else 0
        if self.dropped:
            row["dropped_before"] = self.dropped
        try:
            if self.queued_bytes - self.written_bytes + size > MAX_PENDING_BYTES:
                raise queue.Full
            self.jobs.put_nowait((self.folder, row, media, size))
            self.queued_bytes += size
            self.dropped = 0
        except queue.Full:
            self.dropped += 1
            if self.dropped == 1:
                LOG.warning("recorder.overload dropping events")

    def frame(self, meta, raw):
        if not self.enabled:
            return
        self.frames += 1
        base = f"frames/{self.frames:04d}_{meta.trigger}_{meta.frame_id}"
        path = base + (".jpg" if meta.mime_type == "image/jpeg" else ".webp")
        self.submit(
            "frame.saved",
            {
                "frame_id": meta.frame_id,
                "path": path,
                "meta_path": base + ".meta.json",
                "settle_ms": meta.settle_ms,
                "settled": meta.settled,
                "timing": meta.timing,
                "batch_id": meta.batch_id,
                "observation_id": meta.observation_id,
            },
            (meta, raw),
        )

    def clip(self, raw, kind, **details):
        if not self.enabled:
            return None
        self.clips += 1
        path = f"audio/{self.clips:04d}_{kind}.wav"
        self.submit(
            "vad.end" if kind == "user" else "tts.audio",
            {"path": path, "kind": kind, **details},
            (None, raw),
        )
        return path

    def _run(self):
        files = Files()
        current = None
        try:
            while True:
                job = self.jobs.get()
                if job is None:
                    self.jobs.task_done()
                    break
                folder, row, media, size = job
                try:
                    if current != folder:
                        current = folder
                        files.start(self.root, folder, self.keep)
                    files.write(row, media, self.secrets)
                except Exception as exc:  # noqa: BLE001 - diagnostics must not stop the session
                    LOG.warning("recorder.failure type=%s", type(exc).__name__)
                finally:
                    self.written_bytes += size
                    self.jobs.task_done()
                    del job, row, media
        finally:
            files.close()

    async def flush(self):
        if self.worker:
            await asyncio.to_thread(self.jobs.join)

    async def close(self):
        self.enabled = False
        if self.worker:
            await asyncio.to_thread(self.jobs.put, None)
            await asyncio.to_thread(self.worker.join)
            self.worker = None

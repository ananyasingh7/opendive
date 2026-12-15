"""One local model per process. Anonymous pipes carry raw in-memory audio only."""

import json
import os
import re
import struct
import sys

# Reserved lengths carry only a safe diagnostic category, never exception
# text (which can include paths, transcripts or other private input).
ERRORS = {
    0xFFFFFFFF: "model unavailable",
    0xFFFFFFFE: "model files missing or incomplete",
    0xFFFFFFFD: "missing runtime dependency",
    0xFFFFFFFC: "model initialization or inference failed",
}

WHISPER = "mlx-community/whisper-large-v3-turbo"
KOKORO = "mlx-community/Kokoro-82M-bf16"
COMMAND_PROMPT = (
    "Mac apps: Calendar, Messages, iMessage, Safari, Notes. "
    "Open the Calendar app. Set an event. "
    "Create an event. Send a message."
)


def clauses(text):
    # Split at natural boundaries only. Keep short fragments and numbers together.
    start = 0
    for match in re.finditer(r"[,;:—]\s+", text):
        if match.end() - start >= 12 and len(text) - match.end() >= 10:
            yield text[start : match.end()].strip()
            start = match.end()
    yield text[start:].strip()


def load(kind, voice):
    import numpy as np

    def samples(data):
        return np.frombuffer(data, dtype="<i2").astype(np.float32) / 32768

    if kind == "vad":
        import torch
        from silero_vad import load_silero_vad

        torch.set_num_threads(1)
        model = load_silero_vad()

        def detect(data):
            if not data:
                model.reset_states()
                return b""
            return struct.pack(
                "!f", model(torch.from_numpy(samples(data)), 16000).item()
            )

        # Exercise TorchScript's profiling and optimized paths, then clear history.
        for _ in range(4):
            detect(bytes(1024))
        detect(b"")
        return detect
    if kind == "stt":
        import mlx.core as mx
        from mlx_whisper.transcribe import ModelHolder, transcribe

        ModelHolder.get_model(WHISPER, mx.float16)

        def recognize(data):
            return (
                transcribe(
                    samples(data),
                    path_or_hf_repo=WHISPER,
                    verbose=None,
                    initial_prompt=COMMAND_PROMPT,
                )["text"]
                .strip()
                .encode()
            )

        # Avoid lengthy fallback sampling on silence during initialization.
        transcribe(
            samples(bytes(16000)),
            path_or_hf_repo=WHISPER,
            verbose=None,
            temperature=0.0,
            sample_len=4,
        )
        return recognize
    from mlx_audio.tts.utils import load_model

    model = load_model(KOKORO)

    def speak(data):
        preset, text = json.loads(data)
        for part in clauses(text):
            for result in model.generate(text=part, voice=preset, lang_code=preset[0]):
                if result.sample_rate != 24000:
                    raise ValueError("unexpected sample rate")
                data = np.asarray(result.audio, dtype="<f4").tobytes()
                if data:
                    yield data

    # Warm silently. Nothing from this generator reaches the output pipe.
    for _ in speak(json.dumps([voice, "Ready."])):
        pass
    return speak


def main():
    pipe = os.fdopen(os.dup(1), "wb")
    os.dup2(2, 1)

    def reply(data):
        pipe.write(struct.pack("!I", len(data)))
        pipe.write(data)
        pipe.flush()

    try:
        process = load(*sys.argv[1:])
        reply(b"ready")
        while header := sys.stdin.buffer.read(4):
            size = struct.unpack("!I", header)[0]
            result = process(sys.stdin.buffer.read(size))
            if sys.argv[1] == "tts":
                for chunk in result:
                    reply(chunk)
                reply(b"")  # TTS only: end of synthesis, even on empty output.
            else:
                reply(result)
    except Exception as exc:  # noqa: BLE001 - isolate native library errors at process boundary
        if isinstance(exc, ImportError):
            code = 0xFFFFFFFD
        elif isinstance(exc, FileNotFoundError) or type(exc).__name__ in {
            "LocalEntryNotFoundError",
            "IncompleteSnapshotError",
            "OfflineModeIsEnabled",
        }:
            code = 0xFFFFFFFE
        else:
            code = 0xFFFFFFFC
        pipe.write(struct.pack("!I", code))
        pipe.flush()
        print(type(exc).__name__, file=sys.stderr)


if __name__ == "__main__":
    main()

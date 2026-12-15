"""Tiny paid smoke through the production Router. No native actions."""

import argparse
import asyncio
import json
import subprocess
import tempfile
from pathlib import Path
from uuid import uuid4

from benchmarks.fixtures import fixture
from opendive_daemon.harness import PROFILES, Context, Router
from opendive_daemon.protocol import Settings
from opendive_daemon.recorder import Recorder


async def run(key, root):
    cfg = Settings(openrouter_api_key=key)
    router = Router()
    rec = router.recorder = Recorder(root=root)
    rec.protect(key)
    rec.start(uuid4(), True)
    try:
        router.warm()
        await router.warmup
        for speed in ["reference", "reference", "normal", "fastest"]:
            cfg.speed = "normal" if speed == "reference" else speed
            p = PROFILES[cfg.speed]
            w, q = (1440, 80) if speed == "reference" else (p.edge, p.quality)
            goal, frame, _ = fixture(width=w, q=q)
            ctx = Context()
            await ctx.add(goal, frame)
            async for kind, _ in router.stream(cfg, ctx.messages(cfg, {})):
                pass
            if router.totals.session_cost_usd >= 0.003:
                break
    finally:
        await router.close()
        await rec.close()
    for line in (Path(root) / "latest-daemon/daemon.jsonl").read_text().splitlines():
        row = json.loads(line)
        if row["event"] == "llm.request":
            n = row["payload"]["request_bytes"]
        if row["event"] == "llm.response":
            p = row["payload"]
            print(
                json.dumps(
                    {
                        "bytes": n,
                        **{
                            k: p.get(k)
                            for k in (
                                "http_reused",
                                "drained",
                                "ttft_ms",
                                "tool_ms",
                                "elapsed_ms",
                                "cost_usd",
                            )
                        },
                        "tokens": p["usage"].get("prompt_tokens"),
                    }
                )
            )


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--live", action="store_true", required=True)
    parser.parse_args()
    key = subprocess.check_output(
        ["security", "find-generic-password", "-s", "com.opendive.openrouter", "-w"],
        text=True,
    ).strip()
    with tempfile.TemporaryDirectory(dir=Path(__file__).parent) as root:
        asyncio.run(run(key, root))

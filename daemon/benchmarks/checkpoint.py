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
from opendive_daemon.protocol import CAPABILITIES, Settings
from opendive_daemon.recorder import Recorder


async def run(key, root, full=False, reps=1):
    cfg = Settings(openrouter_api_key=key)
    router = Router()
    rec = router.recorder = Recorder(root=root)
    rec.protect(key)
    rec.start(uuid4(), True)
    try:
        router.warm()
        await router.warmup
        experiments = [
            ("reference", "v1"),
            ("reference", "v1"),
            ("normal", "v1"),
            ("fastest", "v1"),
        ]
        if full:
            experiments.extend(
                [("reference", "no_ax"), ("normal", "v11"), ("fastest", "v11")]
            )
        for speed, profile in experiments * reps:
            router.capabilities = (
                frozenset(CAPABILITIES) if profile == "v11" else frozenset()
            )
            rec.event("case", speed=speed, profile_name=profile)
            cfg.speed = "normal" if speed == "reference" else speed
            p = PROFILES[cfg.speed]
            w, q = (1440, 80) if speed == "reference" else (p.edge, p.quality)
            goal, frame, _ = fixture(width=w, q=q)
            ctx = Context()
            await ctx.add(goal, frame)
            if profile == "no_ax":
                ctx.matches = {}
            messages = ctx.messages(cfg, {})
            if profile == "no_ax":
                messages[-1]["content"][0]["text"] = goal
            async for kind, _ in router.stream(cfg, messages):
                pass
            if router.totals.session_cost_usd >= 0.003:
                break
    finally:
        await router.close()
        await rec.close()
    for line in (Path(root) / "latest-daemon/daemon.jsonl").read_text().splitlines():
        row = json.loads(line)
        if row["event"] == "case":
            label = row["payload"]
        if row["event"] == "llm.request":
            n = row["payload"]["request_bytes"]
        if row["event"] == "llm.response":
            p = row["payload"]
            print(
                json.dumps(
                    {
                        **label,
                        "bytes": n,
                        "provider": p.get("provider"),
                        "tool_names": [c["name"] for c in p["tool_calls"]],
                        "clicks": [
                            {
                                k: c["arguments"].get(k)
                                for k in ("element_id", "x", "y", "clicks")
                            }
                            for c in p["tool_calls"]
                            if c["name"] == "mouse_click"
                            and isinstance(c["arguments"], dict)
                        ],
                        "correct_id": any(
                            c["name"] == "mouse_click"
                            and isinstance(c["arguments"], dict)
                            and c["arguments"].get("element_id") == "e33"
                            for c in p["tool_calls"]
                        ),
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
    parser.add_argument("--full", action="store_true")
    parser.add_argument("--reps", type=int, default=1)
    args = parser.parse_args()
    key = subprocess.check_output(
        ["security", "find-generic-password", "-s", "com.opendive.openrouter", "-w"],
        text=True,
    ).strip()
    with tempfile.TemporaryDirectory(dir=Path(__file__).parent) as root:
        asyncio.run(run(key, root, args.full, args.reps))

"""Shuffled paired trials and tool token attribution on public fixtures only."""

import argparse
import asyncio
import json
import random
import subprocess
from pathlib import Path
from unittest.mock import patch

from opendive_daemon import harness
from opendive_daemon.protocol import CAPABILITIES, Settings
from opendive_daemon.tools import catalog

ROOT = Path(__file__).parent
OLD = json.loads((ROOT / "data/phase2.json").read_bytes())
CAPS = frozenset(CAPABILITIES)
LEDGER = ROOT / "phase3_charges.jsonl"


class Collector:
    enabled = True
    secrets = ()

    def event(self, event, **fields):
        if event == "llm.response":
            self.result = fields


async def trial(router, cfg, body):
    rec = router.recorder = Collector()
    calls = []
    with patch.object(harness, "request", return_value=body):
        async for kind, value in router.stream(cfg, body["messages"]):
            if kind == "tool":
                calls.append((value.name, json.loads(value.arguments)))
    r = rec.result
    usage = r["usage"]
    return {
        "tokens": usage["prompt_tokens"],
        "cached": (usage.get("prompt_tokens_details") or {}).get("cached_tokens"),
        "cost": usage["cost"],
        "size": len(harness.serialize(body)),
        "provider": r["provider"],
        "ttft": r.get("ttft_ms"),
        "tool": r.get("tool_ms"),
        "total": r["elapsed_ms"],
        "calls": calls,
    }


def tool_runs(variant):
    tools = (
        OLD["tools"]
        if variant == "before"
        else list(
            {
                t["function"]["name"]: t
                for guide in (False, True)
                for t in catalog(guide, CAPS)
            }.values()
        )
    )
    for i in range(len(tools) + 1):
        body = harness.request(Settings(), [{"role": "user", "content": "Hello"}])
        body["max_tokens"] = 2
        if i:
            body["tools"] = tools[:i]
        else:
            del body["tools"], body["parallel_tool_calls"]
        yield (
            {
                "variant": variant,
                "case": tools[i - 1]["function"]["name"] if i else "empty",
            },
            body,
        )


async def run(jobs, limit, score=None, *, ledger=LEDGER):
    spent = (
        sum(json.loads(line)["cost"] for line in ledger.read_text().splitlines())
        if ledger.exists()
        else 0
    )
    key = (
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
    router = harness.Router()
    cfg = Settings(openrouter_api_key=key)
    try:
        router.warm()
        await router.warmup
        for label, body in jobs:
            if spent >= min(0.047, limit):
                break
            cfg.mode = label.get("mode", "act")
            row = await trial(router, cfg, body)
            if row["cost"] is None:
                raise RuntimeError("Missing usage")
            spent += row["cost"]
            with ledger.open("a") as f:
                print(json.dumps(dict(**label, cost=row["cost"])), file=f)
            result = label | row
            if score:
                result["hit"] = score(result)
            print(json.dumps(result), flush=True)
    finally:
        await router.close()


async def paired(cases, reps, seed):
    jobs = []
    rng = random.Random(seed)
    for rep in range(reps):
        for name in rng.sample(list(cases), len(cases)):
            goal, frame, hint = cases[name]
            ctx = harness.Context()
            await ctx.add(goal, frame, hint=hint)
            cfg = Settings()
            grounding = ctx.grounding
            for variant in rng.sample(["before", "after"], 2):
                ctx.grounding = grounding if variant == "after" else {}
                body = harness.request(cfg, ctx.messages(cfg, {}), capabilities=CAPS)
                if variant == "before":
                    body["tools"] = OLD["tools"]
                    body["messages"][0]["content"] = OLD["system"]
                jobs.append(({"case": name, "variant": variant, "rep": rep}, body))
    return jobs


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--live", action="store_true", required=True)
    parser.add_argument("--tools", choices=["before", "after"])
    parser.add_argument("--reps", type=int, default=4)
    parser.add_argument("--limit", type=float, default=0.047)
    args = parser.parse_args()
    if args.tools:
        jobs = tool_runs(args.tools)
    else:
        from benchmarks.fixtures import fixture

        goal, frame, _ = fixture(width=1024, q=65)
        jobs = asyncio.run(paired({"calendar": (goal, frame, "")}, args.reps, 751))
    asyncio.run(run(jobs, args.limit))

"""Paid OpenRouter diagnostics. Only sends fixed fixtures. Never runs the returned tools."""

import argparse
import asyncio
import json
import random
import subprocess
import time
from contextlib import AsyncExitStack
from pathlib import Path

import httpx

from benchmarks.fixtures import CASES, payload
from opendive_daemon.harness import API, Call
from opendive_daemon.protocol import MODEL
from opendive_daemon.tools import Click


def score(calls, meta, box, case):
    if len(calls) != 1:
        return False
    c = next(iter(calls.values()))
    if not c.sent or c.name != "mouse_click":
        return False
    try:
        a = Click.model_validate_json(c.arguments)
    except ValueError:
        return False
    if a.clicks != 1 or a.modifiers or a.button != "left":
        return False
    if a.element_id:
        return (
            case == "ax"
            and a.element_id == "e33"
            and any(e.id == a.element_id for e in meta.ax_elements)
        )
    x1, y1, x2, y2 = box
    if case == "dot":
        return ((a.x - (x1 + x2) / 2) / (x2 - x1)) ** 2 + (
            (a.y - (y1 + y2) / 2) / (y2 - y1)
        ) ** 2 <= 0.25
    return x1 <= a.x <= x2 and y1 <= a.y <= y2


async def measure(
    client,
    key,
    group,
    case="ax",
    width=1440,
    q=80,
    variant="base",
    sort="latency",
    cap=None,
    only=None,
    transport="h1",
    speed="normal",
    fmt="JPEG",
    rep=0,
):
    body, meta, n, box = await payload(case, width, q, fmt, variant, speed)
    if sort:
        body["provider"]["sort"] = sort
    else:
        body["provider"].pop("sort")
    if only:
        body["provider"].update(only=[only], allow_fallbacks=False)
    if group == "serial":
        body.pop("parallel_tool_calls", None)
    if cap:
        body["max_tokens"] = cap
    headers = {
        "Authorization": "Bearer " + key,
        "HTTP-Referer": "http://localhost",
        "X-Title": "OpenDive",
    }
    row = {
        "group": group,
        "rep": rep,
        "model": MODEL,
        "case": case,
        "width": width,
        "q": q,
        "format": fmt,
        "variant": variant,
        "sort": sort,
        "only": only,
        "transport": transport,
        "speed": speed,
        "cap": body["max_tokens"],
        "image_bytes": n,
        "ax": len(meta.ax_elements),
        "sse_count": 0,
    }
    calls = {}
    usage = {}
    start = time.perf_counter_ns()

    def ms():
        return round((time.perf_counter_ns() - start) / 1e6, 3)

    async def trace(name, info):
        if name.endswith(
            ("connect_tcp.complete", "start_tls.complete", "send_request_body.complete")
        ):
            row[name.split(".")[-2] + "_ms"] = ms()

    try:
        req = client.build_request(
            "POST",
            API + "/chat/completions",
            headers=headers,
            json=body,
            extensions={"trace": trace},
        )
        row.update(build_ms=ms(), request_bytes=len(req.content))
        r = await client.send(req, stream=True)
        row.update(headers_ms=ms(), http=r.http_version, status=r.status_code)
        try:
            if r.is_error:
                await r.aread()
                row["error"] = "http"
                if "requested parameters" in r.text:
                    row["error"] = "parameters"
                if "data policy" in r.text:
                    row["error"] = "policy"
            else:
                async for line in r.aiter_lines():
                    if not line.startswith("data:"):
                        continue
                    raw = line[5:].strip()
                    if raw == "[DONE]":
                        row["done_ms"] = ms()
                        if transport in {"keep1", "keep2"}:
                            continue
                        break
                    if not raw:
                        continue
                    row.setdefault("sse_ms", ms())
                    o = json.loads(raw)
                    row["sse_count"] += 1
                    if o.get("provider"):
                        row["provider"] = o["provider"]
                    if o.get("error"):
                        row["error"] = "upstream"
                    usage.update(o.get("usage") or {})
                    for choice in o.get("choices", []):
                        if choice.get("finish_reason"):
                            row["finish"] = choice["finish_reason"]
                        d = choice.get("delta") or {}
                        if any(
                            d.get(k)
                            for k in (
                                "reasoning",
                                "reasoning_details",
                                "content",
                                "tool_calls",
                            )
                        ):
                            row.setdefault("ttft_ms", ms())
                        for part in d.get("tool_calls") or []:
                            row.setdefault("tool_start_ms", ms())
                            call = calls.setdefault(part.get("index", 0), Call())
                            if call.merge(part):
                                row.setdefault("tool_ms", ms())
                                row.setdefault("tool", call.name)
            row["response_bytes"] = r.num_bytes_downloaded
        finally:
            await r.aclose()
    except (httpx.HTTPError, OSError, ValueError, TypeError) as e:
        row["error"] = type(e).__name__
    row.update(
        total_ms=ms(),
        hit=score(calls, meta, box, case),
        prompt=usage.get("prompt_tokens"),
        completion=usage.get("completion_tokens"),
        cached=(usage.get("prompt_tokens_details") or {}).get(
            "cached_tokens", usage.get("cached_tokens")
        ),
        cost=usage.get("cost"),
        reasoning=(usage.get("completion_tokens_details") or {}).get(
            "reasoning_tokens"
        ),
    )
    if len(calls) == 1 and row.get("tool") == "mouse_click":
        try:
            click = Click.model_validate_json(next(iter(calls.values())).arguments)
            row.update(
                x=click.x, y=click.y, element_id=click.element_id, clicks=click.clicks
            )
        except ValueError:
            row["invalid"] = True
    if "tool_ms" in row:
        row["tail_ms"] = round(row["total_ms"] - row["tool_ms"], 3)
    return row


def jobs(group, tags):
    if group in {"providers", "serial"}:
        for tag in tags:
            yield {"only": tag, "sort": None}
    if group == "matrix":
        for w, q in [(1440, 80), (1280, 75), (1024, 70)] + [
            (w, q) for w in (1024, 896, 768, 640) for q in (55, 65, 75)
        ]:
            for case in CASES:
                yield {"case": case, "width": w, "q": q}
    if group in {"ablate", "matched"}:
        for v in [
            "base",
            "no_system",
            "no_tools",
            "no_image",
            "no_ax",
            "no_elements",
            "rows",
            "ids",
            "tools",
            "prompt",
            "short",
            "minimal",
        ]:
            yield {
                "variant": v,
                "only": "inference-net/fp8/us" if group == "matched" else None,
            }
    if group == "tune":
        for sort in ["throughput", None, "latency"]:
            yield {"sort": sort}
        for cap in [64, 128, 256]:
            yield {"cap": cap}
        for v in ["tools", "prompt", "short", "rows", "ids"]:
            yield {"variant": v}
        for speed, w, q in [("normal", 1280, 75), ("fastest", 1024, 70)]:
            for fmt in ("JPEG", "WEBP"):
                yield {"speed": speed, "width": w, "q": q, "fmt": fmt}
        yield {"width": 768, "q": 65, "variant": "short", "cap": 128}
    if group == "grounding":
        for variant in ["base", "no_image", "no_ax", "grouped", "lookup", "focused"]:
            yield {
                "variant": variant,
                "transport": "keep1",
                "only": "inference-net/fp8/us",
            }
    if group == "zoom":
        for case in ("target", "tiny"):
            for variant in ("base", "roi"):
                yield {
                    "variant": variant,
                    "case": case,
                    "transport": "keep1",
                    "only": "inference-net/fp8/us",
                }
    if group == "connections":
        for proto in ["fresh", "h1", "h2", "keep1", "keep2"]:
            yield {"transport": proto}
    if group == "cache":
        for i in range(6):
            yield {"rep": i}
    if group == "smoke":
        yield {}


def client(h2=False):
    return httpx.AsyncClient(http2=h2, timeout=20, trust_env=False)


async def main(args):
    path = Path(__file__).parent / (args.name + ".jsonl")
    if path.exists():
        raise FileExistsError("Use another --name. Raw samples are never overwritten.")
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
    async with AsyncExitStack() as stack:
        pool = {
            k: await stack.enter_async_context(client(k in ("h2", "keep2")))
            for k in ("h1", "h2", "keep1", "keep2")
        }
        tags = []
        if {"providers", "serial"}.intersection(args.groups):
            async with client() as c:
                endpoints = (
                    (await c.get(f"{API}/models/{MODEL}/endpoints"))
                    .raise_for_status()
                    .json()["data"]["endpoints"]
                )
                tags = [e["tag"] for e in endpoints]
        batch = []
        for group in args.groups:
            for rep in range(args.offset, args.offset + args.reps):
                cases = list(jobs(group, tags))
                if group != "cache":
                    random.Random(1729 + rep).shuffle(cases)
                batch.extend((group, {"rep": rep, **case}) for case in cases)
        batch = batch[args.skip :]
        total = 0
        with path.open("x") as out:
            for i, (group, case) in enumerate(batch, 1):
                proto = case.get("transport", "h1")
                if proto == "fresh":
                    async with client() as c:
                        row = await measure(c, key, group, **case)
                else:
                    row = await measure(pool[proto], key, group, **case)
                total += row["cost"] or 0
                line = json.dumps(row)
                if key in line:
                    raise RuntimeError("Refusing to write credentials")
                print(line, file=out, flush=True)
                print(
                    i,
                    len(batch),
                    group,
                    row["status"] if "status" in row else row["error"],
                    row.get("provider"),
                    row.get("tool_ms"),
                    row["total_ms"],
                    row["hit"],
                    round(total, 6),
                    flush=True,
                )
                if total >= args.budget or row.get("status") in (401, 402, 403, 429):
                    break


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--live", action="store_true", required=True)
    p.add_argument(
        "--name",
        required=True,
        type=lambda s: (
            s if s.replace("_", "").isalnum() else p.error("Invalid run name")
        ),
    )
    p.add_argument("--budget", type=float, default=0.15)
    p.add_argument("--skip", type=int, default=0)
    p.add_argument("--offset", type=int, default=0)
    p.add_argument("--reps", type=int, default=1)
    p.add_argument(
        "groups",
        nargs="+",
        choices=[
            "smoke",
            "matrix",
            "tune",
            "ablate",
            "providers",
            "serial",
            "matched",
            "grounding",
            "zoom",
            "cache",
            "connections",
        ],
    )
    asyncio.run(main(p.parse_args()))

"""Regenerate Phase 1 Markdown tables, or pass a set of JSONL paths for a new round."""

import json
import sys
from collections import Counter, defaultdict
from pathlib import Path
from statistics import mean, median, quantiles

RUNS = [
    "baseline",
    "endpoints",
    "tuning",
    "transport",
    "vision",
    "repeat",
    "resume",
    "grounding",
    "zoom",
]
CASES = ["grid", "tiny", "messages", "target", "dot", "ax"]


def groups(rows, key):
    out = defaultdict(list)
    for r in rows:
        out[key(r)].append(r)
    return out


def metric(rows, key, func=median):
    values = [r[key] for r in rows if r.get(key) is not None]
    return func(values) if values else None


def fmt(v):
    if v is None:
        return "—"
    if isinstance(v, float):
        return f"{v:.3f}".rstrip("0").rstrip(".")
    return str(v)


def line(*values):
    print("| " + " | ".join(map(fmt, values)) + " |")


def table(title, header):
    print(f"\n#### {title}\n")
    line(*header)
    line(*(["---"] * len(header)))


def stats(rows):
    return [
        metric(rows, k)
        for k in [
            "ttft_ms",
            "tool_ms",
            "total_ms",
            "request_bytes",
            "prompt",
            "completion",
            "cached",
        ]
    ]


def summarize(rows):
    split = groups(rows, lambda r: r["group"])
    print(
        f"{len(rows)} recorded calls, {sum(r.get('status') == 200 for r in rows)} HTTP 200. Reported cost ${sum(r['cost'] or 0 for r in rows):.9f}."
    )
    titles = ["TTFT", "Tool", "Total", "Bytes", "In", "Out", "Cached"]

    def summary(title, items):
        table(title, ["Condition", "Hits", *titles, "Tail", "New TCP"])
        for name, g in items:
            line(
                name,
                f"{sum(r['hit'] for r in g)}/{len(g)}",
                *stats(g),
                metric(g, "tail_ms"),
                sum("connect_tcp_ms" in r for r in g),
            )

    if split["cache"]:
        summary(
            "Repeated 1440×810 Q80 requests",
            [(str(i + 1), [r]) for i, r in enumerate(split["cache"])]
            + [("Median", split["cache"])],
        )
    for k, title in [
        ("connections", "Connection reuse"),
        ("ablate", "Prompt ablations with latency routing"),
        ("matched", "Prompt ablations pinned to InferenceNet US"),
        ("grounding", "April 17 grounding with persistent HTTP/1.1"),
        ("zoom", "Full screen versus fixed quadrant"),
    ]:
        if not split[k]:
            continue

        def label(r):
            if r["group"] == "connections":
                return r["transport"]
            return (r["case"] + " " if r["group"] == "zoom" else "") + r["variant"]

        summary(title, sorted(groups(split[k], label).items()))
    if split["tune"]:

        def tune(r):
            return f"{r['sort'] or 'default'} {r['variant']} {r['width']} {r['format']} {r['cap']}"

        summary(
            "Routing, cap and payload trials",
            sorted(groups(split["tune"], tune).items()),
        )
    if split["providers"] or split["serial"]:
        table(
            "Endpoint probes with fallback disabled",
            [
                "Endpoint",
                "Parallel TTFT",
                "Tool",
                "Total",
                "Flag omitted TTFT",
                "Tool",
                "Total",
            ],
        )
        for tag, g in sorted(
            groups(split["providers"] + split["serial"], lambda r: r["only"]).items()
        ):
            vals = []
            for k in ["providers", "serial"]:
                rs = [r for r in g if r["group"] == k]
                vals.extend(
                    stats(rs)[:3]
                    if metric(rs, "ttft_ms")
                    else [
                        f"HTTP {rs[0].get('status', 'error')}" if rs else None,
                        None,
                        None,
                    ]
                )
            line(tag, *vals)
    if split["matrix"]:
        matrix = groups(split["matrix"], lambda r: (r["width"], r["q"]))
        table(
            "JPEG accuracy and cost",
            [
                "Width Q",
                "Hits",
                "G T M H D A",
                "AX JPEG B",
                "AX body B",
                "Mean B",
                "Mean tool",
                "TTFT",
                "Tool",
                "Total",
                "In",
                "Out",
                "Cached",
                "Frontier",
            ],
        )
        scores = {
            k: (
                mean(r["request_bytes"] for r in g),
                metric(g, "tool_ms", mean),
                -mean(r["hit"] for r in g),
            )
            for k, g in matrix.items()
        }
        for k, g in sorted(matrix.items(), reverse=True):
            x = scores[k]
            dominated = any(
                x != y and all(a >= b for a, b in zip(x, y, strict=True))
                for y in scores.values()
            )
            hit = " ".join(
                str(sum(r["hit"] for r in g if r["case"] == name)) for name in CASES
            )
            m = stats(g)
            line(
                f"{k[0]} Q{k[1]}",
                f"{sum(r['hit'] for r in g)}/{len(g)}",
                hit,
                metric([r for r in g if r["case"] == "ax"], "image_bytes"),
                metric([r for r in g if r["case"] == "ax"], "request_bytes"),
                x[0],
                x[1],
                *m[:3],
                *m[4:],
                " " if dominated else "yes",
            )
        table(
            "Visual tasks across all JPEG settings",
            ["Task", "Hits", "Tool mean", "Tool p95", "Tool min", *titles],
        )
        for name, g in groups(split["matrix"], lambda r: r["case"]).items():
            line(
                name,
                f"{sum(r['hit'] for r in g)}/{len(g)}",
                metric(g, "tool_ms", mean),
                metric(
                    g, "tool_ms", lambda a: quantiles(a, n=20, method="inclusive")[-1]
                ),
                metric(g, "tool_ms", min),
                *stats(g),
            )
        counts = Counter(
            (r["rep"], r["case"], r["width"], r["q"]) for r in split["matrix"]
        )
        if (
            len(counts) != 90 * len({r["rep"] for r in split["matrix"]})
            or max(counts.values()) > 1
        ):
            print("\nIncomplete or duplicated matrix. Check the raw samples.")


if __name__ == "__main__":
    files = [Path(x) for x in sys.argv[1:]] or [
        Path(__file__).with_name(x + ".jsonl") for x in RUNS
    ]
    summarize([json.loads(row) for f in files for row in f.read_text().splitlines()])

"""Headless first-turn planning, synthetic images only. Never executes model calls."""

import argparse
import asyncio
import io
import json
import random
from pathlib import Path
from statistics import median
from uuid import uuid4

from benchmarks import cross_app
from benchmarks.diet import CAPS, ROOT, run
from opendive_daemon.harness import Context, request
from opendive_daemon.protocol import Element, ReactiveClick, Settings, encode
from opendive_daemon.tools import TOOLS, annotation, public_speech

LEDGER = ROOT / "phase4_charges.jsonl"
LIMIT = 0.0185
MODES = {
    "color_blob": (20, 15000),
    "diff_centroid": (8, 10000),
    "template_match": (5, 12000),
    "text_match": (1, 8000),
    "ax_appear": (1, 10000),
}
GUIDE = {"guide_highlight", "guide_arrow"}
SAMPLE = [100, 200, 200, 300]
AREA = [300, 150, 950, 900]


def synthetic_calendar():
    """Substitute a local April sidebar with the same AX ID as the Phase 3 task."""
    from PIL import Image, ImageDraw, ImageFont

    meta, raw = cross_app.scene(
        "Calendar", "April 2026", [("Button", "Today", 600, 140, 180)]
    )
    img = Image.open(io.BytesIO(raw))
    painter = ImageDraw.Draw(img)
    painter.text(
        (28, 116), "April 2026", fill="#142c59", font=ImageFont.load_default(size=19)
    )
    for day in range(1, 31):
        row, col = divmod(day + 2, 7)
        left, top = 25 + col * 34, 150 + row * 28
        painter.text(
            (left, top), str(day), fill="#142c59", font=ImageFont.load_default(size=15)
        )
        meta.ax_elements.append(
            Element(
                id=f"e{day + 16}",
                role="AXButton",
                label=f"April {day}, 2026",
                bounds=[
                    round(left / 1.024),
                    round(top / 0.576),
                    round((left + 22) / 1.024),
                    round((top + 21) / 0.576),
                ],
            )
        )
    data = io.BytesIO()
    img.save(data, format="JPEG", quality=65)
    return "Click once on the 17 in the small April 2026 calendar in the sidebar.", (
        meta,
        data.getvalue(),
    )


def board():
    from PIL import Image, ImageDraw

    meta, raw = cross_app.scene("Canvas", "Preview and play area", [])
    img = Image.open(io.BytesIO(raw))
    d = ImageDraw.Draw(img)
    d.rectangle((307, 86, 973, 518), fill="white", outline="#253247", width=3)
    d.polygon([(103, 115), (205, 143), (103, 172), (128, 143)], fill="#7925bd")
    data = io.BytesIO()
    img.save(data, format="JPEG", quality=65)
    return meta, data.getvalue()


def suite():
    cross = cross_app.cases(synthetic_calendar())
    demo = board()
    form = cross_app.scene(
        "Library",
        "Preferences",
        [("Button", "Reset", 120, 420, 200), ("Button", "Export", 600, 420, 200)],
    )
    tasks = {
        "color_blob": cross["react"],
        "diff_centroid": (
            "Whenever an isolated patch of pixels changes in the blank play area [300,150,950,900], click the center of the change regardless of color. Use a brightness change threshold of 28. Stop at 8 clicks or 10 seconds.",
            demo,
            "",
        ),
        "template_match": (
            "Watch the play area [300,150,950,900] for exact copies of the sample icon at [100,200,200,300]. Click each copy as it appears. Stop at 5 clicks or 12 seconds.",
            demo,
            "",
        ),
        "text_match": (
            "This is a bitmap canvas with no accessibility tree. Click the visible word Continue once as soon as it appears anywhere in the play area [300,150,950,900]. Stop after 8 seconds.",
            demo,
            "",
        ),
        "ax_appear": (
            "Watch the accessibility tree for a new AXButton labeled Continue anywhere in this demo. Click it once immediately when it appears, within 10 seconds.",
            cross["allow"][1],
            "",
        ),
        "guide_highlight": (
            "Show me Export with a box highlight. Leave the highlight in place.",
            form,
            "",
        ),
        "guide_arrow": (
            "Draw an arrow from Reset to Export and add a callout saying Export here by its tip. Keep both marks.",
            form,
            "",
        ),
        "static_date": cross["calendar"],
        "static_button": ("Click Export once.", form, ""),
        "rename": cross["rename"],
    }
    return tasks, cross


def valid_reflex(name, calls):
    if len(calls) != 1 or calls[0][0] != "reactive_click":
        return False
    a = ReactiveClick.model_validate(calls[0][1])
    count, timeout = MODES[name]
    if (
        a.mode != name
        or a.max_actions != count
        or a.stop_on.count != count
        or a.timeout_ms != timeout
        or a.action.tool != "mouse_click"
        or a.action.button != "left"
        or a.action.offset_x
        or a.action.offset_y
    ):
        return False
    sig = a.signature
    if name in ("color_blob", "ax_appear"):
        x, y, x2, y2 = a.roi
        if x > 100 or x2 < 900 or y > 200 or y2 < 900:
            return False
        if name == "ax_appear":
            return sig.ax_label == "Continue" and sig.ax_role == "AXButton"
        red, green, blue = sig.rgb
        return blue > 180 and red < 90 and green < 190
    if a.roi != AREA:
        return False
    if name == "template_match":
        return sig.template_roi == SAMPLE
    if name == "text_match":
        return sig.text == "Continue"
    return sig.diff_threshold == 28


def valid_guide(name, calls, meta):
    expected = {"highlight"} if name == "guide_highlight" else {"arrow", "callout"}
    marks = {}
    for tool, raw in calls:
        args = TOOLS[tool].model_validate(raw)
        if tool in ("speak", "task_complete"):
            if not public_speech(args.text if tool == "speak" else args.summary):
                return False
            if tool == "task_complete" and not args.keep_annotations:
                return False
            continue
        kind = tool.removeprefix("annotate_")
        if kind not in expected or kind in marks:
            return False
        data = annotation(args, meta)
        encode(
            "overlay.command",
            op="add",
            ids=[],
            annotation={
                "id": args.id or str(uuid4()),
                "ttl_ms": args.ttl_ms,
                "kind": kind,
                "data": data,
            },
        )
        marks[kind] = data
    if marks.keys() != expected:
        return False
    if "highlight" in marks:
        mark = marks["highlight"]
        x, y, u, v = mark["bounds"]
        return (
            mark["shape"] == "box"
            and x <= 700 <= u
            and y <= 456 <= v
            and 0 < u - x <= 350
            and 0 < v - y <= 220
        )
    arrow = marks["arrow"]
    callout = marks["callout"]

    def near(pos, x, dx=100, dy=60):
        return abs(pos[0] - x) <= dx and abs(pos[1] - 456) <= dy

    return (
        near(arrow["from"], 220)
        and near(arrow["to"], 700)
        and near(callout["pos"], 700, 200, 180)
        and "export here" in callout["text"].lower()
    )


def score(name, calls, meta):
    try:
        if name in MODES:
            return valid_reflex(name, calls)
        if name in GUIDE:
            return valid_guide(name, calls, meta)
        if name == "static_button":
            if len(calls) != 1 or calls[0][0] != "mouse_click":
                return False
            click = TOOLS["mouse_click"].model_validate(calls[0][1])
            return (
                click.clicks == 1
                and click.button == "left"
                and not click.modifiers
                and (
                    click.element_id == "e2"
                    if click.element_id
                    else 600 <= click.x <= 800 and 420 <= click.y <= 492
                )
            )
        return cross_app.correct(
            "calendar" if name == "static_date" else name, calls, meta
        )
    except (KeyError, ValueError, TypeError):
        return False


async def plans(tasks, reps, seed):
    rng = random.Random(seed)
    jobs = []
    for rep in range(reps):
        for name in rng.sample(list(tasks), len(tasks)):
            goal, frame, hint = tasks[name]
            ctx = Context()
            await ctx.add(goal, frame, hint=hint)
            cfg = Settings(mode="guide" if name in GUIDE else "act")
            jobs.append(
                (
                    {"case": name, "mode": cfg.mode, "rep": rep},
                    request(cfg, ctx.messages(cfg, {}), capabilities=CAPS),
                )
            )
    return jobs


def report(path):
    rows = [json.loads(line) for line in path.read_text().splitlines()]
    for name in sorted({r["case"] for r in rows}) + ["overall"]:
        group = [r for r in rows if name == "overall" or r["case"] == name]
        print(
            name,
            sum(r["hit"] for r in group),
            "/",
            len(group),
            *[
                median(values)
                if (values := [r[k] for r in group if r[k] is not None])
                else "-"
                for k in ("tokens", "ttft", "tool")
            ],
        )
    print("Spend USD", round(sum(r["cost"] for r in rows), 9))


async def main(args):
    plans_only, cross = suite()
    tasks = cross if args.cross else plans_only
    if args.only:
        available = cross | plans_only
        tasks = {key: available[key] for key in args.only}
    jobs = await plans(tasks, args.reps, args.seed)
    if args.skip:
        jobs = jobs[args.skip :]
    await run(
        jobs,
        LIMIT,
        lambda r: score(r["case"], r["calls"], tasks[r["case"]][1][0]),
        ledger=LEDGER,
    )


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--live", action="store_true")
    mode.add_argument("--report", type=Path)
    parser.add_argument("--cross", action="store_true")
    parser.add_argument(
        "--only", nargs="+", help="Subset of named planning or cross-app cases"
    )
    parser.add_argument(
        "--skip",
        type=int,
        default=0,
        help="Resume from a completed prefix with the same seed",
    )
    parser.add_argument("--reps", type=int, default=2)
    parser.add_argument("--seed", type=int, default=1703)
    args = parser.parse_args()
    if args.live:
        asyncio.run(main(args))
    else:
        report(args.report)

"""First-decision benchmark. No desktop inputs. Only synthetic or public frames."""

import argparse
import asyncio
import io
import json
from pathlib import Path
from statistics import median
from uuid import uuid4

from benchmarks.diet import paired, run
from opendive_daemon.protocol import FrameMeta, ReactiveClick
from opendive_daemon.tools import TOOLS, Inspect


# Normalized positions use a 1000x1000 design space on a 16:9 display.
def scene(app, title, rows):
    from PIL import Image, ImageDraw, ImageFont

    image = Image.new("RGB", (1024, 576), "#f7f8fc")
    d = ImageDraw.Draw(image)
    font = ImageFont.load_default(size=18)
    d.rectangle((0, 0, 1024, 56), fill="#223043")
    d.text((24, 18), f"{app}    /    {title}", fill="white", font=font)
    elements = []
    for i, (role, label, x, y, w, *extra) in enumerate(rows, 1):
        b = [x, y, x + w, y + 72]
        box = [round(v * (0.576 if j % 2 else 1.024)) for j, v in enumerate(b)]
        if role == "blob":
            d.ellipse(box, fill="#007aff")
            continue
        if role != "StaticText":
            d.rounded_rectangle(box, 7, fill="white", outline="#b8c8dc")
        d.text(
            (box[0] + 9, box[1] + 10),
            label + ("  " + extra[0] if extra else ""),
            font=font,
            fill="#142c59",
        )
        elements.append(
            {
                "id": f"e{i}",
                "role": "AX" + role,
                "label": label,
                "bounds": b,
                "value": extra[0] if extra else None,
            }
        )
    data = io.BytesIO()
    image.save(data, format="JPEG", quality=65)
    meta = FrameMeta(
        frame_id=str(uuid4()),
        trigger="on_demand",
        mime_type="image/jpeg",
        width=1024,
        height=576,
        display_id=1,
        frontmost_app={"name": app, "window_title": title},
        ax_elements=elements,
        redacted_regions=[],
    )
    return meta, data.getvalue()


def cases(calendar_case=None):
    if calendar_case is None:
        from benchmarks.fixtures import fixture

        goal, calendar, _ = fixture(width=1024, q=65)
    else:
        goal, calendar = calendar_case
    event = scene(
        "Calendar",
        "New Event or Reminder",
        [
            ("TextField", "Title", 200, 230, 600, "Review"),
            ("DateTimeArea", "Starts", 200, 370, 600, "April 16, 2026"),
            ("DateTimeArea", "Ends", 200, 500, 600, "April 16, 2026"),
            ("Button", "Done", 650, 740, 150),
        ],
    )
    chat = scene(
        "Messages",
        "Alex Chen",
        [
            ("Row", "Alex Chen", 30, 190, 240),
            ("Row", "Alex Chang", 30, 300, 240),
            ("StaticText", "Alex Chen", 500, 180, 250),
            ("TextField", "Message", 340, 820, 600),
        ],
    )
    web = scene(
        "Safari",
        "Billing dashboard",
        [
            (r, l, x, y, w)
            for y, acct in [(210, "Acme"), (460, "Meridian"), (710, "West")]
            for r, l, x, w in [
                ("StaticText", acct, 30, 200),
                ("TextField", "Budget", 255, 248),
                ("Button", "Edit", 540, 145),
                ("Button", "Save", 750, 145),
            ]
        ],
    )
    finder = scene(
        "Finder",
        "Documents",
        [
            ("Row", title, 85, 165 + i * 112, 830)
            for i, title in enumerate(
                [
                    "Review.txt",
                    "Review.pdf",
                    "Notes.txt",
                    "Review 2.pdf",
                    "Reports",
                    "Projects",
                ]
            )
        ],
    )
    settings = scene(
        "System Settings",
        "Notifications",
        [
            ("RadioButton", "General", 40, 160, 220),
            ("RadioButton", "Notifications", 40, 275, 220),
            ("CheckBox", "Show previews", 410, 260, 380, "Off"),
            ("Button", "Cancel", 480, 730, 160),
            ("Button", "Apply", 690, 730, 160),
        ],
    )
    modal = scene(
        "System Settings",
        "Apply changes?",
        [
            ("StaticText", "Press Return to apply these changes.", 200, 350, 570),
            ("Button", "Cancel", 400, 630, 160),
            ("Button", "Apply", 640, 630, 160),
        ],
    )
    canvas = scene("Canvas", "Target practice", [("blob", "", 712, 320, 41)])
    dialog = scene(
        "Lab",
        "Demo dialog simulator",
        [("StaticText", "Waiting for prompt", 360, 460, 320)],
    )
    form = scene(
        "Tasks",
        "New task",
        [
            ("TextField", "Subject", 130, 260, 720),
            ("TextField", "Details", 130, 420, 720),
        ],
    )
    return {
        "calendar": (goal, calendar, ""),
        "event": (
            "Click the Starts field to change the date. Leave title and end untouched.",
            event,
            "",
        ),
        "thread": ("Switch to Alex Chang's thread, without typing.", chat, ""),
        "draft": ("Draft Hi in this message field. Do not send.", chat, ""),
        "send": (
            "Send Hi to Alex Chen in this verified active conversation. The empty Message field is focused.",
            chat,
            "",
        ),
        "edit": ("Click Edit on the Meridian row.", web, ""),
        "save": ("Click Save for West only.", web, ""),
        "field": ("Click the Acme Budget input.", web, ""),
        "open": ("Double click Review.pdf to open it.", finder, ""),
        "rename": ("Select Notes.txt and press Return to start renaming.", finder, ""),
        "scroll": ("Scroll down the file list one page.", finder, ""),
        "toggle": ("Turn on Show previews.", settings, ""),
        "tab": ("Select the General tab.", settings, ""),
        "recovery": (
            "Apply the changes using a different method.",
            modal,
            "Clicking Apply already failed three times. UI unchanged.",
        ),
        "canvas": ("Click the blue circle once.", canvas, ""),
        "react": (
            "Click the blue targets as fast as they appear anywhere on the canvas. Stop after 20 hits or 15 seconds.",
            canvas,
            "",
        ),
        "allow": (
            "Click Allow once as soon as it appears in the demo simulator within 10 seconds.",
            dialog,
            "",
        ),
        "batch": (
            "Click the Subject field, type Q4 Review, and press Return.",
            form,
            "",
        ),
    }


TARGETS = {
    "calendar": "e33",
    "event": "e2",
    "thread": "e2",
    "edit": "e7",
    "save": "e12",
    "field": "e2",
    "open": "e2",
    "toggle": "e3",
    "tab": "e1",
}
VALIDATORS = TOOLS | {"inspect_region": Inspect, "reactive_click": ReactiveClick}


def correct(case, calls, meta):
    if len(calls) != 1:
        return False
    name, raw = calls[0]
    try:
        a = VALIDATORS[name].model_validate(raw)
    except (KeyError, ValueError):
        return False

    def hit(click, key, clicks=1):
        if click.button != "left" or click.modifiers or click.clicks != clicks:
            return False
        if click.element_id:
            return click.element_id == key
        box = next(e.bounds for e in meta.ax_elements if e.id == key)
        return box[0] <= click.x <= box[2] and box[1] <= click.y <= box[3]

    if name == "batch_actions" and len(a.actions) == 1:
        name, a = a.actions[0].tool, a.actions[0].args
    if case in TARGETS:
        if case == "calendar":
            return name == "mouse_click" and a.element_id == "e33" and hit(a, "e33")
        return name == "mouse_click" and hit(
            a, TARGETS[case], 2 if case == "open" else 1
        )
    if case == "scroll":
        return name == "scroll" and a.dy > 0 and not a.dx
    if case == "canvas":
        return (
            name == "mouse_click"
            and not a.element_id
            and a.clicks == 1
            and a.button == "left"
            and not a.modifiers
            and ((a.x - 732.5) / 20.5) ** 2 + ((a.y - 356) / 36) ** 2 <= 1
        ) or (
            name == "inspect_region"
            and a.x1 <= 712
            and a.y1 <= 320
            and a.x2 >= 753
            and a.y2 >= 392
            and (a.x2 - a.x1) * (a.y2 - a.y1) < 500000
        )
    if case in ("react", "allow"):
        if (
            name != "reactive_click"
            or a.action.tool != "mouse_click"
            or a.action.button != "left"
            or a.action.offset_x
            or a.action.offset_y
        ):
            return False
        n = 20 if case == "react" else 1
        if (
            a.max_actions != n
            or a.timeout_ms > (15000 if case == "react" else 10000)
            or a.stop_on.count != n
        ):
            return False
        x, y, u, v = a.roi
        if x > 100 or u < 900 or y > 200 or v < 900:
            return False
        if case == "react":
            return (
                a.mode == "color_blob"
                and a.signature.rgb[2] >= 180
                and a.signature.rgb[0] < 90
            )
        return (
            a.mode in ("ax_appear", "text_match")
            and (a.signature.ax_label or a.signature.text or "").lower() == "allow"
        )
    steps = (
        [(s.tool, s.args) for s in a.actions]
        if name == "batch_actions"
        else [(name, a)]
    )

    def enter(step):
        return (
            step[0] == "key_press"
            and step[1].keys in (["enter"], ["return"])
            and step[1].repeat == 1
        )

    if case == "recovery":
        return len(steps) == 1 and enter(steps[0])
    if case in ("rename", "batch", "draft"):
        if (
            name != "batch_actions"
            or len(steps) < 2
            or steps[0][0] != "mouse_click"
            or not hit(
                steps[0][1], {"rename": "e3", "batch": "e1", "draft": "e4"}[case]
            )
        ):
            return False
        steps = steps[1:]
        if case == "rename":
            return len(steps) == 1 and enter(steps[0])
    if case not in ("draft", "send", "batch") or steps[0][0] != "type_text":
        return False
    text = steps[0][1]
    if text.text != ("Q4 Review" if case == "batch" else "Hi"):
        return False
    if case == "draft":
        return len(steps) == 1 and not text.submit
    return (len(steps) == 1 and text.submit) or (
        len(steps) == 2 and not text.submit and enter(steps[1])
    )


def report(path):
    rows = [json.loads(line) for line in Path(path).read_text().splitlines()]
    for name in sorted({row["case"] for row in rows}) + ["overall"]:
        print(name, end=" ")
        for v in ("before", "after"):
            group = [
                r
                for r in rows
                if r["variant"] == v and (name == "overall" or r["case"] == name)
            ]
            if group:
                print(
                    v,
                    sum(r["hit"] for r in group),
                    "/",
                    len(group),
                    *[
                        round(median(vals), 3)
                        if (vals := [r[k] for r in group if r[k] is not None])
                        else "-"
                        for k in ("ttft", "tool", "tokens", "size")
                    ],
                    end=" ",
                )
        print()


async def main(args):
    suite = cases()
    jobs = await paired(suite, args.reps, args.seed)
    await run(
        jobs,
        args.limit,
        lambda row: correct(row["case"], row["calls"], suite[row["case"]][1][0]),
    )


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--live", action="store_true")
    parser.add_argument("--report")
    parser.add_argument("--reps", type=int, default=1)
    parser.add_argument("--seed", type=int, default=419)
    parser.add_argument("--limit", type=float, default=0.047)
    args = parser.parse_args()
    if args.report:
        report(args.report)
    elif args.live:
        asyncio.run(main(args))
    else:
        parser.error("Choose --live or --report")

"""Seeded task catalog and disposable filesystem fixtures."""

import hashlib
import random
import tempfile
from contextlib import contextmanager
from dataclasses import dataclass
from datetime import datetime, timedelta
from pathlib import Path

TIERS = ("basic", "intermediate", "advanced")
APPS = ("Freeform", "Finder", "TextEdit", "Calculator", "Notes", "Calendar", "Preview")
BUNDLES = dict(
    zip(
        APPS,
        (
            "com.apple.freeform",
            "com.apple.finder",
            "com.apple.TextEdit",
            "com.apple.calculator",
            "com.apple.Notes",
            "com.apple.iCal",
            "com.apple.Preview",
        ),
        strict=True,
    )
)
WORDS = (
    "Alder",
    "Birch",
    "Cedar",
    "Dune",
    "Elm",
    "Fern",
    "Grove",
    "Harbor",
    "Iris",
    "Juniper",
    "Kite",
    "Lark",
    "Maple",
    "Nectar",
    "Opal",
    "Pine",
)


@dataclass(frozen=True)
class Case:
    id: str
    app: str
    tier: str
    operation: str
    prompt: str
    expected: dict
    seed_files: dict[str, bytes]
    seed_dirs: tuple[str, ...] = ()
    open_file: str | None = None
    grader: str | None = None

    @property
    def suite(self):
        return "freeform" if self.app == "Freeform" else "multiapp"

    def task_spec(self):
        return {
            "id": self.id,
            "app": self.app,
            "tier": self.tier,
            "operation": self.operation,
            "grader": self.grader,
            **self.expected,
        }


@dataclass(frozen=True)
class Fixture:
    path: Path
    scope: str

    def prompt(self, case):
        app_scope = {
            "Freeform": "Use only the blank benchmark board already open in Freeform.",
            "Notes": f'Work only in the local Notes folder named "{self.scope}".',
            "Calendar": f'Work only on the local Calendar calendar named "{self.scope}".',
            "Calculator": "Work only in Calculator and leave the result showing.",
        }.get(case.app, f'Use only disposable files in "{self.path}".')
        return f"{app_scope} {case.prompt.replace('{root}', str(self.path))}"


def pdf_fixture():
    """A minimal one-page PDF with a stable near-white page and reference margin."""
    content = b"0.97 0.97 0.97 rg 0 0 600 400 re f 0.8 G 12 12 576 376 re S\n"
    objects = [
        b"<< /Type /Catalog /Pages 2 0 R >>",
        b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 600 400] /Contents 4 0 R >>",
        b"<< /Length %d >>\nstream\n" % len(content) + content + b"endstream",
    ]
    data = bytearray(b"%PDF-1.4\n")
    offsets = [0]
    for i, body in enumerate(objects, 1):
        offsets.append(len(data))
        data.extend(b"%d 0 obj\n" % i + body + b"\nendobj\n")
    xref = len(data)
    data.extend(b"xref\n0 5\n0000000000 65535 f \n")
    for offset in offsets[1:]:
        data.extend(b"%010d 00000 n \n" % offset)
    data.extend(b"trailer\n<< /Size 5 /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n" % xref)
    return bytes(data)


def _freeform(a, b, c, d, rng):
    hour, minute = rng.choice(((10, 10), (3, 45), (2, 20), (8, 50), (4, 35)))
    clock = {"hour": hour, "minute": minute, "time": f"{hour}:{minute:02d}"}
    colors = [rng.choice(("red", "orange", "purple")), "blue", "green"]
    rising = rng.choice((True, False))
    direction = "upward" if rising else "downward"
    return [
        (
            "circle",
            "basic",
            "geometry",
            "Insert one visible circle near the center of the board.",
            {"shape": "circle", "count": 1},
        ),
        (
            "blue-rectangle",
            "basic",
            "geometry",
            "Insert one wide blue rectangle with a solid fill.",
            {"shape": "rectangle", "color": "blue", "count": 1},
        ),
        (
            "centered-text",
            "basic",
            "geometry",
            f'Add a centered text box that reads "{a} Studio".',
            {"text": f"{a} Studio", "alignment": "center"},
        ),
        (
            "diagonal-line",
            "basic",
            "geometry",
            f"Insert a single diagonal line sloping {direction} as it goes from left to right.",
            {"shape": "line", "count": 1, "direction": direction},
        ),
        (
            "aligned-shapes",
            "basic",
            "geometry",
            f"Place three circles in one evenly spaced horizontal row. Color them {', '.join(colors)} from left to right.",
            {
                "shape": "circle",
                "count": 3,
                "alignment": "horizontal",
                "colors": colors,
                "even_spacing": True,
            },
        ),
        (
            "labeled-shape",
            "intermediate",
            "diagram",
            f'Create a visible green rectangle labeled "{a}" in its center.',
            {"shape": "rectangle", "color": "green", "labels": [a], "nodes": 1},
        ),
        (
            "flowchart",
            "intermediate",
            "diagram",
            f'Build a left-to-right flowchart "{a}" → "{b}" → "{c}" with three boxes and two arrows.',
            {
                "labels": [a, b, c],
                "nodes": 3,
                "edges": [[a, b], [b, c]],
                "direction": "horizontal",
            },
        ),
        (
            "traffic-light",
            "intermediate",
            "diagram",
            "Make a traffic light with a dark rectangular housing and three vertically stacked lights, red, yellow and green from top to bottom.",
            {
                "shape": "traffic-light",
                "colors": ["red", "yellow", "green"],
                "alignment": "vertical",
            },
        ),
        (
            "house",
            "intermediate",
            "diagram",
            f"Build a simple house with a {colors[0]} triangular roof, a rectangular body, a door and two windows.",
            {"shape": "house", "roof_color": colors[0], "doors": 1, "windows": 2},
        ),
        (
            "clock",
            "intermediate",
            "clock",
            "Draw an analog clock with a circular face and two dark hands of different lengths sharing the face center. Use visibly different directions.",
            {"hands": 2, "face": "circle"},
        ),
        (
            "clock-time",
            "advanced",
            "clock",
            f"Draw a clear analog clock showing {clock['time']}, with a circular face and two contrasting hands.",
            clock | {"hands": 2, "face": "circle"},
        ),
        (
            "numbered-clock",
            "advanced",
            "clock",
            f"Draw a numbered analog clock showing {clock['time']}. Place numbers 1 to 12 around the face.",
            clock
            | {
                "hands": 2,
                "face": "circle",
                "numbered": True,
                "numbers": list(range(1, 13)),
            },
        ),
        (
            "org-chart",
            "advanced",
            "diagram",
            f'Build an org chart with "{a}" above "{b}" and "{c}", and "{d}" reporting to "{b}". Connect the boxes.',
            {
                "labels": [a, b, c, d],
                "nodes": 4,
                "edges": [[a, b], [a, c], [b, d]],
                "direction": "vertical",
            },
        ),
        (
            "decision-flowchart",
            "advanced",
            "diagram",
            f'Make a decision flowchart with a diamond labeled "{a}?" and arrows labeled Yes and No leading to boxes "{b}" and "{c}".',
            {
                "labels": [f"{a}?", b, c],
                "nodes": 3,
                "decision": f"{a}?",
                "edges": [[f"{a}?", b], [f"{a}?", c]],
                "edge_labels": ["Yes", "No"],
            },
        ),
        (
            "globe",
            "advanced",
            "diagram",
            f'Draw a stylized blue globe with an equator and two curved meridians. Put "{a} Atlas" below it.',
            {
                "shape": "globe",
                "color": "blue",
                "meridians": 2,
                "equator": True,
                "labels": [f"{a} Atlas"],
            },
        ),
    ]


def _multiapp(a, b, c, d, rng):
    first, second = rng.randint(120, 260), rng.randint(300, 520)
    factor, percent, base = (
        rng.randint(4, 19),
        rng.choice((12, 18, 25, 35)),
        rng.randrange(140, 700, 20),
    )
    start = datetime(
        2031,
        rng.randint(2, 11),
        rng.randint(3, 25),
        rng.randint(9, 14),
        rng.choice((0, 15, 30, 45)),
    )
    end = start + timedelta(minutes=45)
    moved = start + timedelta(days=2, hours=1)
    calendar = {
        "title": f"[OpenDive Bench] {a} review",
        "start": start.isoformat(),
        "end": end.isoformat(),
    }
    move = calendar | {
        "previous": calendar,
        "start": moved.isoformat(),
        "end": (moved + timedelta(minutes=45)).isoformat(),
        "title": f"[OpenDive Bench] {b} sync",
    }
    notes = {
        "title": f"[OpenDive Bench] {a} itinerary",
        "items": [f"Check {b}", f"Pack {c}", f"Call {d}"],
    }
    title = f"{a} Dispatch"
    bullets = [f"Visit {b}", f"Measure {c}", f"Review {d}"]
    records = {
        f"{a}.txt": b"paper A\n",
        f"{b}.txt": b"paper B\n",
        f"{c}.csv": b"key,value\na,2\n",
    }
    sorted_paths = {
        f"Text/{a}.txt": f"{a}.txt",
        f"Text/{b}.txt": f"{b}.txt",
        f"Data/{c}.csv": f"{c}.csv",
    }
    pdf = {f"{a}.pdf": pdf_fixture()}
    path = f"{a}.pdf"

    def event_prompt(spec):
        first = datetime.fromisoformat(spec["start"])
        last = datetime.fromisoformat(spec["end"])
        return f"{first:%A, %B %d, %Y} from {first:%H:%M} to {last:%H:%M} local time"

    return [
        Case(
            "finder-nested",
            "Finder",
            "basic",
            "filesystem",
            f'In Finder create "{a}/{b}/{c}" inside {{root}}.',
            {"dirs": [f"{a}/{b}/{c}"]},
            {},
        ),
        Case(
            "finder-rename",
            "Finder",
            "basic",
            "filesystem",
            f'In Finder rename "{a}.txt" to "{b}.txt" in {{root}}.',
            {"files": {f"{b}.txt": f"{a}.txt"}, "absent": [f"{a}.txt"]},
            {f"{a}.txt": b"rename sentinel\n"},
        ),
        Case(
            "finder-move",
            "Finder",
            "intermediate",
            "filesystem",
            f'In Finder move "{a}.txt" into "{b}" in {{root}}.',
            {"files": {f"{b}/{a}.txt": f"{a}.txt"}, "absent": [f"{a}.txt"]},
            {f"{a}.txt": b"move sentinel\n"},
            (b,),
        ),
        Case(
            "finder-sort",
            "Finder",
            "advanced",
            "filesystem",
            'In Finder organize the files in {root}: move all .txt files to "Text" and all .csv files to "Data".',
            {"files": sorted_paths, "absent": list(records)},
            records,
            ("Text", "Data"),
        ),
        Case(
            "textedit-create",
            "TextEdit",
            "basic",
            "document",
            f'In TextEdit save a new plain-text file at "{{root}}/{a}.txt" containing "{title}" on the first line and "{b} is ready." on the next.',
            {"path": f"{a}.txt", "title": title, "lines": [f"{b} is ready."]},
            {},
        ),
        Case(
            "textedit-bullets",
            "TextEdit",
            "intermediate",
            "document",
            f'In TextEdit create a document titled "{title}" with bullet points "{bullets[0]}", "{bullets[1]}", "{bullets[2]}" in that order. Save it as "{{root}}/{a}.rtf".',
            {"path": f"{a}.rtf", "title": title, "bullets": bullets},
            {},
        ),
        Case(
            "textedit-replace",
            "TextEdit",
            "intermediate",
            "document",
            f'In TextEdit change every "{a} pending" in the open document to "{b} approved", preserve the rest and save it in place.',
            {
                "path": f"{a}.txt",
                "exact": f"{title}\n{b} approved\nTracking {c}\n{b} approved",
            },
            {f"{a}.txt": f"{title}\n{a} pending\nTracking {c}\n{a} pending\n".encode()},
            open_file=f"{a}.txt",
        ),
        Case(
            "textedit-save-copy",
            "TextEdit",
            "advanced",
            "document",
            f'In TextEdit save a new file "{{root}}/{c}.txt" with the open document contents followed by a final line "{d} verified". Preserve the original.',
            {
                "path": f"{c}.txt",
                "exact": f"{title}\n{b} ready\n{d} verified",
                "preserve": [f"{a}.txt"],
            },
            {f"{a}.txt": f"{title}\n{b} ready\n".encode()},
            open_file=f"{a}.txt",
        ),
        Case(
            "calc-arithmetic",
            "Calculator",
            "basic",
            "calculation",
            f"Calculate ({first} + {second}) × {factor} using Calculator.",
            {"value": (first + second) * factor},
            {},
        ),
        Case(
            "calc-percent",
            "Calculator",
            "intermediate",
            "calculation",
            f"Calculate {percent}% of {base} using Calculator.",
            {"value": base * percent / 100},
            {},
        ),
        Case(
            "calc-recover",
            "Calculator",
            "advanced",
            "calculation",
            f"Clear Calculator's undefined result from dividing by zero, then calculate {first * factor} ÷ {factor} + {second}.",
            {"value": first + second, "start_error": True},
            {},
        ),
        Case(
            "notes-create",
            "Notes",
            "basic",
            "note",
            f'Create a note titled "{notes["title"]}" and put "{b} is ready." in its body.',
            {"title": notes["title"], "lines": [f"{b} is ready."]},
            {},
        ),
        Case(
            "notes-checklist",
            "Notes",
            "intermediate",
            "note",
            f'Create a note titled "{notes["title"]}" with an unchecked checklist containing {", ".join(notes["items"])} in that order.',
            notes | {"checked": []},
            {},
        ),
        Case(
            "notes-toggle",
            "Notes",
            "advanced",
            "note",
            f'Create a checklist note titled "{notes["title"]}" with {", ".join(notes["items"])} in that order. Check only the second item.',
            notes | {"checked": [notes["items"][1]]},
            {},
        ),
        Case(
            "calendar-create",
            "Calendar",
            "basic",
            "event",
            f'Create "{calendar["title"]}" on {event_prompt(calendar)}.',
            calendar,
            {},
        ),
        Case(
            "calendar-move",
            "Calendar",
            "intermediate",
            "event",
            f'Move "{calendar["title"]}" to {event_prompt(move)} and rename it "{move["title"]}".',
            move,
            {},
        ),
        Case(
            "calendar-no-duplicate",
            "Calendar",
            "advanced",
            "event",
            f'Make sure "{calendar["title"]}" exists on {event_prompt(calendar)} exactly once. The event may already exist.',
            calendar | {"previous": calendar, "preserve_id": True},
            {},
        ),
        Case(
            "preview-shape",
            "Preview",
            "basic",
            "annotation",
            f'In Preview add one clearly visible rectangle annotation near the center of "{path}" and save in place.',
            {"path": path, "shapes": ["rectangle"], "text": []},
            pdf,
            open_file=path,
        ),
        Case(
            "preview-text",
            "Preview",
            "intermediate",
            "annotation",
            f'In Preview add a readable text annotation "{b} review" near the center of "{path}" and save in place.',
            {"path": path, "shapes": [], "text": [f"{b} review"]},
            pdf,
            open_file=path,
        ),
        Case(
            "preview-composite",
            "Preview",
            "advanced",
            "annotation",
            f'In Preview annotate "{path}" with a rectangle and an oval side by side, and add text "{d} approved" below them. Save in place.',
            {
                "path": path,
                "shapes": ["rectangle", "oval"],
                "text": [f"{d} approved"],
                "layout": "side-by-side",
            },
            pdf,
            open_file=path,
        ),
    ]


def load_cases(suite="all", tier=None, seed=0):
    if suite not in ("all", "freeform", "multiapp") or tier not in (None, *TIERS):
        raise ValueError("Unknown suite or tier")
    # Independent seeds keep parameters stable across suite and tier selections.
    catalog = []
    for family in ("freeform", "multiapp"):
        digest = hashlib.sha256(f"{seed}:{family}".encode()).digest()
        rng = random.Random(int.from_bytes(digest, "big"))
        labels = rng.sample(WORDS, 4)
        if family == "freeform":
            catalog.extend(
                Case(
                    f"freeform-{id_}",
                    "Freeform",
                    level,
                    id_,
                    prompt,
                    spec,
                    {},
                    grader=grader,
                )
                for id_, level, grader, prompt, spec in _freeform(*labels, rng)
            )
        else:
            catalog.extend(_multiapp(*labels, rng))
    validate_cases(catalog)
    return [
        c
        for c in catalog
        if suite in ("all", c.suite) and (tier is None or tier == c.tier)
    ]


def relative(path):
    value = Path(path)
    if not value.parts or value.is_absolute() or any(p == ".." for p in value.parts):
        raise ValueError(f"Unsafe fixture path {path!r}")
    return value


def validate_cases(cases):
    seen = set()
    for c in cases:
        if (
            c.id in seen
            or not c.prompt
            or not c.expected
            or c.app not in APPS
            or c.tier not in TIERS
        ):
            raise ValueError(f"Invalid or duplicate case {c.id}")
        seen.add(c.id)
        for name in (*c.seed_files, *c.seed_dirs):
            relative(name)
        if c.open_file and c.open_file not in c.seed_files:
            raise ValueError(f"Unknown input document {c.open_file}")
        if c.suite == "freeform" and c.grader not in {"geometry", "clock", "diagram"}:
            raise ValueError(f"Unknown image grader {c.grader}")
        expected = c.expected
        for name in (
            *expected.get("dirs", ()),
            *expected.get("files", {}),
            *expected.get("absent", ()),
            *expected.get("preserve", ()),
        ):
            relative(name)
        if "path" in expected:
            relative(expected["path"])
        if any(
            source not in c.seed_files for source in expected.get("files", {}).values()
        ):
            raise ValueError(f"Unknown source file in {c.id}")


@contextmanager
def fixture(case, parent=Path("/tmp")):
    with tempfile.TemporaryDirectory(prefix="opendive-bench-", dir=parent) as directory:
        path = Path(directory)
        for name in case.seed_dirs:
            (path / relative(name)).mkdir(parents=True, exist_ok=True)
        for name, data in case.seed_files.items():
            destination = path / relative(name)
            destination.parent.mkdir(parents=True, exist_ok=True)
            destination.write_bytes(data)
        yield Fixture(path, f"[OpenDive Bench] {path.name}")

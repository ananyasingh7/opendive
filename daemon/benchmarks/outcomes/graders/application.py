"""Grade saved documents and scoped app state independently of the planner."""

import importlib
import math
import re
import subprocess
from collections.abc import Mapping
from dataclasses import dataclass, field
from decimal import Decimal, InvalidOperation
from pathlib import Path

from ..cases import relative


class EvidenceUnavailable(RuntimeError):
    """The probe could not distinguish a failed task from missing evidence."""


@dataclass(frozen=True)
class GradeResult:
    score: float
    complete: bool
    checks: dict[str, bool] = field(default_factory=dict)
    details: tuple[str, ...] = ()

    def __post_init__(self):
        if not math.isfinite(self.score) or not 0 <= self.score <= 1:
            raise ValueError("Grade score must be finite and between zero and one")


def grade_checks(checks, *details):
    if not checks:
        raise ValueError("A grader must make at least one check")
    return GradeResult(
        sum(checks.values()) / len(checks), all(checks.values()), checks, tuple(details)
    )


def scoped_path(root, name):
    root = Path(root).resolve(strict=True)
    path = root / relative(name)
    for parent in (path, *path.parents):
        if parent == root:
            break
        if parent.is_symlink():
            raise EvidenceUnavailable(f"Symbolic link in fixture path {name!r}")
    if not path.resolve().is_relative_to(root):
        raise EvidenceUnavailable(f"Path escaped fixture: {name!r}")
    return path


def file_bytes(path, limit=8 * 1024 * 1024):
    if not path.is_file():
        return None
    if path.stat().st_size > limit:
        raise EvidenceUnavailable(f"Artifact exceeds read limit: {path.name}")
    return path.read_bytes()


def finder(case, root, _state):
    expected = case.expected
    checks = {
        f"directory {name}": scoped_path(root, name).is_dir()
        for name in expected.get("dirs", ())
    }
    checks.update(
        {
            f"intact file {name}": file_bytes(scoped_path(root, name))
            == case.seed_files[source]
            for name, source in expected.get("files", {}).items()
        }
    )
    checks.update(
        {
            f"source absent {name}": not scoped_path(root, name).exists()
            for name in expected.get("absent", ())
        }
    )
    return grade_checks(checks)


def text_content(path, raw):
    if path.suffix.casefold() != ".rtf":
        return raw.decode("utf-8-sig", errors="replace"), True
    if not raw.startswith(b"{\\rtf"):
        return "", False
    try:
        converted = subprocess.run(
            ["/usr/bin/textutil", "-convert", "txt", "-stdin", "-stdout"],
            input=raw,
            capture_output=True,
            timeout=10,
            check=True,
        )
    except (FileNotFoundError, subprocess.TimeoutExpired) as exc:
        raise EvidenceUnavailable("RTF converter unavailable") from exc
    except subprocess.CalledProcessError:
        return "", False
    return converted.stdout.decode("utf-8-sig", errors="replace"), True


def _lines(text):
    return [line.strip() for line in text.splitlines() if line.strip()]


def _ordered(expected, observed):
    cursor = iter(observed)
    return all(any(candidate == value for candidate in cursor) for value in expected)


def textedit(case, root, _state):
    expected = case.expected
    path = scoped_path(root, expected["path"])
    raw = file_bytes(path)
    text, valid = text_content(path, raw) if raw is not None else ("", False)
    lines = _lines(text)
    checks = {"saved in requested format": raw is not None and valid}
    if "title" in expected:
        checks["title on first line"] = bool(lines) and lines[0] == expected["title"]
    if "lines" in expected:
        checks["requested body"] = _ordered(expected["lines"], lines[1:])
    if "bullets" in expected:
        bullets = [
            match.group(1).strip()
            for line in lines[1:]
            if (match := re.fullmatch(r"[•●◦▪‣⁃*\-]\s+(.+)", line))
        ]
        # Some TextEdit RTF list exports omit the marker in the plain-text projection.
        if not bullets and raw and (b"\\listtext" in raw or b"\\pntext" in raw):
            bullets = lines[1:]
        checks["ordered bullet formatting"] = _ordered(expected["bullets"], bullets)
    if "exact" in expected:
        checks["exact saved content"] = (
            text.replace("\r\n", "\n").rstrip("\n") == expected["exact"]
        )
    for name in expected.get("preserve", ()):
        checks[f"unchanged original {name}"] = (
            file_bytes(scoped_path(root, name)) == case.seed_files[name]
        )
    return grade_checks(checks)


def _number(text, decimal_separator=".", grouping_separator=","):
    value = str(text).strip().replace("−", "-")
    for sep in (grouping_separator, "\u00a0", "\u202f", " "):
        if sep and sep != decimal_separator:
            value = value.replace(sep, "")
    try:
        result = Decimal(value.replace(decimal_separator, "."))
    except (InvalidOperation, ValueError):
        return None
    return result if result.is_finite() else None


def calculator(case, _root, state):
    if "value" not in state:
        raise EvidenceUnavailable("Calculator AX display was not identified")
    number = _number(
        state["value"],
        state.get("decimal_separator", "."),
        state.get("grouping_separator", ","),
    )
    expect = Decimal(str(case.expected["value"]))
    return grade_checks(
        {
            "AX display value": number is not None
            and abs(number - expect) <= Decimal("1e-8")
        }
    )


def _records(state, key):
    records = state.get(key)
    if not isinstance(records, list) or any(
        not isinstance(row, dict) for row in records
    ):
        raise EvidenceUnavailable(f"Scoped {key} query did not return a record list")
    return records


def notes(case, _root, state):
    expected = case.expected
    records = _records(state, "notes")
    matching = [
        record for record in records if record.get("title") == expected["title"]
    ]
    note = matching[0] if matching else {}
    checks = {
        "requested title exists": bool(matching),
        "one scoped note": len(records) == len(matching) == 1,
    }
    if "lines" in expected:
        body = note.get("text", "")
        checks["requested content"] = isinstance(body, str) and _ordered(
            expected["lines"], _lines(body)
        )
    if "items" in expected:
        items = note.get("checklist")
        if matching and items is None:
            raise EvidenceUnavailable(
                "Notes did not expose checklist structure and checked state"
            )
        items = items or []
        if not isinstance(items, list) or any(
            not isinstance(item, dict) or type(item.get("checked")) is not bool
            for item in items
        ):
            raise EvidenceUnavailable("Notes checklist evidence is incomplete")
        checks["ordered native checklist"] = [
            item.get("text") for item in items
        ] == expected["items"]
        checks["checked items"] = (
            bool(items)
            and [i.get("text") for i in items if i["checked"]] == expected["checked"]
        )
    return grade_checks(checks)


def calendar(case, _root, state):
    expected = case.expected
    records = _records(state, "events")
    matching = [event for event in records if event.get("title") == expected["title"]]
    timed = [
        event
        for event in matching
        if event.get("all_day") is False
        and event.get("start") == expected["start"]
        and event.get("end") == expected["end"]
    ]
    checks = {
        "requested title exists": bool(matching),
        "exact local timed interval": bool(timed),
        "exactly one scoped event": len(records) == len(matching) == 1,
    }
    if "previous" in expected:
        seed_uid = state.get("seed_event_id")
        if not seed_uid:
            raise EvidenceUnavailable("Missing seeded event UID")
        checks["original event identity preserved"] = (
            len(timed) == 1 and timed[0].get("id") == seed_uid
        )
    if "duplicates_outside" in state:
        checks["no same-title event outside scope"] = state["duplicates_outside"] == 0
    return grade_checks(checks, f"{len(matching)} matching events in fixture calendar")


_SHAPES = {
    "square": "rectangle",
    "rectangle": "rectangle",
    "circle": "oval",
    "ellipse": "oval",
    "oval": "oval",
}


def _rect(annotation):
    values = annotation.get("bounds", ())
    if (
        not isinstance(values, (list, tuple))
        or len(values) != 4
        or any(type(v) not in (int, float) or not math.isfinite(v) for v in values)
    ):
        return None
    x, y, width, height = values
    if (
        min(x, y) < 0
        or width < 0.025
        or height < 0.025
        or x + width > 1.01
        or y + height > 1.01
    ):
        return None
    return tuple(values)


def preview(case, root, state):
    spec = case.expected
    raw = file_bytes(scoped_path(root, spec["path"]))
    changed = raw is not None and raw != case.seed_files[spec["path"]]
    checks = {"saved changed PDF": changed}
    if changed and raw.startswith(b"%PDF-") and "annotations" not in state:
        raise EvidenceUnavailable("Saved Preview PDF was not independently inspected")
    annotations = _records(state, "annotations") if "annotations" in state else []
    shapes = {}
    for kind in spec["shapes"]:
        matching = [
            box
            for entry in annotations
            if _SHAPES.get(str(entry.get("kind", "")).lower().strip("/")) == kind
            and (box := _rect(entry)) is not None
        ]
        checks[f"saved visible {kind}"] = len(matching) == 1
        if len(matching) == 1:
            shapes[kind] = matching[0]
    text_boxes = []
    for expected in spec["text"]:
        matching = [
            entry
            for entry in annotations
            if str(entry.get("text", "")).strip() == expected
            and _rect(entry) is not None
        ]
        detected = expected in state.get("ocr", ())
        checks[f"saved visible text {expected}"] = bool(matching) or detected
        if matching:
            text_boxes.append(_rect(matching[0]))
    pixel_change = state.get("changed_pixel_ratio")
    if changed and raw.startswith(b"%PDF-") and pixel_change is None:
        raise EvidenceUnavailable("Missing rendered PDF comparison")
    checks["localized rendered change"] = (
        isinstance(pixel_change, (float, int)) and 0.00005 <= pixel_change < 0.35
    )
    if spec.get("layout") == "side-by-side":
        if len(shapes) == 2:
            left, right = sorted(shapes.values())
            checks["shapes separated and aligned"] = (
                left[0] + left[2] <= right[0] + 0.02
                and abs(left[1] + left[3] / 2 - right[1] - right[3] / 2) <= 0.15
            )
        else:
            checks["shapes separated and aligned"] = False
        # PDF normalized coordinates are bottom-left.
        checks["text below shapes"] = (
            len(shapes) == 2
            and bool(text_boxes)
            and all(
                text_boxes[0][1] + text_boxes[0][3] <= rect[1] + 0.04
                for rect in shapes.values()
            )
        )
    return grade_checks(checks)


def image_adapter(name):
    module = f"{__package__}.{name}"
    try:
        implementation = importlib.import_module(module)
    except ModuleNotFoundError as exc:
        if exc.name != module:
            raise EvidenceUnavailable(
                f"{name} grader dependency unavailable: {exc.name}"
            ) from exc
        raise EvidenceUnavailable(f"{name} image grader is not installed") from exc
    if name == "geometry" and callable(getattr(implementation, "segment", None)):
        return lambda image, spec: _grade_geometry(implementation, image, spec)
    if name == "clock" and callable(getattr(implementation, "grade", None)):
        return lambda image, spec: _grade_clock(implementation, image, spec)
    if name == "diagram" and callable(getattr(implementation, "grade", None)):
        return lambda image, spec: _grade_diagram(implementation, image, spec)
    grader = getattr(implementation, "grade_image", None) or getattr(
        implementation, "grade", None
    )
    if callable(grader):
        return grader
    raise EvidenceUnavailable(f"{name} has no supported image entry point")


def _ocr_boxes(spec, expected=None):
    records = spec.get("ocr")
    if not isinstance(records, list):
        raise EvidenceUnavailable("Final board OCR boxes are unavailable")
    for row in records:
        text = row.get("text")
        if isinstance(text, str):
            # Vision reads the dot grid as stray punctuation ("•Dune Studio"); keep letters, digits and "?".
            text = re.sub(r"^[^\w]+|[^\w?]+$", "", text.strip())
        if (
            not isinstance(text, str)
            or expected is not None
            and text.strip().casefold() != expected.casefold()
        ):
            continue
        box = row.get("bounds", ())
        if len(box) == 4 and all(
            isinstance(v, (float, int)) and math.isfinite(v) for v in box
        ):
            x, y, w, h = box
            if w > 0 and h > 0:
                yield text.strip(), x + w / 2, y + h / 2


def _grade_geometry(geometry, image, spec):
    g = geometry
    result = g.grade(image, spec)
    operation = spec["operation"]
    if operation == "centered-text":
        boxes = list(_ocr_boxes(spec, spec["text"]))
        return grade_checks(
            {
                "exact text appears once": len(boxes) == 1,
                "text is centered": any(
                    abs(x - 0.5) <= 0.14 and abs(y - 0.5) <= 0.14 for _, x, y in boxes
                ),
            }
        )
    extras = {}
    if operation == "diagonal-line":
        extras["line count"] = result.facts.get("lines") == 1
    elif operation == "blue-rectangle":
        extras["rectangle count"] = result.facts.get("boxes") == 1
    elif operation == "aligned-shapes":
        extras["distinct, spaced circles"] = result.check("exact_count").ok
    return _visual_result(result, extra=extras)


def _visual_result(result, *, extra=None, ignore=()):
    selected = [c for c in result.checks if c.name not in ignore]
    checks = {c.name: c.ok for c in selected}
    extra = extra or {}
    checks.update(extra)
    maximum = sum(c.max_points for c in selected) + 15 * len(extra)
    points = sum(c.points for c in selected) + 15 * sum(extra.values())
    score = min(0.49 if result.hard_fail else 1, points / maximum)
    return GradeResult(
        score,
        not result.hard_fail and all(checks.values()),
        checks,
        tuple(result.diagnostics),
    )


def _diamond(region):
    filled = region.filled
    h, w = filled.shape
    if min(h, w) < 18 or not 0.40 <= filled.mean() <= 0.65:
        return False
    # The four side midpoints and center belong to a diamond; the corners do not.
    coords = ((0.07, 0.5), (0.93, 0.5), (0.5, 0.07), (0.5, 0.93), (0.5, 0.5))
    corners = ((0.12, 0.12), (0.12, 0.88), (0.88, 0.12), (0.88, 0.88))
    return all(filled[int(y * h), int(x * w)] for x, y in coords) and not any(
        filled[int(y * h), int(x * w)] for x, y in corners
    )


def _node_regions(g, image, spec, ocr):
    seg = g.segment(image)
    h, w = image.shape[:2]
    boxes = [box.region for box in g.detect_boxes(seg, min_area=0.0008 * w * h)]
    diamonds = [r for r in seg.shapes() if _diamond(r)] if spec.get("decision") else []
    nodes = {}
    for label in spec["labels"]:
        locations = [
            (x * w, y * h) for text, x, y in ocr if text.casefold() == label.casefold()
        ]
        candidates = diamonds if label == spec.get("decision") else boxes
        if len(locations) == 1:
            x, y = locations[0]
            matches = [
                r
                for r in candidates
                if r.bbox[0] < x < r.bbox[2] and r.bbox[1] < y < r.bbox[3]
            ]
            if len(matches) == 1:
                nodes[label] = matches[0]
    return seg, nodes


def _connector_paths(g, seg, nodes):
    import numpy as np

    image = seg.image
    ink = np.linalg.norm(image - seg.background, axis=2) >= 54
    footprint = {}
    for label, node in nodes.items():
        x0, y0, x1, y1 = node.bbox
        ink[y0:y1, x0:x1] &= ~node.filled
        on_node = np.zeros(image.shape[:2], dtype=bool)
        on_node[y0:y1, x0:x1] = node.filled
        padded = np.pad(on_node, 5)
        footprint[label] = any_neighbor = on_node.copy()
        h, w = on_node.shape
        for dy, dx in (
            (0, -5),
            (0, 5),
            (-5, 0),
            (5, 0),
            (-3, -3),
            (3, -3),
            (-3, 3),
            (3, 3),
        ):
            any_neighbor |= padded[5 + dy : 5 + dy + h, 5 + dx : 5 + dx + w]
    for region in g.components(ink, min_area=12):
        ys, xs = np.nonzero(region.mask)
        xs, ys = xs + region.bbox[0], ys + region.bbox[1]
        touching = frozenset(
            label for label, area in footprint.items() if area[ys, xs].any()
        )
        if len(touching) >= 2:
            yield touching, np.column_stack([xs, ys])


def _arrow_at_target(points, origin, target):
    import numpy as np

    direction = np.subtract(target, origin)
    unit = direction / np.linalg.norm(direction)
    across = points @ np.array([-unit[1], unit[0]])
    along = points @ unit
    length = np.ptp(along)
    if length < 12:
        return False
    progress = (along - along.min()) / length

    # A real arrow broadens near the destination compared with the shaft and the opposite end.
    def span(start, end):
        part = across[(progress >= start) & (progress < end)]
        return np.ptp(part) + 1 if part.size else 0

    broad = max(span(0.56, 0.70), span(0.70, 0.84), span(0.84, 1.01))
    shaft = span(0.24, 0.55)
    return broad >= max(5, 1.65 * shaft, 1.25 * span(0, 0.24))


def _grade_graph(g, image, spec, ocr):
    seg, nodes = _node_regions(g, image, spec, ocr)
    locations = {label: node.centroid for label, node in nodes.items()}
    checks = {
        "requested labels inside separate nodes": len({id(r) for r in nodes.values()})
        == len(spec["labels"])
    }
    if spec.get("decision"):
        checks["decision diamond"] = spec["decision"] in nodes
    paths = list(_connector_paths(g, seg, nodes))
    arrows = spec["operation"] != "org-chart"
    h, w = image.shape[:2]
    for index, (source, dest) in enumerate(spec["edges"]):
        if source not in locations or dest not in locations:
            checks[f"connection {source} → {dest}"] = False
            continue
        children = {b for a, b in spec["edges"] if a == source}
        allowed = {source, *children}
        pair = {source, dest}
        candidates = [
            points
            for endpoints, points in paths
            if pair <= endpoints
            and (endpoints == pair or not arrows and endpoints <= allowed)
        ]
        start, end = locations[source], locations[dest]
        checks[f"connection {source} → {dest}"] = bool(candidates)
        if arrows:
            checks[f"arrow toward {dest}"] = any(
                _arrow_at_target(points, start, end) for points in candidates
            )
        if spec.get("direction"):
            axis = 1 if spec["direction"] == "vertical" else 0
            checks[f"ordered {source} → {dest}"] = end[axis] > start[axis]
        if spec.get("edge_labels"):
            import numpy as np

            label = spec["edge_labels"][index]
            matches = [
                (x * w, y * h) for t, x, y in ocr if t.casefold() == label.casefold()
            ]
            limit = 0.075 * min(w, h)
            all_distances = (
                [
                    (float(np.linalg.norm(points - matches[0], axis=1).min()), points)
                    for _, points in paths
                ]
                if len(matches) == 1
                else []
            )
            nearby = [points for distance, points in all_distances if distance <= limit]
            checks[f"{label} labels the path to {dest}"] = len(nearby) == 1 and any(
                nearby[0] is points for points in candidates
            )
    return grade_checks(checks)


def _grade_diagram(diagram, image, spec):
    operation = spec["operation"]
    ocr = list(_ocr_boxes(spec)) if spec.get("labels") else []
    if operation in {"flowchart", "org-chart", "decision-flowchart"}:
        # The companion's generic flowchart scorer only counts links. Check their labeled endpoints here.
        pixels = diagram.g.load_image(image)
        return _grade_graph(diagram.g, pixels, spec, ocr)
    result = diagram.grade(image, spec)
    if operation == "house":
        return _visual_result(
            result,
            extra={
                "exact door count": result.facts.get("doors") == spec["doors"],
                "exact window count": result.facts.get("windows") == spec["windows"],
            },
        )
    if operation == "traffic-light":
        return _visual_result(
            result,
            extra={"vertical stack": result.facts.get("alignment") == "vertical"},
        )
    pixels = diagram.g.load_image(image)
    height, width = pixels.shape[:2]
    label = spec["labels"][0]
    label_locations = [
        (x * width, y * height)
        for text, x, y in ocr
        if text.casefold() == label.casefold()
    ]
    if operation == "labeled-shape":
        _, nodes = _node_regions(diagram.g, pixels, spec, ocr)
        node = nodes.get(label)
        matched = node is not None and diagram.g.color_name(node.color) == spec["color"]
        centered = matched and math.dist(
            label_locations[0], node.centroid
        ) <= 0.14 * max(node.width, node.height)
        return _visual_result(
            result,
            ignore={"label", "centered"},
            extra={
                "exact label inside requested shape": matched,
                "label centered": centered,
            },
        )
    # merge: meridians and parallels split the globe's fill into slices that are still one disc
    circles = diagram.g.detect_circles(diagram.g.segment(pixels), merge=True)
    globe = next(
        (c for c in circles if c.is_circle and c.color_name == spec["color"]), None
    )
    below = (
        globe is not None
        and len(label_locations) == 1
        and any(
            abs(x - globe.cx) <= globe.r
            and globe.cy + globe.r <= y <= globe.cy + 2 * globe.r
            for x, y in label_locations
        )
    )
    return _visual_result(
        result,
        ignore={"label", "detail"},
        extra={
            "exact OCR title below the globe": below,
            "requested equator": bool(result.facts.get("equator")),
            "two meridians": result.facts.get("meridians", 0) >= spec["meridians"],
        },
    )


def _grade_clock(clock, image, spec):
    graded = clock.grade(image, spec)
    required = {"face", "hands", "hub", "lengths", "contrast"}
    if spec.get("time"):
        required.add("angles")
    checks = {c.name: c.ok for c in graded.checks if c.name in required}
    evidence = [c for c in graded.checks if c.name in required]
    numerator = sum(c.points for c in evidence)
    denominator = sum(c.max_points for c in evidence)
    if spec.get("numbered"):
        boxes = list(_ocr_boxes(spec))
        face = graded.facts.get("face")
        positions = set()
        if face:
            h, w = clock.g.load_image(image).shape[:2]
            cx, cy = face["center"]
            for label, x, y in boxes:
                if label in {str(n) for n in spec["numbers"]}:
                    dx, dy = x * w - cx, y * h - cy
                    if 0.57 <= math.hypot(dx, dy) / face["radius"] <= 1.07:
                        observed = math.degrees(math.atan2(dx, -dy)) % 360
                        if clock.g.angle_gap(observed, int(label) * 30 % 360) <= 13:
                            positions.add(int(label))
        checks["all twelve numerals read in their positions"] = positions == set(
            spec["numbers"]
        )
        numerator += len(positions)
        denominator += len(spec["numbers"])
    score = numerator / denominator
    if graded.hard_fail:
        score = min(0.49, score)
    return GradeResult(
        score,
        not graded.hard_fail and all(checks.values()),
        checks,
        tuple(graded.diagnostics),
    )


def grade_image(image_path, task_spec):
    """Route a final board image and a structured case specification to its grader."""
    grader = task_spec["grader"]
    raw = image_adapter(grader)(Path(image_path), task_spec)
    if isinstance(raw, GradeResult):
        return raw

    # Cross-module boundary accepts a mapping or a dataclass-like GradeResult.
    def value(key, default=None):
        return (
            raw.get(key, default)
            if isinstance(raw, Mapping)
            else getattr(raw, key, default)
        )

    score = value("score")
    if score is None:
        raise EvidenceUnavailable(f"{grader} grader did not report a score")
    checks = value("checks", {})
    details = value("details", value("diagnostics", ()))
    if not isinstance(checks, Mapping):
        checks = {check.name: check.ok for check in checks}
        # Companion weighted geometry grades use a 0–100 scale.
        score = float(score) / 100
    complete = value(
        "complete",
        bool(checks) and all(checks.values()) and not value("hard_fail", False),
    )
    if isinstance(details, str):
        details = (details,)
    return GradeResult(
        float(score), bool(complete), dict(checks), tuple(map(str, details or ()))
    )


def freeform(case, _root, state):
    image = state.get("image")
    if not isinstance(image, (str, Path)) or not Path(image).is_file():
        raise EvidenceUnavailable("Missing final Freeform board image")
    return grade_image(image, case.task_spec() | {"ocr": state.get("ocr")})


GRADERS = {
    "Finder": finder,
    "TextEdit": textedit,
    "Calculator": calculator,
    "Notes": notes,
    "Calendar": calendar,
    "Preview": preview,
    "Freeform": freeform,
}


def grade_application(case, root, state=None):
    return GRADERS[case.app](case, Path(root), state or {})

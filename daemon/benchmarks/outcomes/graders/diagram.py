# ABOUTME: Deterministic graders for Freeform diagrams: traffic light, labeled shape, flowchart, house, stylized globe.
# ABOUTME: Includes synthetic renderers so each grader is proven on clean positives and broken negatives offline.
"""Each grader returns a :class:`geometry.Grade` (100 points, pass at 75, hard fail caps at 49).

Text is located but never read: Pillow, Tesseract and Vision are unavailable offline, so label
content is reported as unverified in ``Grade.diagnostics`` unless a caller injects ``ocr``.
"""

import itertools
import math

import numpy as np

from . import geometry as g

PASS = g.PASS_SCORE


def _grade_args(spec, key, default=None):
    return (spec or {}).get(key, default)


def _inside(inner_bbox, outer_bbox, slack=1):
    return (
        inner_bbox[0] >= outer_bbox[0] - slack
        and inner_bbox[1] >= outer_bbox[1] - slack
        and inner_bbox[2] <= outer_bbox[2] + slack
        and inner_bbox[3] <= outer_bbox[3] + slack
    )


def _ink(image, fill, threshold=70.0):
    return (
        np.sqrt(
            ((image.astype(np.float32) - np.array(fill, dtype=np.float32)) ** 2).sum(
                axis=2
            )
        )
        > threshold
    )


# ---------------------------------------------------------------------------
# Traffic light
# ---------------------------------------------------------------------------


def grade_traffic_light(image, spec=None, *, pass_score=PASS):
    colors = list(_grade_args(spec, "colors", ["red", "yellow", "green"]))
    image = g.load_image(image)
    segmentation = g.segment(image)
    circles = [c for c in g.detect_circles(segmentation) if c.aspect <= 1.2]
    big = circles[0].r if circles else 0
    lights = [c for c in circles if c.r >= 0.5 * big][:3]
    lights.sort(key=lambda c: c.cy)
    checks, notes, facts = [], [], {"lights": len(lights)}
    checks.append(
        g.Check(
            "lights",
            25.0 * min(1.0, len(lights) / 3),
            25,
            f"{len(lights)} of 3 circles",
        )
    )
    if len(lights) < 3:
        notes.append(
            f"HARD FAIL: only {len(lights)} light(s) found, need 3 stacked circles"
        )
    names = [c.color_name for c in lights]
    facts["colors"] = names
    hits = sum(a == b for a, b in zip(names, colors, strict=False))
    checks.append(
        g.Check("colors", 30.0 * hits / max(1, len(colors)), 30, f"{names} vs {colors}")
    )
    if hits < len(colors):
        notes.append(f"light colors top to bottom are {names}, expected {colors}")
    layout = g.alignment(lights)
    facts["alignment"] = layout.axis
    checks.append(
        g.Check(
            "stacked",
            15.0 * g.ramp(layout.offset_ratio, 0.2, 0.6) if len(lights) >= 2 else 0.0,
            15,
            f"axis {layout.axis}",
        )
    )
    if len(lights) >= 2 and layout.axis != "vertical":
        notes.append(f"lights are not stacked vertically ({layout.axis})")
    clear = all(
        math.dist((a.cx, a.cy), (b.cx, b.cy)) >= 1.6 * max(a.r, b.r)
        for a, b in itertools.pairwise(lights)
    )
    even = 10.0 * g.ramp(layout.spacing_cv, 0.2, 0.6) if len(lights) == 3 else 0.0
    checks.append(
        g.Check(
            "spacing",
            even if clear else min(even, 4.0),
            10,
            f"cv {layout.spacing_cv:.2f}, separated={clear}",
        )
    )
    if len(lights) >= 2 and not clear:
        notes.append("lights overlap or touch")
    sizes = [c.r for c in lights]
    equal = len(lights) >= 2 and (max(sizes) - min(sizes)) / max(sizes) <= 0.2
    checks.append(g.Check("equal_size", 5.0 if equal else 0.0, 5, ""))
    housing = next(
        (
            b
            for b in g.detect_boxes(segmentation)
            if len(lights) >= 2
            and all(b.x0 <= c.cx <= b.x1 and b.y0 <= c.cy <= b.y1 for c in lights)
            and b.height > b.width * 1.1
        ),
        None,
    )
    dark = bool(housing) and g.luminance(housing.color) < 0.2
    checks.append(
        g.Check(
            "housing",
            15.0 if dark else 7.0 if housing else 0.0,
            15,
            "dark tall housing behind the lights" if housing else "none",
        )
    )
    if not housing:
        notes.append("no rectangular housing behind the lights")
    elif not dark:
        notes.append("housing is not dark")
    return g.finish(
        "traffic-light",
        checks,
        notes,
        hard_fail=len(lights) < 3,
        facts=facts,
        pass_score=pass_score,
        required=("lights", "colors"),
    )


# ---------------------------------------------------------------------------
# Labeled shape
# ---------------------------------------------------------------------------


def grade_labeled_shape(image, spec=None, *, ocr=None, pass_score=PASS):
    """A filled shape with a text label in its centre. ``ocr(crop) -> str`` is optional."""
    spec = spec or {}
    image = g.load_image(image)
    segmentation = g.segment(image)
    want_color, label = spec.get("color"), (spec.get("labels") or [""])[0]
    round_shape = spec.get("shape") == "circle"
    shapes = (
        [c for c in g.detect_circles(segmentation) if c.is_circle]
        if round_shape
        else g.detect_boxes(segmentation)
    )
    matched = [s for s in shapes if want_color is None or s.color_name == want_color]
    shape = (matched or shapes or [None])[0]
    checks, notes, facts = [], [], {}
    if shape is None:
        checks += [
            g.Check(n, 0, p)
            for n, p in (
                ("shape", 35),
                ("label", 35),
                ("centered", 15),
                ("contrast", 10),
                ("single", 5),
            )
        ]
        notes.append("HARD FAIL: no shape found")
        return g.finish(
            "labeled-shape",
            checks,
            notes,
            hard_fail=True,
            facts=facts,
            pass_score=pass_score,
        )
    checks.append(
        g.Check(
            "shape",
            35.0 if matched else 20.0,
            35,
            f"{shape.color_name} {type(shape).__name__.lower()}",
        )
    )
    if not matched and want_color:
        notes.append(f"shape is {shape.color_name}, expected {want_color}")
    bounds = shape.region.bbox
    marks = g.text_marks(image, bounds, background=shape.color)
    facts["glyph_marks"] = len(marks)
    expected = len(label.replace(" ", "")) or 3
    present = 25.0 * g.ramp(
        len(marks), 2, 0
    )  # glyph counts drift: letters split, words merge
    similar = (
        10.0 * g.ramp(abs(len(marks) - expected) / expected, 0.5, 2.0) if marks else 0.0
    )
    checks.append(
        g.Check(
            "label",
            present + similar,
            35,
            f"{len(marks)} glyph marks (label has {expected} characters)",
        )
    )
    if not marks:
        notes.append("no label text found inside the shape")
    if ocr and marks:
        crop = image[bounds[1] : bounds[3], bounds[0] : bounds[2]]
        text = ocr(crop)
        facts["ocr"] = text
        if label and label.casefold() not in text.casefold():
            checks[-1] = g.Check(
                "label", checks[-1].points * 0.4, 35, f"OCR read {text!r}"
            )
            notes.append(f"label reads {text!r}, expected {label!r}")
    else:
        notes.append("label text content is not verified (no OCR offline)")
    if marks:
        lx0, lx1 = min(m.bbox[0] for m in marks), max(m.bbox[2] for m in marks)
        ly0, ly1 = min(m.bbox[1] for m in marks), max(m.bbox[3] for m in marks)
        size = max(bounds[2] - bounds[0], bounds[3] - bounds[1])
        offset = (
            math.hypot(
                (lx0 + lx1) / 2 - (bounds[0] + bounds[2]) / 2,
                (ly0 + ly1) / 2 - (bounds[1] + bounds[3]) / 2,
            )
            / size
        )
        checks.append(
            g.Check(
                "centered",
                15.0 * g.ramp(offset, 0.05, 0.3),
                15,
                f"{offset:.0%} off center",
            )
        )
        if offset > 0.1:
            notes.append(f"label is not centered ({offset:.0%} of the shape size off)")
        ink = (
            np.mean([m.color for m in marks], axis=0)
            if all(m.color != (0, 0, 0) for m in marks)
            else (0, 0, 0)
        )
        sample = image[ly0:ly1, lx0:lx1].reshape(-1, 3)
        farthest = sample[
            np.argmax(
                np.sqrt(
                    ((sample.astype(float) - np.array(shape.color)) ** 2).sum(axis=1)
                )
            )
        ]
        ratio = g.contrast_ratio(farthest, shape.color)
        facts["label_contrast"] = round(ratio, 2)
        checks.append(
            g.Check("contrast", 10.0 * g.ramp(ratio, 3.0, 1.3), 10, f"{ratio:.1f}:1")
        )
        if ratio < 3.0:
            notes.append(f"label contrast is low ({ratio:.1f}:1)")
        del ink
    else:
        checks += [g.Check("centered", 0, 15), g.Check("contrast", 0, 10)]
    checks.append(
        g.Check(
            "single",
            5.0 if len(matched or shapes) == 1 else 0.0,
            5,
            f"{len(matched or shapes)} shapes",
        )
    )
    return g.finish(
        "labeled-shape",
        checks,
        notes,
        facts=facts,
        pass_score=pass_score,
        required=("shape", "label"),
    )


# ---------------------------------------------------------------------------
# Flowchart (chain of boxes joined by arrows; also a tree via spec edges)
# ---------------------------------------------------------------------------


def _expand(bbox, pad):
    return bbox[0] - pad, bbox[1] - pad, bbox[2] + pad, bbox[3] + pad


def _connectors(image, segmentation, boxes):
    """Linked box pairs from non-box ink, plus whether each connector shows an arrow head."""
    height, width = image.shape[:2]
    covered = np.zeros((height, width), dtype=bool)
    for box in boxes:
        x0, y0, x1, y1 = (int(v) for v in box.region.bbox)
        covered[y0:y1, x0:x1] = True
    ink = _ink(image, segmentation.background, 60.0) & ~covered
    pairs, heads = set(), 0
    for region in g.components(ink, min_area=8):
        grown = _expand(region.bbox, 0)
        touching = []
        ys, xs = np.nonzero(region.mask)
        xs, ys = xs + region.bbox[0], ys + region.bbox[1]
        for index, box in enumerate(boxes):
            x0, y0, x1, y1 = _expand(box.region.bbox, 4)
            if np.any((xs >= x0) & (xs < x1) & (ys >= y0) & (ys < y1)):
                touching.append(index)
        if len(touching) < 2 or region.width * region.height == 0:
            continue
        del grown
        pairs.add(tuple(sorted(touching[:2])))
        ends = np.column_stack([xs, ys]).astype(float)
        axis = np.linalg.eigh(np.cov((ends - ends.mean(axis=0)).T))[1][:, 1]
        along = (ends - ends.mean(axis=0)) @ axis
        across = (ends - ends.mean(axis=0)) @ np.array([-axis[1], axis[0]])
        bins = np.linspace(along.min(), along.max() + 1e-6, 9)
        widths = [
            np.ptp(across[(along >= a) & (along < b)]) + 1
            if np.any((along >= a) & (along < b))
            else 0
            for a, b in itertools.pairwise(bins)
        ]
        shaft = max(np.percentile([w for w in widths if w], 25), 1.0)
        if max(widths[:2] + widths[-2:]) >= 2.0 * shaft and max(widths) >= 6:
            heads += 1
    return pairs, heads


def grade_flowchart(image, spec=None, *, pass_score=PASS):
    spec = spec or {}
    nodes = int(spec.get("nodes", 3))
    edges = spec.get("edges") or [[i, i + 1] for i in range(nodes - 1)]
    direction = spec.get("direction", "horizontal")
    image = g.load_image(image)
    segmentation = g.segment(image)
    found = g.detect_boxes(segmentation)
    top = found[0].area if found else 0
    boxes = [b for b in found if b.area >= 0.3 * top][:nodes]
    checks, notes, facts = [], [], {"boxes": len(boxes), "expected_nodes": nodes}
    checks.append(
        g.Check(
            "boxes",
            30.0 * min(1.0, len(boxes) / nodes),
            30,
            f"{len(boxes)} of {nodes} boxes",
        )
    )
    if len(boxes) < nodes:
        notes.append(f"found {len(boxes)} box(es), expected {nodes}")
    chain = (
        len(edges) == nodes - 1
        and direction in ("horizontal", "vertical")
        and not spec.get("tree")
    )
    layout = g.alignment(boxes) if len(boxes) >= 2 else None
    if layout and (chain or direction == "horizontal"):
        facts["alignment"] = layout.axis
        right = layout.axis == direction
        checks.append(
            g.Check(
                "arrangement",
                15.0 if right else 0.0,
                15,
                f"{layout.axis} (wanted {direction})",
            )
        )
        if not right:
            notes.append(f"boxes are not arranged {direction}ly ({layout.axis})")
    elif len(boxes) >= 2:  # tree: parents above children
        rows = len({round(b.cy / max(1.0, b.height)) for b in boxes})
        checks.append(
            g.Check("arrangement", 15.0 if rows >= 2 else 0.0, 15, f"{rows} rows")
        )
    else:
        checks.append(g.Check("arrangement", 0, 15))
    pairs, heads = (
        _connectors(image, segmentation, boxes) if len(boxes) >= 2 else (set(), 0)
    )
    facts["linked_pairs"] = len(pairs)
    facts["arrow_heads"] = heads
    linked = min(1.0, len(pairs) / max(1, len(edges)))
    checks.append(
        g.Check(
            "connectors", 30.0 * linked, 30, f"{len(pairs)} of {len(edges)} connections"
        )
    )
    if len(pairs) < len(edges):
        notes.append(f"only {len(pairs)} of {len(edges)} boxes are connected")
    labeled = sum(
        1 for b in boxes if g.text_marks(image, b.region.bbox, background=b.color)
    )
    checks.append(
        g.Check(
            "labels",
            15.0 * labeled / max(1, nodes),
            15,
            f"{labeled} boxes contain text",
        )
    )
    if labeled < len(boxes):
        notes.append(f"{len(boxes) - labeled} box(es) have no text")
    checks.append(
        g.Check(
            "arrow_heads",
            10.0 * min(1.0, heads / max(1, len(edges))) if pairs else 0.0,
            10,
            f"{heads} heads",
        )
    )
    if pairs and heads < len(edges):
        notes.append(f"{len(edges) - heads} connector(s) have no arrow head")
    notes.append("label text content is not verified (no OCR offline)")
    return g.finish(
        "flowchart",
        checks,
        notes,
        hard_fail=len(boxes) < 2,
        facts=facts,
        pass_score=pass_score,
        required=("boxes", "connectors"),
    )


# ---------------------------------------------------------------------------
# House
# ---------------------------------------------------------------------------


def grade_house(image, spec=None, *, pass_score=PASS):
    spec = spec or {}
    doors_wanted, windows_wanted = (
        int(spec.get("doors", 1)),
        int(spec.get("windows", 2)),
    )
    image = g.load_image(image)
    segmentation = g.segment(image)
    boxes = g.detect_boxes(segmentation)
    checks, notes, facts = [], [], {}
    body = next(
        (
            b
            for b in boxes
            if 0.5 <= b.aspect <= 2.2
            and not any(
                o is not b and _inside(b.region.bbox, o.region.bbox) for o in boxes
            )
        ),
        None,
    )
    if body is None:
        checks += [
            g.Check(n, 0, p)
            for n, p in (
                ("body", 25),
                ("roof", 25),
                ("door", 20),
                ("windows", 20),
                ("composition", 10),
            )
        ]
        notes.append("HARD FAIL: no rectangular house body found")
        return g.finish(
            "house", checks, notes, hard_fail=True, facts=facts, pass_score=pass_score
        )
    bx0, by0, bx1, by1 = body.region.bbox
    checks.append(
        g.Check(
            "body",
            25.0,
            25,
            f"{body.color_name} body {body.width:.0f}x{body.height:.0f}",
        )
    )

    triangle = next(
        (
            t
            for t in g.detect_triangles(segmentation)
            if t.y1 <= by0 + 0.12 * body.height
            and t.y1 >= by0 - 0.15 * body.height
            and 0.9 * body.width <= (t.x1 - t.x0) <= 1.7 * body.width
            and abs(t.apex_x - body.cx) <= 0.2 * body.width
        ),
        None,
    )
    roof_color = spec.get("roof_color")
    if triangle:
        wrong = roof_color and triangle.color_name != roof_color
        checks.append(
            g.Check(
                "roof",
                15.0 if wrong else 25.0,
                25,
                f"{triangle.color_name} triangle roof",
            )
        )
        if wrong:
            notes.append(f"roof is {triangle.color_name}, expected {roof_color}")
        facts["roof"] = triangle.color_name
    else:
        strip = np.zeros(image.shape[:2], dtype=bool)
        top = max(0, int(by0 - 1.2 * body.height))
        strip[
            top : int(by0 + 3),
            max(0, int(bx0 - 0.3 * body.width)) : int(bx1 + 0.3 * body.width),
        ] = True
        ink = _ink(image, segmentation.background, 60.0) & strip
        slopes = [
            ln
            for ln in g.detect_lines(ink, min_length=0.3 * body.width)
            if 20 <= ln.orientation <= 70 or 110 <= ln.orientation <= 160
        ]
        rising, falling = (
            [ln for ln in slopes if ln.rising],
            [ln for ln in slopes if not ln.rising],
        )
        ok = bool(rising and falling)
        checks.append(
            g.Check(
                "roof",
                18.0 if ok else 0.0,
                25,
                "two sloped lines above the body" if ok else "no roof",
            )
        )
        if not ok:
            notes.append("no roof found above the body")

    inner = [
        b
        for b in boxes
        if b is not body
        and _inside(b.region.bbox, body.region.bbox, 2)
        and g.color_distance(b.color, body.color) > 40
    ]
    doors = [
        b
        for b in inner
        if b.height >= 0.3 * body.height
        and b.width <= 0.4 * body.width
        and b.region.bbox[3] >= by1 - 0.14 * body.height
    ]
    windows = [b for b in inner if b not in doors and b.height <= 0.4 * body.height]
    facts["doors"], facts["windows"] = len(doors), len(windows)
    checks.append(
        g.Check(
            "door",
            20.0 * min(1.0, len(doors) / doors_wanted),
            20,
            f"{len(doors)} of {doors_wanted}",
        )
    )
    checks.append(
        g.Check(
            "windows",
            20.0 * min(1.0, len(windows) / max(1, windows_wanted)),
            20,
            f"{len(windows)} of {windows_wanted}",
        )
    )
    if len(doors) < doors_wanted:
        notes.append(f"found {len(doors)} door(s), expected {doors_wanted}")
    if len(windows) < windows_wanted:
        notes.append(f"found {len(windows)} window(s), expected {windows_wanted}")
    centered = (triangle is None) or abs(triangle.cx - body.cx) <= 0.15 * body.width
    contrast = g.contrast_ratio(body.color, segmentation.background) >= 1.5
    checks.append(
        g.Check(
            "composition",
            5.0 * centered + 5.0 * contrast,
            10,
            f"roof centered={centered} contrast={contrast}",
        )
    )
    return g.finish(
        "house",
        checks,
        notes,
        facts=facts,
        pass_score=pass_score,
        required=("body", "roof", "door"),
    )


# ---------------------------------------------------------------------------
# Stylized globe
# ---------------------------------------------------------------------------


def _runs(line_mask):
    edges = np.diff(np.r_[0, line_mask.astype(np.int8), 0])
    starts, ends = np.flatnonzero(edges == 1), np.flatnonzero(edges == -1)
    return list(zip(starts.tolist(), ends.tolist(), strict=True))


def _globe_lines(ink, cx, cy, radius):
    """Count parallels (crossing vertical sample columns) and meridians (crossing horizontal rows)."""
    parallels, meridians, equator = [], [], False
    for f in (-0.4, -0.25, 0.25, 0.4):
        column = round(cx + f * radius)
        reach = math.sqrt(max(radius**2 - (f * radius) ** 2, 1)) * 0.92
        span = ink[int(cy - reach) : int(cy + reach), column]
        if span.size and span.mean() < 0.7:
            runs = _runs(span)
            parallels.append(len(runs))
            equator |= any(
                abs((a + b) / 2 - span.size / 2) <= 0.1 * radius for a, b in runs
            )
        row = round(cy + f * radius)
        reach = math.sqrt(max(radius**2 - (f * radius) ** 2, 1)) * 0.92
        sweep = ink[row, int(cx - reach) : int(cx + reach)]
        if sweep.size and sweep.mean() < 0.7:
            meridians.append(len(_runs(sweep)))
    return (
        (int(np.median(parallels)) if parallels else 0),
        (int(np.median(meridians)) if meridians else 0),
        equator,
    )


def grade_globe(image, spec=None, *, pass_score=PASS):
    spec = spec or {}
    image = g.load_image(image)
    segmentation = g.segment(image)
    circles = [
        c for c in g.detect_circles(segmentation, merge=True) if c.aspect <= 1.15
    ]
    want_color, meridians_wanted = spec.get("color"), int(spec.get("meridians", 2))
    globe = next(
        (c for c in circles if want_color is None or c.color_name == want_color),
        circles[0] if circles else None,
    )
    checks, notes, facts = [], [], {}
    if globe is None:
        checks += [
            g.Check(n, 0, p)
            for n, p in (
                ("circle", 30),
                ("detail", 35),
                ("label", 15),
                ("contrast", 10),
                ("composition", 10),
            )
        ]
        notes.append("HARD FAIL: no circle found")
        return g.finish(
            "globe", checks, notes, hard_fail=True, facts=facts, pass_score=pass_score
        )
    matched = want_color is None or globe.color_name == want_color
    checks.append(
        g.Check(
            "circle",
            30.0 if matched else 18.0,
            30,
            f"{globe.color_name} circle r={globe.r:.0f}",
        )
    )
    if not matched:
        notes.append(f"globe is {globe.color_name}, expected {want_color}")

    height, width = image.shape[:2]
    yy, xx = np.mgrid[0:height, 0:width]
    inside = np.hypot(xx + 0.5 - globe.cx, yy + 0.5 - globe.cy) <= globe.r * 0.9
    ink = _ink(image, globe.color, 55.0) & inside
    parallels, meridians, equator = _globe_lines(ink, globe.cx, globe.cy, globe.r)
    facts.update({"parallels": parallels, "meridians": meridians, "equator": equator})
    grid = 15.0 * min(1.0, meridians / max(1, meridians_wanted)) + 5.0 * min(
        1.0, parallels / 1
    )
    grid += 15.0 if (equator or not spec.get("equator")) and parallels else 0.0
    continents = [
        b
        for b in g.detect_blobs(image, None, min_area=int(0.03 * globe.area))
        if math.hypot(b.cx - globe.cx, b.cy - globe.cy) < globe.r * 0.9
        and b.area < 0.6 * globe.area
        and g.color_distance(b.color, globe.color) > 60
        and b.solidity <= 1.0
    ]
    land = 35.0 if len(continents) >= 2 else 22.0 if continents else 0.0
    checks.append(
        g.Check(
            "detail",
            max(grid, land),
            35,
            f"{meridians} meridians, {parallels} parallels, equator={equator}, {len(continents)} landmasses",
        )
    )
    if grid < 30 and not continents:
        notes.append(
            f"globe interior lacks detail: {meridians} meridian(s) of {meridians_wanted}, {parallels} parallel(s), equator={equator}"
        )
    labels = spec.get("labels") or []
    if labels:
        below = (
            int(globe.cx - 1.3 * globe.r),
            int(globe.cy + globe.r + 2),
            int(globe.cx + 1.3 * globe.r),
            min(height, int(globe.cy + globe.r * 1.9)),
        )
        marks = g.text_marks(image, below, background=segmentation.background)
        expected = len(labels[0].replace(" ", ""))
        checks.append(
            g.Check(
                "label",
                15.0 * g.ramp(len(marks), max(2, expected * 0.5), 0),
                15,
                f"{len(marks)} glyph marks below the globe",
            )
        )
        if len(marks) < 2:
            notes.append("no label text below the globe")
        else:
            notes.append("label text content is not verified (no OCR offline)")
    else:
        checks.append(g.Check("label", 15.0, 15, "no label requested"))
    detail_ink = image[ink]
    ratio = (
        g.contrast_ratio(detail_ink.mean(axis=0), globe.color)
        if detail_ink.size
        else 1.0
    )
    checks.append(
        g.Check(
            "contrast",
            10.0 * g.ramp(ratio, 2.0, 1.2) if not continents or grid else 10.0,
            10,
            f"{ratio:.1f}:1",
        )
    )
    clipped = globe.region.touches_border
    stray = [
        b
        for b in g.detect_boxes(segmentation)
        if b.area > 0.01 * height * width and not _inside(b.region.bbox, globe.bbox, 6)
    ]
    checks.append(
        g.Check(
            "composition",
            5.0 * (not clipped) + 5.0 * (not stray),
            10,
            f"clipped={clipped} stray={len(stray)}",
        )
    )
    return g.finish(
        "globe",
        checks,
        notes,
        facts=facts,
        pass_score=pass_score,
        required=("circle", "detail"),
    )


GRADERS = {
    "traffic-light": grade_traffic_light,
    "rectangle": grade_labeled_shape,
    "circle": grade_labeled_shape,
    "flowchart": grade_flowchart,
    "house": grade_house,
    "globe": grade_globe,
}


def grade(image, spec=None, *, pass_score=PASS):
    """Dispatch on ``spec["shape"]``; specs with ``edges``/``nodes`` are flowcharts and trees."""
    spec = spec or {}
    shape = spec.get("shape")
    if shape in ("rectangle", "circle") and spec.get("labels"):
        return grade_labeled_shape(image, spec, pass_score=pass_score)
    if shape in GRADERS and shape not in ("rectangle", "circle"):
        return GRADERS[shape](image, spec, pass_score=pass_score)
    if spec.get("edges") or spec.get("nodes", 0) > 1:
        return grade_flowchart(image, spec, pass_score=pass_score)
    raise ValueError(f"no diagram grader for spec {spec!r}")


# ---------------------------------------------------------------------------
# Synthetic scenes
# ---------------------------------------------------------------------------

WHITE, INK = (240, 240, 240), (20, 20, 24)
RED, YELLOW, GREEN, BLUE = (225, 45, 45), (240, 200, 30), (40, 175, 70), (40, 90, 220)


def render_traffic_light(
    colors=(RED, YELLOW, GREEN),
    *,
    size=(300, 520),
    spread=1.0,
    housing=(30, 30, 34),
    overlap=False,
):
    canvas = g.Canvas(*size, (200, 200, 205))
    cx, radius = size[0] / 2, 44
    step = radius * (1.2 if overlap else 2.5) * spread
    top = size[1] / 2 - step
    canvas.rect(
        cx - radius * 1.6,
        top - radius * 1.5,
        cx + radius * 1.6,
        top + 2 * step + radius * 1.5,
        housing,
    )
    for index, color in enumerate(colors):
        canvas.disc(cx, top + index * step, radius, color)
    return canvas.image()


def render_labeled_box(
    label="ALDER",
    *,
    color=GREEN,
    shape="rectangle",
    size=(480, 320),
    text_color=INK,
    text_offset=(0, 0),
    text=True,
):
    canvas = g.Canvas(*size)
    canvas.dot_grid()
    cx, cy = size[0] / 2, size[1] / 2
    if shape == "circle":
        canvas.disc(cx, cy, 110, color)
    else:
        canvas.rect(cx - 140, cy - 80, cx + 140, cy + 80, color)
    if text:
        canvas.text(cx + text_offset[0], cy + text_offset[1], label, 28, text_color)
    return canvas.image()


def render_flowchart(
    labels=("PLAN", "BUILD", "SHIP"),
    *,
    size=(760, 240),
    connect=True,
    heads=True,
    vertical=False,
):
    canvas = g.Canvas(*(size[::-1] if vertical else size))
    n = len(labels)
    w, h = (150, 80)
    for index, label in enumerate(labels):
        cx = canvas.width / 2 if vertical else canvas.width / (n + 1) * (index + 1)
        cy = canvas.height / (n + 1) * (index + 1) if vertical else canvas.height / 2
        canvas.rect(cx - w / 2, cy - h / 2, cx + w / 2, cy + h / 2, (60, 80, 120))
        canvas.text(cx, cy, label, 21, WHITE)
        if connect and index < n - 1:
            nx = canvas.width / 2 if vertical else canvas.width / (n + 1) * (index + 2)
            ny = (
                canvas.height / (n + 1) * (index + 2) if vertical else canvas.height / 2
            )
            a = (cx, cy + h / 2) if vertical else (cx + w / 2, cy)
            b = (nx, ny - h / 2) if vertical else (nx - w / 2, ny)
            canvas.line(a, b, 4, (230, 230, 230))
            if heads:
                ux, uy = (0, 1) if vertical else (1, 0)
                px, py = -uy, ux
                tip = b
                canvas.polygon(
                    [
                        tip,
                        (tip[0] - ux * 16 + px * 9, tip[1] - uy * 16 + py * 9),
                        (tip[0] - ux * 16 - px * 9, tip[1] - uy * 16 - py * 9),
                    ],
                    (230, 230, 230),
                )
    return canvas.image()


def render_house(
    *, size=(520, 460), roof=RED, windows=2, door=True, roof_kind="triangle"
):
    canvas = g.Canvas(*size, (30, 30, 32))
    x0, x1, y0, y1 = 140, 380, 210, 400
    canvas.rect(x0, y0, x1, y1, (225, 205, 160))
    if roof_kind == "triangle":
        canvas.polygon([(x0 - 20, y0), (x1 + 20, y0), ((x0 + x1) / 2, 80)], roof)
    elif roof_kind == "lines":
        canvas.line((x0 - 20, y0), ((x0 + x1) / 2, 90), 6, roof)
        canvas.line((x1 + 20, y0), ((x0 + x1) / 2, 90), 6, roof)
    if door:
        canvas.rect(240, 300, 290, y1, (110, 70, 40))
    for index in range(windows):
        wx = 165 + index * 150
        canvas.rect(wx, 240, wx + 45, 285, (120, 180, 230))
    return canvas.image()


def render_globe(
    *,
    size=(420, 480),
    color=BLUE,
    meridians=2,
    equator=True,
    parallels=1,
    label="ATLAS",
    continents=0,
    flat=False,
):
    canvas = g.Canvas(*size)
    cx, cy, radius = size[0] / 2, 200, 140
    canvas.disc(cx, cy, radius, color)
    if not flat:
        if equator:
            canvas.line((cx - radius, cy), (cx + radius, cy), 4, WHITE)
        for index in range(parallels):
            offset = radius * (0.45 + 0.0 * index) * (1 if index % 2 == 0 else -1)
            half = math.sqrt(radius**2 - offset**2)
            canvas.line((cx - half, cy + offset), (cx + half, cy + offset), 4, WHITE)
        for index in range(meridians):
            rx = radius * (0.35 + 0.3 * index)
            canvas.arc(cx, cy, rx, radius, 4, WHITE, -90, 90)
            canvas.arc(cx, cy, rx, radius, 4, WHITE, 90, 270)
        canvas.line(
            (cx, cy - radius), (cx, cy + radius), 4, WHITE
        ) if meridians else None
    for index in range(continents):
        px, py = cx - 50 + index * 70, cy - 30 + index * 40
        canvas.polygon(
            [
                (px, py),
                (px + 50, py - 10),
                (px + 60, py + 30),
                (px + 20, py + 55),
                (px - 15, py + 25),
            ],
            GREEN,
        )
    if label:
        canvas.text(cx, 400, label, 28, WHITE)
    return canvas.image()

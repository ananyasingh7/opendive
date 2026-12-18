# ABOUTME: Deterministic 100-point analog-clock grader: face, hub, two hands, angles, lengths, markers, contrast.
# ABOUTME: Also ships a synthetic clock renderer so graders and replays can be tested without a model.
"""Rubric (100 points)::

    circular face 15 | hub alignment <= 5% of radius 15 | two distinguishable hands 20
    hand angles for the requested time 15 | hour hand shorter than minute hand 10
    hour markers or numerals 15 | hand/face contrast 5 | clean composition 5

HARD FAIL (score capped at 49, never a pass): no circular face, or fewer than two hand strokes.
The one exception is a requested time whose hands overlap (for example 12:00), where a single
visible stroke is accepted and the diagnostics say so.

Hands are straight strokes found by Hough voting inside the face; the hub is the face centre.
Hour vs minute is decided by length (the longer stroke is the minute hand). Numerals are detected
as glyph-sized marks near the hour positions; their digits are not read (no OCR offline).
"""

import math
import re

import numpy as np

from . import geometry as g

WEIGHTS = {
    "face": 15,
    "hub": 15,
    "hands": 20,
    "angles": 15,
    "lengths": 10,
    "markers": 15,
    "contrast": 5,
    "composition": 5,
}
HOUR_TOLERANCE = 9.0
MINUTE_TOLERANCE = 6.0
HAND_SEPARATION = 7.0
OVERLAP = 8.0


def parse_time(spec):
    """Read ``(hour, minute)`` from ``{"hour", "minute"}``, ``{"time": "10:10"}`` or ``"10:10"``."""
    if spec is None:
        return None
    if isinstance(spec, str):
        spec = {"time": spec}
    if spec.get("hour") is not None and spec.get("minute") is not None:
        return int(spec["hour"]) % 12, int(spec["minute"]) % 60
    match = re.fullmatch(r"\s*(\d{1,2}):(\d{2})\s*", str(spec.get("time", "")))
    return (int(match[1]) % 12, int(match[2]) % 60) if match else None


def expected_angles(hour, minute):
    """Clock bearings (0 = 12 o'clock, clockwise) of the hour and minute hands."""
    return (hour % 12) * 30.0 + minute * 0.5, minute * 6.0


class Hand:
    """A hand stroke: its clock bearing, reach from the hub and how far its axis sits off the hub."""

    def __init__(self, line, hub, tip=None, offset=None, length=None, bearing=None):
        self.line = line
        self.tip = tip or line.tip_from(hub)
        self.length = length if length is not None else math.dist(self.tip, hub)
        self.bearing = bearing if bearing is not None else g.bearing(hub, self.tip)
        self.attached = offset if offset is not None else line.line_distance_to(hub)

    def as_fact(self, radius):
        return {
            "bearing": round(self.bearing, 1),
            "length_ratio": round(self.length / radius, 3),
            "hub_gap_ratio": round(self.attached / radius, 3),
            "thickness": round(self.line.thickness, 1),
        }


def _find_face(segmentation):
    frame = segmentation.image.shape[0] * segmentation.image.shape[1]
    faces = [
        c
        for c in g.detect_circles(segmentation)
        if c.area >= frame * 0.02 and c.aspect <= 1.35
    ]
    return faces[0] if faces else None


def _face_fill(image, face, yy, xx):
    """The colour inside the face: its own cluster colour, or the median of the interior if hollow."""
    if not face.hollow:
        return face.color
    inner = (np.hypot(xx - face.cx, yy - face.cy) <= face.r * 0.6) & (
        np.hypot(xx - face.cx, yy - face.cy) >= face.r * 0.15
    )
    return tuple(int(v) for v in np.median(image[inner], axis=0))


def _ink_inside(image, face):
    height, width = image.shape[:2]
    yy, xx = np.mgrid[0:height, 0:width]
    xx, yy = xx + 0.5, yy + 0.5
    fill = _face_fill(image, face, yy, xx)
    inner = face.r * 0.97
    if face.hollow:  # an outline-only face: stay inside the stroke
        inner = math.sqrt(max(face.area - face.region.area, 1) / math.pi) * 0.97
    inside = np.hypot(xx - face.cx, yy - face.cy) <= inner
    distance = np.sqrt(
        ((image.astype(np.float32) - np.array(fill, dtype=np.float32)) ** 2).sum(axis=2)
    )
    return inside & (distance > 60.0), fill, inner


def _split_ink(ink, face):
    """Separate marker-sized marks in the outer annulus from candidate hand strokes."""
    markers, strokes = [], np.zeros_like(ink)
    for region in g.components(ink, min_area=3):
        x0, y0, x1, y1 = region.bbox
        ys, xs = np.nonzero(region.mask)
        cx, cy = x0 + float(xs.mean()) + 0.5, y0 + float(ys.mean()) + 0.5
        diagonal = math.hypot(x1 - x0, y1 - y0)
        radial = math.hypot(cx - face.cx, cy - face.cy) / face.r
        if diagonal < 0.4 * face.r and radial >= 0.5:
            markers.append((cx, cy, diagonal))
        elif diagonal >= 0.12 * face.r:
            strokes[ys + y0, xs + x0] = True
    return markers, strokes


def _ray_reach(strokes, center, radius, gap=3):
    """Per-degree distance a ray from the hub follows continuous ink, starting within 0.12 R."""
    angles = np.radians(np.arange(360.0))
    steps = np.arange(0.0, radius * 0.99, 1.0)
    xs = np.clip(
        np.rint(center[0] + np.sin(angles)[:, None] * steps[None, :] - 0.5).astype(int),
        0,
        strokes.shape[1] - 1,
    )
    ys = np.clip(
        np.rint(center[1] - np.cos(angles)[:, None] * steps[None, :] - 0.5).astype(int),
        0,
        strokes.shape[0] - 1,
    )
    samples = strokes[ys, xs]
    alive = np.zeros(360, dtype=bool)
    last = np.full(360, -10_000)
    reach = np.zeros(360)
    window = int(0.12 * radius)
    for i in range(samples.shape[1]):
        ink = samples[:, i]
        if i <= window:
            alive |= ink
        hit = alive & ink
        last[hit] = i
        reach[hit] = i
        alive &= (i - last) <= gap
    return reach


def _reach_peaks(reach, floor, prominence):
    """Circular local maxima (plateaus handled) of ``reach`` above ``floor``, each with its angle."""
    n = len(reach)
    smooth = np.convolve(
        np.r_[reach[-1:], reach, reach[:1]], np.ones(3) / 3, mode="valid"
    )
    shift = int(np.argmin(smooth))
    rolled = np.roll(smooth, -shift)
    candidates = [
        i
        for i in range(1, n - 1)
        if rolled[i] >= floor
        and rolled[i] >= rolled[max(0, i - 3) : i + 4].max() - 1e-9
    ]
    peaks, group = [], []
    for i in [*candidates, None]:
        if group and (i is None or i - group[-1] > 3):
            peaks.append((float(np.mean(group)), float(max(rolled[k] for k in group))))
            group = []
        if i is not None:
            group.append(i)
    kept = []
    for position, height in peaks:
        lows = []
        for step in (
            -1,
            1,
        ):  # valley to the nearest higher (or equal, earlier) peak on each side
            low, k = height, int(position)
            while 0 < k < n - 1:
                k += step
                low = min(low, rolled[k])
                if any(abs(p - k) < 1 and h > height for p, h in peaks):
                    break
            lows.append(low)
        if height - max(lows) >= prominence:
            kept.append((((position + shift) % n), height))
    return kept


def _radial_hands(strokes, center, radius):
    """Hands that radiate from the hub, found by following ink along rays; they may point in any direction."""
    reach = _ray_reach(strokes, center, radius)
    hands = []
    ys, xs = np.nonzero(strokes)
    px, py = xs + 0.5 - center[0], ys + 0.5 - center[1]
    pr = np.hypot(px, py)
    pa = np.degrees(np.arctan2(px, -py)) % 360.0
    for angle, length in _reach_peaks(reach, 0.22 * radius, 0.1 * radius):
        wedge = (
            (np.abs((pa - angle + 180.0) % 360.0 - 180.0) <= 4.0)
            & (pr >= 0.15 * radius)
            & (pr <= length + 2)
        )
        offset, thick = 0.0, 1.0
        if wedge.sum() >= 8:
            pts = np.column_stack([px[wedge], py[wedge]])
            mean = pts.mean(axis=0)
            direction = np.linalg.eigh(np.cov((pts - mean).T))[1][:, 1]
            offset = abs(float(mean[0] * direction[1] - mean[1] * direction[0]))
            thick = float(wedge.sum() / max(length, 1.0))
        theta = math.radians(angle)
        tip = (
            center[0] + math.sin(theta) * length,
            center[1] - math.cos(theta) * length,
        )
        line = g.Line(tuple(center), tip, float(length), thick, int(wedge.sum()))
        if (
            offset <= 0.12 * radius
        ):  # a ray that merely grazes a stroke beside the hub is not a hand
            hands.append(Hand(line, center, tip, offset, float(length), float(angle)))
    return sorted(hands, key=lambda h: -h.length)


_dedupe = g.dedupe_lines


def _hands_from(lines, hub, radius):
    """One hand per stroke, except a stroke that runs straight through the hub with substantial
    length on both sides (hands pointing in opposite directions, e.g. 9:15), which is two hands."""
    hands = []
    for line in lines:
        near = line.line_distance_to(hub) <= 0.15 * radius
        reach = sorted(math.dist(p, hub) for p in (line.p0, line.p1))
        if near and reach[0] >= 0.2 * radius:
            hands += [Hand(line, hub, line.p0), Hand(line, hub, line.p1)]
        else:
            hands.append(Hand(line, hub))
    return hands


def _distinct(hands):
    """Longest first, dropping stubs that point the same way as a longer hand (under 6 degrees apart)."""
    kept = []
    for hand in sorted(hands, key=lambda h: -h.length):
        if all(g.angle_gap(hand.bearing, k.bearing) >= 6.0 for k in kept):
            kept.append(hand)
    return kept


def _orientation_gap(a, b):
    gap = abs(a.orientation - b.orientation)
    return min(gap, 180.0 - gap)


def _pivot(hands, center):
    """How far the hands' axes sit from the face centre: the worse of the two longest hands."""
    return max((h.attached for h in hands[:2]), default=None)


def _angle_points(hands, expected):
    """Points out of 15 for hand directions, plus diagnostics. ``hands`` sorted longest first."""
    minute, hour = hands[0], hands[1]
    notes = []
    if expected:
        want_hour, want_minute = expected_angles(*expected)
        options = [(hour, minute)]
        if (
            hour.length > 0.92 * minute.length
        ):  # near-equal lengths: either may be the minute hand
            options.append((minute, hour))
        best = None
        for h, m in options:
            eh, em = (
                g.angle_gap(h.bearing, want_hour),
                g.angle_gap(m.bearing, want_minute),
            )
            if best is None or eh + em < best[0] + best[1]:
                best = (eh, em, h, m)
        eh, em, h, m = best
        points = 7.5 * g.ramp(eh, HOUR_TOLERANCE, HOUR_TOLERANCE * 4) + 7.5 * g.ramp(
            em, MINUTE_TOLERANCE, MINUTE_TOLERANCE * 4
        )
        label = f"{expected[0] or 12}:{expected[1]:02d}"
        if em > MINUTE_TOLERANCE:
            notes.append(
                f"minute hand points at {m.bearing:.0f} deg but {label} needs {want_minute:.0f} deg (off by {em:.0f})"
            )
        if eh > HOUR_TOLERANCE:
            notes.append(
                f"hour hand points at {h.bearing:.0f} deg but {label} needs {want_hour:.0f} deg (off by {eh:.0f})"
            )
        return (
            points,
            notes,
            {
                "expected": label,
                "hour_error": round(eh, 1),
                "minute_error": round(em, 1),
            },
        )
    # No requested time: the hour hand must sit where this minute hand implies (30 deg per hour).
    drift = ((hour.bearing % 30.0) - (minute.bearing / 12.0) + 15.0) % 30.0 - 15.0
    points = 15.0 * g.ramp(abs(drift), 5.0, 14.0)
    if abs(drift) > 5.0:
        notes.append(
            f"hands are inconsistent: hour hand is {abs(drift):.0f} deg off where this minute hand implies"
        )
    return points, notes, {"consistency_error": round(abs(drift), 1)}


def _overrun(image, segmentation, center, radius):
    """A long thin stroke just outside the face is a hand that overshoots; glyph-sized marks are not."""
    height, width = image.shape[:2]
    yy, xx = np.mgrid[0:height, 0:width]
    distance = np.hypot(xx + 0.5 - center[0], yy + 0.5 - center[1])
    ring = (distance > 1.04 * radius) & (distance < 1.4 * radius)
    ink = ring & (
        np.sqrt(
            (
                (
                    image.astype(np.float32)
                    - np.array(segmentation.background, dtype=np.float32)
                )
                ** 2
            ).sum(axis=2)
        )
        > 60.0
    )
    return any(
        max(r.width, r.height) >= 0.12 * radius
        and min(r.width, r.height) <= 0.08 * radius
        for r in g.components(ink, min_area=6)
    )


def _marker_coverage(markers, face):
    covered = set()
    for cx, cy, _ in markers:
        angle = g.bearing((face.cx, face.cy), (cx, cy))
        hour = round(angle / 30.0) % 12
        if g.angle_gap(angle, hour * 30.0) <= 15.0:
            covered.add(hour or 12)
    return covered


def grade(image, spec=None, *, pass_score=g.PASS_SCORE):
    """Grade an image (path, bytes or array). ``spec`` may carry ``hour``/``minute``/``time``/``numbered``."""
    spec = (
        spec
        if isinstance(spec, dict)
        else ({"time": spec} if isinstance(spec, str) else {})
    )
    expected = parse_time(spec)
    image = g.load_image(image)
    segmentation = g.segment(image)
    checks, notes, facts = [], [], {"expected_time": spec.get("time") if spec else None}
    face = _find_face(segmentation)
    if face is None:
        checks.append(g.Check("face", 0, WEIGHTS["face"], "no circular face"))
        checks += [
            g.Check(name, 0, pts) for name, pts in WEIGHTS.items() if name != "face"
        ]
        notes.append("HARD FAIL: missing circular clock face")
        return g.finish(
            "clock", checks, notes, hard_fail=True, facts=facts, pass_score=pass_score
        )

    center, radius = (face.cx, face.cy), face.r
    facts["face"] = {
        "center": [round(face.cx, 1), round(face.cy, 1)],
        "radius": round(radius, 1),
        "circularity": round(face.circularity, 3),
        "fill": list(face.color),
    }
    checks.append(
        g.Check(
            "face",
            WEIGHTS["face"] * g.ramp(face.circularity, 0.93, 0.8),
            WEIGHTS["face"],
            f"circularity {face.circularity:.2f}",
        )
    )
    if face.circularity < 0.93:
        notes.append(f"face is not a clean circle (circularity {face.circularity:.2f})")

    ink, fill, _ = _ink_inside(image, face)
    markers, strokes = _split_ink(ink, face)
    away = (
        np.hypot(
            *(
                np.mgrid[0 : strokes.shape[0], 0 : strokes.shape[1]][::-1]
                + 0.5
                - np.array(center)[:, None, None]
            )
        )
        > 0.12 * radius
    )
    band = float(min(5.0, max(1.5, g.stroke_width(strokes & away) / 2.0)))
    lines = g.detect_lines(
        strokes, min_length=0.22 * radius, gap=max(3.0, 0.03 * radius), band=band
    )
    hands = _distinct(_radial_hands(strokes, center, radius))[:3]
    if (
        len(hands) < 2
    ):  # hands that do not radiate from the face centre: add or fall back to straight strokes
        straight = _distinct(_hands_from(_dedupe(lines), center, radius))
        floating = [
            h
            for h in straight
            if h.attached > 0.15 * radius
            and h.line.length >= 0.3 * radius
            and h.line.hub_distance(center)
            < 0.6 * radius  # a stroke wholly in the marker annulus is a numeral
            and all(
                k.line.distance_to(h.line.midpoint) > max(6.0, 0.06 * radius)
                for k in hands
            )
        ]
        hands = _distinct(hands + floating)[:3] if hands else straight[:3]
    facts["hands"] = [h.as_fact(radius) for h in hands]
    facts["line_count"] = len(lines)

    overlap = bool(expected) and g.angle_gap(*expected_angles(*expected)) <= OVERLAP
    hard = False
    if len(hands) < 2 and not (overlap and hands):
        hard = True
        if not hands:
            notes.append("HARD FAIL: no hands detected inside the face")
        else:
            notes.append(
                "HARD FAIL: only 1 line detected inside the face; missing second hand (need hour and minute hands)"
            )

    # Two distinguishable hands.
    if len(hands) >= 2:
        gap = g.angle_gap(hands[0].bearing, hands[1].bearing)
        if gap >= HAND_SEPARATION or overlap:
            checks.append(
                g.Check(
                    "hands",
                    WEIGHTS["hands"],
                    WEIGHTS["hands"],
                    f"{len(hands)} strokes, {gap:.0f} deg apart",
                )
            )
        else:
            checks.append(
                g.Check("hands", 8, WEIGHTS["hands"], f"hands only {gap:.0f} deg apart")
            )
            notes.append(f"hands are not distinguishable: only {gap:.0f} deg apart")
    elif hands and overlap:
        checks.append(
            g.Check(
                "hands",
                16,
                WEIGHTS["hands"],
                "hands overlap at this time; one stroke accepted",
            )
        )
        notes.append(
            "hands overlap at the requested time; a single stroke was accepted"
        )
    else:
        checks.append(
            g.Check("hands", 0, WEIGHTS["hands"], f"{len(hands)} hand strokes")
        )

    # Hub alignment.
    error = _pivot(hands, center)
    if error is None:
        checks.append(g.Check("hub", 0, WEIGHTS["hub"], "no hands to align"))
    else:
        ratio = error / radius
        facts["hub_error_ratio"] = round(ratio, 3)
        checks.append(
            g.Check(
                "hub",
                WEIGHTS["hub"] * g.ramp(ratio, 0.05, 0.25),
                WEIGHTS["hub"],
                f"{ratio:.0%} of radius",
            )
        )
        if ratio > 0.05:
            what = "the line is" if len(hands) == 1 else "the hands meet"
            notes.append(
                f"off-center: {what} {ratio:.0%} of the face radius from the center (limit 5%)"
            )

    # Hand directions and relative lengths.
    if len(hands) >= 2:
        points, angle_notes, angle_facts = _angle_points(hands, expected)
        checks.append(g.Check("angles", points, WEIGHTS["angles"], str(angle_facts)))
        notes += angle_notes
        facts["angles"] = angle_facts
        ratio = hands[1].length / hands[0].length
        facts["hour_minute_length_ratio"] = round(ratio, 3)
        pts = (
            WEIGHTS["lengths"]
            * g.ramp(ratio, 0.85, 1.0)
            * g.ramp(hands[0].length / radius, 0.45, 0.2)
        )
        checks.append(
            g.Check("lengths", pts, WEIGHTS["lengths"], f"hour/minute {ratio:.2f}")
        )
        if ratio > 0.85:
            notes.append(
                f"hour hand is not clearly shorter than the minute hand (ratio {ratio:.2f})"
            )
    elif (
        overlap and hands
    ):  # the minute hand is all that can be judged when the hands coincide
        want = expected_angles(*expected)[1]
        err = g.angle_gap(hands[0].bearing, want)
        checks.append(
            g.Check(
                "angles",
                WEIGHTS["angles"] * g.ramp(err, MINUTE_TOLERANCE, 4 * MINUTE_TOLERANCE),
                WEIGHTS["angles"],
                f"overlapping hands, minute error {err:.0f} deg",
            )
        )
        checks.append(
            g.Check(
                "lengths",
                5.0,
                WEIGHTS["lengths"],
                "hands overlap; length order not judged",
            )
        )
    else:
        checks.append(g.Check("angles", 0, WEIGHTS["angles"], "needs two hands"))
        checks.append(g.Check("lengths", 0, WEIGHTS["lengths"], "needs two hands"))

    # Hour markers or numerals.
    covered = _marker_coverage(markers, face)
    facts["markers_covered"] = sorted(covered)
    checks.append(
        g.Check(
            "markers",
            WEIGHTS["markers"] * len(covered) / 12.0,
            WEIGHTS["markers"],
            f"{len(covered)}/12 hour positions marked",
        )
    )
    if len(covered) < 12:
        notes.append(
            f"hour markers or numerals: only {len(covered)}/12 positions marked"
        )
    if spec.get("numbered"):
        facts["numerals_unverified"] = "digits are located, not read (no OCR offline)"

    # Contrast of the hands against the face.
    if hands:
        ys, xs = np.nonzero(strokes)
        ink_rgb = tuple(float(v) for v in image[ys, xs].mean(axis=0))
        ratio = g.contrast_ratio(ink_rgb, fill)
        facts["hand_contrast"] = round(ratio, 2)
        checks.append(
            g.Check(
                "contrast",
                WEIGHTS["contrast"] * g.ramp(ratio, 4.5, 1.5),
                WEIGHTS["contrast"],
                f"{ratio:.1f}:1",
            )
        )
        if ratio < 3.0:
            notes.append(
                f"low contrast: hands are {ratio:.1f}:1 against the face (want 4.5:1)"
            )
    else:
        checks.append(g.Check("contrast", 0, WEIGHTS["contrast"], "no hands"))

    # Clean composition: hands inside, face sized and unclipped, nothing stray outside.
    inside = (
        all(math.dist(h.tip, center) <= 1.04 * radius for h in hands)
        if hands
        else False
    )
    inside = inside and not _overrun(image, segmentation, center, radius)
    sized = radius >= 0.12 * min(image.shape[:2])
    clipped = face.region.touches_border
    face_box = face.bbox
    stray = [
        r
        for r in segmentation.shapes()
        if r is not face.region
        and r.area >= image.shape[0] * image.shape[1] * 0.002
        and g.contrast_ratio(r.color, segmentation.background)
        >= 1.5  # dim view controls are not content
        and not (
            face_box[0] <= r.bbox[0]
            and face_box[1] <= r.bbox[1]
            and r.bbox[2] <= face_box[2]
            and r.bbox[3] <= face_box[3]
        )
    ]
    pts = 2.0 * inside + 1.0 * sized + 1.0 * (not clipped) + 1.0 * (not stray)
    checks.append(
        g.Check(
            "composition",
            pts,
            WEIGHTS["composition"],
            f"inside={inside} sized={sized} stray={len(stray)}",
        )
    )
    if hands and not inside:
        notes.append("a hand extends outside the clock face")
    if stray:
        notes.append(f"{len(stray)} stray shape(s) outside the clock face")

    return g.finish(
        "clock",
        checks,
        notes,
        hard_fail=hard,
        facts=facts,
        pass_score=pass_score,
        required=("face", "hands", "angles") if expected else ("face", "hands"),
    )


# ---------------------------------------------------------------------------
# Synthetic clocks (fixtures for tests and replays)
# ---------------------------------------------------------------------------


def render(
    hour=10,
    minute=10,
    *,
    size=(420, 420),
    numerals=True,
    ticks=False,
    face=(255, 255, 255),
    ink=(20, 20, 24),
    background=(28, 28, 28),
    hub_offset=(0.0, 0.0),
    hour_length=0.5,
    minute_length=0.78,
    hand_width=None,
    hands=2,
    dot_grid=True,
):
    """Draw a clean analog clock and return an ``HxWx3`` uint8 array.

    ``hub_offset`` is a fraction of the radius that shifts where the hands pivot, which makes
    off-centre clocks for the negative tests.
    """
    width, height = size
    canvas = g.Canvas(width, height, background)
    if dot_grid:
        canvas.dot_grid(26, (62, 62, 66))
    cx, cy, radius = width / 2, height / 2, min(width, height) * 0.42
    stroke = hand_width or max(3.0, radius * 0.035)
    if face is None:  # outline-only face: a ring in the ink colour over the background
        canvas.ring(cx, cy, radius - stroke / 2, stroke, ink)
    else:
        canvas.disc(cx, cy, radius, face)
    if numerals:
        for number in range(1, 13):
            angle = math.radians(number * 30.0)
            canvas.text(
                cx + math.sin(angle) * radius * 0.8,
                cy - math.cos(angle) * radius * 0.8,
                str(number),
                radius * 0.2,
                ink,
            )
    if ticks:
        for number in range(12):
            angle = math.radians(number * 30.0)
            near, far = radius * 0.84, radius * 0.95
            canvas.line(
                (cx + math.sin(angle) * near, cy - math.cos(angle) * near),
                (cx + math.sin(angle) * far, cy - math.cos(angle) * far),
                stroke * 0.8,
                ink,
            )
    px, py = cx + hub_offset[0] * radius, cy + hub_offset[1] * radius
    want_hour, want_minute = expected_angles(hour, minute)
    strokes = [
        (want_hour, hour_length, stroke * 1.35),
        (want_minute, minute_length, stroke),
    ]
    if hands == 1:
        strokes = strokes[1:]
    for angle, length, width_px in strokes:
        radians = math.radians(angle)
        canvas.line(
            (px, py),
            (
                px + math.sin(radians) * radius * length,
                py - math.cos(radians) * radius * length,
            ),
            width_px,
            ink,
        )
    canvas.disc(px, py, stroke * 1.2, ink)
    return canvas.image()

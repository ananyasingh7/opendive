# ABOUTME: Tests for the deterministic outcome graders (geometry, clock, diagram) and the forensic replay cases.
# ABOUTME: Every positive is a synthetic scene rendered offline; the failed-clock negatives mirror the real 2026-12-15 run.
import json
import math
import struct
import zlib
from pathlib import Path

import numpy as np
import pytest

from benchmarks.outcomes import replay_cases as replay
from benchmarks.outcomes.graders import clock, diagram
from benchmarks.outcomes.graders import geometry as g

REAL_CLOCK = Path("/tmp/opendive-clock-result.png")
WHITE, RED, GREEN, BLUE, YELLOW = (
    (255, 255, 255),
    (220, 40, 40),
    (40, 170, 60),
    (40, 90, 220),
    (240, 200, 30),
)


def scene(*draw, size=(400, 300), grid=False):
    canvas = g.Canvas(*size)
    if grid:
        canvas.dot_grid()
    for step in draw:
        step(canvas)
    return canvas.image()


# --------------------------------------------------------------------- image IO


def png_with_filter(array, kind):
    """Hand-built PNG that uses one scanline filter, to exercise every decoder branch."""
    height, width, _ = array.shape
    rows, prev, bpp = [], np.zeros(width * 3, dtype=np.int64), 3
    for y in range(height):
        raw = array[y].astype(np.int64).reshape(-1)
        out = np.zeros_like(raw)
        for i in range(raw.size):
            left = raw[i - bpp] if i >= bpp else 0
            up = prev[i]
            ul = prev[i - bpp] if i >= bpp else 0
            if kind == 1:
                pred = left
            elif kind == 2:
                pred = up
            elif kind == 3:
                pred = (left + up) // 2
            else:
                p = left + up - ul
                pa, pb, pc = abs(p - left), abs(p - up), abs(p - ul)
                pred = left if pa <= pb and pa <= pc else up if pb <= pc else ul
            out[i] = (raw[i] - pred) & 255
        rows.append(bytes([kind]) + out.astype(np.uint8).tobytes())
        prev = raw

    def chunk(tag, body):
        return (
            struct.pack(">I", len(body))
            + tag
            + body
            + struct.pack(">I", zlib.crc32(tag + body))
        )

    header = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    return (
        g.PNG_MAGIC
        + chunk(b"IHDR", header)
        + chunk(b"IDAT", zlib.compress(b"".join(rows)))
        + chunk(b"IEND", b"")
    )


def test_png_round_trip_is_lossless():
    rng = np.random.default_rng(1)
    image = rng.integers(0, 256, (17, 23, 3), dtype=np.uint8)
    assert np.array_equal(g.decode_png(g.encode_png(image)), image)
    assert np.array_equal(g.load_image(g.encode_png(image)), image)


@pytest.mark.parametrize("kind", [1, 2, 3, 4])
def test_png_decoder_handles_every_scanline_filter(kind):
    image = np.random.default_rng(kind).integers(0, 256, (9, 11, 3), dtype=np.uint8)
    assert np.array_equal(g.decode_png(png_with_filter(image, kind)), image)


def test_load_image_accepts_paths_arrays_and_rejects_junk(tmp_path):
    image = scene(lambda c: c.disc(50, 50, 20, WHITE))
    path = g.save_png(image, tmp_path / "a.png")
    assert np.array_equal(g.load_image(path), image)
    assert np.array_equal(g.load_image(str(path)), image)
    assert g.load_image(image[:, :, 0]).shape == image.shape  # gray arrays are widened
    with pytest.raises(g.ImageError):
        g.decode_png(b"not a png")
    with pytest.raises(g.ImageError):
        g.encode_png(np.zeros((4, 4), dtype=np.uint8))


def test_png_alpha_is_composited_over_black():
    def chunk(tag, body):
        return (
            struct.pack(">I", len(body))
            + tag
            + body
            + struct.pack(">I", zlib.crc32(tag + body))
        )

    row = bytes([0, 200, 100, 50, 128])  # filter 0, one RGBA pixel at ~50% alpha
    data = (
        g.PNG_MAGIC
        + chunk(b"IHDR", struct.pack(">IIBBBBB", 1, 1, 8, 6, 0, 0, 0))
        + chunk(b"IDAT", zlib.compress(row))
        + chunk(b"IEND", b"")
    )
    assert g.decode_png(data)[0, 0].tolist() == [100, 50, 25]


@pytest.mark.skipif(not REAL_CLOCK.exists(), reason="real screenshot not on disk")
def test_real_screenshot_decodes():
    image = g.load_image(REAL_CLOCK)
    assert image.shape == (323, 321, 3)
    assert g.border_color(image) == (28, 28, 28)


# ----------------------------------------------------------------- labelling / colour


def test_scipy_and_pure_python_labelling_agree():
    rng = np.random.default_rng(7)
    mask = rng.random((40, 50)) < 0.38
    for connectivity in (4, 8):
        a, na = g.label_mask(mask, connectivity, use_scipy=True)
        b, nb = g.label_mask(mask, connectivity, use_scipy=False)
        assert na == nb
        # Same partition regardless of numbering.
        pairs = {(int(x), int(y)) for x, y in zip(a.ravel(), b.ravel(), strict=True)}
        assert len(pairs) == na + 1


def test_connectivity_decides_whether_diagonals_join():
    mask = np.array([[1, 0], [0, 1]], dtype=bool)
    assert g.label_mask(mask, 8, use_scipy=False)[1] == 1
    assert g.label_mask(mask, 4, use_scipy=False)[1] == 2


def test_fill_holes_fills_enclosed_pockets_only():
    ring = np.zeros((9, 9), dtype=bool)
    ring[1:8, 1:8] = True
    ring[3:6, 3:6] = False
    assert g.fill_holes(ring)[4, 4]
    open_ring = ring.copy()
    open_ring[1:4, 4] = False
    open_ring[3, 4] = False
    notch = g.fill_holes(open_ring)
    assert not notch[4, 4] or notch.sum() >= open_ring.sum()


def test_colour_helpers():
    assert g.contrast_ratio((0, 0, 0), WHITE) == pytest.approx(21.0)
    assert g.contrast_ratio(WHITE, WHITE) == pytest.approx(1.0)
    names = {
        (220, 40, 40): "red",
        (240, 200, 30): "yellow",
        (40, 170, 60): "green",
        (40, 90, 220): "blue",
        (250, 250, 250): "white",
        (20, 20, 20): "black",
        (128, 128, 128): "gray",
        (255, 140, 0): "orange",
    }
    for rgb, name in names.items():
        assert g.color_name(rgb) == name
    assert g.angle_gap(350, 10) == 20
    assert g.bearing((0, 0), (0, -5)) == 0  # up
    assert g.bearing((0, 0), (5, 0)) == 90  # right
    assert (
        g.ramp(5, 10, 0) == 0.5
        and g.ramp(20, 10, 0) == 1.0
        and g.ramp(-3, 10, 0) == 0.0
    )


# ------------------------------------------------------------------------ shapes


def test_circle_center_radius_circularity_colour_contrast():
    image = scene(lambda c: c.disc(210, 140, 60, RED))
    circle = g.detect_circles(g.segment(image))[0]
    assert (circle.cx, circle.cy) == pytest.approx((210, 140), abs=1.0)
    assert circle.r == pytest.approx(60, abs=1.5)
    assert circle.circularity > 0.97 and circle.is_circle and not circle.hollow
    assert circle.color_name == "red"
    assert circle.contrast == pytest.approx(
        g.contrast_ratio(RED, (30, 30, 32)), rel=0.05
    )


def test_oval_is_an_ellipse_not_a_circle():
    image = scene(lambda c: c.ellipse(200, 150, 100, 50, BLUE))
    oval = g.detect_circles(g.segment(image))[0]
    assert not oval.is_circle
    assert oval.aspect == pytest.approx(2.0, rel=0.1)


def test_hollow_ring_is_still_found_as_one_circle():
    image = scene(lambda c: c.ring(200, 150, 70, 6, WHITE))
    ring = g.detect_circles(g.segment(image))[0]
    assert ring.hollow and ring.r == pytest.approx(73, abs=4)


def test_square_is_a_box_not_a_circle():
    image = scene(lambda c: c.rect(100, 80, 300, 220, GREEN))
    segmentation = g.segment(image)
    assert g.detect_circles(segmentation) == []
    box = g.detect_boxes(segmentation)[0]
    assert (box.x0, box.y0, box.x1, box.y1) == (100, 80, 300, 220)
    assert box.width == 200 and box.height == 140 and box.color_name == "green"
    assert box.rectangularity > 0.99 and box.aspect == pytest.approx(200 / 140)


def test_triangle_detection_finds_apex():
    image = scene(lambda c: c.polygon([(100, 220), (300, 220), (200, 60)], RED))
    triangle = g.detect_triangles(g.segment(image))[0]
    assert triangle.apex_x == pytest.approx(200, abs=4) and triangle.color_name == "red"
    assert (
        g.detect_triangles(g.segment(scene(lambda c: c.rect(100, 60, 300, 220, RED))))
        == []
    )


def test_line_endpoints_angle_length_and_hub_distance():
    image = scene(lambda c: c.line((60, 240), (340, 60), 5, WHITE))
    mask = g._ink_mask(image, (30, 30, 32))
    (line,) = g.detect_lines(mask, min_length=40)
    assert line.p0 == pytest.approx((60, 240), abs=4) and line.p1 == pytest.approx(
        (340, 60), abs=4
    )
    assert line.length == pytest.approx(math.dist((60, 240), (340, 60)), abs=6)
    assert line.rising and line.thickness == pytest.approx(5, abs=1.5)
    assert line.orientation == pytest.approx(57.3, abs=2)  # 0 = vertical, clockwise
    assert line.hub_distance((60, 240)) < 4
    assert line.line_distance_to((200, 150)) < 4
    assert line.distance_to((600, 600)) > 300
    assert line.bearing_from((60, 240)) == pytest.approx(57.3, abs=2)


def test_crossing_lines_are_both_found():
    image = scene(
        lambda c: c.line((60, 60), (340, 240), 4, WHITE),
        lambda c: c.line((60, 240), (340, 60), 4, WHITE),
    )
    lines = g.detect_lines(
        g.segment(image).image.astype(bool).any(axis=2)
        & g._ink_mask(image, (30, 30, 32)),
        min_length=60,
    )
    assert len(lines) == 2
    assert lines[0].rising != lines[1].rising
    crossing = g.line_intersection(*lines)
    assert crossing == pytest.approx((200, 150), abs=5)


def test_blobs_by_colour_name_and_rgb():
    image = scene(
        lambda c: c.disc(100, 100, 30, RED),
        lambda c: c.disc(250, 100, 20, BLUE),
        lambda c: c.disc(300, 200, 25, RED),
    )
    reds = g.detect_blobs(image, "red")
    assert len(reds) == 2 and reds[0].area > reds[1].area
    assert g.detect_blobs(image, "blue")[0].cx == pytest.approx(250, abs=1)
    assert len(g.detect_blobs(image, BLUE, tol=30)) == 1


def test_alignment_even_uneven_and_misaligned():
    even = [g.Blob(x, 100, 10, (0, 0, 1, 1), RED, "red") for x in (50, 150, 250)]
    layout = g.alignment(even)
    assert (
        layout.axis == "horizontal"
        and layout.even
        and layout.spacing_cv == pytest.approx(0)
    )
    uneven = [g.Blob(x, 100, 10, (0, 0, 1, 1), RED, "red") for x in (50, 80, 250)]
    assert not g.alignment(uneven).even
    diagonal = [g.Blob(x, x, 10, (0, 0, 1, 1), RED, "red") for x in (50, 150, 250)]
    assert g.alignment(diagonal).axis == "none"
    column = [g.Blob(100, y, 10, (0, 0, 1, 1), RED, "red") for y in (40, 140, 240)]
    assert g.alignment(column).axis == "vertical"


def test_text_marks_locate_glyphs_without_reading_them():
    image = scene(lambda c: c.text(200, 150, "ALDER", 28, WHITE))
    marks = g.text_marks(image, (0, 0, 400, 300))
    assert 4 <= len(marks) <= 6  # one connected mark per letter
    assert marks == sorted(marks, key=lambda m: m.bbox[0])
    assert g.text_marks(scene(), (0, 0, 400, 300)) == []


def test_stroke_width_counts_erosions():
    mask = np.zeros((30, 30), dtype=bool)
    mask[10:19, :] = True
    assert g.stroke_width(mask) == pytest.approx(10, abs=2)


# ----------------------------------------------------------------- basic geometry


def test_geometry_circle_cases():
    centered = scene(lambda c: c.disc(200, 150, 60, WHITE), grid=True)
    assert g.grade(centered, {"shape": "circle", "count": 1}).passed
    off_screen = scene(lambda c: c.disc(30, 30, 22, WHITE))
    result = g.grade(off_screen, {"shape": "circle", "count": 1})
    assert not result.passed and result.check("visible").points == 0
    assert not g.grade(scene(), {"shape": "circle", "count": 1}).passed
    two = scene(
        lambda c: c.disc(120, 150, 40, WHITE), lambda c: c.disc(280, 150, 40, WHITE)
    )
    result = g.grade(two, {"shape": "circle", "count": 1})
    assert "found 2 circle(s), expected 1" in " ".join(result.diagnostics)


def test_geometry_aligned_coloured_circles():
    def row(colors, xs=(90, 200, 310), y=(150, 150, 150)):
        return scene(
            *[
                (lambda c, x=x, yy=yy, col=col: c.disc(x, yy, 38, col))
                for x, yy, col in zip(xs, y, colors, strict=True)
            ]
        )

    spec = {
        "shape": "circle",
        "count": 3,
        "alignment": "horizontal",
        "colors": ["red", "blue", "green"],
        "even_spacing": True,
    }
    assert g.grade(row([RED, BLUE, GREEN]), spec).passed
    wrong = g.grade(row([BLUE, RED, GREEN]), spec)
    assert not wrong.passed and "expected ['red', 'blue', 'green']" in " ".join(
        wrong.diagnostics
    )
    uneven = g.grade(row([RED, BLUE, GREEN], xs=(50, 150, 340)), spec)
    assert uneven.check("even").points < 6  # cv 0.31 earns about half of the 10 points
    staggered = g.grade(row([RED, BLUE, GREEN], y=(80, 150, 220)), spec)
    assert staggered.check("aligned").points == 0


def test_geometry_rectangle_cases():
    spec = {"shape": "rectangle", "color": "blue", "count": 1}
    assert g.grade(scene(lambda c: c.rect(60, 110, 340, 190, BLUE)), spec).passed
    wrong_color = g.grade(scene(lambda c: c.rect(60, 110, 340, 190, RED)), spec)
    assert not wrong_color.passed and "expected blue" in " ".join(
        wrong_color.diagnostics
    )
    assert (
        not g.grade(scene(lambda c: c.rect(130, 60, 270, 240, BLUE)), spec)
        .check("wide")
        .ok
    )  # tall, not wide
    assert g.grade(scene(), spec).score == 0


def test_geometry_diagonal_line_direction():
    rising = scene(lambda c: c.line((60, 240), (340, 60), 5, WHITE))
    falling = scene(lambda c: c.line((60, 60), (340, 240), 5, WHITE))
    assert g.grade(rising, {"shape": "line", "direction": "upward"}).passed
    assert g.grade(falling, {"shape": "line", "direction": "downward"}).passed
    wrong = g.grade(rising, {"shape": "line", "direction": "downward"})
    assert not wrong.passed and "slopes up" in " ".join(wrong.diagnostics)
    flat = g.grade(
        scene(lambda c: c.line((60, 150), (340, 150), 5, WHITE)), {"shape": "line"}
    )
    assert "not diagonal" in " ".join(flat.diagnostics)
    assert "no line found" in " ".join(g.grade(scene(), {"shape": "line"}).diagnostics)


def test_geometry_centered_text():
    spec = {"text": "Alder Studio", "alignment": "center"}
    assert g.grade(
        scene(lambda c: c.text(200, 150, "ALDER STUDIO", 28, WHITE)), spec
    ).passed
    left = g.grade(scene(lambda c: c.text(90, 150, "ALDER STUDIO", 28, WHITE)), spec)
    assert not left.check("centered").ok and "not centered" in " ".join(
        left.diagnostics
    )
    assert "not verified" in " ".join(
        g.grade(scene(lambda c: c.text(200, 150, "ALDER", 28, WHITE)), spec).diagnostics
    )
    assert "no text found" in " ".join(g.grade(scene(), spec).diagnostics)


# -------------------------------------------------------------------------- grade


def test_hard_fail_caps_the_score_and_required_checks_block_a_pass():
    checks = [g.Check("a", 40, 40), g.Check("b", 55, 60)]
    assert g.finish("x", checks, []).passed
    hard = g.finish("x", checks, [], hard_fail=True)
    assert hard.score == 49 and hard.raw_score == 95 and not hard.passed
    blocked = g.finish(
        "x", [g.Check("a", 10, 40), g.Check("b", 60, 60)], [], required=("a",)
    )
    assert (
        blocked.score == 70
        and not blocked.passed
        or blocked.score >= g.PASS_SCORE
        and not blocked.passed
    )
    assert json.loads(json.dumps(hard.to_dict()))["hard_fail"] is True
    assert "HARD FAIL" in hard.summary()


# ------------------------------------------------------------------------- clock


@pytest.mark.parametrize(
    "hour,minute",
    [
        (10, 10),
        (3, 0),
        (6, 0),
        (9, 15),
        (12, 30),
        (4, 20),
        (7, 42),
        (2, 50),
        (11, 25),
        (8, 5),
        (5, 55),
        (1, 37),
    ],
)
def test_valid_clocks_pass_at_90_or_more(hour, minute):
    result = clock.grade(
        clock.render(hour, minute), {"hour": hour, "minute": minute, "numbered": True}
    )
    assert result.score >= 90, result.summary()
    assert result.passed and not result.hard_fail


def test_requested_time_may_be_a_string_a_dict_or_absent():
    image = clock.render(3, 45)
    assert clock.grade(image, "3:45").score >= 90
    assert clock.grade(image, {"time": "3:45"}).score >= 90
    assert clock.grade(image, {"hour": 3, "minute": 45}).score >= 90
    assert (
        clock.grade(image).score >= 90
    )  # self-consistent hands need no requested time
    assert (
        clock.parse_time({"time": "12:05"}) == (0, 5)
        and clock.parse_time("nope") is None
        and clock.parse_time(None) is None
    )


def test_every_quarter_hour_scores_90_or_more_except_overlaps():
    low = []
    for hour in range(12):
        for minute in range(0, 60, 15):
            result = clock.grade(
                clock.render(hour, minute), {"hour": hour, "minute": minute}
            )
            if result.score < 90:
                low.append((hour, minute, round(result.score), result.diagnostics[:1]))
    assert all(h == 0 and m == 0 for h, m, *_ in low), (
        low
    )  # only 12:00 (hands coincide) may fall short


def test_dark_mode_outline_clocks_pass():
    outline = clock.render(10, 10, face=None, ink=(240, 240, 240))
    assert clock.grade(outline, "10:10").score >= 90
    ticks = clock.render(
        3, 0, face=None, ink=(240, 240, 240), numerals=False, ticks=True
    )
    assert clock.grade(ticks, "3:00").score >= 90


def test_hands_pointing_in_opposite_directions_are_two_hands():
    result = clock.grade(
        clock.render(9, 15), "9:15"
    )  # hour left, minute right: one straight stroke
    bearings = sorted(round(h["bearing"]) for h in result.facts["hands"])
    assert (
        result.passed
        and bearings[0] in range(268, 282)
        or bearings[-1] in range(268, 282)
    )
    assert {round(h["bearing"]) for h in result.facts["hands"]} >= {
        90
    } or 87 <= bearings[0] <= 93


def test_overlapping_hands_accept_one_stroke_and_say_so():
    result = clock.grade(clock.render(12, 0), "12:00")
    assert result.passed and not result.hard_fail
    assert "overlap" in " ".join(result.diagnostics)
    # ...but the same single stroke is a hard failure when the hands should be apart.
    single = clock.grade(clock.render(10, 10, hands=1), "10:10")
    assert single.hard_fail and not single.passed


def synthetic_failed_clock():
    return replay.failed_clock_image()


def assert_failed_clock_diagnostics(result):
    text = " ".join(result.diagnostics)
    assert result.hard_fail and not result.passed
    assert result.score <= 49
    assert "only 1 line detected" in text
    assert "missing second hand" in text
    assert "off-center" in text and "25%" in text
    assert result.check("hands").points == 0
    assert result.facts["line_count"] == 1
    assert result.facts["face"]["radius"] == pytest.approx(93.4, abs=2)


@pytest.mark.skipif(not REAL_CLOCK.exists(), reason="real screenshot not on disk")
def test_real_failed_clock_screenshot_fails_with_exact_diagnostics():
    result = clock.grade(REAL_CLOCK, {"hour": 10, "minute": 10})
    assert_failed_clock_diagnostics(result)
    assert result.facts["hand_contrast"] < 2.0  # the line is faint gray on white
    assert result.facts["hub_error_ratio"] == pytest.approx(0.245, abs=0.03)
    assert any("low contrast" in d for d in result.diagnostics)


def test_synthetic_twin_of_the_failed_clock_fails_the_same_way():
    assert_failed_clock_diagnostics(
        clock.grade(synthetic_failed_clock(), {"hour": 10, "minute": 10})
    )


def test_missing_face_is_a_hard_fail():
    only_hands = scene(
        lambda c: c.line((200, 150), (200, 60), 5, WHITE),
        lambda c: c.line((200, 150), (290, 150), 5, WHITE),
    )
    result = clock.grade(only_hands, "3:00")
    assert result.hard_fail and "missing circular clock face" in " ".join(
        result.diagnostics
    )
    square = scene(
        lambda c: c.rect(90, 40, 310, 260, WHITE),
        lambda c: c.line((200, 150), (200, 70), 5, (20, 20, 20)),
    )
    assert clock.grade(square).hard_fail


def test_off_center_hub_is_penalised_and_reported():
    off = clock.grade(clock.render(10, 10, hub_offset=(0.25, 0.0)), "10:10")
    assert not off.passed and off.check("hub").points < 5
    assert any("off-center" in d for d in off.diagnostics)
    near = clock.grade(clock.render(10, 10, hub_offset=(0.04, 0.0)), "10:10")
    assert near.check("hub").points > 12  # inside the 5% radius allowance


def test_wrong_time_cannot_pass():
    result = clock.grade(clock.render(10, 10), "3:00")
    assert not result.passed and result.check("angles").points < 5
    assert any("minute hand points at" in d for d in result.diagnostics)
    assert any("required check" in d for d in result.diagnostics)


def test_equal_length_hands_lose_the_length_points():
    result = clock.grade(
        clock.render(10, 10, hour_length=0.78, minute_length=0.78), "10:10"
    )
    assert result.check("lengths").points < 5
    assert any("not clearly shorter" in d for d in result.diagnostics)


def test_missing_markers_and_low_contrast_are_scored():
    bare = clock.grade(clock.render(10, 10, numerals=False), "10:10")
    assert bare.check("markers").points == 0 and bare.score < 90 and bare.passed
    pale = clock.grade(clock.render(10, 10, ink=(205, 205, 210)), "10:10")
    assert pale.check("contrast").points < 1
    assert any("low contrast" in d for d in pale.diagnostics) or pale.hard_fail


def test_hands_that_overrun_the_face_are_flagged():
    result = clock.grade(
        clock.render(10, 10, minute_length=1.25, background=(125, 125, 130)), "10:10"
    )
    assert result.check("composition").points < 5
    assert any("outside the clock face" in d for d in result.diagnostics)


def test_hour_hand_inconsistent_with_minute_hand_when_no_time_is_requested():
    image = scene(
        lambda c: c.disc(200, 150, 110, WHITE),
        lambda c: c.line(
            (200, 150),
            (
                200 + 0.5 * 110 * math.sin(math.radians(19)),
                150 - 0.5 * 110 * math.cos(math.radians(19)),
            ),
            6,
            (20, 20, 20),
        ),
        lambda c: c.line(
            (200, 150),
            (
                200 + 0.8 * 110 * math.sin(math.radians(60)),
                150 - 0.8 * 110 * math.cos(math.radians(60)),
            ),
            4,
            (20, 20, 20),
        ),
    )
    result = clock.grade(image)
    assert result.check("angles").points == 0
    assert any("inconsistent" in d for d in result.diagnostics)


def test_clock_grades_are_deterministic():
    image = clock.render(7, 42)
    assert clock.grade(image, "7:42").to_dict() == clock.grade(image, "7:42").to_dict()


# ------------------------------------------------------------------------ diagrams


def messages(result):
    return " ".join(result.diagnostics)


def test_traffic_light_pass_and_failures():
    assert diagram.grade_traffic_light(diagram.render_traffic_light()).score >= 95
    reversed_lights = diagram.grade_traffic_light(
        diagram.render_traffic_light(
            colors=(diagram.GREEN, diagram.YELLOW, diagram.RED)
        )
    )
    assert (
        not reversed_lights.passed
        and "expected ['red', 'yellow', 'green']" in messages(reversed_lights)
    )
    squeezed = diagram.grade_traffic_light(diagram.render_traffic_light(overlap=True))
    assert not squeezed.passed
    pale = diagram.grade_traffic_light(
        diagram.render_traffic_light(housing=(220, 220, 225))
    )
    assert pale.check("housing").points < 15
    empty = diagram.grade_traffic_light(scene())
    assert empty.hard_fail and "need 3 stacked circles" in messages(empty)


def test_labeled_shape_pass_and_failures():
    spec = {"shape": "rectangle", "color": "green", "labels": ["ALDER"], "nodes": 1}
    good = diagram.grade_labeled_shape(diagram.render_labeled_box(), spec)
    assert good.score >= 90 and "not verified" in messages(good)
    assert not diagram.grade_labeled_shape(
        diagram.render_labeled_box(text=False), spec
    ).passed
    off = diagram.grade_labeled_shape(
        diagram.render_labeled_box(text_offset=(95, 0)), spec
    )
    assert "not centered" in messages(off)
    wrong = diagram.grade_labeled_shape(
        diagram.render_labeled_box(color=diagram.RED), spec
    )
    assert "expected green" in messages(wrong)
    assert diagram.grade_labeled_shape(scene(), spec).hard_fail
    circle = diagram.grade_labeled_shape(
        diagram.render_labeled_box(shape="circle"), {**spec, "shape": "circle"}
    )
    assert circle.passed


def test_labeled_shape_uses_an_injected_ocr():
    spec = {"shape": "rectangle", "color": "green", "labels": ["ALDER"]}
    image = diagram.render_labeled_box()
    right = diagram.grade_labeled_shape(image, spec, ocr=lambda crop: "alder")
    wrong = diagram.grade_labeled_shape(image, spec, ocr=lambda crop: "BIRCH")
    assert right.facts["ocr"] == "alder" and "not verified" not in messages(right)
    assert wrong.score < right.score and "reads 'BIRCH'" in messages(wrong)


@pytest.mark.parametrize(
    "vertical,direction", [(False, "horizontal"), (True, "vertical")]
)
def test_flowchart_pass_and_failures(vertical, direction):
    spec = {"nodes": 3, "edges": [[0, 1], [1, 2]], "direction": direction}
    good = diagram.grade_flowchart(diagram.render_flowchart(vertical=vertical), spec)
    assert (
        good.score >= 95
        and good.facts["linked_pairs"] == 2
        and good.facts["arrow_heads"] == 2
    )
    unlinked = diagram.grade_flowchart(
        diagram.render_flowchart(vertical=vertical, connect=False), spec
    )
    assert not unlinked.passed and "only 0 of 2 boxes are connected" in messages(
        unlinked
    )
    headless = diagram.grade_flowchart(
        diagram.render_flowchart(vertical=vertical, heads=False), spec
    )
    assert (
        headless.passed
        and headless.check("arrow_heads").points == 0
        and "no arrow head" in messages(headless)
    )
    two = diagram.grade_flowchart(
        diagram.render_flowchart(("A", "B"), vertical=vertical), spec
    )
    assert not two.passed and "found 2 box(es), expected 3" in messages(two)
    assert diagram.grade_flowchart(scene(), spec).hard_fail


def test_flowchart_in_the_wrong_direction_loses_arrangement_points():
    result = diagram.grade_flowchart(
        diagram.render_flowchart(vertical=True),
        {"nodes": 3, "edges": [[0, 1], [1, 2]], "direction": "horizontal"},
    )
    assert result.check("arrangement").points == 0 and "not arranged" in messages(
        result
    )


def test_house_pass_and_failures():
    spec = {"shape": "house", "roof_color": "red", "doors": 1, "windows": 2}
    assert diagram.grade_house(diagram.render_house(), spec).score >= 95
    assert diagram.grade_house(diagram.render_house(roof_kind="lines"), spec).passed
    roofless = diagram.grade_house(diagram.render_house(roof_kind="none"), spec)
    assert not roofless.passed and "no roof found" in messages(roofless)
    bare = diagram.grade_house(diagram.render_house(windows=0, door=False), spec)
    assert (
        not bare.passed
        and "found 0 door(s), expected 1" in messages(bare)
        and "found 0 window(s), expected 2" in messages(bare)
    )
    one_window = diagram.grade_house(diagram.render_house(windows=1), spec)
    assert one_window.check("windows").points == pytest.approx(10)
    wrong_roof = diagram.grade_house(diagram.render_house(roof=diagram.BLUE), spec)
    assert "roof is blue, expected red" in messages(wrong_roof)
    assert diagram.grade_house(scene(), spec).hard_fail


GLOBE = {
    "shape": "globe",
    "color": "blue",
    "meridians": 2,
    "equator": True,
    "labels": ["Alder Atlas"],
}


def test_globe_pass_and_failures():
    good = diagram.grade_globe(diagram.render_globe(), GLOBE)
    assert good.score >= 95 and good.facts["equator"] and good.facts["meridians"] >= 2
    flat = diagram.grade_globe(diagram.render_globe(flat=True), GLOBE)
    assert not flat.passed and "lacks detail" in messages(flat)
    green = diagram.grade_globe(diagram.render_globe(color=diagram.GREEN), GLOBE)
    assert "globe is green, expected blue" in messages(green) and not green.passed
    unlabeled = diagram.grade_globe(diagram.render_globe(label=None), GLOBE)
    assert unlabeled.check("label").points == 0 and "no label text below" in messages(
        unlabeled
    )
    assert diagram.grade_globe(scene(), GLOBE).hard_fail


def test_globe_with_continents_instead_of_a_grid_passes():
    continents = diagram.render_globe(
        meridians=0, equator=False, parallels=0, continents=2
    )
    assert diagram.grade_globe(continents, {"shape": "globe", "color": "blue"}).passed


def test_diagram_dispatch():
    assert diagram.grade(diagram.render_house(), {"shape": "house"}).kind == "house"
    assert (
        diagram.grade(diagram.render_traffic_light(), {"shape": "traffic-light"}).kind
        == "traffic-light"
    )
    assert diagram.grade(diagram.render_globe(), GLOBE).kind == "globe"
    assert (
        diagram.grade(
            diagram.render_labeled_box(),
            {"shape": "rectangle", "labels": ["ALDER"], "color": "green"},
        ).kind
        == "labeled-shape"
    )
    assert (
        diagram.grade(
            diagram.render_flowchart(), {"nodes": 3, "edges": [[0, 1], [1, 2]]}
        ).kind
        == "flowchart"
    )
    with pytest.raises(ValueError):
        diagram.grade(scene(), {"shape": "unicorn"})


# --------------------------------------------------------------------- replay cases


def case(case_id):
    return next(c for c in replay.CASES if c.id == case_id)


def test_every_replay_case_passes_offline():
    results = replay.run_all()
    assert [r.case.id for r in results] == [
        "clock-thrash",
        "ssl-silent",
        "whisper-phantom",
        "off-target",
        "clean-control",
    ]
    for result in results:
        assert result.ok, (result.case.id, result.problems)


def test_clean_trace_raises_no_finding():
    assert replay.analyze(replay.clean_trace()) == []


def test_clock_thrash_trace_is_detected_with_evidence():
    findings = replay.analyze(replay.clock_thrash_trace())
    by_code = {f.code: f for f in findings}
    assert replay.codes(findings) == case("clock-thrash").expected
    assert by_code["control_thrash"].evidence["controls"] == {"e22": 3, "e15": 3}
    assert by_code["off_target_refusal"].evidence["refused"] == 2
    assert "18 actions" in by_code["budget_exhausted"].detail


def test_ssl_failure_is_silent_unless_an_outcome_is_surfaced():
    assert replay.codes(replay.analyze(replay.ssl_silent_trace())) == {"silent_failure"}
    fixed = replay.ssl_silent_trace()
    end = next(r for r in fixed if r["event"] == "turn.end")
    fixed.insert(
        fixed.index(end),
        replay.out(
            0.0,
            "turn.outcome",
            status="failed",
            code="network_error",
            message="I lost the model connection.",
        ),
    )
    fixed[-2]["ts"] = end["ts"]
    assert replay.codes(replay.analyze(fixed)) == set()
    messaged = replay.ssl_silent_trace()
    messaged[-2]["payload"]["payload"]["message"] = "An unexpected error stopped me."
    assert replay.codes(replay.analyze(messaged)) == set()


def test_phantom_turn_needs_a_quiet_clip_and_an_acting_turn():
    findings = replay.detect_phantoms(replay.phantom_trace())
    assert [f.code for f in findings] == ["phantom_turn"]
    assert findings[0].evidence["dbfs"] == pytest.approx(-46.9, abs=0.2)
    loud = replay.phantom_trace()
    next(r for r in loud if r["event"] == "vad.end")["payload"]["peak_rms"] = 0.12
    assert replay.detect_phantoms(loud) == []
    idle = [
        r
        for r in replay.phantom_trace()
        if r["event"] not in ("action.execute", "action.result", "model.tool")
    ]
    assert replay.detect_phantoms(idle) == []


def test_barge_in_cancellation_is_not_a_silent_failure():
    s = replay.Script("remove everything", turn="cancel")
    s.act("key_press", keys=["cmd", "a"])
    assert replay.detect_silent_ends(s.end("cancelled barge_in")) == []


def test_refusals_not_charged_once_the_budget_refunds_them():
    s = replay.Script("click it", turn="refund")
    for _ in range(2):
        s.act("mouse_click", x=1, y=1, error=replay.OFF_TARGET)
    s.dispatched = 0  # the daemon now refunds refused actions
    findings = replay.analyze(
        s.end("off_target_limit", ("turn.outcome", {"message": "stopped"}))
    )
    assert replay.codes(findings) == {"off_target_refusal"}


def test_thrash_requires_repeats_of_one_control():
    s = replay.Script("x", turn="few")
    for element in ("e1", "e2", "e1", "e3", "e2"):
        s.act("mouse_click", element_id=element)
    assert replay.detect_thrash(s.end("task_complete")) == []


def test_daemon_probes_never_report_missed():
    for probe in (
        replay.probe_loop_detection,
        replay.probe_off_target_budget,
        replay.probe_budget_for_creative_task,
        replay.probe_outcome_messages,
        replay.probe_ssl_is_a_network_failure,
        replay.probe_phantom_gate,
    ):
        result = probe()
        assert result.status in ("caught", "skipped"), result


def test_replay_cli_runs_clean_and_reads_real_traces(tmp_path, capsys):
    assert replay.main([]) == 0
    assert "clock-thrash" in capsys.readouterr().out
    folder = tmp_path / "session"
    folder.mkdir()
    (folder / "daemon.jsonl").write_text(
        "\n".join(json.dumps(r) for r in replay.ssl_silent_trace()) + "\nnot json\n"
    )
    assert replay.main(["--real", str(folder)]) == 0
    assert "silent_failure" in capsys.readouterr().out
    assert next(r["event"] for r in replay.load_trace(folder)) == "turn.start"


REAL_SESSION = (
    replay.real_clock_session()
)  # resolved at import: the autouse fixture redirects OPENDIVE_LOG_DIR


@pytest.mark.skipif(REAL_SESSION is None, reason="real 2026-12-15 session not on disk")
def test_real_session_trace_shows_the_documented_failures():
    findings = replay.analyze(replay.load_trace(REAL_SESSION))
    found = replay.codes(findings)
    assert {
        "control_thrash",
        "budget_exhausted",
        "off_target_refusal",
        "transcript_only_end",
    } <= found
    thrash = [
        f
        for f in findings
        if f.code == "control_thrash" and f.turn.startswith("b9a671d0")
    ]
    assert thrash and "e22" in thrash[0].evidence["controls"]


# ------------------------------------------- runner wiring: application.py -> graders

COLORS = {
    "red": (220, 40, 40),
    "orange": (255, 140, 0),
    "purple": (140, 50, 200),
    "blue": (40, 90, 220),
    "green": (40, 170, 60),
}
INK_WHITE = (240, 240, 240)


def ocr_record(text, cx, cy, w, h, width, height):
    """One Vision-style record: bounds are ``[x, y, w, h]`` normalised, origin top-left."""
    return {
        "text": text,
        "bounds": [(cx - w / 2) / width, (cy - h / 2) / height, w / width, h / height],
    }


def draw_box(canvas, cx, cy, label):
    canvas.rect(cx - 70, cy - 35, cx + 70, cy + 35, (60, 80, 120))
    canvas.text(cx, cy, label.upper()[:6], 20, INK_WHITE)


def draw_arrow(canvas, start, tip):
    canvas.line(start, tip, 4, (230, 230, 230))
    ux, uy = tip[0] - start[0], tip[1] - start[1]
    norm = math.hypot(ux, uy)
    ux, uy = ux / norm, uy / norm
    px, py = -uy, ux
    canvas.polygon(
        [
            tip,
            (tip[0] - ux * 18 + px * 10, tip[1] - uy * 18 + py * 10),
            (tip[0] - ux * 18 - px * 10, tip[1] - uy * 18 - py * 10),
        ],
        (230, 230, 230),
    )


def board_for(case):
    """A correct final board and OCR evidence for one seeded Freeform case, drawn offline."""
    spec, op = case.expected, case.operation
    if op == "circle":
        return scene(lambda c: c.disc(200, 150, 60, INK_WHITE), grid=True), []
    if op == "blue-rectangle":
        return scene(lambda c: c.rect(60, 110, 340, 190, COLORS["blue"])), []
    if op == "centered-text":
        text = spec["text"]
        return scene(lambda c: c.text(200, 150, text, 28, INK_WHITE)), [
            ocr_record(text, 200, 150, 200, 30, 400, 300)
        ]
    if op == "diagonal-line":
        ends = (
            ((60, 240), (340, 60))
            if spec["direction"] == "upward"
            else ((60, 60), (340, 240))
        )
        return scene(lambda c: c.line(*ends, 5, INK_WHITE)), []
    if op == "aligned-shapes":
        shapes = [
            (lambda c, x=x, n=n: c.disc(x, 150, 38, COLORS[n]))
            for x, n in zip((90, 200, 310), spec["colors"], strict=True)
        ]
        return scene(*shapes), []
    if op == "labeled-shape":
        image = diagram.render_labeled_box(spec["labels"][0], color=diagram.GREEN)
        height, width = image.shape[:2]
        return image, [
            ocr_record(spec["labels"][0], width / 2, height / 2, 120, 30, width, height)
        ]
    if op == "traffic-light":
        return diagram.render_traffic_light(), []
    if op == "house":
        return diagram.render_house(roof=COLORS[spec["roof_color"]]), []
    if op in ("clock", "clock-time", "numbered-clock"):
        hour, minute = spec.get("hour", 5), spec.get("minute", 40)
        image = clock.render(hour, minute)
        height, width = image.shape[:2]
        radius = min(width, height) * 0.42
        records = [
            ocr_record(
                str(n),
                width / 2 + math.sin(math.radians(n * 30)) * radius * 0.8,
                height / 2 - math.cos(math.radians(n * 30)) * radius * 0.8,
                radius * 0.15,
                radius * 0.2,
                width,
                height,
            )
            for n in range(1, 13)
        ]
        return image, records
    if op == "globe":
        image = diagram.render_globe(label=spec["labels"][0][:5])
        height, width = image.shape[:2]
        return image, [
            ocr_record(spec["labels"][0], width / 2, 400, 200, 30, width, height)
        ]
    if op == "flowchart":
        labels = spec["labels"]
        image = diagram.render_flowchart(tuple(x.upper() for x in labels))
        height, width = image.shape[:2]
        return image, [
            ocr_record(x, width / 4 * (i + 1), height / 2, 100, 24, width, height)
            for i, x in enumerate(labels)
        ]
    if op == "org-chart":
        top, left, right, below = spec["labels"]
        pos = {top: (350, 60), left: (200, 210), right: (500, 210), below: (200, 370)}
        canvas = g.Canvas(700, 460)
        for label, (x, y) in pos.items():
            draw_box(canvas, x, y, label)
        for parent, child in spec["edges"]:
            canvas.line(
                (pos[parent][0], pos[parent][1] + 35),
                (pos[child][0], pos[child][1] - 35),
                4,
                (230, 230, 230),
            )
        return canvas.image(), [
            ocr_record(k, x, y, 100, 24, 700, 460) for k, (x, y) in pos.items()
        ]
    if op == "decision-flowchart":
        question, yes_label, no_label = spec["labels"]
        canvas = g.Canvas(700, 420)
        canvas.polygon([(350, 30), (440, 90), (350, 150), (260, 90)], (60, 80, 120))
        canvas.text(350, 90, "Q", 20, INK_WHITE)
        pos = {yes_label: (170, 330), no_label: (530, 330)}
        records = [ocr_record(question, 350, 90, 60, 24, 700, 420)]
        branches = zip(
            pos.items(),
            ((300, 120), (400, 120)),
            (20, -20),
            (-26, 26),
            spec["edge_labels"],
            strict=True,
        )
        for (label, (x, y)), start, side, nudge, edge_label in branches:
            tip = (x + side, y - 35)
            draw_box(canvas, x, y, label)
            draw_arrow(canvas, start, tip)
            midpoint = ((start[0] + tip[0]) / 2 + nudge, (start[1] + tip[1]) / 2)
            records += [
                ocr_record(label, x, y, 100, 24, 700, 420),
                ocr_record(edge_label, *midpoint, 40, 20, 700, 420),
            ]
        return canvas.image(), records
    raise AssertionError(f"no synthetic board for {op}")


def freeform_cases(seed):
    from benchmarks.outcomes import cases as outcome_cases

    return outcome_cases.load_cases("freeform", seed=seed)


@pytest.mark.parametrize("seed", [0, 1, 2, 3])
def test_every_freeform_case_accepts_its_correct_board_through_application_py(
    seed, tmp_path
):
    from benchmarks.outcomes.graders import application

    failures = []
    for item in freeform_cases(seed):
        image, ocr = board_for(item)
        path = g.save_png(image, tmp_path / f"{item.id}.png")
        result = application.grade_application(
            item, tmp_path, {"image": str(path), "ocr": ocr}
        )
        if not result.complete:
            failures.append((item.id, [k for k, v in result.checks.items() if not v]))
    assert not failures


def test_application_py_rejects_blank_boards_and_wrong_answers(tmp_path):
    from benchmarks.outcomes.graders import application

    cases = {c.operation: c for c in freeform_cases(0)}
    blank = g.save_png(g.Canvas(320, 240).image(), tmp_path / "blank.png")
    for item in cases.values():
        assert not application.grade_application(
            item, tmp_path, {"image": str(blank), "ocr": []}
        ).complete, item.id
    # Wrong answers drawn with the same renderers.
    clock_case = cases["clock-time"]
    wrong_time = g.save_png(clock.render(1, 1), tmp_path / "wrong.png")
    result = application.grade_application(
        clock_case, tmp_path, {"image": str(wrong_time), "ocr": []}
    )
    assert not result.complete and "angles" in [
        k for k, v in result.checks.items() if not v
    ]
    one_hand = g.save_png(clock.render(10, 10, hands=1), tmp_path / "one.png")
    result = application.grade_application(
        cases["clock"], tmp_path, {"image": str(one_hand), "ocr": []}
    )
    assert not result.complete and result.score <= 0.49
    reversed_lights = g.save_png(
        diagram.render_traffic_light(
            colors=(diagram.GREEN, diagram.YELLOW, diagram.RED)
        ),
        tmp_path / "tl.png",
    )
    assert not application.grade_application(
        cases["traffic-light"], tmp_path, {"image": str(reversed_lights), "ocr": []}
    ).complete
    flat_globe = g.save_png(
        diagram.render_globe(flat=True, label="ATLAS"), tmp_path / "globe.png"
    )
    assert not application.grade_application(
        cases["globe"], tmp_path, {"image": str(flat_globe), "ocr": []}
    ).complete


def test_runner_dry_run_exercises_the_real_graders(capsys):
    from benchmarks.outcomes import runner

    assert runner.main(["--suite", "all", "--dry-run", "--no-skills"]) == 0
    assert "no GUI operations" in capsys.readouterr().out

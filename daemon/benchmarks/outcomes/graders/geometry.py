# ABOUTME: Deterministic, model-independent shape detection (circles, boxes, lines, blobs) on screenshots, numpy only.
# ABOUTME: Also hosts the shared Grade/Check result types, a PNG codec and a tiny synthetic Canvas used by tests.
"""Pillow, OpenCV and scikit-image are not installed in ``daemon/.venv``, so this module
decodes PNG with ``zlib``, segments by colour with numpy and fits shapes from image moments.
JPEG is decoded through Pillow when present, else macOS ``sips``; PNG needs neither.

Conventions: pixel coordinates are ``(x, y)`` with the origin top-left. Bearings are clock
style: 0 degrees points up, 90 right, 180 down, 270 left, always clockwise.
"""

import itertools
import math
import shutil
import struct
import subprocess
import tempfile
import zlib
from dataclasses import dataclass, field
from pathlib import Path

import numpy as np

PASS_SCORE = 75.0


class ImageError(ValueError):
    """The image could not be decoded with the installed packages."""


# ---------------------------------------------------------------------------
# Grade result types shared by every grader
# ---------------------------------------------------------------------------


@dataclass(frozen=True)
class Check:
    name: str
    points: float
    max_points: float
    detail: str = ""

    @property
    def ok(self):
        return self.points >= self.max_points - 1e-9


@dataclass
class Grade:
    kind: str
    score: float
    passed: bool
    hard_fail: bool
    checks: list
    diagnostics: list
    facts: dict = field(default_factory=dict)
    raw_score: float = 0.0

    def check(self, name):
        return next(c for c in self.checks if c.name == name)

    def to_dict(self):
        return {
            "kind": self.kind,
            "score": round(self.score, 1),
            "raw_score": round(self.raw_score, 1),
            "passed": self.passed,
            "hard_fail": self.hard_fail,
            "checks": [
                {
                    "name": c.name,
                    "points": round(c.points, 1),
                    "max": c.max_points,
                    "detail": c.detail,
                }
                for c in self.checks
            ],
            "diagnostics": list(self.diagnostics),
            "facts": self.facts,
        }

    def summary(self):
        verdict = "HARD FAIL" if self.hard_fail else "PASS" if self.passed else "FAIL"
        return f"{self.kind}: {self.score:.0f}/100 {verdict}; " + "; ".join(
            self.diagnostics
        )


def finish(
    kind,
    checks,
    diagnostics,
    *,
    hard_fail=False,
    facts=None,
    pass_score=PASS_SCORE,
    hard_cap=49.0,
    required=(),
):
    """Sum the checks. A hard failure caps the score so it can never read as a pass.

    ``required`` names checks that must earn at least 70% of their points to pass at all, so a
    clock showing the wrong time or a traffic light in the wrong order cannot pass on the rest.
    """
    raw = sum(c.points for c in checks)
    score = min(raw, hard_cap) if hard_fail else raw
    weak = [
        c.name for c in checks if c.name in required and c.points < 0.7 * c.max_points
    ]
    passed = not hard_fail and score >= pass_score and not weak
    if weak and score >= pass_score and not hard_fail:
        diagnostics = [*diagnostics, f"required check(s) failed: {', '.join(weak)}"]
    return Grade(
        kind,
        score,
        passed,
        hard_fail,
        list(checks),
        list(diagnostics),
        facts or {},
        raw,
    )


def ramp(value, full, zero):
    """1.0 at ``full``, 0.0 at ``zero``, linear between (works for either direction)."""
    if full == zero:
        return 1.0 if value == full else 0.0
    return float(min(1.0, max(0.0, (value - zero) / (full - zero))))


# ---------------------------------------------------------------------------
# PNG codec (8 and 16 bit, non-interlaced) and image loading
# ---------------------------------------------------------------------------

PNG_MAGIC = b"\x89PNG\r\n\x1a\n"
CHANNELS = {0: 1, 2: 3, 3: 1, 4: 2, 6: 4}


def _chunks(data):
    pos = len(PNG_MAGIC)
    while pos + 8 <= len(data):
        (length,) = struct.unpack(">I", data[pos : pos + 4])
        kind = data[pos + 4 : pos + 8]
        yield kind, data[pos + 8 : pos + 8 + length]
        pos += 12 + length


def _unfilter(raw, height, stride, bpp):
    out = np.zeros((height, stride), dtype=np.uint8)
    prev = np.zeros(stride, dtype=np.uint8)
    pos = 0
    for y in range(height):
        kind = raw[pos]
        line = np.frombuffer(raw, dtype=np.uint8, count=stride, offset=pos + 1)
        pos += stride + 1
        if kind == 0:
            row = line.copy()
        elif kind == 1:
            row = np.empty(stride, dtype=np.uint8)
            for c in range(bpp):
                row[c::bpp] = np.cumsum(line[c::bpp], dtype=np.uint64) & 0xFF
        elif kind == 2:
            row = (line.astype(np.uint16) + prev) & 0xFF
            row = row.astype(np.uint8)
        elif kind in (3, 4):
            row = bytearray(line.tobytes())
            above = prev.tobytes()
            for i in range(stride):
                left = row[i - bpp] if i >= bpp else 0
                up = above[i]
                if kind == 3:
                    row[i] = (row[i] + ((left + up) >> 1)) & 0xFF
                else:
                    ul = above[i - bpp] if i >= bpp else 0
                    p = left + up - ul
                    pa, pb, pc = abs(p - left), abs(p - up), abs(p - ul)
                    pred = left if pa <= pb and pa <= pc else up if pb <= pc else ul
                    row[i] = (row[i] + pred) & 0xFF
            row = np.frombuffer(bytes(row), dtype=np.uint8)
        else:
            raise ImageError(f"bad PNG filter {kind}")
        out[y] = row
        prev = out[y]
    return out


def decode_png(data):
    """PNG bytes to an ``HxWx3`` uint8 RGB array (alpha is composited over black)."""
    if not data.startswith(PNG_MAGIC):
        raise ImageError("not a PNG")
    header, palette, idat = None, None, []
    for kind, body in _chunks(data):
        if kind == b"IHDR":
            header = struct.unpack(">IIBBBBB", body)
        elif kind == b"PLTE":
            palette = np.frombuffer(body, dtype=np.uint8).reshape(-1, 3)
        elif kind == b"IDAT":
            idat.append(body)
    if header is None or not idat:
        raise ImageError("truncated PNG")
    width, height, depth, color, _, _, interlace = header
    if interlace or depth not in (8, 16) or color not in CHANNELS:
        raise ImageError(
            f"unsupported PNG (depth={depth} color={color} interlace={interlace})"
        )
    channels = CHANNELS[color]
    bytes_per_sample = depth // 8
    bpp = channels * bytes_per_sample
    raw = zlib.decompress(b"".join(idat))
    pixels = _unfilter(raw, height, width * bpp, bpp)
    if depth == 16:
        pixels = pixels.reshape(height, width * channels, 2)[:, :, 0]
    pixels = pixels.reshape(height, width, channels)
    if color == 3:
        if palette is None:
            raise ImageError("palette PNG without PLTE")
        return palette[pixels[:, :, 0]]
    if color in (0, 4):
        gray = pixels[:, :, :1]
        rgb = np.repeat(gray, 3, axis=2)
        alpha = pixels[:, :, 1:2] if color == 4 else None
    else:
        rgb = pixels[:, :, :3]
        alpha = pixels[:, :, 3:4] if color == 6 else None
    if alpha is not None:
        rgb = (rgb.astype(np.uint16) * alpha // 255).astype(np.uint8)
    return np.ascontiguousarray(rgb)


def encode_png(array):
    """``HxWx3`` uint8 to PNG bytes (filter 0, so decoding is fast)."""
    rgb = np.ascontiguousarray(np.asarray(array, dtype=np.uint8))
    if rgb.ndim != 3 or rgb.shape[2] != 3:
        raise ImageError("encode_png needs an HxWx3 array")
    height, width, _ = rgb.shape
    scan = np.zeros((height, width * 3 + 1), dtype=np.uint8)
    scan[:, 1:] = rgb.reshape(height, width * 3)

    def chunk(kind, body):
        crc = zlib.crc32(kind + body) & 0xFFFFFFFF
        return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", crc)

    header = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    return (
        PNG_MAGIC
        + chunk(b"IHDR", header)
        + chunk(b"IDAT", zlib.compress(scan.tobytes(), 6))
        + chunk(b"IEND", b"")
    )


def save_png(array, path):
    Path(path).write_bytes(encode_png(array))
    return Path(path)


def _decode_other(path):
    try:
        from PIL import Image  # optional; not installed in daemon/.venv

        with Image.open(path) as image:
            return np.asarray(image.convert("RGB"), dtype=np.uint8)
    except ImportError:
        pass
    sips = shutil.which("sips")
    if not sips:
        raise ImageError(
            f"{path}: JPEG/other formats need Pillow or macOS sips; convert to PNG"
        )
    with tempfile.TemporaryDirectory() as folder:
        target = Path(folder) / "frame.png"
        done = subprocess.run(
            [sips, "-s", "format", "png", str(path), "--out", str(target)],
            capture_output=True,
            check=False,
            timeout=30,
        )
        if done.returncode or not target.exists():
            raise ImageError(f"sips could not convert {path}")
        return decode_png(target.read_bytes())


def load_image(source):
    """Accept an ndarray, PNG bytes, or a path; return ``HxWx3`` uint8 RGB."""
    if isinstance(source, np.ndarray):
        array = source
        if array.ndim == 2:
            array = np.repeat(array[:, :, None], 3, axis=2)
        return np.ascontiguousarray(array[:, :, :3].astype(np.uint8))
    if isinstance(source, bytes | bytearray):
        return decode_png(bytes(source))
    path = Path(source)
    data = path.read_bytes()
    return decode_png(data) if data.startswith(PNG_MAGIC) else _decode_other(path)


# ---------------------------------------------------------------------------
# Colour helpers
# ---------------------------------------------------------------------------


def luminance(rgb):
    """WCAG relative luminance of an sRGB triple (0..255)."""
    channel = []
    for value in rgb:
        v = float(value) / 255.0
        channel.append(v / 12.92 if v <= 0.03928 else ((v + 0.055) / 1.055) ** 2.4)
    return 0.2126 * channel[0] + 0.7152 * channel[1] + 0.0722 * channel[2]


def contrast_ratio(a, b):
    la, lb = luminance(a), luminance(b)
    hi, lo = max(la, lb), min(la, lb)
    return (hi + 0.05) / (lo + 0.05)


def color_distance(a, b):
    return float(math.dist([float(x) for x in a], [float(x) for x in b]))


def hsv(rgb):
    r, g, b = (float(x) / 255.0 for x in rgb)
    high, low = max(r, g, b), min(r, g, b)
    delta = high - low
    if delta == 0:
        hue = 0.0
    elif high == r:
        hue = 60.0 * (((g - b) / delta) % 6)
    elif high == g:
        hue = 60.0 * ((b - r) / delta + 2)
    else:
        hue = 60.0 * ((r - g) / delta + 4)
    return hue, (0.0 if high == 0 else delta / high), high


HUES = (
    ("red", 0, 18),
    ("orange", 18, 40),
    ("yellow", 40, 70),
    ("green", 70, 165),
    ("cyan", 165, 195),
    ("blue", 195, 255),
    ("purple", 255, 300),
    ("pink", 300, 340),
    ("red", 340, 361),
)


def color_name(rgb):
    """Coarse human colour name: hue buckets plus black/white/gray for low saturation."""
    hue, sat, val = hsv(rgb)
    if val < 0.18:
        return "black"
    if sat < 0.18:
        return "white" if val > 0.85 else "gray"
    for name, low, high in HUES:
        if low <= hue < high:
            return name
    return "red"


# ---------------------------------------------------------------------------
# Connected components
# ---------------------------------------------------------------------------


def _label_runs(mask, connectivity):
    """Run-length union-find labelling; identical output contract to scipy.ndimage.label."""
    height = mask.shape[0]
    reach = 1 if connectivity == 8 else 0
    parent = [0]

    def find(x):
        while parent[x] != x:
            parent[x] = parent[parent[x]]
            x = parent[x]
        return x

    runs, previous = [], []
    for y in range(height):
        padded = np.concatenate(([0], mask[y].astype(np.int8), [0]))
        edges = np.diff(padded)
        starts, ends = np.flatnonzero(edges == 1), np.flatnonzero(edges == -1)
        current, j = [], 0
        for start, end in zip(starts.tolist(), ends.tolist(), strict=True):
            while j < len(previous) and previous[j][1] + reach <= start:
                j += 1
            label, k = 0, j
            while k < len(previous) and previous[k][0] < end + reach:
                other = find(previous[k][2])
                if label == 0:
                    label = other
                elif other != label:
                    parent[max(label, other)] = min(label, other)
                    label = min(label, other)
                k += 1
            if label == 0:
                label = len(parent)
                parent.append(label)
            current.append((start, end, label))
            runs.append((y, start, end, label))
        previous = current
    roots = {}
    labels = np.zeros(mask.shape, dtype=np.int32)
    for y, start, end, label in runs:
        root = find(label)
        labels[y, start:end] = roots.setdefault(root, len(roots) + 1)
    return labels, len(roots)


def label_mask(mask, connectivity=8, *, use_scipy=None):
    """Label connected foreground pixels. Returns ``(labels, count)``; background is 0."""
    mask = np.asarray(mask, dtype=bool)
    if use_scipy is not False:
        try:
            from scipy import ndimage

            structure = np.ones((3, 3), dtype=int) if connectivity == 8 else None
            labels, count = ndimage.label(mask, structure=structure)
            return labels.astype(np.int32), int(count)
        except ImportError:
            if use_scipy:
                raise
    return _label_runs(mask, connectivity)


def fill_holes(mask):
    """Fill background pockets fully enclosed by the foreground (returns a new array)."""
    padded = np.pad(np.asarray(mask, dtype=bool), 1)
    labels, _ = label_mask(~padded, connectivity=4)
    outside = labels[0, 0]
    return (padded | (labels != outside))[1:-1, 1:-1]


@dataclass
class Region:
    """A connected area of one colour cluster, cropped to its bounding box."""

    color: tuple
    area: int
    bbox: tuple  # x0, y0, x1, y1 (x1/y1 exclusive)
    mask: np.ndarray
    touches_border: bool = False
    _filled: np.ndarray | None = field(default=None, repr=False)

    @property
    def width(self):
        return self.bbox[2] - self.bbox[0]

    @property
    def height(self):
        return self.bbox[3] - self.bbox[1]

    @property
    def filled(self):
        if self._filled is None:
            self._filled = fill_holes(self.mask)
        return self._filled

    @property
    def filled_area(self):
        return int(self.filled.sum())

    @property
    def hollow(self):
        return self.filled_area > self.area * 1.15

    @property
    def centroid(self):
        ys, xs = np.nonzero(self.filled)
        return self.bbox[0] + float(xs.mean()) + 0.5, self.bbox[1] + float(
            ys.mean()
        ) + 0.5

    @property
    def fill_ratio(self):
        return self.filled_area / max(1, self.width * self.height)


def components(mask, *, min_area=1, connectivity=8, use_scipy=None):
    """Connected components of a boolean mask as :class:`Region` objects (color unset)."""
    labels, count = label_mask(mask, connectivity, use_scipy=use_scipy)
    if not count:
        return []
    height, width = labels.shape
    flat = labels.ravel()
    order = np.argsort(flat, kind="stable")
    counts = np.bincount(flat, minlength=count + 1)
    out, cursor = [], int(counts[0])
    for label in range(1, count + 1):
        size = int(counts[label])
        index = order[cursor : cursor + size]
        cursor += size
        if size < min_area:
            continue
        ys, xs = np.divmod(index, width)
        x0, x1, y0, y1 = (
            int(xs.min()),
            int(xs.max()) + 1,
            int(ys.min()),
            int(ys.max()) + 1,
        )
        crop = np.zeros((y1 - y0, x1 - x0), dtype=bool)
        crop[ys - y0, xs - x0] = True
        border = x0 == 0 or y0 == 0 or x1 == width or y1 == height
        out.append(Region((0, 0, 0), size, (x0, y0, x1, y1), crop, border))
    return out


# ---------------------------------------------------------------------------
# Colour segmentation
# ---------------------------------------------------------------------------


@dataclass
class Segmentation:
    image: np.ndarray
    background: tuple
    regions: list  # every Region, background included (flagged by is_background)

    def shapes(self):
        """Regions that are not the page background."""
        return [r for r in self.regions if not self.is_background(r)]

    def is_background(self, region):
        return (
            region.touches_border and color_distance(region.color, self.background) < 30
        )

    @property
    def size(self):
        return self.image.shape[1], self.image.shape[0]


def border_color(image):
    ring = np.concatenate([image[0], image[-1], image[:, 0], image[:, -1]])
    return tuple(int(v) for v in np.median(ring, axis=0))


def segment(image, *, tol=38.0, max_colors=18, min_area=None):
    """Cluster pixels by colour then split clusters into connected regions.

    ``min_area`` defaults to 0.02 percent of the frame, which drops the Freeform dot grid and
    anti-aliasing slivers while keeping 6 px strokes.
    """
    image = load_image(image)
    height, width = image.shape[:2]
    min_area = min_area or max(12, int(height * width * 0.0002))
    flat = image.reshape(-1, 3).astype(np.int32)
    todo = np.arange(flat.shape[0])
    seeds = []
    for _ in range(max_colors):
        if todo.size < flat.shape[0] * 0.004:
            break
        sample = flat[todo]
        keys = (
            (sample[:, 0] >> 4) * 256 + (sample[:, 1] >> 4) * 16 + (sample[:, 2] >> 4)
        )
        top = np.bincount(keys).argmax()
        seed = sample[keys == top].mean(axis=0)
        near = np.sqrt(((sample - seed) ** 2).sum(axis=1)) <= tol
        seed = sample[near].mean(axis=0)
        seeds.append(tuple(round(float(v)) for v in seed))
        todo = todo[~(np.sqrt(((sample - seed) ** 2).sum(axis=1)) <= tol)]
    palette = np.array(seeds, dtype=np.float32)
    nearest = np.empty(flat.shape[0], dtype=np.int16)
    best = np.full(flat.shape[0], np.inf, dtype=np.float32)
    nearest[:] = -1
    for index, seed in enumerate(palette):
        distance = np.sqrt(((flat - seed) ** 2).sum(axis=1)).astype(np.float32)
        take = (distance < best) & (distance <= tol * 1.6)
        best[take], nearest[take] = distance[take], index
    nearest = nearest.reshape(height, width)
    regions = []
    for index, seed in enumerate(seeds):
        for region in components(nearest == index, min_area=min_area):
            region.color = seed
            regions.append(region)
    return Segmentation(image, border_color(image), regions)


# ---------------------------------------------------------------------------
# Shapes
# ---------------------------------------------------------------------------


def _moments(mask):
    ys, xs = np.nonzero(mask)
    cx, cy = float(xs.mean()), float(ys.mean())
    cov = np.cov(np.vstack([xs - cx, ys - cy])) if xs.size > 2 else np.eye(2)
    values, vectors = np.linalg.eigh(cov)
    major = vectors[:, 1]
    semi_a, semi_b = (
        2.0 * math.sqrt(max(values[1], 1e-9)),
        2.0 * math.sqrt(max(values[0], 1e-9)),
    )
    return cx + 0.5, cy + 0.5, semi_a, semi_b, math.atan2(major[1], major[0])


def _ellipse_iou(mask, cx, cy, semi_a, semi_b, theta):
    height, width = mask.shape
    pad = int(max(semi_a, semi_b)) + 2
    ys, xs = np.mgrid[-pad : height + pad, -pad : width + pad]
    dx, dy = xs + 0.5 - cx, ys + 0.5 - cy
    u = dx * math.cos(theta) + dy * math.sin(theta)
    v = -dx * math.sin(theta) + dy * math.cos(theta)
    ideal = (u / semi_a) ** 2 + (v / semi_b) ** 2 <= 1.0
    padded = np.pad(mask, pad)
    union = (ideal | padded).sum()
    return float((ideal & padded).sum() / union) if union else 0.0


@dataclass
class Circle:
    cx: float
    cy: float
    r: float  # equivalent radius, sqrt(area / pi)
    rx: float
    ry: float
    circularity: float  # IoU with the ideal ellipse of the same moments
    color: tuple
    color_name: str
    contrast: float  # WCAG ratio against the page background
    hollow: bool
    area: int
    bbox: tuple
    region: Region = field(repr=False, default=None)

    @property
    def aspect(self):
        return max(self.rx, self.ry) / max(1e-9, min(self.rx, self.ry))

    @property
    def is_circle(self):
        return self.aspect <= 1.15


@dataclass
class Box:
    x0: float
    y0: float
    x1: float
    y1: float
    rectangularity: float  # filled area / bounding box
    color: tuple
    color_name: str
    contrast: float
    hollow: bool
    area: int
    region: Region = field(repr=False, default=None)

    @property
    def width(self):
        return self.x1 - self.x0

    @property
    def height(self):
        return self.y1 - self.y0

    @property
    def cx(self):
        return (self.x0 + self.x1) / 2

    @property
    def cy(self):
        return (self.y0 + self.y1) / 2

    @property
    def aspect(self):
        return self.width / max(1e-9, self.height)


@dataclass
class Triangle:
    x0: float
    y0: float
    x1: float
    y1: float
    apex_x: float
    color: tuple
    color_name: str
    area: int
    region: Region = field(repr=False, default=None)

    @property
    def cx(self):
        return (self.x0 + self.x1) / 2

    @property
    def cy(self):
        return (self.y0 + self.y1) / 2


@dataclass
class Blob:
    cx: float
    cy: float
    area: int
    bbox: tuple
    color: tuple
    color_name: str
    solidity: float = 1.0


def _stats(segmentation, region):
    return (
        region.color,
        color_name(region.color),
        contrast_ratio(region.color, segmentation.background),
    )


def merged_shapes(segmentation):
    """Everything that is not background, merged into connected silhouettes.

    A globe whose meridians split its fill into slices is still one round silhouette. Each
    silhouette takes the colour covering most of its pixels.
    """
    height, width = segmentation.image.shape[:2]
    owner = np.full((height, width), -1, dtype=np.int32)
    shapes = segmentation.shapes()
    for index, region in enumerate(shapes):
        x0, y0, x1, y1 = region.bbox
        owner[y0:y1, x0:x1][region.mask] = index
    out = []
    for blob in components(owner >= 0, min_area=1):
        x0, y0, x1, y1 = blob.bbox
        votes = np.bincount(owner[y0:y1, x0:x1][blob.mask], minlength=len(shapes))
        by_color = {}
        for index, count in enumerate(votes):
            by_color[shapes[index].color] = by_color.get(shapes[index].color, 0) + int(
                count
            )
        blob.color = max(by_color, key=by_color.get)
        out.append(blob)
    return out


def detect_circles(
    segmentation, *, min_iou=0.84, min_area=None, max_aspect=2.5, merge=False
):
    """Circles and ovals (hole-filled silhouettes), largest first. ``merge`` joins touching colours."""
    segmentation = (
        segmentation
        if isinstance(segmentation, Segmentation)
        else segment(segmentation)
    )
    floor = (
        min_area or segmentation.image.shape[0] * segmentation.image.shape[1] * 0.0006
    )
    out = []
    for region in merged_shapes(segmentation) if merge else segmentation.shapes():
        if region.filled_area < floor or min(region.width, region.height) < 6:
            continue
        mask = region.filled
        cx, cy, semi_a, semi_b, theta = _moments(mask)
        if semi_a / semi_b > max_aspect:
            continue
        iou = _ellipse_iou(mask, cx, cy, semi_a, semi_b, theta)
        if iou < min_iou:
            continue
        color, name, contrast = _stats(segmentation, region)
        x0, y0 = region.bbox[:2]
        out.append(
            Circle(
                x0 + cx,
                y0 + cy,
                math.sqrt(region.filled_area / math.pi),
                semi_a,
                semi_b,
                iou,
                color,
                name,
                contrast,
                region.hollow,
                region.filled_area,
                region.bbox,
                region,
            )
        )
    return sorted(out, key=lambda c: -c.area)


def detect_boxes(segmentation, *, min_fill=0.85, min_area=None, circle_iou=0.9):
    """Axis-aligned rectangles and rounded boxes, largest first."""
    segmentation = (
        segmentation
        if isinstance(segmentation, Segmentation)
        else segment(segmentation)
    )
    floor = (
        min_area or segmentation.image.shape[0] * segmentation.image.shape[1] * 0.0006
    )
    out = []
    for region in segmentation.shapes():
        if region.filled_area < floor or min(region.width, region.height) < 6:
            continue
        if region.fill_ratio < min_fill:
            continue
        cx, cy, semi_a, semi_b, theta = _moments(region.filled)
        if _ellipse_iou(region.filled, cx, cy, semi_a, semi_b, theta) >= circle_iou:
            continue
        color, name, contrast = _stats(segmentation, region)
        x0, y0, x1, y1 = region.bbox
        out.append(
            Box(
                x0,
                y0,
                x1,
                y1,
                region.fill_ratio,
                color,
                name,
                contrast,
                region.hollow,
                region.filled_area,
                region,
            )
        )
    return sorted(out, key=lambda b: -b.area)


def detect_triangles(segmentation, *, min_area=None):
    """Upright isosceles triangles (narrow top, wide base, about half the bounding box)."""
    segmentation = (
        segmentation
        if isinstance(segmentation, Segmentation)
        else segment(segmentation)
    )
    floor = (
        min_area or segmentation.image.shape[0] * segmentation.image.shape[1] * 0.0006
    )
    out = []
    for region in segmentation.shapes():
        if region.filled_area < floor or region.width < 8 or region.height < 8:
            continue
        if not 0.4 <= region.fill_ratio <= 0.62:
            continue
        mask, rows = region.filled, region.height
        top = mask[: max(1, rows // 6)].sum(axis=1).mean() / region.width
        base = mask[-max(1, rows // 6) :].sum(axis=1).mean() / region.width
        if top > 0.3 or base < 0.7:
            continue
        columns = np.nonzero(mask[0])[0]
        apex = region.bbox[0] + (
            float(columns.mean()) if columns.size else region.width / 2
        )
        x0, y0, x1, y1 = region.bbox
        out.append(
            Triangle(
                x0,
                y0,
                x1,
                y1,
                apex,
                region.color,
                color_name(region.color),
                region.filled_area,
                region,
            )
        )
    return sorted(out, key=lambda t: -t.area)


def color_names(image):
    """Vectorised :func:`color_name` for every pixel (an object array of names)."""
    rgb = image.astype(np.float32) / 255.0
    high, low = rgb.max(axis=2), rgb.min(axis=2)
    delta = high - low
    safe = np.where(delta == 0, 1.0, delta)
    r, g_, b = rgb[..., 0], rgb[..., 1], rgb[..., 2]
    hue = (
        np.where(
            high == r,
            ((g_ - b) / safe) % 6,
            np.where(high == g_, (b - r) / safe + 2, (r - g_) / safe + 4),
        )
        * 60.0
    )
    hue = np.where(delta == 0, 0.0, hue)
    sat = np.where(high == 0, 0.0, delta / np.where(high == 0, 1.0, high))
    names = np.full(image.shape[:2], "red", dtype=object)
    for name, start, end in HUES:
        names[(hue >= start) & (hue < end)] = name
    names[sat < 0.18] = "gray"
    names[(sat < 0.18) & (high > 0.85)] = "white"
    names[high < 0.18] = "black"
    return names


def detect_blobs(image, color=None, *, tol=70.0, min_area=20):
    """Blobs of a colour: a colour name (``"red"``), an ``(r, g, b)`` triple, or ``None`` for all."""
    image = load_image(image)
    if color is None:
        mask = np.ones(image.shape[:2], dtype=bool)
    elif isinstance(color, str):
        mask = color_names(image) == color
    else:
        mask = (
            np.sqrt(((image.astype(np.int32) - np.array(color)) ** 2).sum(axis=2))
            <= tol
        )
    out = []
    for region in components(mask, min_area=min_area):
        y0 = region.bbox[1]
        ys, xs = np.nonzero(region.mask)
        rgb = tuple(int(v) for v in image[ys + y0, xs + region.bbox[0]].mean(axis=0))
        solidity = region.area / max(1, region.filled_area)
        out.append(
            Blob(
                region.bbox[0] + float(xs.mean()) + 0.5,
                y0 + float(ys.mean()) + 0.5,
                region.area,
                region.bbox,
                rgb,
                color_name(rgb),
                solidity,
            )
        )
    return sorted(out, key=lambda b: -b.area)


# ---------------------------------------------------------------------------
# Lines (iterative Hough segment extraction)
# ---------------------------------------------------------------------------


@dataclass
class Line:
    p0: tuple  # left-most endpoint (top-most when vertical)
    p1: tuple
    length: float
    thickness: float
    votes: int

    @property
    def vector(self):
        return self.p1[0] - self.p0[0], self.p1[1] - self.p0[1]

    @property
    def orientation(self):
        """Undirected bearing in [0, 180): 0 is vertical, 90 horizontal."""
        dx, dy = self.vector
        return math.degrees(math.atan2(dx, -dy)) % 180.0

    @property
    def rising(self):
        """True when the line climbs on screen as it goes left to right."""
        dx, dy = self.vector
        return dx != 0 and dy < 0

    @property
    def midpoint(self):
        return (self.p0[0] + self.p1[0]) / 2, (self.p0[1] + self.p1[1]) / 2

    def distance_to(self, point):
        """Perpendicular distance from ``point`` to the segment."""
        (x0, y0), (x1, y1) = self.p0, self.p1
        dx, dy = x1 - x0, y1 - y0
        span = dx * dx + dy * dy
        t = (
            0.0
            if span == 0
            else max(
                0.0, min(1.0, ((point[0] - x0) * dx + (point[1] - y0) * dy) / span)
            )
        )
        return math.hypot(point[0] - (x0 + t * dx), point[1] - (y0 + t * dy))

    def line_distance_to(self, point):
        """Distance from ``point`` to the infinite line through the segment."""
        (x0, y0), (x1, y1) = self.p0, self.p1
        span = math.hypot(x1 - x0, y1 - y0)
        return (
            abs((x1 - x0) * (y0 - point[1]) - (x0 - point[0]) * (y1 - y0)) / span
            if span
            else 0.0
        )

    def tip_from(self, hub):
        """The endpoint farthest from ``hub``."""
        return max((self.p0, self.p1), key=lambda p: math.dist(p, hub))

    def hub_distance(self, hub):
        """Distance from ``hub`` to the nearest endpoint, so a hand floating off the hub reads far."""
        return min(math.dist(self.p0, hub), math.dist(self.p1, hub))

    def bearing_from(self, hub):
        """Clock bearing (0 = up, clockwise) from ``hub`` to the far endpoint."""
        return bearing(hub, self.tip_from(hub))


def bearing(origin, target):
    return (
        math.degrees(math.atan2(target[0] - origin[0], -(target[1] - origin[1])))
        % 360.0
    )


def angle_gap(a, b):
    """Smallest absolute difference between two bearings in degrees."""
    return abs((a - b + 180.0) % 360.0 - 180.0)


def line_intersection(a, b):
    """Intersection of the infinite lines through two :class:`Line` segments, or ``None``."""
    (x1, y1), (x2, y2) = a.p0, a.p1
    (x3, y3), (x4, y4) = b.p0, b.p1
    den = (x1 - x2) * (y3 - y4) - (y1 - y2) * (x3 - x4)
    if abs(den) < 1e-9:
        return None
    t = ((x1 - x3) * (y3 - y4) - (y1 - y3) * (x3 - x4)) / den
    return x1 + t * (x2 - x1), y1 + t * (y2 - y1)


def stroke_width(mask, limit=40):
    """Thickest stroke in a mask, in pixels, found by counting 3x3 erosions until it vanishes."""
    current = np.asarray(mask, dtype=bool)
    rounds = 0
    while current.any() and rounds < limit:
        padded = np.pad(current, 1)
        current = np.logical_and.reduce(
            [
                padded[dy : dy + current.shape[0], dx : dx + current.shape[1]]
                for dy in range(3)
                for dx in range(3)
            ]
        )
        rounds += 1
    return 2.0 * rounds


def _near_run(points, member, band):
    """Which of ``points`` lie within ``band`` of any pixel in ``member`` (a short, rejected run)."""
    if not len(points):
        return np.zeros(0, dtype=bool)
    box_lo, box_hi = member.min(axis=0) - band, member.max(axis=0) + band
    return ((points >= box_lo) & (points <= box_hi)).all(axis=1)


def detect_lines(
    mask, *, min_length=12.0, gap=3.0, max_lines=8, band=2.0, theta_step=1.0
):
    """Straight segments in a boolean ink mask, longest evidence first.

    Each round votes every ink pixel into a (theta, rho) accumulator, takes the strongest peak,
    walks along it to the longest gap-tolerant run, then retires that run's pixels so weaker lines
    surface. Retired pixels still bridge gaps, so a stroke that crosses an earlier one stays whole.
    """
    mask = np.asarray(mask, dtype=bool)
    ys, xs = np.nonzero(mask)
    points = np.column_stack([xs, ys]).astype(np.float64) + 0.5
    claimed = np.empty((0, 2))
    thetas = np.radians(np.arange(0.0, 180.0, theta_step))
    cos, sin = np.cos(thetas), np.sin(thetas)
    out = []
    for _ in range(max_lines):
        if len(points) < min_length * 0.6:
            break
        rho = (
            points[:, 0][None, :] * cos[:, None] + points[:, 1][None, :] * sin[:, None]
        )
        low = math.floor(rho.min()) - 2
        bins = int(math.ceil(rho.max()) - low) + 5
        index = (np.rint(rho).astype(np.int64) - low) + np.arange(len(thetas))[
            :, None
        ] * bins
        hist = (
            np.bincount(index.ravel(), minlength=len(thetas) * bins)
            .reshape(len(thetas), bins)
            .astype(np.float64)
        )
        kernel = np.ones(2 * math.ceil(band) + 1)
        smooth = np.stack([np.convolve(row, kernel, mode="same") for row in hist])
        t_index, r_index = np.unravel_index(int(smooth.argmax()), smooth.shape)
        if smooth[t_index, r_index] < min_length * 0.6:
            break
        rho0 = float(r_index + low)
        pool = np.vstack([points, claimed])
        offset = pool[:, 0] * cos[t_index] + pool[:, 1] * sin[t_index] - rho0
        near = np.abs(offset) <= band + 0.5
        if not near.any():
            break
        along = -pool[near, 0] * sin[t_index] + pool[near, 1] * cos[t_index]
        order = np.argsort(along)
        along, chosen = along[order], np.flatnonzero(near)[order]
        cut = np.flatnonzero(np.diff(along) > gap) + 1
        runs = np.split(np.arange(len(along)), cut)
        run = max(runs, key=lambda r: along[r[-1]] - along[r[0]])
        span = float(along[run[-1]] - along[run[0]]) + 1.0
        member = pool[chosen[run]]
        if span < min_length:
            points = points[~_near_run(points, member, band)]
            continue
        center = member.mean(axis=0)
        vectors = np.linalg.eigh(np.cov((member - center).T))[1]
        direction = vectors[:, 1]
        t = (member - center) @ direction
        ends = [
            center + direction * float(t.min()),
            center + direction * float(t.max()),
        ]
        ends.sort(key=lambda p: (p[0], p[1]))
        thickness = len(member) / span
        line = Line(
            (float(ends[0][0]), float(ends[0][1])),
            (float(ends[1][0]), float(ends[1][1])),
            span,
            thickness,
            len(member),
        )
        out.append(line)
        reach = thickness / 2.0 + 1.5
        gone = np.array([line.distance_to(tuple(p)) <= reach for p in points])
        claimed = np.vstack([claimed, points[gone]])
        points = points[~gone]
    return out


def dedupe_lines(lines):
    """Drop sliver duplicates: a weaker stroke lying entirely inside a stronger one's band.

    Two real hands only a few degrees apart still diverge by more than the band at their tips,
    and collinear opposite hands never overlap, so neither is mistaken for a duplicate.
    """
    kept = []
    for line in sorted(lines, key=lambda ln: -ln.length):
        twin = any(
            max(
                k.distance_to(line.p0),
                k.distance_to(line.p1),
                k.distance_to(line.midpoint),
            )
            <= max(3.0, (k.thickness + line.thickness) / 2 + 2.0)
            for k in kept
        )
        if not twin:
            kept.append(line)
    return kept


# ---------------------------------------------------------------------------
# Multi-shape layout
# ---------------------------------------------------------------------------


@dataclass
class Alignment:
    axis: str  # horizontal | vertical | none
    offset_ratio: float  # cross-axis spread / mean shape size
    spacings: list
    spacing_cv: float  # coefficient of variation of the gaps (0 = perfectly even)
    order: list  # indices of the input shapes along the main axis

    @property
    def even(self):
        return len(self.spacings) >= 1 and self.spacing_cv <= 0.25


def alignment(shapes):
    """Row/column alignment and spacing of anything with ``cx``/``cy`` (circles, boxes, blobs)."""
    if len(shapes) < 2:
        return Alignment("none", 0.0, [], 0.0, list(range(len(shapes))))
    xs = np.array([s.cx for s in shapes], dtype=float)
    ys = np.array([s.cy for s in shapes], dtype=float)
    size = float(
        np.mean(
            [
                max(
                    getattr(s, "r", 0) * 2,
                    getattr(s, "width", 0),
                    getattr(s, "height", 0),
                    1,
                )
                for s in shapes
            ]
        )
    )
    horizontal = float(np.ptp(xs)) >= float(np.ptp(ys))
    main, cross = (xs, ys) if horizontal else (ys, xs)
    order = [int(i) for i in np.argsort(main)]
    gaps = np.diff(main[order])
    cv = float(gaps.std() / gaps.mean()) if len(gaps) > 1 and gaps.mean() else 0.0
    ratio = float(np.ptp(cross) / size)
    axis = ("horizontal" if horizontal else "vertical") if ratio <= 0.35 else "none"
    return Alignment(axis, ratio, [float(g) for g in gaps], cv, order)


# ---------------------------------------------------------------------------
# Text-like marks (no OCR available offline)
# ---------------------------------------------------------------------------


def text_marks(image, bounds, *, background=None, min_height=4):
    """Glyph-like components inside ``bounds`` (x0, y0, x1, y1) that differ from the local fill.

    Returns regions sorted left to right. This detects *that text is present and where*; it
    cannot read it, so callers must treat label content as unverified unless they inject an OCR.
    """
    image = load_image(image)
    x0, y0, x1, y1 = (int(v) for v in bounds)
    crop = image[max(0, y0) : y1, max(0, x0) : x1]
    if crop.size == 0:
        return []
    fill = np.array(
        background
        if background is not None
        else np.median(crop.reshape(-1, 3), axis=0),
        dtype=np.float32,
    )
    ink = np.sqrt(((crop.astype(np.float32) - fill) ** 2).sum(axis=2)) > 70.0
    marks = [
        r
        for r in components(ink, min_area=3)
        if r.height >= min_height
        and not (r.width > crop.shape[1] * 0.6 and r.height > crop.shape[0] * 0.6)
    ]
    for mark in marks:
        mark.bbox = (
            mark.bbox[0] + max(0, x0),
            mark.bbox[1] + max(0, y0),
            mark.bbox[2] + max(0, x0),
            mark.bbox[3] + max(0, y0),
        )
    return sorted(marks, key=lambda r: r.bbox[0])


# ---------------------------------------------------------------------------
# Synthetic canvas (tests and replay fixtures)
# ---------------------------------------------------------------------------

DIGITS = {
    "0": ("01110", "10001", "10011", "10101", "11001", "10001", "01110"),
    "1": ("00100", "01100", "00100", "00100", "00100", "00100", "01110"),
    "2": ("01110", "10001", "00001", "00010", "00100", "01000", "11111"),
    "3": ("11110", "00001", "00001", "01110", "00001", "00001", "11110"),
    "4": ("00010", "00110", "01010", "10010", "11111", "00010", "00010"),
    "5": ("11111", "10000", "11110", "00001", "00001", "10001", "01110"),
    "6": ("00110", "01000", "10000", "11110", "10001", "10001", "01110"),
    "7": ("11111", "00001", "00010", "00100", "01000", "01000", "01000"),
    "8": ("01110", "10001", "10001", "01110", "10001", "10001", "01110"),
    "9": ("01110", "10001", "10001", "01111", "00001", "00010", "01100"),
}


def glyph(char):
    """A 7x5 bitmap: real digits, deterministic pseudo-glyphs for anything else."""
    if char in DIGITS:
        return np.array([[c == "1" for c in row] for row in DIGITS[char]])
    rng = np.random.default_rng(ord(char))
    bitmap = rng.random((7, 5)) < 0.45
    bitmap[:, 0] = True  # a stem keeps each pseudo-letter one connected mark
    bitmap[3, :] = True
    reached = np.zeros_like(bitmap)
    reached[:, 0] = True
    for _ in range(8):  # drop bits that do not connect to the stem
        grown = reached.copy()
        grown[1:] |= reached[:-1]
        grown[:-1] |= reached[1:]
        grown[:, 1:] |= reached[:, :-1]
        grown[:, :-1] |= reached[:, 1:]
        reached = grown & bitmap
    return reached


class Canvas:
    """Anti-aliased float canvas with just enough primitives to draw test scenes."""

    def __init__(self, width, height, background=(30, 30, 32)):
        self.width, self.height = width, height
        self.pixels = np.empty((height, width, 3), dtype=np.float64)
        self.pixels[:] = background

    def _paint(self, coverage, color, box):
        x0, y0, x1, y1 = box
        region = self.pixels[y0:y1, x0:x1]
        alpha = np.clip(coverage, 0.0, 1.0)[:, :, None]
        region[:] = region * (1 - alpha) + np.array(color, dtype=np.float64) * alpha

    def _window(self, x0, y0, x1, y1):
        x0, y0 = max(0, math.floor(x0) - 1), max(0, math.floor(y0) - 1)
        x1, y1 = min(self.width, math.ceil(x1) + 1), min(self.height, math.ceil(y1) + 1)
        if x1 <= x0 or y1 <= y0:
            return None
        ys, xs = np.mgrid[y0:y1, x0:x1]
        return (x0, y0, x1, y1), xs + 0.5, ys + 0.5

    def disc(self, cx, cy, r, color):
        window = self._window(cx - r, cy - r, cx + r, cy + r)
        if window:
            box, xs, ys = window
            self._paint(r + 0.5 - np.hypot(xs - cx, ys - cy), color, box)
        return self

    def ellipse(self, cx, cy, rx, ry, color):
        window = self._window(cx - rx, cy - ry, cx + rx, cy + ry)
        if window:
            box, xs, ys = window
            scale = min(rx, ry)
            self._paint(
                (1 - np.hypot((xs - cx) / rx, (ys - cy) / ry)) * scale + 0.5, color, box
            )
        return self

    def ring(self, cx, cy, r, width, color):
        window = self._window(
            cx - r - width, cy - r - width, cx + r + width, cy + r + width
        )
        if window:
            box, xs, ys = window
            self._paint(
                width / 2 + 0.5 - np.abs(np.hypot(xs - cx, ys - cy) - r), color, box
            )
        return self

    def arc(self, cx, cy, rx, ry, width, color, start=0.0, end=360.0):
        """Elliptical arc stroke from ``start`` to ``end`` degrees (0 = right, clockwise)."""
        steps = max(24, int(abs(end - start) / 3))
        angles = np.radians(np.linspace(start, end, steps))
        points = [(cx + rx * math.cos(a), cy + ry * math.sin(a)) for a in angles]
        for a, b in itertools.pairwise(points):
            self.line(a, b, width, color)
        return self

    def line(self, p0, p1, width, color):
        (x0, y0), (x1, y1) = p0, p1
        pad = width / 2 + 1
        window = self._window(
            min(x0, x1) - pad, min(y0, y1) - pad, max(x0, x1) + pad, max(y0, y1) + pad
        )
        if window:
            box, xs, ys = window
            dx, dy = x1 - x0, y1 - y0
            span = dx * dx + dy * dy or 1.0
            t = np.clip(((xs - x0) * dx + (ys - y0) * dy) / span, 0, 1)
            distance = np.hypot(xs - (x0 + t * dx), ys - (y0 + t * dy))
            self._paint(width / 2 + 0.5 - distance, color, box)
        return self

    def rect(self, x0, y0, x1, y1, color):
        window = self._window(x0, y0, x1, y1)
        if window:
            box, xs, ys = window
            inside = np.minimum.reduce([xs - x0, x1 - xs, ys - y0, y1 - ys])
            self._paint(inside + 0.5, color, box)
        return self

    def outline(self, x0, y0, x1, y1, width, color):
        for a, b in (
            ((x0, y0), (x1, y0)),
            ((x1, y0), (x1, y1)),
            ((x1, y1), (x0, y1)),
            ((x0, y1), (x0, y0)),
        ):
            self.line(a, b, width, color)
        return self

    def polygon(self, points, color, samples=3):
        xs_all, ys_all = [p[0] for p in points], [p[1] for p in points]
        window = self._window(min(xs_all), min(ys_all), max(xs_all), max(ys_all))
        if not window:
            return self
        box, xs, ys = window
        hits = np.zeros(xs.shape)
        for i in range(samples):
            for j in range(samples):
                px, py = xs - 0.5 + (i + 0.5) / samples, ys - 0.5 + (j + 0.5) / samples
                inside = np.zeros(xs.shape, dtype=bool)
                for a, b in zip(points, points[1:] + points[:1], strict=True):
                    crosses = (a[1] > py) != (b[1] > py)
                    slope = (b[0] - a[0]) * (py - a[1]) / (b[1] - a[1] + 1e-12) + a[0]
                    inside ^= crosses & (px < slope)
                hits += inside
        self._paint(hits / samples**2, color, box)
        return self

    def text(self, x, y, string, height, color, gap=1):
        """Draw ``string`` with its centre at ``(x, y)``; digits are real, letters pseudo-glyphs."""
        scale = max(1, round(height / 7))
        cells = [glyph(ch) for ch in string if ch != " "]
        total = len(cells) * 5 * scale + (len(cells) - 1) * gap * scale
        left, top = x - total / 2, y - 7 * scale / 2
        for number, cell in enumerate(cells):
            for row in range(7):
                for col in range(5):
                    if cell[row, col]:
                        px = left + (number * (5 + gap) + col) * scale
                        self.rect(
                            px,
                            top + row * scale,
                            px + scale,
                            top + (row + 1) * scale,
                            color,
                        )
        return self

    def dot_grid(self, step=24, color=(70, 70, 74)):
        for y in range(step // 2, self.height, step):
            for x in range(step // 2, self.width, step):
                self.disc(x, y, 1.5, color)
        return self

    def image(self):
        return np.clip(np.rint(self.pixels), 0, 255).astype(np.uint8)


# ---------------------------------------------------------------------------
# Basic-tier geometry grader (circle, rectangle, line, aligned shapes, centred text)
# ---------------------------------------------------------------------------


def _ink_mask(image, background, threshold=60.0):
    return (
        np.sqrt(
            (
                (image.astype(np.float32) - np.array(background, dtype=np.float32)) ** 2
            ).sum(axis=2)
        )
        > threshold
    )


def _strip_specks(mask, min_area=24):
    """Drop connected components smaller than ``min_area`` pixels."""
    kept = np.zeros_like(mask)
    for region in components(mask, min_area=min_area):
        x0, y0, x1, y1 = region.bbox
        kept[y0:y1, x0:x1] |= region.mask
    return kept


def grade(image, spec=None, *, pass_score=PASS_SCORE):
    """Grade the five basic Freeform cases from a spec such as ``{"shape": "circle", "count": 1}``."""
    spec = spec or {}
    image = load_image(image)
    height, width = image.shape[:2]
    segmentation = segment(image)
    checks, notes, facts = [], [], {}
    shape = spec.get("shape")
    if spec.get("text") or spec.get("alignment") == "center":
        ink = _ink_mask(image, segmentation.background)
        marks = [r for r in components(ink, min_area=3) if r.height >= 4]
        facts["glyph_marks"] = len(marks)
        text = spec.get("text", "")
        wanted = len(text.replace(" ", ""))
        checks.append(
            Check(
                "text_present",
                40.0 * ramp(len(marks), max(2, wanted * 0.6), 1),
                40,
                f"{len(marks)} glyph-like marks",
            )
        )
        if marks:
            x0, x1 = min(m.bbox[0] for m in marks), max(m.bbox[2] for m in marks)
            y0, y1 = min(m.bbox[1] for m in marks), max(m.bbox[3] for m in marks)
            off_x, off_y = (
                abs((x0 + x1) / 2 - width / 2) / width,
                abs((y0 + y1) / 2 - height / 2) / height,
            )
            facts["text_offset"] = [round(off_x, 3), round(off_y, 3)]
            checks.append(
                Check(
                    "centered",
                    40.0 * ramp(off_x, 0.05, 0.25),
                    40,
                    f"horizontal offset {off_x:.0%}",
                )
            )
            checks.append(
                Check(
                    "size", 20.0 * ramp(y1 - y0, 6, 2), 20, f"text height {y1 - y0}px"
                )
            )
            if off_x > 0.05:
                notes.append(f"text is not centered ({off_x:.0%} off horizontally)")
        else:
            checks += [Check("centered", 0, 40), Check("size", 0, 20)]
            notes.append("no text found")
        notes.append("text content is not verified (no OCR offline)")
    elif shape == "line":
        ink = _ink_mask(image, segmentation.background)
        ink[[0, -1], :] = False  # screenshot edges are not content
        ink[:, [0, -1]] = False
        # The Freeform dot grid would otherwise vote into phantom lines.
        ink = _strip_specks(ink)
        ink[int(height * 0.92) :] = (
            False  # zoom and view controls float along the bottom edge
        )
        lines = dedupe_lines(detect_lines(ink, min_length=0.1 * min(height, width)))
        facts["lines"] = len(lines)
        line = lines[0] if lines else None
        checks.append(
            Check("line_present", 50.0 if line else 0.0, 50, f"{len(lines)} line(s)")
        )
        if line:
            tilt = abs(90.0 - line.orientation)  # 0 horizontal .. 90 vertical
            tilt = min(tilt, 180 - tilt) if tilt > 90 else tilt
            diagonal = 20.0 <= tilt <= 70.0
            checks.append(
                Check(
                    "diagonal",
                    20.0 if diagonal else 0.0,
                    20,
                    f"{tilt:.0f} deg from horizontal",
                )
            )
            want = spec.get("direction")
            ok = want is None or (want == "upward") == line.rising
            checks.append(
                Check(
                    "direction",
                    30.0 if ok else 0.0,
                    30,
                    "rising" if line.rising else "falling",
                )
            )
            if not diagonal:
                notes.append(f"line is not diagonal ({tilt:.0f} deg from horizontal)")
            if not ok:
                notes.append(
                    f"line slopes {'up' if line.rising else 'down'}, expected {want}"
                )
        else:
            checks += [Check("diagonal", 0, 20), Check("direction", 0, 30)]
            notes.append("no line found")
        if len(lines) > 1:
            notes.append(f"{len(lines)} lines found, expected 1")
    elif shape == "rectangle":
        # Selection toolbars and handles are dim chrome; a real shape stands out from the board.
        boxes = [b for b in detect_boxes(segmentation) if b.contrast >= 1.8]
        want = spec.get("color")
        match = [b for b in boxes if want is None or b.color_name == want]
        facts["boxes"] = len(boxes)
        checks.append(
            Check("box_present", 40.0 if boxes else 0.0, 40, f"{len(boxes)} box(es)")
        )
        checks.append(Check("color", 30.0 if match else 0.0, 30, f"wanted {want}"))
        wide = bool(match) and match[0].aspect >= 1.3
        checks.append(
            Check(
                "wide",
                15.0 if wide else 0.0,
                15,
                f"aspect {match[0].aspect:.2f}" if match else "",
            )
        )
        solid = bool(match) and not match[0].hollow
        checks.append(Check("solid_fill", 15.0 if solid else 0.0, 15, ""))
        if not boxes:
            notes.append("no rectangle found")
        elif not match:
            notes.append(f"rectangle is {boxes[0].color_name}, expected {want}")
        if len(boxes) > spec.get("count", 1):
            notes.append(
                f"{len(boxes)} rectangles found, expected {spec.get('count', 1)}"
            )
    else:  # circles, optionally aligned and coloured
        circles = [c for c in detect_circles(segmentation) if c.is_circle]
        count = spec.get("count", 1)
        facts["circles"] = len(circles)
        checks.append(
            Check(
                "circles",
                40.0 * min(1.0, len(circles) / count),
                40,
                f"{len(circles)} of {count}",
            )
        )
        exact = len(circles) == count
        checks.append(Check("exact_count", 10.0 if exact else 0.0, 10, ""))
        if not exact:
            notes.append(f"found {len(circles)} circle(s), expected {count}")
        use = sorted(circles[:count], key=lambda c: c.cx)
        if count == 1:
            near = (
                bool(use)
                and abs(use[0].cx - width / 2) < 0.35 * width
                and abs(use[0].cy - height / 2) < 0.35 * height
            )
            big = bool(use) and use[0].r >= 0.03 * min(width, height)
            checks.append(
                Check(
                    "visible",
                    25.0 if near and big else 0.0,
                    25,
                    "near center and visible",
                )
            )
            checks.append(
                Check(
                    "circular",
                    25.0 * ramp(use[0].circularity if use else 0, 0.95, 0.84),
                    25,
                    "",
                )
            )
        else:
            layout = alignment(use)
            facts["alignment"] = layout.axis
            checks.append(
                Check(
                    "aligned",
                    20.0 if layout.axis == spec.get("alignment", "horizontal") else 0.0,
                    20,
                    layout.axis,
                )
            )
            checks.append(
                Check(
                    "even",
                    10.0 * ramp(layout.spacing_cv, 0.15, 0.5)
                    if spec.get("even_spacing")
                    else 10.0,
                    10,
                    f"cv {layout.spacing_cv:.2f}",
                )
            )
            wanted = spec.get("colors") or []
            got = [use[i].color_name for i in layout.order if i < len(use)]
            facts["colors"] = got
            hits = sum(a == b for a, b in zip(got, wanted, strict=False))
            checks.append(
                Check(
                    "colors",
                    20.0 * hits / max(1, len(wanted)) if wanted else 20.0,
                    20,
                    f"{got} vs {wanted}",
                )
            )
            if layout.axis != spec.get("alignment", "horizontal"):
                notes.append(
                    f"shapes are not in a {spec.get('alignment', 'horizontal')} row"
                )
            if wanted and hits < len(wanted):
                notes.append(f"colors left to right are {got}, expected {wanted}")
    needs = {
        "text": ("text_present", "centered"),
        "line": ("line_present", "diagonal", "direction"),
        "rectangle": ("box_present", "color"),
    }
    kind = "text" if (spec.get("text") or spec.get("alignment") == "center") else shape
    required = needs.get(kind) or (
        ("circles", "aligned", "colors")
        if spec.get("count", 1) > 1
        else ("circles", "visible")
    )
    return finish(
        "geometry", checks, notes, facts=facts, pass_score=pass_score, required=required
    )

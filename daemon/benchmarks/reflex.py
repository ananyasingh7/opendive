"""CPU feasibility probe. No screen capture, OS input, timers or live clicks."""

import json
from statistics import mean, quantiles
from time import perf_counter_ns

import numpy as np


def detect(frame):
    # A bounded single-color detector. Reject ambiguity, small specks and large changes.
    sample = frame[::4, ::4]
    y, x = np.nonzero(
        (sample[..., 0] < 40) & (sample[..., 1] < 110) & (sample[..., 2] > 200)
    )
    if not 95 <= len(x) <= 130 or np.ptp(x) > 12 or np.ptp(y) > 12:
        return None
    return (int(x.mean() * 4), int(y.mean() * 4))


def run(hz):
    rng = np.random.default_rng(12)
    frame = np.full((810, 1440, 3), 245, dtype=np.uint8)
    y, x = np.ogrid[-24:25, -24:25]
    shape = x * x + y * y <= 24**2
    samples = []
    delays = []
    last = previous = None
    bad = 0
    for trial in range(200):
        x, y = map(int, rng.integers([100, 90], [1350, 750]))
        phase = rng.uniform(0, 1000 / hz)
        for tick in range(hz // 6):
            frame.fill(245)
            # One distractor, two frames of ambiguity, then a stable target.
            frame[5:54, 5:54][shape] = [240, 40, 50]
            if tick < 2:
                frame[5:54, 60:109][shape] = [22, 89, 236]
                frame[5:54, 120:169][shape] = [22, 89, 236]
            else:
                frame[y - 24 : y + 25, x - 24 : x + 25][shape] = [22, 89, 236]
            start = perf_counter_ns()
            point = detect(frame)
            fire = point is not None and point == previous and point != last
            previous = point
            if fire:
                last = point
            if point is None:
                last = None
            elapsed = (perf_counter_ns() - start) / 1e6
            samples.append(elapsed)
            if fire:
                if tick < 2 or (point[0] - x) ** 2 + (point[1] - y) ** 2 > 24**2:
                    bad += 1
                else:
                    delays.append(phase + (tick - 2) * 1000 / hz + elapsed)
    assert len(delays) == 200 and not bad
    return {
        "hz": hz,
        "frames": len(samples),
        "hits": len(delays),
        "false": bad,
        "cpu_mean_ms": mean(samples),
        "cpu_p95_ms": quantiles(samples, n=20)[-1],
        "cpu_max_ms": max(samples),
        "modeled_mean_ms": mean(delays),
    }


if __name__ == "__main__":
    print(json.dumps([run(hz) for hz in (60, 120)], indent=2))

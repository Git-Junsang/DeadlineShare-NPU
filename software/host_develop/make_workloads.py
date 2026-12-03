"""정책 비교에 쓸 도착·데드라인 trace를 만든다. seed가 같으면 trace도 같다.

arrival_us는 예정 시각이고, 실제 도착 시각은 보드가 잰다.
"""

from __future__ import annotations

import argparse
import csv
import hashlib
import json
import math
import random
from pathlib import Path


TRACE_FIELDS = ("request_id", "image_id", "arrival_us", "deadline_us")
DEFAULT_BURST_PERIOD_US = 100_000
BURST_DUTY = 0.20
BURST_RATE_MULTIPLIER = 4.0
QUIET_RATE_MULTIPLIER = (1 - BURST_DUTY * BURST_RATE_MULTIPLIER) / (1 - BURST_DUTY)


def derived_rng(seed: int, *parts: object) -> random.Random:
    """난수열을 용도별로 나눈다. 데드라인 모드를 바꿔도 도착과 이미지는 그대로다."""
    key = ":".join(map(str, (seed, *parts))).encode("utf-8")
    return random.Random(int.from_bytes(hashlib.sha256(key).digest()[:8], "little"))


def make_arrivals(count: int, rate_per_s: float, pattern: str, rng: random.Random,
                  period_us: int = DEFAULT_BURST_PERIOD_US) -> list[int]:
    if count < 2 or not math.isfinite(rate_per_s) or rate_per_s <= 0:
        raise ValueError("count must be >=2 and arrival rate must be positive")
    if pattern not in ("poisson", "bursty") or period_us <= 1:
        raise ValueError("unknown pattern or invalid burst period")
    timestamps = [0]
    t_us = 0.0
    for _ in range(count - 1):
        if pattern == "poisson":
            t_us += rng.expovariate(rate_per_s / 1_000_000)
        else:
            # 주기의 20%는 4배, 나머지 80%는 0.25배 Poisson. 평균은 rate_per_s
            while True:
                cycle_start = math.floor(t_us / period_us) * period_us
                on_end = cycle_start + period_us * BURST_DUTY
                active = t_us < on_end
                boundary = on_end if active else cycle_start + period_us
                multiplier = BURST_RATE_MULTIPLIER if active else QUIET_RATE_MULTIPLIER
                candidate = t_us + rng.expovariate(rate_per_s * multiplier / 1_000_000)
                if candidate < boundary:
                    t_us = candidate
                    break
                t_us = boundary
        timestamps.append(round(t_us))
    return timestamps


def peak_in_window(times_us: list[int], window_us: int = 1000) -> int:
    """길이 window_us인 구간 [t, t + window_us) 안의 최대 요청 수."""
    if window_us <= 0:
        raise ValueError("window_us must be positive")
    ordered = sorted(times_us)
    left = 0
    peak = 0
    for right, t in enumerate(ordered):
        while t - ordered[left] >= window_us:
            left += 1
        peak = max(peak, right - left + 1)
    return peak


def parse_numbers(value: str, value_type, label: str) -> list:
    try:
        result = [value_type(part.strip()) for part in value.split(",")]
    except ValueError as exc:
        raise ValueError(f"invalid {label} list: {value}") from exc
    if not result or any(not math.isfinite(item) or item <= 0 for item in result):
        raise ValueError(f"{label} must contain positive finite numbers")
    if len(set(result)) != len(result):
        raise ValueError(f"duplicate {label} in {value}")
    return result


def generate_plan(images: Path, out_dir: Path, rates: list[float], seeds: list[int],
                  count: int, patterns: list[str], deadline_modes: list[str],
                  fixed_deadline_us: int = 5000,
                  mixed_deadlines_us: tuple[int, ...] = (2500, 5000, 8000),
                  period_us: int = DEFAULT_BURST_PERIOD_US,
                  min_gap_us: int = 0) -> dict:
    image_bytes = images.stat().st_size
    if not image_bytes or image_bytes % 784:
        raise ValueError("images.bin must contain a whole number of 784-byte images")
    if count < 2 or count >= 0xFFFFFFFF:
        raise ValueError("count must be between 2 and 2^32-2")
    if min_gap_us < 0:
        raise ValueError("minimum gap must be nonnegative")
    if not 0 < fixed_deadline_us <= 0xFFFFFFFF or not mixed_deadlines_us or any(
            not 0 < value <= 0xFFFFFFFF for value in mixed_deadlines_us):
        raise ValueError("deadlines must be positive u32 microseconds")
    if not patterns or any(p not in ("poisson", "bursty") for p in patterns):
        raise ValueError("patterns must be poisson and/or bursty")
    if not deadline_modes or any(m not in ("fixed", "mixed") for m in deadline_modes):
        raise ValueError("deadline modes must be fixed and/or mixed")
    if len(set(patterns)) != len(patterns) or len(set(deadline_modes)) != len(deadline_modes):
        raise ValueError("duplicate pattern or deadline mode")
    n_images = image_bytes // 784
    out_dir.mkdir(parents=True, exist_ok=True)
    scenarios = []
    for pattern in patterns:
        for rate in rates:
            if not math.isfinite(rate) or rate <= 0:
                raise ValueError("rates must be positive finite requests/second")
            rate_text = format(rate, "g")
            for seed in seeds:
                if seed < 0:
                    raise ValueError("seeds must be nonnegative")
                arrivals = make_arrivals(count, rate, pattern,
                                         derived_rng(seed, pattern, rate_text, "arrival"),
                                         period_us)
                if min_gap_us:
                    # UART로 보낼 수 있게 간격을 벌린다. 이 trace는 Poisson이 아니다
                    for index in range(1, len(arrivals)):
                        arrivals[index] = max(arrivals[index],
                                              arrivals[index - 1] + min_gap_us)
                image_rng = derived_rng(seed, pattern, rate_text, "images")
                image_ids = [image_rng.randrange(n_images) for _ in range(count)]
                deadline_rng = derived_rng(seed, pattern, rate_text, "deadlines")
                mixed = [deadline_rng.choice(mixed_deadlines_us) for _ in range(count)]
                for mode in deadline_modes:
                    deadlines = ([fixed_deadline_us] * count if mode == "fixed"
                                 else mixed)
                    filename = (f"{pattern}_rate{rate_text.replace('.', 'p')}_"
                                f"seed{seed}_{mode}.csv")
                    with (out_dir / filename).open("w", newline="", encoding="utf-8") as fp:
                        writer = csv.writer(fp)
                        writer.writerow(TRACE_FIELDS)
                        writer.writerows((i + 1, image_ids[i], arrivals[i], deadlines[i])
                                         for i in range(count))
                    duration = arrivals[-1] - arrivals[0]
                    scenarios.append({
                        "pattern": pattern, "target_rate_per_s": rate, "seed": seed,
                        "deadline_mode": mode, "trace": filename,
                        "request_count": count,
                        "realized_planned_rate_per_s": (
                            round((count - 1) * 1_000_000 / duration, 3) if duration else None),
                        "planned_peak_1ms": peak_in_window(arrivals),
                        "planned_peak_10ms": peak_in_window(arrivals, 10_000),
                        "planned_min_gap_us": min(b - a for a, b in zip(arrivals, arrivals[1:])),
                    })
    plan = {"format": "host-uart-v4-workload-plan-1", "images_file": images.name,
            "image_count": n_images, "count_per_run": count,
            "burst_period_us": period_us, "burst_duty": BURST_DUTY,
            "min_gap_us": min_gap_us,
            "burst_rate_multiplier": BURST_RATE_MULTIPLIER,
            "quiet_rate_multiplier": QUIET_RATE_MULTIPLIER,
            "fixed_deadline_us": fixed_deadline_us,
            "mixed_deadlines_us": list(mixed_deadlines_us), "scenarios": scenarios}
    (out_dir / "plan.json").write_text(json.dumps(plan, ensure_ascii=False, indent=2) + "\n",
                                         encoding="utf-8")
    return plan


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--images", required=True, type=Path)
    parser.add_argument("--out-dir", required=True, type=Path)
    parser.add_argument("--rates", default="25,75,150", help="target requests/s")
    parser.add_argument("--seeds", default="1,2,3", help="independent repetitions")
    parser.add_argument("--count", type=int, default=200, help="requests per trace")
    parser.add_argument("--patterns", default="poisson,bursty")
    parser.add_argument("--deadline-modes", default="fixed,mixed")
    parser.add_argument("--fixed-deadline-us", type=int, default=5000)
    parser.add_argument("--mixed-deadlines-us", default="2500,5000,8000")
    parser.add_argument("--burst-period-us", type=int, default=DEFAULT_BURST_PERIOD_US)
    parser.add_argument("--min-gap-us", type=int, default=0,
                        help="optional UART-safe shaping; then traces are no longer pure Poisson")
    args = parser.parse_args()
    try:
        plan = generate_plan(
            args.images, args.out_dir, parse_numbers(args.rates, float, "rates"),
            parse_numbers(args.seeds, int, "seeds"), args.count,
            [p.strip() for p in args.patterns.split(",")],
            [m.strip() for m in args.deadline_modes.split(",")],
            args.fixed_deadline_us,
            tuple(parse_numbers(args.mixed_deadlines_us, int, "mixed deadlines")),
            args.burst_period_us, args.min_gap_us)
    except (ValueError, OSError) as exc:
        parser.error(str(exc))
    print(f"Wrote {len(plan['scenarios'])} fixed, repeatable trace(s) to {args.out_dir}. "
          "Each trace is reused unchanged for every policy.")


if __name__ == "__main__":
    main()

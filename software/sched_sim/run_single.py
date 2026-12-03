"""run_single.py - 단일 모델 정책 비교 (최종보고서의 SW 시뮬레이션)

  python3 software/sched_sim/run_single.py
    -> software/sched_sim/results/single_board.csv, summary_single_board.md

요청은 보드 재생과 같은 생성기(host_develop/make_workloads.py)로 만들고
T_exec 표는 보드 측정값(board_info_before.json)을 쓴다.
"""
import csv
import json
import sys
from pathlib import Path

import numpy as np

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(ROOT / "software" / "host_develop"))
import sim  # noqa: E402
import make_workloads as W  # noqa: E402

BOARD = ROOT / "software/analysis_data/board/2026-11-13_build7_fw4/board_info_before.json"
OUT = HERE / "results"
N_REQ = 20_000
SEEDS = [1, 2, 3, 4, 5]
RATES = [500, 750, 1000, 1250, 1500, 1750, 2000, 2250]
D_FIXED, D_MIXED = 5000, (2500, 5000, 8000)          # µs, make_workloads 기본값
MODES = {"5": "fixed", "2.5·5·8": "mixed"}

POLICIES = {"FIFO B=1": sim.fifo_1}
for b in (2, 3, 4, 8, 16):
    POLICIES[f"FIFO B≤{b}"] = sim.make_fifo_fixed(b)
POLICIES["FIFO 순서 + 동적 B"] = sim.fifo_dyn
POLICIES["제안"] = sim.edf_dyn


def trace(rate, mode, seed):
    """make_workloads.generate_plan과 같은 규칙으로 도착 시각과 데드라인을 만든다"""
    rt = format(rate, "g")
    arr = W.make_arrivals(N_REQ, rate, "poisson", W.derived_rng(seed, "poisson", rt, "arrival"))
    rng = W.derived_rng(seed, "poisson", rt, "deadlines")
    mixed = [rng.choice(D_MIXED) for _ in range(N_REQ)]
    D = mixed if mode == "mixed" else [D_FIXED] * N_REQ
    return [sim.Req(i, float(a), "big", float(a + d)) for i, (a, d) in enumerate(zip(arr, D))]


def table(rows, d, key, fmt):
    cell = {(r["policy"], r["rate"]): r[key] for r in rows if r["D_ms"] == d}
    out = ["| 정책 \\ 요청률 (요청/s) | " + " | ".join(f"{x:,}" for x in RATES) + " |",
           "|---|" + "---:|" * len(RATES)]
    for p in POLICIES:
        out.append(f"| {p} | " + " | ".join(fmt(cell[(p, x)]) for x in RATES) + " |")
    return "\n".join(out)


def main():
    info = json.loads(BOARD.read_text())
    sim.MODELS["big"]["T"] = [float(info[f"T_exec_us_B{b}"]) for b in range(1, sim.B_MAX + 1)]
    rows = []
    for d, mode in MODES.items():
        for rate in RATES:
            trs = [trace(rate, mode, s) for s in SEEDS]
            for name, pol in POLICIES.items():
                ms = [sim.metrics(*sim.simulate(tr, pol)) for tr in trs]
                miss = np.array([m["miss"] for m in ms]) * 100
                rows.append({"policy": name, "rate": rate, "D_ms": d,
                             "miss_pct": miss.mean(), "miss_min": miss.min(), "miss_max": miss.max(),
                             "B_mean": np.mean([m["B_mean"] for m in ms]),
                             "lat_p99_us": np.mean([m["lat_p99"] for m in ms])})
                print(f"D={d:8s} rate={rate:5d} {name:16s} miss={miss.mean():6.2f}%", flush=True)
    OUT.mkdir(exist_ok=True)
    with open(OUT / "single_board.csv", "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=list(rows[0]))
        w.writeheader()
        w.writerows(rows)
    pct = lambda x: f"{x:.2f}"  # noqa: E731
    md = ["# 단일 모델 정책 비교 (자동 생성, run_single.py)", "",
          f"SW 시뮬레이션. 포아송 도착, 시드 {len(SEEDS)}개 x 요청 {N_REQ:,}개 평균, 앞 5% 요청은 통계에서 제외.",
          f"T_exec 표는 보드 측정값 `{BOARD.name}` (µs): " + ", ".join(f"{t:g}" for t in sim.MODELS['big']['T']), ""]
    for d in MODES:
        md += [f"## D = {d} ms: 데드라인 위반율 (%)", "", table(rows, d, "miss_pct", pct), "",
               f"### D = {d} ms: 배치당 평균 B", "", table(rows, d, "B_mean", pct), ""]
    (OUT / "summary_single_board.md").write_text("\n".join(md), encoding="utf-8")


if __name__ == "__main__":
    main()

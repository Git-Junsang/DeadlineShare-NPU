"""run_exp.py - 정책 비교 실험 (실험 보고서 04, M_big과 M_base를 섞은 워크로드)

  python3 software/sched_sim/run_exp.py     -> software/sched_sim/results/*.csv, summary.md

S1 혼합 도착률, S2 M_big만 도착률, S3 혼합 데드라인, S4 혼합 고정 B 상한을 바꿔 가며 잰다.
"""
import csv
import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
import sim  # noqa: E402

OUT = Path(__file__).resolve().parent / "results"
N_REQ = 20_000
SEEDS = [1, 2, 3, 4, 5]
D_BASE = 5_000.0                      # µs

KEYS = ["miss", "miss_big", "miss_base", "lat_mean", "lat_p99", "lat_max",
        "B_mean", "dram_kib_per_img", "thru"]


def run(policies, rates, p_big, Ds):
    rows = []
    for rate in rates:
        for D in Ds:
            for name, pol in policies.items():
                ms = []
                for s in SEEDS:
                    tr = sim.make_trace(rate, N_REQ, p_big, D, s)
                    ms.append(sim.metrics(*sim.simulate(tr, pol)))
                row = {"policy": name, "rate": rate, "p_big": p_big, "D_ms": D / 1000}
                for k in KEYS:
                    v = np.array([m[k] for m in ms])
                    row[k] = float(np.nanmean(v))
                    if k == "miss":
                        row["miss_min"], row["miss_max"] = float(v.min()), float(v.max())
                rows.append(row)
                print(f"{name:18s} rate={rate:5d} p_big={p_big} D={D/1000:4.1f}ms "
                      f"miss={row['miss']*100:6.2f}%", flush=True)
    return rows


def save(name, rows):
    with open(OUT / f"{name}.csv", "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=list(rows[0]))
        w.writeheader()
        w.writerows(rows)


def pct(x):
    return "0" if x == 0 else f"{x * 100:.2f}"


def table(rows, col, colname, fmt=pct, key="miss"):
    pols = list(dict.fromkeys(r["policy"] for r in rows))
    cols = list(dict.fromkeys(r[col] for r in rows))
    cell = {(r["policy"], r[col]): r[key] for r in rows}
    out = [f"| 정책 \\ {colname} | " + " | ".join(f"{c:g}" for c in cols) + " |",
           "|---|" + "---:|" * len(cols)]
    for p in pols:
        out.append(f"| {p} | " + " | ".join(fmt(cell[(p, c)]) for c in cols) + " |")
    return "\n".join(out)


def main():
    OUT.mkdir(exist_ok=True)
    P = sim.POLICIES
    fixed = {"FIFO B=1": sim.fifo_1}
    for b in (2, 4, 8, 16):
        fixed[f"FIFO 고정 B≤{b}"] = sim.make_fifo_fixed(b)
    fixed["EDF 동적 B (제안)"] = sim.edf_dyn

    s1 = run(P, [500, 1000, 1500, 2000, 2500, 3000, 3250, 3500, 3750], 0.5, [D_BASE])
    s2 = run(P, [250, 500, 750, 1000, 1250, 1500, 1750, 2000, 2250], 1.0, [D_BASE])
    s3 = run(P, [3000], 0.5, [d * 1000.0 for d in (2, 3, 4, 5, 7, 10, 15)])
    s4 = run(fixed, [1000, 2000, 3000, 3500], 0.5, [D_BASE])
    for name, rows in (("s1_mixed_rate", s1), ("s2_big_rate", s2),
                       ("s3_mixed_deadline", s3), ("s4_fixed_b", s4)):
        save(name, rows)

    f1 = lambda x: f"{x:,.0f}"  # noqa: E731
    f2 = lambda x: f"{x:.2f}"   # noqa: E731
    md = [
        "# 스케줄링 정책 비교 결과 (자동 생성)",
        "",
        f"SW 시뮬레이션. 시드 {len(SEEDS)}개 x 요청 {N_REQ:,}개 평균, 앞 5% 요청은 통계에서 제외.",
        "실행 시간 표는 sim.py 머리말 참고 (M_big: RTL 시뮬레이션값, M_base: 계산값). 보드 측정값이 아니다.",
        "",
        f"## S1 혼합 (M_big 50%), D = {D_BASE/1000:g} ms — 마감 위반율 (%)",
        "", table(s1, "rate", "도착률 (요청/s)"), "",
        "### S1 p99 처리시간 (µs)", "", table(s1, "rate", "도착률", f1, "lat_p99"), "",
        "### S1 M_big 위반율 (%)", "", table(s1, "rate", "도착률", pct, "miss_big"), "",
        "### S1 M_base 위반율 (%)", "", table(s1, "rate", "도착률", pct, "miss_base"), "",
        "### S1 평균 배치 크기", "", table(s1, "rate", "도착률", f2, "B_mean"), "",
        f"## S2 단일 M_big, D = {D_BASE/1000:g} ms — 마감 위반율 (%)",
        "", table(s2, "rate", "도착률 (요청/s)"), "",
        "### S2 p99 처리시간 (µs)", "", table(s2, "rate", "도착률", f1, "lat_p99"), "",
        "### S2 이미지당 DRAM 가중치 전송량 (KiB)", "",
        table(s2, "rate", "도착률", f1, "dram_kib_per_img"), "",
        "## S3 혼합, 도착률 3,000 요청/s — 마감 D에 따른 위반율 (%)",
        "", table(s3, "D_ms", "D (ms)"), "",
        f"## S4 혼합, D = {D_BASE/1000:g} ms — 고정 B 상한별 위반율 (%)",
        "", table(s4, "rate", "도착률 (요청/s)"), "",
        "### S4 p99 처리시간 (µs)", "", table(s4, "rate", "도착률", f1, "lat_p99"), "",
    ]
    (OUT / "summary.md").write_text("\n".join(md))


if __name__ == "__main__":
    main()

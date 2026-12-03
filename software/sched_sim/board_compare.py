"""board_compare.py - 보드 재생 결과와 SW 시뮬레이션 비교

  python3 software/sched_sim/board_compare.py software/analysis_data/board/<실행 폴더>
    -> <실행 폴더>/board_vs_sim.md

같은 요청 기록(replay_wl/*.csv)과 보드의 T_exec 표(board_info_*.json)로 sim.py를 돌려
<정책>_summary.json과 비교한다. 앞 5%를 빼지 않고 전체 요청을 센다.
"""
import csv
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import sim  # noqa: E402

MODES = {"fifo_b1": sim.fifo_1, "fifo_b16": sim.make_fifo_fixed(16),
         "sjf_b16": sim.sjf_fixed16, "edf_dynamic": sim.edf_dyn}


def load_trace(path):
    with open(path, newline="") as f:
        rows = list(csv.DictReader(f))
    return [sim.Req(i, float(r["arrival_us"]), "big", float(r["arrival_us"]) + float(r["deadline_us"]))
            for i, r in enumerate(rows)]


def main():
    run = Path(sys.argv[1])
    info = next(p for p in (run / "board_info_full.json", run / "board_info_before.json") if p.exists())
    T = [float(json.loads(info.read_text())[f"T_exec_us_B{b}"]) for b in range(1, 17)]
    sim.MODELS["big"]["T"] = T
    lines = [f"# 보드 재생 vs SW 시뮬레이션 (`{run.name}`)", "",
             f"같은 요청 기록, 배치 시간 표 = 보드 보정값 `{info.name}` (µs): " + ", ".join(f"{t:g}" for t in T), "",
             "| 기록 | 정책 | 보드 위반 % | SW 위반 % | 보드 평균 B | SW 평균 B | 보드 도착 충실도 |",
             "|---|---|---:|---:|---:|---:|---|"]
    for tr in sorted((run / "replay_wl").glob("*.csv")):
        reqs = load_trace(tr)
        for mode, pol in MODES.items():
            sp = run / f"replay_{tr.stem}" / f"{mode}_summary.json"
            if not sp.exists():
                continue
            b = json.loads(sp.read_text())
            out, batches = sim.simulate(reqs, pol)
            m = sim.metrics(out, batches, warmup=0.0)
            dist = b["observed_B_distribution"]
            bmean = sum(int(k) * v for k, v in dist.items()) / max(1, sum(dist.values()))
            sim_b = sum(n * n for _, n, _, _ in batches) / sum(n for _, n, _, _ in batches)
            lines.append(f"| {tr.stem} | {mode} | {b['deadline_miss_pct_valid']} | {m['miss'] * 100:.2f} | "
                         f"{bmean:.2f} | {sim_b:.2f} | {b['arrival_fidelity']} |")
    lines += ["", "평균 B는 요청 단위다(요청이 속한 배치의 B 평균)."]
    (run / "board_vs_sim.md").write_text("\n".join(lines) + "\n", encoding="utf-8")
    print("\n".join(lines))


if __name__ == "__main__":
    main()

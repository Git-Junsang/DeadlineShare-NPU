"""run_sil.py - Linux로 빌드한 펌웨어를 실제 Host 스크립트로 시험한다

  make -C software/firmware_develop sil
  python3 software/firmware_develop/sil/run_sil.py [--python <pyserial이 있는 python>] [--quick]

모델과 이미지 적재 -> 정책마다 live 실행 -> 재생 순서로 돌린다.
예측이 모두 sw_pred.csv와 같고 오류가 없으면 PASS.
"""
from __future__ import annotations

import argparse
import csv
import json
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
HOST = ROOT / "software/host_develop"
FW = ROOT / "software/firmware_develop/build/fw_sil"
DATA = ROOT / "software/data/host"
W = ROOT / "software/model_weights/M_big"


def run(py: str, script: str, *args, timeout: int = 1200) -> str:
    cmd = [py, str(HOST / script), *map(str, args)]
    out = subprocess.run(cmd, cwd=HOST, capture_output=True, text=True, timeout=timeout)
    if out.returncode:
        raise SystemExit(f"{script} failed:\n{out.stdout}\n{out.stderr}")
    return out.stdout


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--python", default=sys.executable)
    ap.add_argument("--out", type=Path, default=ROOT / "software/firmware_develop/build/sil_run")
    ap.add_argument("--quick", action="store_true", help="smaller live and replay traces")
    a = ap.parse_args()
    a.out.mkdir(parents=True, exist_ok=True)
    fw = subprocess.Popen([str(FW)], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    port = fw.stdout.readline().split()[1]
    print(f"fw_sil on {port}")
    report = {}
    try:
        t = time.monotonic()
        print(run(a.python, "board_preload.py", "--model-bin", W / "ddr3_image.bin",
                  "--images", DATA / "images.bin", "--metadata", W / "quantization_metadata.json",
                  "--port", port, "--manifest", a.out / "preload_manifest.json").strip().splitlines()[-1])
        report["preload_s"] = round(time.monotonic() - t, 1)
        print(run(a.python, "board_info.py", "--port", port, "--json", a.out / "board_info.json"))

        # live: 같은 trace를 정책마다 실행
        count = 100 if a.quick else 400
        run(a.python, "make_workloads.py", "--images", DATA / "images.bin", "--out-dir", a.out / "live_wl",
            "--rates", "300", "--patterns", "poisson", "--seeds", "1", "--count", count,
            "--deadline-modes", "mixed")
        trace = next((a.out / "live_wl").glob("*.csv"))
        live = {}
        for pol, mb in (("fifo", 1), ("fifo", 16), ("sjf", 16), ("edf", 16)):
            tag = f"{pol}_b{mb}"
            run(a.python, "host_demo.py", "--transport", "uart-live", "--policy", pol,
                "--max-batch", mb, "--port", port, "--manifest", a.out / "preload_manifest.json",
                "--images", DATA / "images.bin", "--labels", DATA / "labels.csv",
                "--sw-pred", DATA / "sw_pred.csv", "--trace", trace,
                "--out", a.out / f"live_{tag}.csv", "--summary", a.out / f"live_{tag}.json")
            live[tag] = json.loads((a.out / f"live_{tag}.json").read_text())
        report["live"] = live

        # 재생: 1,750 요청/s
        count = 2000 if a.quick else 20000
        run(a.python, "make_workloads.py", "--images", DATA / "images.bin", "--out-dir", a.out / "replay_wl",
            "--rates", "1750", "--patterns", "poisson", "--seeds", "1", "--count", count,
            "--deadline-modes", "fixed")
        trace = next((a.out / "replay_wl").glob("*.csv"))
        print(run(a.python, "host_replay.py", "--trace", trace, "--images", DATA / "images.bin",
                  "--labels", DATA / "labels.csv", "--sw-pred", DATA / "sw_pred.csv",
                  "--manifest", a.out / "preload_manifest.json", "--port", port,
                  "--run-timeout", 600, "--out-dir", a.out / "replay", timeout=3600))
        report["replay"] = {m: json.loads((a.out / "replay" / f"{m}_summary.json").read_text())
                            for m in ("fifo_b1", "fifo_b16", "sjf_b16", "edf_dynamic")}
    finally:
        fw.terminate()
        fw.wait(5)
    (a.out / "sil_report.json").write_text(json.dumps(report, indent=2, ensure_ascii=False))

    bad = []
    for tag, s in report["live"].items():
        print(f"live {tag:9s} q={s['total_requests']} acc={s['accuracy_pct_all_q']}% "
              f"sw_match={s['reference_match_pct_valid']}% miss={s['deadline_violation_pct_valid']}% "
              f"p99={s['board_latency_p99_us']}us errors={s['error_count']} "
              f"batches={s['observed_batches_by_size']}")
        if s["error_count"] or s["reference_match_pct_valid"] != 100:
            bad.append(f"live {tag}")
    for m, s in report["replay"].items():
        print(f"replay {m:11s} miss={s['deadline_miss_pct_valid']}% p99={s['latency_p99_us']}us "
              f"B={s['observed_B_distribution']} wbytes/img={s['measured_weight_bytes_per_image']} "
              f"acc={s['accuracy_pct_all']}% fidelity={s['arrival_fidelity']}")
        if s["error_count"] or any(r["sw_match"] != "1" for r in csv.DictReader(
                (a.out / "replay" / f"{m}_results.csv").open())):
            bad.append(f"replay {m}")
    print("SIL", "FAIL: " + ", ".join(bad) if bad else "PASS")
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    main()

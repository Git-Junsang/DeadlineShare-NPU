"""버퍼 실험 스윕 (Questa). 프로젝트 루트에서 실행한다

  python3 hardware/sim/buffer_exp/scripts/run_exp.py build
  python3 hardware/sim/buffer_exp/scripts/run_exp.py <e2|e2s|e3|e4|all> [-j 4]

결과: hardware/sim/buffer_exp/build/results/<exp>.csv
"""
import argparse
import csv
import re
import subprocess
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

EXP = Path("hardware/sim/buffer_exp")
WORK = EXP / "build/work"
LOGS = EXP / "build/logs"
RES = EXP / "build/results"
SRC = ["hardware/src/mul.v", "hardware/src/mac.v", "hardware/src/qaunt.v",
       "hardware/src/argmax10.v", "hardware/src/mac_fsm.v",
       "hardware/src/bias_table.v", "hardware/src/wbuf_ring.v", "hardware/src/abuf.v",
       "hardware/src/wbuf_fc_adapter.v"]

# 2.0 GB/s = 0.625 beat/cycle. refresh를 끄면 6250이 같은 평균이다
RATE_REF = {1.5: 4850, 2.0: 6466, 2.5: 8083}
RATE_NOREF = {2.0: 6250}


def build():
    WORK.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(["vlib", str(WORK)], check=True, capture_output=True)
    files = SRC + sorted(map(str, (EXP / "rtl").glob("*.v"))) + sorted(map(str, (EXP / "tb").glob("*.v")))
    subprocess.run(["vlog", "-quiet", "-work", str(WORK)] + files, check=True)
    subprocess.run(["vopt", "-quiet", "-work", str(WORK), "tb_buf_sys", "-o", "tb1"], check=True)


def cfg(eng, N, B, NB=1, XPF=0, LAT=20, BW=2.0, REF=True):
    return dict(eng=eng, N=N, B=B, NB=NB, XPF=XPF, LAT=LAT, BW=BW, REF=int(REF))


def experiments(name):
    if name == "e2":      # slot 수 x batch 크기
        return [cfg(1, n, b) for n in (1, 2, 3, 4, 6, 8, 16)
                for b in (1, 2, 3, 4, 5, 6, 8)]
    if name == "e2s":     # 첫 데이터 지연과 refresh의 영향
        return [cfg(1, n, b, LAT=lat, REF=ref) for n in (1, 2, 3, 4, 5, 6, 8, 16)
                for b in (2, 3, 4) for lat in (20, 60, 100) for ref in (True, False)]
    if name == "e3":      # T_exec(B)
        return [cfg(1, n, b, BW=bw) for n in (2, 4) for bw in (1.5, 2.0, 2.5) for b in range(1, 17)]
    if name == "e4":      # batch 간 프리페치, 연속 3 batch
        return [cfg(1, n, b, NB=3, XPF=x) for n in (2, 4, 16)
                for b in (1, 2, 4, 8) for x in (0, 1)]
    raise ValueError(name)


PAT = re.compile(r"RESULT (.*)")


def run_one(c, exp):
    rate = (RATE_REF if c["REF"] else RATE_NOREF)[c["BW"]]
    refp = 780 if c["REF"] else 0
    tag = f"{exp}_e{c['eng']}_N{c['N']}_B{c['B']}_NB{c['NB']}_X{c['XPF']}_L{c['LAT']}_bw{c['BW']}_r{c['REF']}"
    cmd = ["vsim", "-c", "-lib", str(WORK), f"tb{c['eng']}", "-l", str(LOGS / f"{tag}.log"),
           f"+N={c['N']}", f"+B={c['B']}", f"+NB={c['NB']}", f"+XPF={c['XPF']}",
           f"+LAT={c['LAT']}", f"+RATE={rate}", f"+REFP={refp}", f"+TAG={tag}",
           "-do", "run -all; quit -f"]
    for attempt in range(5):
        out = subprocess.run(cmd, capture_output=True, text=True).stdout
        rows = []
        for m in PAT.finditer(out):
            kv = dict(x.split("=", 1) for x in m.group(1).split())
            rows.append({**c, **{k: v for k, v in kv.items() if k not in ("tag",)}})
        if len(rows) == c["NB"]:
            return rows
        time.sleep(5 + 5 * attempt)      # 라이선스가 없으면 기다렸다가 다시 한다
    raise RuntimeError(f"failed: {tag}\n{out[-2000:]}")


def run(exp, jobs):
    LOGS.mkdir(parents=True, exist_ok=True)
    RES.mkdir(parents=True, exist_ok=True)
    cfgs = experiments(exp)
    t = time.time()
    with ThreadPoolExecutor(jobs) as ex:
        rows = [r for rs in ex.map(lambda c: run_one(c, exp), cfgs) for r in rs]
    with open(RES / f"{exp}.csv", "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=list(rows[0].keys()))
        w.writeheader()
        w.writerows(rows)
    print(f"{exp}: {len(cfgs)} runs, {len(rows)} rows, {time.time() - t:.0f}s")


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("exp")
    ap.add_argument("-j", type=int, default=4)
    a = ap.parse_args()
    if a.exp == "build":
        build()
    else:
        for e in (["e2", "e2s", "e3", "e4"] if a.exp == "all" else [a.exp]):
            run(e, a.j)

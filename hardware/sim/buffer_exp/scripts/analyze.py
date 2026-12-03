"""버퍼 실험 결과 요약 (마크다운 표)

  python3 hardware/sim/buffer_exp/scripts/analyze.py > hardware/sim/buffer_exp/results/summary.md
"""
import csv
from collections import defaultdict
from pathlib import Path

RES = Path(__file__).resolve().parents[1] / "results"
F = 100e6
TILES = 43088          # P=64일 때 M_big tile 수
ROWS = 2570


def load(name):
    rows = list(csv.DictReader(open(RES / f"{name}.csv")))
    for r in rows:
        for k, v in r.items():
            try:
                r[k] = float(v) if "." in v else int(v)
            except ValueError:
                pass
    return rows


def table(rows, rkey, ckey, val, rvals=None, cvals=None, fmt="{:,.1f}", rname=None):
    cell = {(r[rkey], r[ckey]): val(r) for r in rows}
    rvals = rvals or sorted({r[rkey] for r in rows})
    cvals = cvals or sorted({r[ckey] for r in rows})
    out = [f"| {rname or rkey} \\ {ckey} | " + " | ".join(str(c) for c in cvals) + " |",
           "|---|" + "---:|" * len(cvals)]
    for rv in rvals:
        out.append(f"| {rv} | " + " | ".join(fmt.format(cell[(rv, c)]) if (rv, c) in cell else "—"
                                            for c in cvals) + " |")
    return "\n".join(out)


def us(r):
    return r["cycles"] / 100


def e2():
    d = load("e2")
    print("## E2 슬롯 수 스윕\n")
    for e, name in ((0, "현재 fc_engine"), (1, "파이프라인 프로토타입")):
        x = [r for r in d if r["eng"] == e]
        ref = {r["B"]: r["cycles"] for r in x if r["N"] == 16}
        print(f"### {name}: 배치 실행 시간 (µs)\n")
        print(table(x, "N", "B", us))
        print(f"\n### {name}: N=16 대비 증가율 (%)\n")
        print(table(x, "N", "B", lambda r: (r["cycles"] / ref[r["B"]] - 1) * 100, fmt="{:.2f}"))
        stall = (lambda r: (r["wait_row"] - ROWS) / r["cycles"] * 100) if e == 0 else \
                (lambda r: r["wait_row"] / r["cycles"] * 100)
        print(f"\n### {name}: 엔진의 행 대기 비율 (% of cycles)\n")
        print(table(x, "N", "B", stall, fmt="{:.1f}"))
        print(f"\n### {name}: 첫 MAC 시각 (사이클)\n")
        print(table(x, "N", "B", lambda r: r["first_fire"], fmt="{:.0f}"))
        print()


def e2s():
    d = load("e2s")
    print("## E2 민감도 (파이프라인, N=16 대비 증가율 %)\n")
    for b in (2, 3, 4):
        x = [dict(r, cond=f"L{r['LAT']}/{'ref' if r['REF'] else 'noref'}") for r in d if r["B"] == b]
        ref = {r["cond"]: r["cycles"] for r in x if r["N"] == 16}
        conds = [f"L{l}/{f}" for f in ("ref", "noref") for l in (20, 60, 100)]
        print(f"### B={b}\n")
        print(table(x, "N", "cond", lambda r: (r["cycles"] / ref[r["cond"]] - 1) * 100,
                    cvals=conds, fmt="{:.2f}"))
        print(f"\nN=16 실행 시간(µs): " + ", ".join(f"{c} {ref[c] / 100:,.1f}" for c in conds) + "\n")


def e3():
    d = load("e3")
    print("## E3 T_exec(B)\n")
    x = [dict(r, cond=f"N{r['N']}/{r['BW']}GB/s") for r in d if r["eng"] == 1]
    conds = [f"N{n}/{bw}GB/s" for n in (2, 4) for bw in (1.5, 2.0, 2.5)]
    print(table(x, "B", "cond", us, cvals=conds))
    print()
    # 식 max(전송, B x 연산)과 비교 (N=4)
    ddr_bytes = 2692096
    print("| BW | B | 시뮬 (µs) | max(전송, B×연산) (µs) | 차이 (µs) |\n|---|---:|---:|---:|---:|")
    for r in x:
        if r["N"] != 4:
            continue
        model = max(ddr_bytes / (r["BW"] * 1e9) * 1e6, r["B"] * TILES / F * 1e6)
        print(f"| {r['BW']} | {r['B']} | {us(r):,.1f} | {model:,.1f} | {us(r) - model:+.1f} |")
    print()
    y = [r for r in d if r["eng"] == 0]
    print("| B | 현재 엔진 시뮬 (µs) | 식 (1 + 타일×(2+3B)) (µs) | 이미지당 (µs) |\n|---|---:|---:|---:|")
    for r in sorted(y, key=lambda r: r["B"]):
        f = (ROWS + TILES * (2 + 3 * r["B"])) / F * 1e6
        print(f"| {r['B']} | {us(r):,.1f} | {f:,.1f} | {us(r) / r['B']:,.1f} |")
    print()


def e4():
    d = load("e4")
    print("## E4 배치 경계 프리페치 (연속 3배치, 2·3번째 배치 평균)\n")
    agg = defaultdict(list)
    ff = defaultdict(list)
    for r in d:
        if r["batch"] >= 1:
            agg[(r["eng"], r["N"], r["B"], r["XPF"])].append(r["cycles"])
            ff[(r["eng"], r["N"], r["B"], r["XPF"])].append(r["first_fire"])
    print("| 엔진 | N | B | 끔 (µs) | 켬 (µs) | 단축 (µs) | 첫 MAC 끔→켬 (사이클) |\n|---|---:|---:|---:|---:|---:|---|")
    for (e, n, b, x) in sorted(agg):
        if x:
            continue
        off = sum(agg[(e, n, b, 0)]) / 2 / 100
        on = sum(agg[(e, n, b, 1)]) / 2 / 100
        f0 = sum(ff[(e, n, b, 0)]) / 2
        f1 = sum(ff[(e, n, b, 1)]) / 2
        print(f"| {'현재' if e == 0 else '파이프'} | {n} | {b} | {off:,.1f} | {on:,.1f} | {off - on:,.1f} | {f0:.0f} → {f1:.0f} |")
    print()


if __name__ == "__main__":
    e2()
    e2s()
    e3()
    e4()

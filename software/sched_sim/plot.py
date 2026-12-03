"""plot.py - run_exp.py 결과 그래프 (실험 보고서 04)

  python3 software/sched_sim/plot.py     -> software/sched_sim/results/sched_miss.png
"""
import csv
from pathlib import Path

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt  # noqa: E402

RES = Path(__file__).resolve().parent / "results"
YMAX = 40

plt.rcParams.update({
    "font.family": "Noto Sans CJK KR", "font.size": 10, "axes.unicode_minus": False,
    "axes.edgecolor": "#c3c2b7", "axes.labelcolor": "#52514e", "xtick.color": "#52514e",
    "ytick.color": "#52514e", "axes.spines.top": False, "axes.spines.right": False,
    "figure.facecolor": "#fcfcfb", "axes.facecolor": "#fcfcfb",
})

STYLE = {
    "FIFO B=1":          ("#2a78d6", "o"),
    "FIFO 고정 B≤16":    ("#eb6834", "s"),
    "SJF 고정 B≤16":     ("#1baf7a", "^"),
    "EDF 동적 B (제안)": ("#eda100", "D"),
}


def load(name):
    return list(csv.DictReader(open(RES / f"{name}.csv")))


def panel(ax, rows, xkey, title, xlabel, skip=()):
    for pol, (c, mk) in STYLE.items():
        if pol in skip:
            continue
        pts = [(float(r[xkey]), float(r["miss"]) * 100) for r in rows if r["policy"] == pol]
        xs, ys = zip(*pts)
        ax.plot(xs, ys, color=c, lw=2, marker=mk, ms=6, mec="#fcfcfb", mew=1.5,
                label=pol, clip_on=True, zorder=3)
    ax.set_ylim(0, YMAX)
    ax.set_title(title, loc="left", fontsize=11, color="#0b0b0b")
    ax.set_xlabel(xlabel)
    ax.grid(axis="y", color="#e8e7e2", lw=0.8)
    ax.set_axisbelow(True)


def main():
    fig, axs = plt.subplots(1, 3, figsize=(13, 4.2), constrained_layout=True)
    panel(axs[0], load("s1_mixed_rate"), "rate", "혼합 (M_big 50%), D = 5 ms", "도착률 (요청/s)")
    panel(axs[1], load("s2_big_rate"), "rate", "단일 M_big, D = 5 ms", "도착률 (요청/s)",
          skip=("SJF 고정 B≤16",))
    panel(axs[2], load("s3_mixed_deadline"), "D_ms", "혼합, 도착률 3,000 요청/s", "마감 D (ms)")
    axs[0].set_ylabel("마감 위반율 (%)")
    axs[0].annotate("FIFO B=1: 1,500부터 100%", xy=(1250, YMAX), xytext=(1500, YMAX * 0.82),
                    color="#52514e", fontsize=9, arrowprops=dict(arrowstyle="-", color="#c3c2b7"))
    axs[1].annotate("단일 모델은 SJF = FIFO", xy=(0.3, 0.9), xycoords="axes fraction",
                    color="#52514e", fontsize=9)
    axs[2].annotate("FIFO B=1: 전 구간 100%", xy=(0.45, 0.9), xycoords="axes fraction",
                    color="#52514e", fontsize=9)
    h, l = axs[0].get_legend_handles_labels()
    fig.legend(h, l, loc="upper center", ncol=4, frameon=False, bbox_to_anchor=(0.5, 1.09))
    fig.savefig(RES / "sched_miss.png", dpi=150, bbox_inches="tight")


if __name__ == "__main__":
    main()

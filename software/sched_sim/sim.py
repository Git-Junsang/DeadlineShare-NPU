"""sim.py - 배치 정책 시뮬레이터 (run_exp.py, run_single.py, board_compare.py가 함께 쓴다)

가속기 1개, 선점 없음. batch가 끝나거나 쉬는 동안 요청이 오면 정책이 다음 batch를 고른다.
한 batch의 요청은 동시에 완료된다.

실행 시간 표 T_exec[model][B] (µs)
  M_big  : RTL 시뮬레이션값 (buffer_exp E3, N=4, 2.0 GB/s)
  M_base : max(전송, B x 연산) 계산값. 실험 보고서 04에서만 쓰는 보조 모델
run_single.py와 board_compare.py는 M_big 표를 보드 측정값으로 바꿔 쓴다.
"""
import heapq
from dataclasses import dataclass, field

import numpy as np

B_MAX = 16

# hardware/sim/buffer_exp/results/e3.csv (eng=1, N=4, BW=2.0), 사이클 / 100
T_BIG = [1346.01, 1346.09, 1346.86, 1724.13, 2155.01, 2585.89, 3016.77, 3447.65,
         3878.53, 4309.41, 4740.29, 5171.17, 5602.05, 6032.93, 6463.81, 6894.69]

# M_base (784->512->128->10), FC1 행은 800 B로 패딩, P = 64
BASE_BYTES = 512 * 800 + 128 * 512 + 10 * 128          # 476,416 B
BASE_TILES = 512 * 13 + 128 * 8 + 10 * 2                # 7,700 tile/이미지
T_BASE = [max(BASE_BYTES / 2.0e9 * 1e6, b * BASE_TILES / 100) for b in range(1, B_MAX + 1)]

MODELS = {
    "big": {"T": T_BIG, "bytes": 2_692_096},
    "base": {"T": T_BASE, "bytes": BASE_BYTES},
}


def t_exec(m, b):
    return MODELS[m]["T"][b - 1]


@dataclass
class Req:
    rid: int
    t_arr: float
    model: str
    deadline: float
    t_start: float = -1.0
    t_done: float = -1.0
    batch: int = -1


def make_trace(rate, n, p_big, D, seed):
    """포아송 도착(평균 rate 요청/s), 확률 p_big로 M_big, 데드라인 t_arr + D (µs)"""
    rng = np.random.default_rng(seed)
    gaps = rng.exponential(1e6 / rate, n)
    t = np.cumsum(gaps)
    kinds = np.where(rng.random(n) < p_big, "big", "base")
    return [Req(i, float(t[i]), str(kinds[i]), float(t[i] + D)) for i in range(n)]


# 정책: 입력은 현재 시각과 도착순 큐, 출력은 (모델, 실행할 요청 리스트)

def same_model(q, m, key):
    return sorted((r for r in q if r.model == m), key=key)


def fifo_1(now, q):
    """FIFO, B = 1"""
    r = q[0]
    return r.model, [r]


def make_fifo_fixed(bmax):
    def fifo_fixed(now, q):
        """FIFO 순서, 맨 앞 요청의 모델로 최대 bmax개"""
        m = q[0].model
        return m, same_model(q, m, lambda r: r.t_arr)[:bmax]
    fifo_fixed.__name__ = f"fifo_fixed{bmax}"
    return fifo_fixed


def sjf_fixed16(now, q):
    """SJF: B=1 시간이 짧은 모델부터, 최대 16개"""
    m = min(q, key=lambda r: (t_exec(r.model, 1), r.t_arr)).model
    return m, same_model(q, m, lambda r: r.t_arr)[:B_MAX]


def largest_b(now, m, cand):
    """cand 앞에서부터 묶어 데드라인을 지키는 가장 큰 B

    B=1로도 늦는 요청은 데드라인 검사에서 빼고 batch에는 넣는다.
    """
    late = now + t_exec(m, 1)
    for b in range(len(cand), 0, -1):
        live = [r.deadline for r in cand[:b] if r.deadline >= late]
        if not live or now + t_exec(m, b) <= min(live):
            return cand[:b]
    return cand[:1]


def edf_dyn(now, q):
    """제안 정책: EDF 순서, 데드라인을 지키는 가장 큰 B"""
    m = min(q, key=lambda r: (r.deadline, r.t_arr)).model
    return m, largest_b(now, m, same_model(q, m, lambda r: (r.deadline, r.t_arr))[:B_MAX])


def fifo_dyn(now, q):
    """요인 분리용: 순서는 FIFO, B는 제안 정책과 같은 규칙"""
    m = q[0].model
    return m, largest_b(now, m, same_model(q, m, lambda r: r.t_arr)[:B_MAX])


POLICIES = {
    "FIFO B=1": fifo_1,
    "FIFO 고정 B≤16": make_fifo_fixed(16),
    "SJF 고정 B≤16": sjf_fixed16,
    "EDF 동적 B (제안)": edf_dyn,
}


def simulate(trace, policy, t_decide=0.0):
    """(요청 리스트, batch 기록)을 돌려준다. trace는 바꾸지 않는다"""
    reqs = [Req(r.rid, r.t_arr, r.model, r.deadline) for r in trace]
    q, batches = [], []
    i, now, busy_until = 0, 0.0, 0.0
    n = len(reqs)
    while i < n or q:
        # 가속기가 비는 시각까지 온 요청을 큐에 넣는다
        if not q and i < n and reqs[i].t_arr > busy_until:
            now = reqs[i].t_arr
        else:
            now = busy_until
        while i < n and reqs[i].t_arr <= now:
            q.append(reqs[i])
            i += 1
        if not q:
            continue
        now += t_decide
        m, sel = policy(now, q)
        b = len(sel)
        done = now + t_exec(m, b)
        bid = len(batches)
        for r in sel:
            r.t_start, r.t_done, r.batch = now, done, bid
        ids = {r.rid for r in sel}
        q = [r for r in q if r.rid not in ids]
        batches.append((m, b, now, done))
        busy_until = done
    return reqs, batches


def metrics(reqs, batches, warmup=0.05):
    """앞 warmup 비율의 요청은 통계에서 뺀다"""
    k = int(len(reqs) * warmup)
    rs = reqs[k:]
    lat = np.array([r.t_done - r.t_arr for r in rs])
    miss = np.array([r.t_done > r.deadline for r in rs])
    out = {
        "miss": miss.mean(),
        "lat_mean": lat.mean(),
        "lat_p99": np.percentile(lat, 99),
        "lat_max": lat.max(),
    }
    for m in MODELS:
        sel = np.array([r.model == m for r in rs])
        out[f"miss_{m}"] = miss[sel].mean() if sel.any() else float("nan")
    bs = np.array([b for _, b, _, _ in batches])
    out["B_mean"] = bs.mean()
    # 이미지당 DRAM 가중치 전송량 (KiB)
    tot = sum(MODELS[m]["bytes"] for m, _, _, _ in batches)
    out["dram_kib_per_img"] = tot / len(reqs) / 1024
    span = max(r.t_done for r in reqs) - reqs[0].t_arr
    out["thru"] = len(reqs) / span * 1e6
    return out

"""버퍼 실험 입력 생성과 RTL 결과 비교

  python3 hardware/sim/buffer_exp/scripts/gen_ref.py gen
      -> data/inputs.hex (16장, 512-bit/줄, byte 0 = LSB), data/shifts.txt
  python3 hardware/sim/buffer_exp/scripts/gen_ref.py check <dump> <B> [NB]
      -> RTL 덤프(R/C 줄)를 참조 결과와 비트 비교 (NB: 연속 batch 수)

참조 식은 quant와 같다: (acc + bias) >>> S, ReLU, INT8 포화
입력은 시드를 고정한 난수 픽셀이다
"""
import sys
from pathlib import Path

import numpy as np

ROOT = Path(__file__).resolve().parents[4]
WDIR = ROOT / "software/model_weights/M_big"
EXP = Path(__file__).resolve().parents[1]
DATA = EXP / "data"
DIMS = [784, 2048, 512, 10]
STRIDE = [800, 2048, 512]
P = 64
MAXB = 16
SEED = 20261009


def load_layers():
    layers = []
    for l in range(3):
        w = np.fromfile(WDIR / f"ddr3_weight/fc{l + 1}_weight_int8.bin", dtype=np.int8)
        w = w.reshape(DIMS[l + 1], STRIDE[l])[:, :DIMS[l]].astype(np.int64)
        b = np.fromfile(WDIR / f"ddr3_bias/fc{l + 1}_bias_int32.bin", dtype="<i4")
        layers.append((w, b[:DIMS[l + 1]].astype(np.int64)))
    return layers


def inputs():
    rng = np.random.default_rng(SEED)
    pix = rng.integers(0, 256, size=(MAXB, 784))
    return ((254 * pix + 255) // 510).astype(np.int64)       # quant_input과 같은 식


def requant_rtl(acc, s, relu):
    r = acc >> s                                             # 산술 시프트(내림)
    return np.clip(r, 0, 127) if relu else np.clip(r, -128, 127)


def forward(x, layers, shifts):
    outs = []
    for l, (w, b) in enumerate(layers):
        acc = x @ w.T + b
        assert np.abs(acc).max() < 2**31
        x = requant_rtl(acc, shifts[l], l < 2)
        outs.append(x)
    return outs


def pick_shifts(x, layers):
    """출력의 99백분위가 127 안에 들도록 레이어별 shift를 고른다"""
    shifts = []
    for l, (w, b) in enumerate(layers):
        acc = x @ w.T + b
        q = np.percentile(np.abs(acc), 99)
        s = max(0, int(np.ceil(np.log2(max(q, 1) / 127))))
        shifts.append(s)
        x = requant_rtl(acc, s, l < 2)
    return shifts


def gen():
    DATA.mkdir(parents=True, exist_ok=True)
    layers = load_layers()
    x = inputs()
    shifts = pick_shifts(x, layers)
    with open(DATA / "inputs.hex", "w") as f:
        for img in x:
            buf = np.zeros(13 * P, dtype=np.uint8)
            buf[:784] = img.astype(np.uint8)
            for t in range(13):
                f.write(buf[t * P:(t + 1) * P][::-1].tobytes().hex().upper() + "\n")
    (DATA / "shifts.txt").write_text(" ".join(map(str, shifts)) + "\n")
    outs = forward(x, layers, shifts)
    for l, o in enumerate(outs):
        zero = (o == 0).mean() * 100
        sat = (np.abs(o) >= 127).mean() * 100
        print(f"layer{l + 1} shift={shifts[l]} zero={zero:.1f}% sat={sat:.1f}%")
    print("argmax:", outs[2].argmax(1).tolist())


def check(dump, B, NB=1):
    """덤프의 모든 줄을 비교한다. 연속 batch에서 앞 batch의 오류도 잡는다"""
    layers = load_layers()
    x = inputs()[:B]
    shifts = list(map(int, (DATA / "shifts.txt").read_text().split()))
    outs = forward(x, layers, shifts)
    exp_cls = outs[2].argmax(1).tolist()
    seen = [np.zeros((B, DIMS[l + 1]), dtype=np.int64) for l in range(3)]
    n_r = n_c = bad = bad_c = 0
    for line in open(dump):
        f = line.split()
        if f[0] == "R":
            l, b, o = map(int, f[1:4])
            v = int(f[4]) if f[4].lstrip("-").isdigit() else None   # x/z -> 불일치
            bad += v is None or v != outs[l][b, o]
            seen[l][b, o] += 1
            n_r += 1
        elif f[0] == "C":
            b = int(f[1])
            bad_c += (not f[2].isdigit()) or int(f[2]) != exp_cls[b]
            n_c += 1
    each_nb = all((s == NB).all() for s in seen)
    total = NB * B * sum(DIMS[1:])
    ok = bad == 0 and bad_c == 0 and n_r == total and n_c == NB * B and each_nb
    print(f"results={n_r}/{total} mismatches={bad} classes={n_c}/{NB * B} "
          f"class_mismatches={bad_c} every_output_x{NB}={each_nb} -> {'PASS' if ok else 'FAIL'}")
    return ok


if __name__ == "__main__":
    if sys.argv[1] == "gen":
        gen()
    else:
        nb = int(sys.argv[4]) if len(sys.argv) > 4 else 1
        sys.exit(0 if check(sys.argv[2], int(sys.argv[3]), nb) else 1)

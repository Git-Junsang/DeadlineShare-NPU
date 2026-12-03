"""make_host_data.py - Host용 데이터와 골든 데이터 생성

  python3 software/model_develop/make_host_data.py     quantize_export.py 다음, 프로젝트 루트에서 실행

입력: software/model_weights/M_big/의 가중치와 metadata, MNIST 테스트셋
출력 (software/ 기준, 기존 파일을 덮어쓴다)
  model_weights/M_big/golden/
    golden_acc1~3.hex     앞 100장, 레이어별 INT32 누산값 (bias 포함)
    golden_out1~3.hex     앞 100장, 레이어별 INT8 출력
    golden_test_all.csv   10,000장. pred, logit은 INT32 누산값, pred_int8, q_logit은 INT8 (보드와 같음)
  model_weights/M_big/quantization_metadata.json     requant, requant_shift, 정확도 갱신
  data/host/images.bin    10,000 x 784 B, INT8
  data/host/labels.bin    10,000 B
  data/host/labels.csv    image_id,actual_digit
  data/host/sw_pred.csv   image_id,sw_pred (pred_int8)

입력이나 1층 누산값이 기존 골든과 다르면 아무것도 쓰지 않는다.
재양자화 식은 quantize_export.py와 같다. 동점이면 작은 번호를 고른다 (argmax10과 같음).
"""
import gzip
import json
import math
from pathlib import Path

import numpy as np

SOFTWARE = Path(__file__).resolve().parent.parent
MODEL = "M_big"
W_DIR = SOFTWARE / "model_weights" / MODEL
GOLDEN_DIR = W_DIR / "golden"
META_PATH = W_DIR / "quantization_metadata.json"
DATA_DIR = SOFTWARE / "data" / "dataset"
HOST_DIR = SOFTWARE / "data" / "host"
N_TEST = 10000
N_GOLDEN = 100
REQUANT_TEXT = ("out = clip((acc + bias) >>> shift), arithmetic shift (floor), no multiplier/rounding, "
                "same as RTL quant.v; shift = round(-log2(in_scale*w_scale/out_scale)); "
                "ReLU layers 0..127, last layer -128..127")


def _read_idx(path):
    opener = gzip.open if path.suffix == ".gz" else open
    with opener(path, "rb") as f:
        data = f.read()
    ndim = data[3]
    shape = [int.from_bytes(data[4 + 4 * i:8 + 4 * i], "big") for i in range(ndim)]
    return np.frombuffer(data, dtype=np.uint8, offset=4 + 4 * ndim).reshape(shape)


MNIST_URL = "https://ossci-datasets.s3.amazonaws.com/mnist/"   # torchvision과 같은 주소
MNIST_FILES = ("t10k-images-idx3-ubyte", "t10k-labels-idx1-ubyte")


def _find_mnist():
    """software/data 아래에서 MNIST 테스트 파일(.gz 포함)을 찾는다"""
    for ext in ("", ".gz"):
        hits = [sorted((SOFTWARE / "data").rglob(f + ext)) for f in MNIST_FILES]
        if all(hits):
            return hits[0][0], hits[1][0]
    return None


def load_mnist_test():
    """MNIST 테스트셋을 torchvision 없이 읽는다"""
    found = _find_mnist()
    if found is None:
        import urllib.request
        raw = DATA_DIR / "MNIST" / "raw"
        raw.mkdir(parents=True, exist_ok=True)
        for f in MNIST_FILES:
            print(f"- 내려받는 중: {f}.gz")
            urllib.request.urlretrieve(MNIST_URL + f + ".gz", raw / (f + ".gz"))
        found = _find_mnist()
    xi, yi = found
    print(f"- MNIST: {xi.parent}")
    return _read_idx(xi).reshape(-1, 784), _read_idx(yi).astype(np.int64)


def hw_shift(m):
    """레이어 scale로 shift를 구한다 (FC1~FC3 = 11, 9, 11)"""
    return round(-math.log2(m["in_scale"] * m["w_scale"] / m["out_scale"]))


def load_layers(meta):
    layers = []
    for name, m in meta["layers"].items():
        w = np.fromfile(W_DIR / "ddr3_weight" / f"{name}_weight_int8.bin", dtype=np.int8)
        w = w.reshape(m["rows"], m["row_bytes"])[:, :m["in_dim"]]  # 행 패딩 제거 (FC1 800 -> 784)
        b = np.fromfile(W_DIR / "ddr3_bias" / f"{name}_bias_int32.bin", dtype="<i4")[:m["b_count"]]
        layers.append(dict(name=name, W=w.astype(np.int32), b=b.astype(np.int32),
                           shift=hw_shift(m), relu=m["relu"]))
    return layers


def quant_input(pix):
    """round(p/255*127)"""
    return ((254 * pix.astype(np.int32) + 255) // 510).astype(np.int8)


def requant(acc, shift, relu):
    """quant.v와 같은 식. acc에는 bias가 더해져 있다"""
    r = acc.astype(np.int64) >> shift
    return np.clip(r, 0 if relu else -128, 127).astype(np.int8)


def forward(layers, xq):
    a = xq
    accs, outs = [], []
    for ly in layers:
        acc = a.astype(np.int32) @ ly["W"].T + ly["b"]
        assert np.abs(acc.astype(np.int64)).max() < 2**31, "누산기가 INT32 범위를 넘음"
        a = requant(acc, ly["shift"], ly["relu"])
        accs.append(acc)
        outs.append(a)
    return accs, outs


def read_hex_bytes(path):
    return np.array([int(s, 16) for s in path.read_text().split()], dtype=np.uint8).view(np.int8)


def read_hex_int32(path):
    return np.array([int(s, 16) for s in path.read_text().split()], dtype=np.uint32).view(np.int32)


def write_hex_bytes(path, data):
    with open(path, "w", newline="\r\n") as f:          # 골든 파일은 CRLF
        f.write("".join(f"{v:02X}\n" for v in np.asarray(data).astype(np.uint8).ravel()))


def write_hex_int32(path, data):
    with open(path, "w", newline="\r\n") as f:          # INT32 2의 보수, 8자리
        f.write("".join(f"{int(v) & 0xFFFFFFFF:08X}\n" for v in np.asarray(data).ravel()))


def main():
    meta = json.loads(META_PATH.read_text(encoding="utf-8"))
    x, y = load_mnist_test()
    assert x.shape == (N_TEST, 784) and y.shape == (N_TEST,)
    xq = quant_input(x)
    layers = load_layers(meta)
    print("- shift: " + ", ".join(f"{ly['name']} {ly['shift']}" for ly in layers))

    # 입력과 1층 누산값은 기존 골든과 같아야 한다
    g_accs, g_outs = forward(layers, xq[:N_GOLDEN])
    assert np.array_equal(read_hex_bytes(GOLDEN_DIR / "golden_input_xq.hex"), xq[:N_GOLDEN].ravel()), \
        "입력이 golden_input_xq.hex와 다름"
    assert np.array_equal(read_hex_int32(GOLDEN_DIR / "golden_acc1.hex"), g_accs[0].ravel()), \
        "1층 누산값이 golden_acc1.hex와 다름 (가중치·바이어스 파일 확인)"

    accs, qs = [], []
    for s in range(0, N_TEST, 1000):
        a, o = forward(layers, xq[s:s + 1000])
        accs.append(a[-1])
        qs.append(o[-1])
    acc3, q3 = np.concatenate(accs), np.concatenate(qs)
    pred32, pred8 = acc3.argmax(1), q3.argmax(1)
    acc8 = 100 * float((pred8 == y).mean())

    # 레이어별 골든 (앞 100장)
    for l, (a, o) in enumerate(zip(g_accs, g_outs)):
        write_hex_int32(GOLDEN_DIR / f"golden_acc{l + 1}.hex", a)
        write_hex_bytes(GOLDEN_DIR / f"golden_out{l + 1}.hex", o)

    # 테스트 10,000장
    csv_path = GOLDEN_DIR / "golden_test_all.csv"
    header = ("idx,label,pred," + ",".join(f"logit{k}" for k in range(10))
              + ",pred_int8," + ",".join(f"q_logit{k}" for k in range(10)))
    rows = np.column_stack([np.arange(N_TEST), y, pred32, acc3, pred8, q3.astype(np.int64)])
    np.savetxt(csv_path, rows, fmt="%d", delimiter=",", header=header, comments="")

    # metadata
    meta["requant"] = REQUANT_TEXT
    meta["int8_test_accuracy"] = round(acc8, 2)
    for ly in layers:
        m = meta["layers"][ly["name"]]
        m.pop("requant_multiplier", None)
        m["requant_shift"] = ly["shift"]
    META_PATH.write_text(json.dumps(meta, indent=2, ensure_ascii=False), encoding="utf-8")

    # Host용 이미지와 정답
    HOST_DIR.mkdir(parents=True, exist_ok=True)
    (HOST_DIR / "images.bin").write_bytes(xq.tobytes())
    (HOST_DIR / "labels.bin").write_bytes(y.astype(np.uint8).tobytes())
    ids = np.arange(N_TEST)
    np.savetxt(HOST_DIR / "labels.csv", np.column_stack([ids, y]), fmt="%d", delimiter=",",
               header="image_id,actual_digit", comments="")
    np.savetxt(HOST_DIR / "sw_pred.csv", np.column_stack([ids, pred8]), fmt="%d", delimiter=",",
               header="image_id,sw_pred", comments="")

    ties = int(((q3 == q3.max(1, keepdims=True)).sum(1) > 1).sum())
    print(f"- 정확도 (INT8 로짓 기준, 보드와 같은 방식) {acc8:.2f}%")
    print(f"- INT8 로짓 최댓값이 동점인 이미지 {ties}장 (작은 번호를 고름, argmax10과 같음)")
    print(f"- 저장: {GOLDEN_DIR}/golden_acc1~3.hex, golden_out1~3.hex, golden_test_all.csv")
    print(f"        {META_PATH}")
    print(f"        {HOST_DIR / 'images.bin'} ({xq.nbytes:,} B)")
    print(f"        {HOST_DIR / 'labels.bin'} ({y.size:,} B)")
    print(f"        {HOST_DIR / 'labels.csv'}, {HOST_DIR / 'sw_pred.csv'}")


if __name__ == "__main__":
    main()

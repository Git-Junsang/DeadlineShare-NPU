"""quantize_export.py - INT8 양자화, DDR3 이미지와 골든 데이터 생성

  python quantize_export.py [--model M_big|M_base]     train.py 다음에 실행
  입력과 출력: ./output/<모델>/
  출력은 software/model_weights/<모델>/로 옮겨 쓴다 (golden_*는 golden/ 아래)

  입력      x_q = round(p/255*127) = (254*p + 255)//510, scale_in = 1/127
  가중치    레이어별 대칭 INT8, scale_w = max|W|/127, W[out][in] 행 우선
  bias      INT32 = round(b / (scale_in * scale_w))
  재양자화  out = clip((acc + bias) >>> shift), 산술 시프트, quant.v와 같은 식
            shift = round(-log2(scale_in*scale_w/scale_out)), ReLU 0~127, 마지막 층 -128~127
  scale_out 학습 이미지로 구한 레이어 출력 최댓값 / 127
"""
import argparse
import json
from pathlib import Path

import numpy as np
import torch
from torchvision import datasets

from model import MODELS

SEED = 42
N_CALIB = 10000             # scale_out을 구하는 학습 이미지 수
N_GOLDEN = 100              # 레이어별 골든을 저장할 이미지 수

DATA_DIR = "./data"
OUTPUT_DIR = "./output"

ALIGNMENT_BYTES = 32        # MIG 256 bit = 32 B
WEIGHT_ALIGN = 0x1000       # 레이어별 가중치 시작 주소 정렬
BIAS_REGION_ALIGN = 0x10000  # bias 영역 시작 주소 정렬
IMAGE_QUEUE_OFFSET = 0x300000  # 입력 이미지 영역 시작

S_IN = 1.0 / 127.0


def align_up(n, a):
    return (n + a - 1) // a * a


def load_fp32(model_name, out_dir, n_layers):
    path = out_dir / f"{model_name.lower()}_fp32_state_dict.pt"
    if not path.exists():
        raise FileNotFoundError(f"{path} 없음. 먼저 python train.py --model {model_name} 실행")
    sd = torch.load(path, map_location="cpu", weights_only=True)
    Ws = [sd[f"fc{i + 1}.weight"].numpy().astype(np.float32) for i in range(n_layers)]
    bs = [sd[f"fc{i + 1}.bias"].numpy().astype(np.float32) for i in range(n_layers)]
    return Ws, bs


def load_raw_mnist():
    """원본 uint8 픽셀(0~255)"""
    train_ds = datasets.MNIST(root=DATA_DIR, train=True, download=True)
    test_ds = datasets.MNIST(root=DATA_DIR, train=False, download=True)
    return dict(
        train_x=train_ds.data.numpy().reshape(-1, 784).astype(np.uint8),
        test_x=test_ds.data.numpy().reshape(-1, 784).astype(np.uint8),
        test_y=test_ds.targets.numpy().astype(np.int64),
    )


def quant_input(pix):
    """uint8 (N, 784) -> int8, round(p/255*127)"""
    return ((254 * pix.astype(np.int32) + 255) // 510).astype(np.int8)


def quantize_model(Ws, bs, calib_pix):
    """FP32 -> INT8 가중치, INT32 bias, shift"""
    s_in = S_IN
    x = calib_pix.astype(np.float32) / 255.0      # FP32 학습 때와 같은 입력
    layers = []
    for l, (W, b) in enumerate(zip(Ws, bs)):
        last = l == len(Ws) - 1
        s_w = float(np.abs(W).max()) / 127.0 or 1.0
        Wq = np.clip(np.round(W / s_w), -127, 127).astype(np.int8)
        bq = np.clip(np.round(b / (s_in * s_w)), -2**31, 2**31 - 1).astype(np.int32)
        y = x @ W.T + b
        if not last:
            y = np.maximum(y, 0)
        s_out = (float(np.abs(y).max()) / 127.0) or 1.0
        scale = s_in * s_w / s_out
        shift = int(round(-np.log2(scale)))           # quant.v는 곱셈 없이 시프트만 한다
        layers.append(dict(Wq=Wq, bq=bq, shift=shift, relu=not last,
                           s_w=s_w, s_in=s_in, s_out=s_out))
        x, s_in = y, s_out
    return layers


def requant(acc, shift, relu):
    """quant.v와 같은 식. acc에는 bias가 더해져 있다"""
    r = acc.astype(np.int64) >> shift
    return np.clip(r, 0 if relu else -128, 127).astype(np.int8)


def int_forward(layers, pix, keep_all=False):
    """정수 연산만 쓰는 참조 모델"""
    a = quant_input(pix)
    accs, outs = [], []
    for ly in layers:
        acc = np.matmul(a.astype(np.int32), ly["Wq"].T.astype(np.int32)) + ly["bq"]
        assert np.abs(acc.astype(np.int64)).max() < 2**31, "누산기가 INT32 범위를 넘음"
        a = requant(acc, ly["shift"], ly["relu"])
        accs.append(acc)
        outs.append(a)
    return (accs, outs) if keep_all else (accs[-1], outs[-1])


# DDR3 저장 형식
def pack_weights(Wq):
    """행(출력 뉴런 1개)마다 32 B 배수로 0 패딩 (FC1 784 -> 800 B)"""
    out_dim, in_dim = Wq.shape
    stride = align_up(in_dim, ALIGNMENT_BYTES)
    rows = np.zeros((out_dim, stride), dtype=np.int8)
    rows[:, :in_dim] = Wq
    return rows.tobytes(), stride, stride - in_dim


def pad_bytes_32b(data):
    pad = align_up(len(data), ALIGNMENT_BYTES) - len(data)
    return data + b"\x00" * pad, pad


def write_hex256(path, data):
    """한 줄에 32 B, byte 0이 LSB"""
    assert len(data) % ALIGNMENT_BYTES == 0
    with open(path, "w") as f:
        for k in range(0, len(data), ALIGNMENT_BYTES):
            f.write(data[k:k + ALIGNMENT_BYTES][::-1].hex().upper() + "\n")


def write_hex_bytes(path, data):
    with open(path, "w") as f:
        f.write("".join(f"{v:02X}\n" for v in bytes(data)))


def build_ddr3(layers):
    """레이어별 바이트열과 DDR3 오프셋"""
    w_blobs, b_blobs, info = [], [], []
    for ly in layers:
        wb, stride, row_pad = pack_weights(ly["Wq"])
        bb, b_pad = pad_bytes_32b(ly["bq"].astype("<i4").tobytes())      # little-endian
        w_blobs.append(wb)
        b_blobs.append(bb)
        info.append(dict(rows=int(ly["Wq"].shape[0]), in_dim=int(ly["Wq"].shape[1]),
                         row_bytes=stride, w_row_pad_bytes=row_pad, w_bytes=len(wb),
                         b_count=int(ly["bq"].size), b_bytes=len(bb), b_pad_bytes=b_pad))
    cur = 0
    for i, wb in enumerate(w_blobs):
        info[i]["w_offset"] = cur
        cur = align_up(cur + len(wb), WEIGHT_ALIGN)
    cur = align_up(info[-1]["w_offset"] + len(w_blobs[-1]), BIAS_REGION_ALIGN)
    for i, bb in enumerate(b_blobs):
        info[i]["b_offset"] = cur
        cur += len(bb)
    assert cur <= IMAGE_QUEUE_OFFSET, "가중치/바이어스 영역이 입력 이미지 영역을 침범"
    image = bytearray(align_up(cur, ALIGNMENT_BYTES))
    for i in range(len(layers)):
        image[info[i]["w_offset"]:info[i]["w_offset"] + len(w_blobs[i])] = w_blobs[i]
        image[info[i]["b_offset"]:info[i]["b_offset"] + len(b_blobs[i])] = b_blobs[i]
    return w_blobs, b_blobs, bytes(image), info


def export_ddr3(layers, out_dir):
    w_dir, b_dir = out_dir / "ddr3_weight", out_dir / "ddr3_bias"
    w_dir.mkdir(parents=True, exist_ok=True)
    b_dir.mkdir(parents=True, exist_ok=True)
    w_blobs, b_blobs, image, info = build_ddr3(layers)
    for i in range(len(layers)):
        name = f"fc{i + 1}"
        (w_dir / f"{name}_weight_int8.bin").write_bytes(w_blobs[i])
        (b_dir / f"{name}_bias_int32.bin").write_bytes(b_blobs[i])
        write_hex256(w_dir / f"{name}_weight_int8.hex", w_blobs[i])
        write_hex256(b_dir / f"{name}_bias_int32.hex", b_blobs[i])
    (out_dir / "ddr3_image.bin").write_bytes(image)
    write_hex256(out_dir / "ddr3_image.hex", image)
    return info, len(image)


def export_golden(layers, raw, out_dir):
    test_x, test_y = raw["test_x"], raw["test_y"]

    # 앞 N_GOLDEN장: 레이어별 acc(INT32)와 out(INT8)
    gx = test_x[:N_GOLDEN]
    accs, outs = int_forward(layers, gx, keep_all=True)
    write_hex_bytes(out_dir / "golden_input_xq.hex", quant_input(gx).astype(np.uint8).ravel())
    for l, (a, o) in enumerate(zip(accs, outs)):
        write_hex_bytes(out_dir / f"golden_out{l + 1}.hex", o.astype(np.uint8).ravel())
        with open(out_dir / f"golden_acc{l + 1}.hex", "w") as f:      # INT32 2의 보수, 8자리
            f.write("".join(f"{int(v) & 0xFFFFFFFF:08X}\n" for v in a.ravel()))

    # 테스트 10,000장. pred는 INT32 누산값의 argmax
    # pred_int8은 INT8 logit의 argmax (보드와 같음, 동점이면 작은 번호)
    logits, qlogits = [], []
    for s in range(0, len(test_x), 1000):
        acc, out = int_forward(layers, test_x[s:s + 1000])
        logits.append(acc)
        qlogits.append(out)
    logits, qlogits = np.concatenate(logits), np.concatenate(qlogits).astype(np.int64)
    pred, pred8 = logits.argmax(1), qlogits.argmax(1)
    n_cls = logits.shape[1]
    header = ("idx,label,pred," + ",".join(f"logit{k}" for k in range(n_cls))
              + ",pred_int8," + ",".join(f"q_logit{k}" for k in range(n_cls)))
    rows = np.column_stack([np.arange(len(test_y)), test_y, pred, logits, pred8, qlogits])
    np.savetxt(out_dir / "golden_test_all.csv", rows, fmt="%d", delimiter=",", header=header, comments="")
    return 100.0 * float((pred8 == test_y).mean())


def main():
    ap = argparse.ArgumentParser(description="DeadlineShare-NPU INT8 양자화/정답 생성")
    ap.add_argument("--model", choices=list(MODELS), default="M_big")
    model_name = ap.parse_args().model

    dims = MODELS[model_name].DIMS
    out_dir = Path(OUTPUT_DIR) / model_name
    n_layers = len(dims) - 1

    print("==============================================")
    print(f" DeadlineShare-NPU 양자화/정답 생성 : {model_name} {dims}")
    print("==============================================")

    Ws, bs = load_fp32(model_name, out_dir, n_layers)
    raw = load_raw_mnist()

    summary_path = out_dir / "train_summary.json"
    train_summary = json.loads(summary_path.read_text(encoding="utf-8")) if summary_path.exists() else {}

    rng = np.random.default_rng(SEED)
    idx = rng.choice(len(raw["train_x"]), min(N_CALIB, len(raw["train_x"])), replace=False)
    layers = quantize_model(Ws, bs, raw["train_x"][idx])

    info, image_bytes = export_ddr3(layers, out_dir)
    int8_acc = export_golden(layers, raw, out_dir)

    meta = {
        "model": model_name,
        "dims": dims,
        "input_quantization": "round(p/255*127) = (254*p+255)//510, scale_in = 1/127",
        "requant": ("out = clip((acc + bias) >>> shift), arithmetic shift (floor), no multiplier/rounding, "
                    "same as RTL quant.v; shift = round(-log2(in_scale*w_scale/out_scale)); "
                    "ReLU layers 0..127, last layer -128..127"),
        "endianness": "Little-Endian",
        "alignment_bytes": ALIGNMENT_BYTES,
        "memory_map": {
            "WEIGHT_OFFSETS": {f"fc{i + 1}": f"0x{m['w_offset']:08X}" for i, m in enumerate(info)},
            "BIAS_OFFSETS": {f"fc{i + 1}": f"0x{m['b_offset']:08X}" for i, m in enumerate(info)},
            "IMAGE_QUEUE_OFFSET": f"0x{IMAGE_QUEUE_OFFSET:08X} (reserved)",
        },
        "weight_bytes_raw": sum(ly["Wq"].size for ly in layers),
        "weight_bytes_in_ddr3": sum(m["w_bytes"] for m in info),
        "ddr3_image_bytes": image_bytes,
        "fp32_test_accuracy": train_summary.get("test_acc"),
        "int8_test_accuracy": int8_acc,
        "layers": {},
    }
    for i, (m, ly) in enumerate(zip(info, layers)):
        meta["layers"][f"fc{i + 1}"] = dict(
            **m, w_scale=ly["s_w"], in_scale=ly["s_in"], out_scale=ly["s_out"],
            requant_shift=ly["shift"], relu=ly["relu"])
    with open(out_dir / "quantization_metadata.json", "w", encoding="utf-8") as f:
        json.dump(meta, f, indent=2, ensure_ascii=False)

    fp32 = meta["fp32_test_accuracy"]
    print(f"- FP32 test acc : {fp32:.2f}%" if fp32 is not None else "- FP32 test acc : (train_summary.json 없음)")
    print(f"- INT8 test acc : {int8_acc:.2f}%")
    print(f"- 가중치 {meta['weight_bytes_raw']:,} B -> DDR3 {meta['weight_bytes_in_ddr3']:,} B, "
          f"이미지 {image_bytes:,} B")
    for k, v in meta["memory_map"]["WEIGHT_OFFSETS"].items():
        print(f"  {k}: weight@{v}  bias@{meta['memory_map']['BIAS_OFFSETS'][k]}")
    print(f"- 결과 폴더: {out_dir.resolve()}")


if __name__ == "__main__":
    main()

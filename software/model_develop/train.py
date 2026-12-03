"""train.py - FP32 학습 (MNIST 학습 54,000 / 검증 6,000 / 테스트 10,000)

  python train.py [--model M_big|M_base]     다음 단계는 quantize_export.py

검증 로스가 PATIENCE번 이어서 줄지 않으면 멈추고, 가장 낮았던 에포크의 가중치를 저장한다.
테스트셋 정확도는 기록만 한다.
출력: ./output/<모델>/ (가중치 .pt, train_log.csv, train_summary.json, train_curve.png)
"""
import argparse
import copy
import csv
import json
import random
from pathlib import Path

import numpy as np
import torch
import torch.nn as nn
from torch.utils.data import DataLoader, random_split
from torchvision import datasets, transforms

from model import MODELS, build_model

SEED = 42
MAX_EPOCHS = 100
BATCH_SIZE = 128
LR = 1e-3

VAL_SIZE = 6000             # 학습셋에서 떼어 쓴다
PATIENCE = 5                # 개선이 없어도 기다릴 에포크 수
MIN_DELTA = 0               # 조금이라도 줄면 개선으로 본다

DATA_DIR = "./data"
OUTPUT_DIR = "./output"


def set_seed(seed=SEED):
    random.seed(seed)
    np.random.seed(seed)
    torch.manual_seed(seed)
    if torch.cuda.is_available():
        torch.cuda.manual_seed_all(seed)


def make_loaders():
    transform = transforms.ToTensor()        # 픽셀 0~255 -> 0.0~1.0
    full_train = datasets.MNIST(root=DATA_DIR, train=True, download=True, transform=transform)
    test_ds = datasets.MNIST(root=DATA_DIR, train=False, download=True, transform=transform)

    g = torch.Generator().manual_seed(SEED)
    train_ds, val_ds = random_split(full_train, [len(full_train) - VAL_SIZE, VAL_SIZE], generator=g)

    train_loader = DataLoader(train_ds, batch_size=BATCH_SIZE, shuffle=True,
                              generator=torch.Generator().manual_seed(SEED))
    train_eval_loader = DataLoader(train_ds, batch_size=1000, shuffle=False)
    val_loader = DataLoader(val_ds, batch_size=1000, shuffle=False)
    test_loader = DataLoader(test_ds, batch_size=1000, shuffle=False)

    print(f"데이터: 학습 {len(train_ds):,} / 검증 {len(val_ds):,} / 테스트 {len(test_ds):,}")
    return train_loader, train_eval_loader, val_loader, test_loader


def train_one_epoch(model, loader, criterion, optimizer, device):
    model.train()
    total_loss, correct, total = 0.0, 0, 0
    for images, labels in loader:
        images, labels = images.to(device), labels.to(device)
        optimizer.zero_grad()
        outputs = model(images)
        loss = criterion(outputs, labels)
        loss.backward()
        optimizer.step()
        total_loss += loss.item() * images.size(0)
        correct += (outputs.argmax(1) == labels).sum().item()
        total += labels.size(0)
    return total_loss / total, 100.0 * correct / total


@torch.no_grad()
def evaluate(model, loader, criterion, device):
    model.eval()
    total_loss, correct, total = 0.0, 0, 0
    for images, labels in loader:
        images, labels = images.to(device), labels.to(device)
        outputs = model(images)
        total_loss += criterion(outputs, labels).item() * images.size(0)
        correct += (outputs.argmax(1) == labels).sum().item()
        total += labels.size(0)
    return total_loss / total, 100.0 * correct / total


def save_curve(log_rows, path):
    try:
        import matplotlib
        matplotlib.use("Agg")
        import matplotlib.pyplot as plt
    except ImportError:
        print("matplotlib 없음: 그래프 생략 (train_log.csv로 확인)")
        return
    ep = [r["epoch"] for r in log_rows]
    fig, (ax1, ax2) = plt.subplots(1, 2, figsize=(11, 4))
    ax1.plot(ep, [r["train_loss"] for r in log_rows], label="train")
    ax1.plot(ep, [r["val_loss"] for r in log_rows], label="val")
    ax1.set_xlabel("epoch"); ax1.set_ylabel("loss"); ax1.set_title("Loss"); ax1.legend()
    ax2.plot(ep, [r["train_acc"] for r in log_rows], label="train")
    ax2.plot(ep, [r["val_acc"] for r in log_rows], label="val")
    ax2.plot(ep, [r["test_acc"] for r in log_rows], label="test", linestyle="--")
    ax2.set_xlabel("epoch"); ax2.set_ylabel("accuracy (%)"); ax2.set_title("Accuracy"); ax2.legend()
    fig.tight_layout()
    fig.savefig(path, dpi=120)
    plt.close(fig)


def train(model, loaders, device, out_dir):
    train_loader, train_eval_loader, val_loader, test_loader = loaders
    criterion = nn.CrossEntropyLoss()
    optimizer = torch.optim.Adam(model.parameters(), lr=LR)

    log_path = out_dir / "train_log.csv"
    fields = ["epoch", "train_loss", "train_acc", "val_loss", "val_acc", "test_loss", "test_acc"]
    log_rows = []

    best_val_loss = float("inf")
    best_epoch = 0
    best_state = None
    wait = 0

    with open(log_path, "w", newline="") as f:
        writer = csv.DictWriter(f, fieldnames=fields)
        writer.writeheader()

        for epoch in range(1, MAX_EPOCHS + 1):
            tr_loss, tr_acc = train_one_epoch(model, train_loader, criterion, optimizer, device)
            va_loss, va_acc = evaluate(model, val_loader, criterion, device)
            te_loss, te_acc = evaluate(model, test_loader, criterion, device)   # 기록용

            row = dict(epoch=epoch, train_loss=round(tr_loss, 6), train_acc=round(tr_acc, 3),
                       val_loss=round(va_loss, 6), val_acc=round(va_acc, 3),
                       test_loss=round(te_loss, 6), test_acc=round(te_acc, 3))
            writer.writerow(row)
            f.flush()
            log_rows.append(row)

            if va_loss < best_val_loss - MIN_DELTA:
                best_val_loss, best_epoch, wait = va_loss, epoch, 0
                best_state = copy.deepcopy({k: v.detach().cpu() for k, v in model.state_dict().items()})
                mark = "*"
            else:
                wait += 1
                mark = f" (개선 없음 {wait}/{PATIENCE})"

            print(f"[Epoch {epoch:03d}] train loss={tr_loss:.4f} acc={tr_acc:.2f}% | "
                  f"val loss={va_loss:.4f} acc={va_acc:.2f}% | test acc={te_acc:.2f}%{mark}")

            if wait >= PATIENCE:
                print(f"\nEarly stopping: {epoch} 에포크에서 중단, best = {best_epoch} 에포크")
                break
        else:
            print(f"\n경고: MAX_EPOCHS({MAX_EPOCHS})까지 검증 로스가 계속 줄었음. MAX_EPOCHS를 늘려 다시 실행 권장")

    stopped_epoch = log_rows[-1]["epoch"]
    model.load_state_dict(best_state)

    # best 가중치로 다시 평가. 학습셋도 eval 모드로 잰다
    tr_loss, tr_acc = evaluate(model, train_eval_loader, criterion, device)
    va_loss, va_acc = evaluate(model, val_loader, criterion, device)
    te_loss, te_acc = evaluate(model, test_loader, criterion, device)

    save_curve(log_rows, out_dir / "train_curve.png")

    return dict(
        best_epoch=best_epoch, stopped_epoch=stopped_epoch,
        train_loss=tr_loss, train_acc=tr_acc,
        val_loss=va_loss, val_acc=va_acc,
        test_loss=te_loss, test_acc=te_acc,
        train_test_acc_gap=tr_acc - te_acc,        # 과적합 확인용
    )


def main():
    ap = argparse.ArgumentParser(description="DeadlineShare-NPU FP32 학습")
    ap.add_argument("--model", choices=list(MODELS), default="M_big")
    model_name = ap.parse_args().model

    set_seed()
    dims = MODELS[model_name].DIMS
    out_dir = Path(OUTPUT_DIR) / model_name
    out_dir.mkdir(parents=True, exist_ok=True)
    device = torch.device("cuda" if torch.cuda.is_available() else "cpu")

    print("==============================================")
    print(f" DeadlineShare-NPU 학습 : {model_name} {dims}  (device={device})")
    print("==============================================")

    loaders = make_loaders()
    model = build_model(model_name).to(device)
    result = train(model, loaders, device, out_dir)

    weight_path = out_dir / f"{model_name.lower()}_fp32_state_dict.pt"
    torch.save(model.state_dict(), weight_path)

    summary = dict(
        model=model_name, dims=dims, dataset="MNIST (torchvision)",
        n_train=60000 - VAL_SIZE, n_val=VAL_SIZE, n_test=10000,
        settings=dict(seed=SEED, max_epochs=MAX_EPOCHS, batch_size=BATCH_SIZE, lr=LR,
                      optimizer="Adam", loss="CrossEntropyLoss",
                      early_stopping=dict(monitor="val_loss", patience=PATIENCE, min_delta=MIN_DELTA)),
        **result,
        weight_file=weight_path.name,
    )
    with open(out_dir / "train_summary.json", "w", encoding="utf-8") as f:
        json.dump(summary, f, indent=2, ensure_ascii=False)

    print("==============================================")
    print(f"- best epoch {result['best_epoch']} (중단 {result['stopped_epoch']})")
    print(f"- train acc {result['train_acc']:.2f}% / val acc {result['val_acc']:.2f}% / "
          f"test acc {result['test_acc']:.2f}%")
    print(f"- train - test 정확도 차이: {result['train_test_acc_gap']:+.2f}%p")
    print(f"- 가중치: {weight_path.resolve()}")


if __name__ == "__main__":
    main()

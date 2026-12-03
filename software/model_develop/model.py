"""model.py - MNIST MLP 모델 정의

  M_big  : 784 -> 2048 -> 512 -> 10, 주 모델
  M_base : 784 -> 512 -> 128 -> 10, 실험 보고서 04에서만 쓰는 보조 모델

레이어 이름 fc1~fc3가 가중치 파일 이름이 된다.
"""
import torch
import torch.nn as nn


class MBig(nn.Module):
    """784 -> 2048 -> 512 -> 10"""
    DIMS = [784, 2048, 512, 10]

    def __init__(self):
        super().__init__()
        self.fc1 = nn.Linear(784, 2048)
        self.fc2 = nn.Linear(2048, 512)
        self.fc3 = nn.Linear(512, 10)

    def forward(self, x):
        x = x.view(x.size(0), -1)                # (N, 1, 28, 28) -> (N, 784)
        x = torch.relu(self.fc1(x))
        x = torch.relu(self.fc2(x))
        return self.fc3(x)


class MBase(nn.Module):
    """784 -> 512 -> 128 -> 10"""
    DIMS = [784, 512, 128, 10]

    def __init__(self):
        super().__init__()
        self.fc1 = nn.Linear(784, 512)
        self.fc2 = nn.Linear(512, 128)
        self.fc3 = nn.Linear(128, 10)

    def forward(self, x):
        x = x.view(x.size(0), -1)                # (N, 1, 28, 28) -> (N, 784)
        x = torch.relu(self.fc1(x))
        x = torch.relu(self.fc2(x))
        return self.fc3(x)


# --model 인자로 고른다
MODELS = {
    "M_big": MBig,
    "M_base": MBase,
}


def build_model(name):
    if name not in MODELS:
        raise ValueError(f"알 수 없는 모델: {name} (가능: {list(MODELS)})")
    return MODELS[name]()


if __name__ == "__main__":
    for name in MODELS:
        m = build_model(name)
        n_w = sum(fc.weight.numel() for fc in (m.fc1, m.fc2, m.fc3))
        n_b = sum(fc.bias.numel() for fc in (m.fc1, m.fc2, m.fc3))
        print(f"{name} {m.DIMS}: 가중치 {n_w:,}개 (INT8 {n_w:,} B = {n_w / 1024:,.1f} KiB), 바이어스 {n_b:,}개")
        print(m)

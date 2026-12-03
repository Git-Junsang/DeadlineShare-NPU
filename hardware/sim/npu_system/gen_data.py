"""tb_npu_system 입력: images.bin 앞부분을 256-bit beat HEX로 바꾼다 (DDR +0x300000)

한 줄이 32 B beat, byte 0이 LSB (ddr3_image.hex와 같은 형식)
  python3 hardware/sim/npu_system/gen_data.py
"""
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
BEATS = 4096                                   # axi_ddr_model의 IMG_BEATS와 같다. 167장 분량

raw = (ROOT / "software/data/host/images.bin").read_bytes()[:BEATS * 32]
assert len(raw) == BEATS * 32
out = ROOT / "hardware/sim/npu_system/data/images_tb.hex"
out.write_text("".join(raw[i:i + 32][::-1].hex() + "\n" for i in range(0, len(raw), 32)))
print(f"{out.relative_to(ROOT)}: {BEATS} beats, images 0..{len(raw) // 784 - 1}")

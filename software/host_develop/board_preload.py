"""M_big 모델과 INT8 이미지를 UART로 DDR에 올리고 확인 기록(manifest)을 저장한다.

host_demo.py(uart-live)와 host_replay.py보다 먼저 한 번 실행한다.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import struct
import tempfile
import time
import zipfile
import zlib
from contextlib import contextmanager
from dataclasses import dataclass
from pathlib import Path
from typing import Callable, BinaryIO, Iterator

from board_protocol import (MAX_PAYLOAD, CHUNK_FIELDS, REGION_IMAGES,
                            REGION_MODEL, VERSION, BoardLink, crc32)


PIXELS_PER_IMAGE = 784
DEFAULT_DDR_BYTES = 1 << 30
LAYER_FIELDS = struct.Struct("<HHHII BB")
# in_dim, out_dim, 행 크기(패딩 포함), weight 오프셋, bias 오프셋, shift, ReLU


@dataclass(frozen=True)
class Source:
    size: int
    open: Callable[[], BinaryIO]


@contextmanager
def input_sources(bundle: Path | None, model_bin: Path | None,
                  images: Path | None, metadata: Path | None
                  ) -> Iterator[tuple[Source, Source, dict]]:
    if bundle:
        if any(item is not None for item in (model_bin, images, metadata)):
            raise ValueError("--bundle cannot be combined with separate inputs")
        with zipfile.ZipFile(bundle) as archive:
            model = archive.getinfo("ddr3_image.bin")
            image = archive.getinfo("images.bin")
            meta = json.loads(archive.read("quantization_metadata.json"))
            yield (Source(model.file_size, lambda: archive.open(model)),
                   Source(image.file_size, lambda: archive.open(image)), meta)
    else:
        if not model_bin or not images or not metadata:
            raise ValueError("pass --bundle, or all of --model-bin/--images/--metadata")
        yield (Source(model_bin.stat().st_size, lambda: model_bin.open("rb")),
               Source(images.stat().st_size, lambda: images.open("rb")),
               json.loads(metadata.read_text(encoding="utf-8")))


def image_ddr_offset(meta: dict) -> int:
    value = meta["memory_map"]["IMAGE_QUEUE_OFFSET"]
    # 메타데이터에는 "0x00300000 (reserved)"로 적혀 있다
    if isinstance(value, str):
        value = value.split()[0]
        return int(value, 0)
    return int(value)


def validate_layout(meta: dict, model_size: int, images_size: int,
                    ddr_size: int = DEFAULT_DDR_BYTES) -> tuple[int, int, bytes]:
    """모델 배치를 검사하고 CONFIG_MODEL payload를 만든다."""
    if meta.get("model") != "M_big" or meta.get("endianness") != "Little-Endian":
        raise ValueError("expected the provided M_big little-endian layout")
    dims = meta["dims"]
    names = ("fc1", "fc2", "fc3")
    if len(dims) != len(names) + 1 or any(not 0 < d <= 0xFFFF for d in dims):
        raise ValueError("invalid layer dimensions")
    if model_size != meta["ddr3_image_bytes"] or model_size <= 0:
        raise ValueError("model binary size does not match quantization metadata")
    if images_size <= 0 or images_size % PIXELS_PER_IMAGE:
        raise ValueError("images.bin must contain whole 784-byte INT8 images")
    n_images = images_size // PIXELS_PER_IMAGE
    if n_images > 0xFFFFFFFF:
        raise ValueError("image bank exceeds the u32 image count")
    alignment = meta["alignment_bytes"]
    image_base = image_ddr_offset(meta)
    if alignment != 32 or image_base % alignment or images_size % alignment:
        raise ValueError("DDR addresses and sizes must be 32-byte aligned")
    if image_base < model_size or image_base + images_size > ddr_size:
        raise ValueError("image bank overlaps the model or exceeds DDR capacity")
    occupied = []
    config = bytearray(struct.pack("<BH", len(names), PIXELS_PER_IMAGE))
    for index, name in enumerate(names):
        layer = meta["layers"][name]
        in_dim, out_dim = dims[index:index + 2]
        if layer["in_dim"] != in_dim or layer["rows"] != out_dim:
            raise ValueError(f"{name}: inconsistent dimensions")
        row_bytes = layer["row_bytes"]
        w_offset, b_offset = layer["w_offset"], layer["b_offset"]
        w_length, b_length = layer["w_bytes"], layer["b_bytes"]
        shift, relu = layer["requant_shift"], layer["relu"]
        if (not in_dim <= row_bytes <= 0xFFFF or row_bytes % alignment or
                w_length != row_bytes * out_dim or
                b_length < layer["b_count"] * 4 or
                layer["b_count"] != out_dim or
                b_length % alignment or
                w_offset % alignment or b_offset % alignment or
                not 0 <= shift < 64 or type(relu) is not bool):
            raise ValueError(f"{name}: invalid padded row, bias, or quantization")
        for start, length in ((w_offset, w_length), (b_offset, b_length)):
            if start < 0 or length <= 0 or start + length > model_size:
                raise ValueError(f"{name}: data outside model binary")
            occupied.append((start, start + length))
        config.extend(LAYER_FIELDS.pack(in_dim, out_dim, row_bytes,
                                        w_offset, b_offset, shift, int(relu)))
    occupied.sort()
    if any(right[0] < left[1] for left, right in zip(occupied, occupied[1:])):
        raise ValueError("weights and biases overlap in model binary")
    if max(stop for _, stop in occupied) != model_size:
        raise ValueError("model binary has an unexplained trailing region")
    return image_base, n_images, bytes(config)


def fingerprint(source: Source) -> tuple[int, str]:
    checksum, digest = 0, hashlib.sha256()
    with source.open() as stream:
        while block := stream.read(64 * 1024):
            checksum = zlib.crc32(block, checksum)
            digest.update(block)
    return checksum & 0xFFFFFFFF, digest.hexdigest()


def upload_region(board: BoardLink, region: int, ddr_offset: int,
                  source: Source, expected_crc32: int, chunk_size: int) -> None:
    board.begin_region(region, ddr_offset, source.size, expected_crc32)
    offset, next_progress = 0, 1024 * 1024
    with source.open() as stream:
        while block := stream.read(chunk_size):
            if offset + len(block) > source.size:
                raise ValueError("source grew during transfer")
            board.write_chunk(region, offset, block)
            offset += len(block)
            if offset >= next_progress or offset == source.size:
                label = {REGION_MODEL: "model", REGION_IMAGES: "images",
                         2: "trace"}.get(region, f"region {region}")
                print(f"[{label}] DDR ACK: {offset:,} / {source.size:,} bytes")
                next_progress = offset + 1024 * 1024
    if offset != source.size:
        raise ValueError("source shrank during transfer")
    board.commit_region(region, offset, expected_crc32)


def write_manifest(path: Path, manifest: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile("w", encoding="utf-8", dir=path.parent,
                                     prefix=path.name + ".", suffix=".tmp",
                                     delete=False) as fp:
        temp_name = fp.name
        json.dump(manifest, fp, indent=2, ensure_ascii=False)
        fp.write("\n")
    os.replace(temp_name, path)


def preload(model: Source, images: Source, meta: dict, board: BoardLink,
            chunk_size: int, manifest_path: Path,
            ddr_size: int = DEFAULT_DDR_BYTES) -> dict:
    if chunk_size < 32 or chunk_size > MAX_PAYLOAD - CHUNK_FIELDS.size or chunk_size % 32:
        raise ValueError("--chunk-size must be a multiple of 32, at most 4064")
    image_base, n_images, config = validate_layout(
        meta, model.size, images.size, ddr_size)
    model_crc, model_sha = fingerprint(model)
    images_crc, images_sha = fingerprint(images)
    config_crc = crc32(config)
    print(f"Model: {model.size:,} B, DDR +0x0, CRC32={model_crc:08x}")
    print(f"Images: {images.size:,} B ({n_images:,}), DDR +0x{image_base:08x}, "
          f"CRC32={images_crc:08x}")
    start = time.monotonic()
    upload_region(board, REGION_MODEL, 0, model, model_crc, chunk_size)
    board.config_model(config)
    upload_region(board, REGION_IMAGES, image_base, images, images_crc, chunk_size)
    board.check_ready(model_crc, images_crc, n_images, config_crc)
    manifest = {
        "protocol_version": VERSION,
        "ready_confirmed": True,
        "model_size": model.size,
        "model_crc32": model_crc,
        "model_sha256": model_sha,
        "model_ddr_offset": 0,
        "config_crc32": config_crc,
        "images_size": images.size,
        "images_crc32": images_crc,
        "images_sha256": images_sha,
        "images_ddr_offset": image_base,
        "image_count": n_images,
        "image_stride": PIXELS_PER_IMAGE,
    }
    write_manifest(manifest_path, manifest)
    print(f"[READY] Board confirmed both regions and layer configuration; "
          f"{time.monotonic()-start:.1f} s. Manifest: {manifest_path}")
    return manifest


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bundle", type=Path,
                        help="fc3.zip with ddr3_image.bin, images.bin, metadata")
    parser.add_argument("--model-bin", type=Path,
                        help="padded weights + biases from quantize_export.py")
    parser.add_argument("--images", type=Path, help="flat 784-byte INT8 image file")
    parser.add_argument("--metadata", type=Path,
                        help="matching quantization_metadata.json")
    parser.add_argument("--port", required=True, help="e.g. /dev/ttyUSB0")
    parser.add_argument("--baud", type=int, default=115200)
    parser.add_argument("--timeout", type=float, default=5.0)
    parser.add_argument("--chunk-size", type=int, default=3072)
    parser.add_argument("--ddr-bytes", type=int, default=DEFAULT_DDR_BYTES)
    parser.add_argument("--manifest", type=Path, default=Path("preload_manifest.json"))
    args = parser.parse_args()
    if args.baud <= 0 or args.timeout <= 0:
        parser.error("baud and timeout must be positive")
    with input_sources(args.bundle, args.model_bin, args.images, args.metadata) as (
            model, images, metadata):
        board = BoardLink(args.port, args.baud, args.timeout)
        try:
            preload(model, images, metadata, board, args.chunk_size,
                    args.manifest, args.ddr_bytes)
        finally:
            board.close()


if __name__ == "__main__":
    main()

"""요청 기록을 DDR에 올리고 보드 타이머로 재생한 뒤 결과를 회수해 정책별로 비교한다.

board_preload.py로 모델과 이미지를 먼저 적재한다.
"""

# 재생 규약: UART v4 공통 프레임(A5 5A, version 04, CRC-32/IEEE)의 확장. 모든 정수는 little endian
#
# DDR (DDR 시작 기준 오프셋)
#   요청 기록 region 2: 0x01000000, 결과 기록: 0x01100000부터 1 MiB, 최대 26,214건
#   두 영역은 펌웨어와 DMA가 쓰는 영역과 겹치지 않아야 한다
#
# TRACE 32 B, CSV 순서
#   <IIQIB11x> request_id, image_id, scheduled_arrival_us, deadline_us,
#              model_id (0 = M_big, 1 = M_base), 0 패딩
# RESULT 40 B, 끝난 순서가 아니라 trace 인덱스 순서
#   <II4BIQQQ> request_id, image_id, model_id, predicted_digit, status, actual_B,
#              batch_id, t_arrival_us, t_start_us, t_done_us
#   세 시각의 원점은 T0. t_arrival은 스케줄러 큐에 들어간 시각, t_start는 처리를 시작한 시각
#
# 명령 (제어 명령의 request_id는 0xFFFFFFFF)
#   0x0C REPLAY_ARM <IIIIBBBB>  trace_crc32, count, trace_base, result_base,
#        policy (0 FIFO, 1 SJF, 2 EDF), B_cap, models_mask (bit 0 M_big, bit 1 M_base),
#        flags = 1 (재생 중 결과를 보내지 않음)
#        ACK detail = CRC32(payload). region 2가 commit되지 않았거나, 준비되지 않은 모델이거나,
#        trace가 잘못되면 거부. 이전 큐, 결과 기록, 스케줄러 상태, 남은 가중치, DMA 카운터를
#        지우고 DDR의 모델, 이미지, trace는 유지
#   0x0D REPLAY_START <I>  run_id, ACK detail = run_id
#        정책마다 ACK를 보낸 뒤 T0를 새로 잡는다. 보드 타이머로 trace 시각에 큐에 넣고
#        큐가 빌 때까지 처리한다. 재생 중에는 RESULT 없이 결과를 DDR에 쓴다
#   0x0E REPLAY_DONE <IIIQ>  run_id, count, 결과 기록 전체를 DDR에서 다시 읽은 CRC32,
#        가중치 DDR 읽기 바이트 (카운터가 없으면 0xffffffffffffffff). 헤더 request_id = run_id
#        trace와 큐가 모두 끝나고 결과 기록을 다 쓴 뒤에 보낸다
#   0x0F REPLAY_READ <IHH>  첫 결과 인덱스, 개수, 0. 헤더 request_id = 첫 인덱스
#   0x10 REPLAY_DATA <IHH> + 40 B 결과  인덱스 순서, 개수는 READ와 같고 reserved = 0
#        헤더 request_id = 첫 인덱스. 프레임 CRC와 REPLAY_DONE의 CRC를 모두 확인한다
#
# region 2는 0x06 BEGIN_REGION, 0x07 WRITE_CHUNK, 0x08 COMMIT_REGION으로 적재한다.
# ACK는 DDR에 쓴 뒤에 오고 COMMIT은 다시 읽은 CRC로 확인한다
# 모델과 이미지는 0x09 CHECK_READY로 확인한다
# (policy, B_cap): fifo_b1 (0, 1), fifo_b16 (0, 16), sjf_b16 (1, 16), edf_dynamic (2, 16)
# EDF는 보드가 T_exec 표를 보고 1..B_cap에서 B를 고른다. Host는 B를 정하지 않는다

from __future__ import annotations

import argparse
import csv
import hashlib
import io
import json
import math
import random
import struct
import time
from collections import Counter
from dataclasses import dataclass
from pathlib import Path

from board_preload import Source, upload_region
from board_protocol import (MAX_PAYLOAD, CHUNK_FIELDS, BoardLink,
                            CONTROL_ID, crc32, read_frame)
from host_demo import load_labels, load_sw_predictions


REGION_TRACE = 2
TRACE_BASE = 0x01000000
RESULT_BASE = 0x01100000
REGION_BYTES = 0x00100000
TRACE = struct.Struct("<IIQIB11x")
RESULT = struct.Struct("<II4BIQQQ")
ARM_FIELDS = struct.Struct("<IIIIBBBB")
DONE_FIELDS = struct.Struct("<IIIQ")
READ_FIELDS = struct.Struct("<IHH")
ARM = 0x0C
START = 0x0D
DONE = 0x0E
READ = 0x0F
DATA = 0x10
NO_COUNTER = 0xFFFFFFFFFFFFFFFF
POLICIES = {"fifo_b1": (0, 1), "fifo_b16": (0, 16),
            "sjf_b16": (1, 16), "edf_dynamic": (2, 16)}
MAX_READ_RECORDS = (4096 - READ_FIELDS.size) // RESULT.size


@dataclass(frozen=True)
class Job:
    request_id: int
    image_id: int
    arrival_us: int
    deadline_us: int
    model_id: int
    actual_digit: int
    sw_pred: int | None


def parse_trace(path: Path, images: Path, labels: Path,
                sw_pred: Path | None = None, model1_fraction: float = 0,
                seed: int = 1) -> list[Job]:
    """trace를 읽어 검사한다. 모든 정책이 같은 목록을 쓴다."""
    size = images.stat().st_size
    if size <= 0 or size % 784:
        raise ValueError("images.bin must contain an integer number of 784-byte images")
    n_images = size // 784
    ground = load_labels(labels)
    predictions = load_sw_predictions(sw_pred)
    if not 0 <= model1_fraction <= 1 or not math.isfinite(model1_fraction):
        raise ValueError("model1_fraction must be in [0,1]")
    jobs = []
    with path.open(newline="", encoding="utf-8-sig") as stream:
        reader = csv.DictReader(stream)
        required = {"request_id", "image_id", "arrival_us", "deadline_us"}
        if not required <= set(reader.fieldnames or ()):
            raise ValueError(f"trace requires {','.join(sorted(required))}")
        has_model_column = "model_id" in (reader.fieldnames or ())
        if has_model_column and model1_fraction:
            raise ValueError("model_id column and --model1-fraction cannot both select models")
        used = set()
        previous_arrival = -1
        for lineno, row in enumerate(reader, start=2):
            try:
                rid = int(row["request_id"])
                image_id = int(row["image_id"])
                arrival_us = int(row["arrival_us"])
                deadline_us = int(row["deadline_us"])
                model_id = int(row["model_id"]) if has_model_column else 0
            except (TypeError, ValueError) as exc:
                raise ValueError(f"invalid trace field at line {lineno}") from exc
            if not 0 <= rid < CONTROL_ID or rid in used:
                raise ValueError(f"invalid or repeated request ID on line {lineno}")
            if image_id not in ground or image_id >= n_images or image_id < 0:
                raise ValueError(f"image {image_id} has no data or label on line {lineno}")
            if not 0 <= arrival_us <= 0xFFFFFFFFFFFFFFFF or arrival_us < previous_arrival:
                raise ValueError(f"nonmonotonic or invalid arrival at line {lineno}")
            if not 0 < deadline_us <= 0xFFFFFFFF or model_id not in (0, 1):
                raise ValueError(f"invalid deadline or model ID on line {lineno}")
            if sw_pred is not None and image_id not in predictions:
                raise ValueError(f"missing SW reference for image {image_id}")
            used.add(rid)
            previous_arrival = arrival_us
            jobs.append(Job(rid, image_id, arrival_us, deadline_us, model_id,
                            ground[image_id], predictions.get(image_id)))
    if not jobs or len(jobs) * TRACE.size > REGION_BYTES or len(jobs) * RESULT.size > REGION_BYTES:
        raise ValueError("empty trace or more results than 1 MiB DDR reservation")
    if model1_fraction:
        if sw_pred is not None:
            raise ValueError("M_big sw_pred.csv cannot validate mixed M_base outputs")
        picks = set(random.Random(seed).sample(
            range(len(jobs)), round(len(jobs) * model1_fraction)))
        jobs = [Job(job.request_id, job.image_id, job.arrival_us, job.deadline_us,
                    int(index in picks), job.actual_digit, None)
                for index, job in enumerate(jobs)]
    if sw_pred is not None and any(job.model_id == 1 for job in jobs):
        raise ValueError("M_big SW reference cannot validate M_base predictions")
    return jobs


def make_trace_bin(jobs: list[Job]) -> bytes:
    return b"".join(TRACE.pack(j.request_id, j.image_id, j.arrival_us,
                               j.deadline_us, j.model_id) for j in jobs)


def _mean(values: list[int | float]) -> float | None:
    return round(sum(values) / len(values), 3) if values else None


def _p99(values: list[int]) -> int | None:
    return sorted(values)[math.ceil(0.99 * len(values)) - 1] if values else None


class ReplayLink:
    def __init__(self, board: BoardLink):
        self.board = board

    def upload_trace(self, binary: bytes, chunk_size: int) -> None:
        if len(binary) % TRACE.size:
            raise ValueError("trace has a partial record")
        upload_region(self.board, REGION_TRACE, TRACE_BASE,
                      Source(len(binary), lambda: io.BytesIO(binary)),
                      crc32(binary), chunk_size)

    def execute(self, trace_crc: int, count: int, mode: str, model_mask: int,
                run_id: int, timeout_s: float, chunk_records: int
                ) -> tuple[list[tuple], int | None]:
        policy, cap = POLICIES[mode]
        config = ARM_FIELDS.pack(trace_crc, count, TRACE_BASE, RESULT_BASE,
                                 policy, cap, model_mask, 1)
        self.board.control(ARM, config, crc32(config))
        self.board.control(START, struct.pack("<I", run_id), run_id)
        deadline = time.monotonic() + timeout_s
        while True:
            if time.monotonic() >= deadline:
                raise TimeoutError("board replay did not finish by --run-timeout")
            try:
                kind, rid, payload = read_frame(self.board.port)
            except TimeoutError:
                # 시리얼 읽기 timeout은 실행 전체 timeout보다 짧다
                continue
            if kind != DONE or rid != run_id or len(payload) != DONE_FIELDS.size:
                raise ValueError("unexpected frame while waiting for REPLAY_DONE")
            done_id, records, expected_crc, weight_bytes = DONE_FIELDS.unpack(payload)
            if done_id != run_id or records != count:
                raise ValueError("board replay count or run ID mismatch")
            break
        raw_log = bytearray()
        for offset in range(0, count, chunk_records):
            take = min(chunk_records, count - offset)
            self.board.send(READ, offset, READ_FIELDS.pack(offset, take, 0))
            kind, rid, payload = read_frame(self.board.port)
            if kind != DATA or rid != offset or len(payload) != READ_FIELDS.size + take * RESULT.size:
                raise ValueError("invalid replay log chunk header or size")
            got_offset, got_count, reserved = READ_FIELDS.unpack_from(payload)
            if (got_offset, got_count, reserved) != (offset, take, 0):
                raise ValueError("replay result log chunk has an incorrect index")
            raw_log.extend(payload[READ_FIELDS.size:])
        if crc32(raw_log) != expected_crc:
            raise ValueError("DDR replay log CRC disagrees with fetched records")
        records = [RESULT.unpack_from(raw_log, i * RESULT.size) for i in range(count)]
        return records, None if weight_bytes == NO_COUNTER else weight_bytes


def score(jobs: list[Job], records: list[tuple], mode: str,
          weight_bytes: int | None, arrival_tolerance_us: int
          ) -> tuple[list[dict], dict]:
    if len(jobs) != len(records):
        raise ValueError("result log does not have one record per request")
    rows = []
    for job, record in zip(jobs, records):
        rid, image_id, model_id, prediction, status, actual_b, batch_id, arrival, start, done = record
        if (rid, image_id, model_id) != (job.request_id, job.image_id, job.model_id):
            raise ValueError("result log differs from source trace at a fixed index")
        if status == 0 and (not 0 <= prediction <= 9 or
                            not 1 <= actual_b <= POLICIES[mode][1] or
                            not arrival <= start <= done):
            raise ValueError("invalid class, batch size, or board timestamps")
        valid = status == 0
        latency = done - arrival if valid else None
        correct = prediction == job.actual_digit if valid else None
        rows.append({
            "request_id": rid, "image_id": image_id, "model_id": model_id,
            "scheduled_arrival_us": job.arrival_us, "board_arrival_us": arrival,
            "deadline_us": job.deadline_us, "selected_policy": mode,
            "status": status, "predicted_class": prediction if valid else "",
            "actual_digit": job.actual_digit,
            "correct": int(correct) if valid else "",
            "sw_prediction": job.sw_pred if job.sw_pred is not None else "",
            "sw_match": (int(prediction == job.sw_pred)
                         if valid and job.sw_pred is not None else ""),
            "batch_size": actual_b if valid else "", "batch_id": batch_id if valid else "",
            "board_start_us": start if valid else "", "board_done_us": done if valid else "",
            "processing_us": done - start if valid else "",
            "queue_wait_us": start - arrival if valid else "",
            "latency_us": latency if valid else "",
            "deadline_met": int(latency <= job.deadline_us) if valid else "",
            "deadline_violation": int(latency > job.deadline_us) if valid else "",
        })
    good = [row for row in rows if row["status"] == 0]
    latencies = [row["latency_us"] for row in good]
    arrivals = [row["board_arrival_us"] for row in rows]
    error = len(rows) - len(good)
    misses = sum(row["deadline_violation"] for row in good)
    span = max((row["board_done_us"] for row in good), default=0) - min(arrivals)
    arrival_error = max(abs(row["board_arrival_us"] - row["scheduled_arrival_us"])
                        for row in rows)
    summary = {
        "source": "BOARD_TIMED_REPLAY", "policy": mode, "request_count": len(rows),
        "correct_count": sum(row["correct"] for row in good),
        "accuracy_pct_all": round(100 * sum(row["correct"] for row in good) / len(rows), 3),
        "deadline_miss_count": misses,
        "deadline_miss_pct_valid": round(100 * misses / len(good), 3) if good else None,
        "deadline_failure_pct_all": round(100 * (misses + error) / len(rows), 3),
        "error_count": error, "error_pct_all": round(100 * error / len(rows), 3),
        "latency_mean_us": _mean(latencies), "latency_p99_us": _p99(latencies),
        "processing_mean_us": _mean([row["processing_us"] for row in good]),
        "queue_wait_mean_us": _mean([row["queue_wait_us"] for row in good]),
        "observed_B_distribution": dict(sorted(Counter(
            str(row["batch_size"]) for row in good).items(), key=lambda item: int(item[0]))),
        "throughput_per_s": (round(len(rows) * 1_000_000 / span, 3)
                             if not error and span > 0 else None),
        "measured_weight_ddr_bytes": weight_bytes,
        "measured_weight_bytes_per_image": (round(weight_bytes / len(good), 3)
                                            if weight_bytes is not None and good else None),
        "max_arrival_error_us": arrival_error,
        "arrival_fidelity": ("VALID" if error == 0 and
                             arrival_error <= arrival_tolerance_us else "INVALID"),
    }
    return rows, summary


def write_rows(path: Path, rows: list[dict]) -> None:
    with path.open("w", newline="", encoding="utf-8") as stream:
        writer = csv.DictWriter(stream, fieldnames=rows[0].keys())
        writer.writeheader()
        writer.writerows(rows)


def run(args: argparse.Namespace) -> dict:
    modes = [s.strip() for s in args.policies.split(",")]
    if len(modes) != len(set(modes)) or not modes or any(m not in POLICIES for m in modes):
        raise ValueError("policies must be distinct fifo_b1,fifo_b16,sjf_b16,edf_dynamic")
    if not 1 <= args.chunk_records <= MAX_READ_RECORDS:
        raise ValueError(f"--chunk-records must be in 1..{MAX_READ_RECORDS}")
    if args.chunk_size < 32 or args.chunk_size > MAX_PAYLOAD - CHUNK_FIELDS.size or args.chunk_size % 32:
        raise ValueError("--chunk-size must be a multiple of 32, at most 4064")
    if args.arrival_tolerance_us < 0 or args.run_timeout <= 0 or args.baud <= 0:
        raise ValueError("timeout, baud, and arrival tolerance must be valid")
    jobs = parse_trace(args.trace, args.images, args.labels, args.sw_pred,
                       args.model1_fraction, args.seed)
    raw = make_trace_bin(jobs)
    args.out_dir.mkdir(parents=True, exist_ok=True)
    # 이전 실행의 결과 파일이 남지 않게 지운다
    for old in ("comparison.csv", "campaign_summary.json", *(
            name for mode in POLICIES for name in (
                f"{mode}_results.csv", f"{mode}_summary.json"))):
        (args.out_dir / old).unlink(missing_ok=True)
    (args.out_dir / "replay_trace.bin").write_bytes(raw)
    manifest = {"trace_crc32": crc32(raw), "trace_sha256": hashlib.sha256(raw).hexdigest(),
                "trace_count": len(jobs), "trace_record_bytes": TRACE.size,
                "trace_ddr_offset": TRACE_BASE, "result_ddr_offset": RESULT_BASE,
                "models_mask": sum(1 << mid for mid in {j.model_id for j in jobs}),
                "policies": modes, "source_trace": str(args.trace),
                "hardware_implementation": "PROPOSED_NOT_VERIFIED"}
    (args.out_dir / "replay_plan.json").write_text(
        json.dumps(manifest, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    if args.prepare_only:
        return {**manifest, "mode": "PREPARE_ONLY", "board_runs": 0}
    if not args.port or not args.manifest:
        raise ValueError("board replay needs --port and --manifest from board_preload.py")
    base = json.loads(args.manifest.read_text(encoding="utf-8"))
    if base.get("protocol_version") != 4 or not base.get("ready_confirmed"):
        raise ValueError("DDR model/image preload manifest is missing or not UART v4")
    if base["image_count"] * 784 != args.images.stat().st_size:
        raise ValueError("image bank differs in size from preload manifest")
    image_digest = hashlib.sha256(args.images.read_bytes()).hexdigest()
    if base["images_sha256"] != image_digest:
        raise ValueError("images differ from verified DDR preload")
    if base["images_ddr_offset"] + base["images_size"] > TRACE_BASE:
        raise ValueError("trace DDR reservation overlaps the image bank")
    board = BoardLink(args.port, args.baud, args.timeout)
    try:
        board.check_ready(base["model_crc32"], base["images_crc32"],
                          base["image_count"], base["config_crc32"])
        replay = ReplayLink(board)
        replay.upload_trace(raw, args.chunk_size)
        summaries = {}
        result_rows = {}
        for run_id, mode in enumerate(modes, start=1):
            records, weight_bytes = replay.execute(manifest["trace_crc32"],
                len(jobs), mode, manifest["models_mask"], run_id,
                args.run_timeout, args.chunk_records)
            rows, summary = score(jobs, records, mode, weight_bytes,
                                  args.arrival_tolerance_us)
            summary["trace_sha256"] = manifest["trace_sha256"]
            result_rows[mode] = rows
            summaries[mode] = summary
            write_rows(args.out_dir / f"{mode}_results.csv", rows)
            (args.out_dir / f"{mode}_summary.json").write_text(
                json.dumps(summary, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
            print(f"[{mode}] completed {len(records)} results; "
                  f"deadline miss={summary['deadline_miss_pct_valid']}%, "
                  f"arrival fidelity={summary['arrival_fidelity']}")
    finally:
        board.close()
    valid = all(s["arrival_fidelity"] == "VALID" for s in summaries.values())
    spread = max((max(result_rows[mode][idx]["board_arrival_us"] for mode in modes) -
                  min(result_rows[mode][idx]["board_arrival_us"] for mode in modes)
                  for idx in range(len(jobs))), default=0)
    if spread > args.arrival_tolerance_us:
        valid = False
    comparison = []
    if valid:
        for mode in modes:
            s = summaries[mode]
            comparison.append({"policy": mode, "q": s["request_count"],
                               "deadline_miss_pct_valid": s["deadline_miss_pct_valid"],
                               "deadline_failure_pct_all": s["deadline_failure_pct_all"],
                               "mean_latency_us": s["latency_mean_us"],
                               "p99_latency_us": s["latency_p99_us"],
                               "weight_ddr_bytes_per_image": s["measured_weight_bytes_per_image"],
                               "miss_delta_vs_fifo_b16_pp": (
                                   round(s["deadline_miss_pct_valid"] -
                                         summaries["fifo_b16"]["deadline_miss_pct_valid"], 3)
                                   if "fifo_b16" in summaries else "")})
        write_rows(args.out_dir / "comparison.csv", comparison)
    result = {"mode": "BOARD_TIMED_REPLAY", "board_runs": len(modes),
              "trace_count": len(jobs), "trace_sha256": manifest["trace_sha256"],
              "comparison_valid": valid, "max_cross_policy_arrival_spread_us": spread,
              "note": "No comparisons are exported unless all board arrivals and results pass."}
    (args.out_dir / "campaign_summary.json").write_text(
        json.dumps(result, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    return result


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--trace", required=True, type=Path,
                        help="request_id,image_id,arrival_us,deadline_us[,model_id]")
    parser.add_argument("--images", required=True, type=Path)
    parser.add_argument("--labels", required=True, type=Path)
    parser.add_argument("--sw-pred", type=Path, help="M_big only; Host reference, never sent")
    parser.add_argument("--manifest", type=Path, help="successful board_preload.py manifest")
    parser.add_argument("--port", help="FPGA CP2102N UART data port")
    parser.add_argument("--baud", type=int, default=115200)
    parser.add_argument("--timeout", type=float, default=5)
    parser.add_argument("--run-timeout", type=float, default=300)
    parser.add_argument("--chunk-size", type=int, default=3072)
    parser.add_argument("--chunk-records", type=int, default=80)
    parser.add_argument("--policies", default=",".join(POLICIES))
    parser.add_argument("--model1-fraction", type=float, default=0,
                        help="0.5 assigns precisely half requests to pre-provisioned M_base")
    parser.add_argument("--seed", type=int, default=1)
    parser.add_argument("--arrival-tolerance-us", type=int, default=100)
    parser.add_argument("--prepare-only", action="store_true",
                        help="make binary replay trace; no UART or FPGA access")
    parser.add_argument("--out-dir", type=Path, required=True)
    args = parser.parse_args()
    try:
        print(json.dumps(run(args), indent=2, ensure_ascii=False))
    except (OSError, ValueError, RuntimeError, TimeoutError, KeyError) as exc:
        parser.error(str(exc))


if __name__ == "__main__":
    main()

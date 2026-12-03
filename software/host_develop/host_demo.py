"""MNIST 추론 요청을 보내고 분류 결과와 데드라인 위반 여부를 기록한다.

mock은 보드 없이 Host 흐름만 돌리고, uart-live는 보드에 UART v4 요청을 보낸다.
이미지는 미리 INT8로 바꾼 파일을 쓰고, 배치 크기는 보드가 정한다.
"""

from __future__ import annotations

import argparse
import csv
import hashlib
import json
import queue
import struct
import threading
import time
import zlib
from dataclasses import dataclass, replace
from enum import IntEnum
from pathlib import Path
from typing import Protocol

from analysis import LOGICAL_MODEL_WEIGHT_BYTES, summarize_results
from board_protocol import BoardLink, VERSION as LIVE_VERSION


PIXELS_PER_IMAGE = 784
MAGIC = b"\xA5\x5A"
VERSION = 3  # uart-draft 프레임. uart-live는 board_protocol.py의 v4
LOAD_IMAGE = 1
ACK = 2
SET_POLICY = 3
START_REPLAY = 4
RESULT = 5
CONTROL_ID = 0xFFFFFFFF
MAX_PAYLOAD = 4096

# little endian
FRAME_FIELDS = struct.Struct("<BBHI")  # version, type, payload 길이, request ID
LOAD_FIELDS = struct.Struct("<IQI")  # image ID, 도착 시각 (us), 상대 데드라인 (us)
ACK_FIELDS = struct.Struct("<BB")  # 응답한 command, status (0 = 성공)
RESULT_FIELDS = struct.Struct("<IBBBBIQQQ")
# image ID, policy, class, status, B, batch ID, 도착, 처리 시간, 완료 (us)


class Policy(IntEnum):
    FIFO = 0
    SJF = 1
    EDF = 2


@dataclass(frozen=True)
class Request:
    request_id: int
    image_id: int
    arrival_us: int
    deadline_us: int  # 도착부터 잰 상대 데드라인 D
    pixels: bytes  # signed INT8 784 B
    golden_class: int | None = None  # SW INT8 예측
    actual_digit: int | None = None  # 정답, 보드에 보내지 않음


@dataclass(frozen=True)
class Response:
    request_id: int
    image_id: int
    policy_used: Policy | None
    class_idx: int | None
    batch_size: int | None
    arrival_us: int | None
    processing_us: int | None
    completion_us: int | None
    status: str
    batch_id: int | None = None


class Transport(Protocol):
    def set_policy(self, policy: Policy) -> None: ...

    def load(self, request: Request) -> None: ...

    def start(self, request_count: int) -> None: ...

    def receive(self) -> Response: ...

    def close(self) -> None: ...


def load_labels(labels_path: Path | None) -> dict[int, int]:
    """MNIST 정답. 보드에는 보내지 않는다."""
    if labels_path is None:
        return {}
    labels: dict[int, int] = {}
    with labels_path.open(newline="", encoding="utf-8-sig") as fp:
        reader = csv.DictReader(fp)
        if not {"image_id", "actual_digit"} <= set(reader.fieldnames or []):
            raise ValueError("labels CSV needs image_id,actual_digit columns")
        for line, row in enumerate(reader, start=2):
            try:
                image_id, actual = int(row["image_id"]), int(row["actual_digit"])
            except (ValueError, TypeError) as exc:
                raise ValueError(f"invalid label on line {line}") from exc
            if image_id < 0 or not 0 <= actual <= 9:
                raise ValueError(f"invalid image ID or digit on line {line}")
            if image_id in labels:
                raise ValueError(f"duplicate image ID in labels CSV: {image_id}")
            labels[image_id] = actual
    return labels


def load_sw_predictions(pred_path: Path | None) -> dict[int, int]:
    """보드 결과와 비교할 SW 예측."""
    if pred_path is None:
        return {}
    predictions: dict[int, int] = {}
    with pred_path.open(newline="", encoding="utf-8-sig") as fp:
        reader = csv.DictReader(fp)
        if not {"image_id", "sw_pred"} <= set(reader.fieldnames or []):
            raise ValueError("SW prediction CSV needs image_id,sw_pred columns")
        for line, row in enumerate(reader, start=2):
            try:
                image_id, prediction = int(row["image_id"]), int(row["sw_pred"])
            except (ValueError, TypeError) as exc:
                raise ValueError(f"invalid software prediction on line {line}") from exc
            if image_id < 0 or not 0 <= prediction <= 9:
                raise ValueError(f"invalid image ID or prediction on line {line}")
            if image_id in predictions:
                raise ValueError(f"duplicate image ID in SW predictions: {image_id}")
            predictions[image_id] = prediction
    return predictions


def load_requests(images_path: Path, trace_path: Path,
                  labels_path: Path | None = None,
                  sw_pred_path: Path | None = None) -> list[Request]:
    """trace의 요청마다 이미지, 정답, SW 예측을 묶는다."""
    images = images_path.read_bytes()
    if not images or len(images) % PIXELS_PER_IMAGE:
        raise ValueError("images.bin must contain whole 784-byte INT8 images")
    n_images = len(images) // PIXELS_PER_IMAGE
    labels = load_labels(labels_path)
    sw_predictions = load_sw_predictions(sw_pred_path)
    requests = []
    seen = set()
    required = {"request_id", "image_id", "arrival_us", "deadline_us"}
    with trace_path.open(newline="", encoding="utf-8-sig") as fp:
        reader = csv.DictReader(fp)
        missing = required - set(reader.fieldnames or [])
        if missing:
            raise ValueError(f"trace.csv is missing columns: {', '.join(sorted(missing))}")
        for line, row in enumerate(reader, start=2):
            try:
                request_id = int(row["request_id"])
                image_id = int(row["image_id"])
                arrival_us = int(row["arrival_us"])
                deadline_us = int(row["deadline_us"])
                golden_text = (row.get("golden_class") or "").strip()
                actual_text = (row.get("actual_digit") or "").strip()
                golden_class = int(golden_text) if golden_text else None
                actual_digit = int(actual_text) if actual_text else None
            except (ValueError, TypeError, AttributeError) as exc:
                raise ValueError(f"invalid trace.csv data on line {line}: {exc}") from exc
            if not 0 <= request_id < CONTROL_ID or request_id in seen:
                raise ValueError(f"invalid or duplicate request_id on line {line}")
            if not 0 <= image_id < n_images:
                raise ValueError(f"image_id outside images.bin on line {line}")
            if arrival_us < 0 or deadline_us <= 0:
                raise ValueError(f"arrival_us must be >= 0 and deadline_us > 0 (line {line})")
            if golden_class is not None and not 0 <= golden_class <= 9:
                raise ValueError(f"golden_class must be 0..9 (line {line})")
            if actual_digit is not None and not 0 <= actual_digit <= 9:
                raise ValueError(f"actual_digit must be 0..9 (line {line})")
            if image_id in labels:
                if actual_digit is not None and actual_digit != labels[image_id]:
                    raise ValueError(f"conflicting true digit for image {image_id}")
                actual_digit = labels[image_id]
            if sw_pred_path is not None:
                if image_id not in sw_predictions:
                    raise ValueError(f"missing SW prediction for image {image_id}")
                if (golden_class is not None and
                        golden_class != sw_predictions[image_id]):
                    raise ValueError(f"conflicting SW prediction for image {image_id}")
                golden_class = sw_predictions[image_id]
            seen.add(request_id)
            offset = image_id * PIXELS_PER_IMAGE
            requests.append(Request(request_id, image_id, arrival_us, deadline_us,
                                    images[offset:offset + PIXELS_PER_IMAGE],
                                    golden_class, actual_digit))
    if not requests:
        raise ValueError("trace.csv contains no requests")
    return requests


def workload_hash(requests: list[Request]) -> str:
    """요청 순서와 픽셀까지 포함한 해시. 정책 비교 때 같은 입력인지 확인한다."""
    digest = hashlib.sha256()
    for request in requests:
        metadata = (request.request_id, request.image_id, request.arrival_us,
                    request.deadline_us, request.actual_digit,
                    request.golden_class)
        digest.update(json.dumps(metadata, separators=(",", ":")).encode("ascii"))
        digest.update(request.pixels)
    return digest.hexdigest()


def pack_frame(kind: int, request_id: int, payload: bytes = b"") -> bytes:
    """magic | version, type, 길이, request ID | payload | CRC32"""
    if len(payload) > MAX_PAYLOAD or not 0 <= request_id <= CONTROL_ID:
        raise ValueError("invalid draft frame length or request ID")
    body = FRAME_FIELDS.pack(VERSION, kind, len(payload), request_id) + payload
    return MAGIC + body + struct.pack("<I", zlib.crc32(body))


def read_exact(port, count: int) -> bytes:
    data = bytearray()
    while len(data) < count:
        part = port.read(count - len(data))
        if not part:
            raise TimeoutError(f"UART timeout while reading {count} bytes")
        data.extend(part)
    return bytes(data)


def read_frame(port) -> tuple[int, int, bytes]:
    """magic을 찾아 version과 CRC를 확인하고 (type, ID, payload)를 돌려준다."""
    tail = b""
    for _ in range(4096):
        tail = (tail + read_exact(port, 1))[-len(MAGIC):]
        if tail == MAGIC:
            break
    else:
        raise ValueError("UART frame start was not found")
    fields = read_exact(port, FRAME_FIELDS.size)
    version, kind, payload_size, request_id = FRAME_FIELDS.unpack(fields)
    if version != VERSION or payload_size > MAX_PAYLOAD:
        raise ValueError("unsupported UART frame version or payload size")
    payload = read_exact(port, payload_size)
    received_crc, = struct.unpack("<I", read_exact(port, 4))
    if received_crc != zlib.crc32(fields + payload):
        raise ValueError("UART frame CRC mismatch")
    return kind, request_id, payload


class UartDraftTransport:
    """이미지를 요청마다 보내는 v3 전송. 보드 펌웨어는 v4만 지원한다."""

    def __init__(self, port_name: str | None = None, baud: int = 115200,
                 timeout: float = 5.0, io=None):
        if io is not None:  # 시험용 가짜 포트
            self.port = io
        else:
            try:
                import serial
            except ImportError as exc:
                raise RuntimeError("UART mode requires: pip install pyserial") from exc
            if not port_name:
                raise ValueError("--port is required for uart-draft")
            self.port = serial.Serial(port_name, baudrate=baud,
                                      bytesize=serial.EIGHTBITS,
                                      parity=serial.PARITY_NONE,
                                      stopbits=serial.STOPBITS_ONE,
                                      timeout=timeout, write_timeout=timeout)

    def _expect_ack(self, command: int, expected_id: int) -> None:
        kind, request_id, payload = read_frame(self.port)
        if (kind != ACK or request_id != expected_id or
                payload != ACK_FIELDS.pack(command, 0)):
            raise ValueError(f"unexpected or failed ACK for request {expected_id}")

    def _send_frame(self, kind: int, request_id: int, payload: bytes) -> None:
        frame = pack_frame(kind, request_id, payload)
        if self.port.write(frame) != len(frame):
            raise TimeoutError("UART write did not transmit the complete frame")

    def set_policy(self, policy: Policy) -> None:
        self._send_frame(SET_POLICY, CONTROL_ID, bytes([policy]))
        self._expect_ack(SET_POLICY, CONTROL_ID)

    def load(self, request: Request) -> None:
        if not 0 <= request.image_id <= 0xFFFFFFFF:
            raise ValueError("image_id exceeds the draft 32-bit field")
        if not 0 <= request.arrival_us <= 0xFFFFFFFFFFFFFFFF:
            raise ValueError("arrival_us exceeds the draft 64-bit field")
        if not 0 < request.deadline_us <= 0xFFFFFFFF:
            raise ValueError("deadline_us exceeds the draft 32-bit field")
        if len(request.pixels) != PIXELS_PER_IMAGE:
            raise ValueError("expected 784 signed INT8 pixel bytes")
        payload = LOAD_FIELDS.pack(request.image_id, request.arrival_us,
                                   request.deadline_us) + request.pixels
        self._send_frame(LOAD_IMAGE, request.request_id, payload)
        self._expect_ack(LOAD_IMAGE, request.request_id)

    def start(self, request_count: int) -> None:
        self._send_frame(START_REPLAY, CONTROL_ID,
                         struct.pack("<I", request_count))
        self._expect_ack(START_REPLAY, CONTROL_ID)

    def receive(self) -> Response:
        kind, request_id, payload = read_frame(self.port)
        if kind != RESULT or len(payload) != RESULT_FIELDS.size:
            raise ValueError("expected a RESULT frame")
        return decode_result(request_id, RESULT_FIELDS.unpack(payload))

    def close(self) -> None:
        self.port.close()


def decode_result(request_id: int, fields: tuple) -> Response:
    image_id, policy_num, cls, status, batch, batch_id, arrival, processing, done = fields
    try:
        policy = Policy(policy_num)
    except ValueError as exc:
        if not status:
            raise ValueError("board returned an unknown policy") from exc
        policy = None  # 오류 응답은 policy가 없을 수 있다
    if status:
        return Response(request_id, image_id, policy, None, None, None,
                        None, None, f"BOARD_ERROR_{status}")
    if cls > 9 or batch < 1 or done < arrival or processing > done - arrival:
        raise ValueError("board returned invalid class, B, or timestamps")
    return Response(request_id, image_id, policy, cls, batch, arrival,
                    processing, done, "OK", batch_id)


def checked_preload_manifest(manifest_path: Path, images_path: Path,
                             requests: list[Request]) -> dict:
    """로컬 images.bin이 DDR에 적재한 것과 같은지 확인한다."""
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    if manifest.get("protocol_version") != LIVE_VERSION or not manifest.get("ready_confirmed"):
        raise ValueError("manifest is not from a completed UART v4 preload")
    images = images_path.read_bytes()
    if (len(images) != manifest.get("images_size") or
            len(images) != manifest.get("image_count", -1) * PIXELS_PER_IMAGE or
            hashlib.sha256(images).hexdigest() != manifest.get("images_sha256") or
            zlib.crc32(images) & 0xFFFFFFFF != manifest.get("images_crc32")):
        raise ValueError("local images.bin differs from the preloaded image bank")
    if (manifest.get("image_stride") != PIXELS_PER_IMAGE or
            manifest.get("model_size", 0) <= 0 or
            any(not 0 <= request.image_id < manifest["image_count"] for request in requests)):
        raise ValueError("invalid preload manifest or request image ID")
    for field in ("model_crc32", "images_crc32", "config_crc32"):
        if not isinstance(manifest.get(field), int) or not 0 <= manifest[field] <= 0xFFFFFFFF:
            raise ValueError(f"invalid {field} in preload manifest")
    return manifest


class MockTransport:
    """가짜 보드. class와 시각은 합성 값이다."""

    def __init__(self, latency_us: int = 1300, reverse_results: bool = False):
        if latency_us <= 0:
            raise ValueError("mock latency must be positive")
        self.latency_us = latency_us
        self.reverse_results = reverse_results
        self.policy: Policy | None = None
        self.requests: list[Request] = []
        self.results: list[Response] = []

    def set_policy(self, policy: Policy) -> None:
        self.policy = policy  # 이름만 기록

    def load(self, request: Request) -> None:
        self.requests.append(request)

    def start(self, request_count: int) -> None:
        if request_count != len(self.requests):
            raise ValueError("request count does not match loaded images")
        if self.policy is None:
            raise ValueError("policy must be selected before replay")
        previous_done = 0
        for batch_id, request in enumerate(sorted(
                self.requests, key=lambda r: (r.arrival_us, r.request_id))):
            start = max(request.arrival_us, previous_done)
            done = start + self.latency_us
            previous_done = done
            self.results.append(Response(request.request_id, request.image_id,
                                         self.policy, request.image_id % 10, 1,
                                         request.arrival_us, self.latency_us, done,
                                         "SIMULATED", batch_id))
        if self.reverse_results:
            self.results.reverse()

    def receive(self) -> Response:
        if not self.results:
            raise TimeoutError("no more mock results")
        return self.results.pop(0)

    def close(self) -> None:
        pass


def run_session(requests: list[Request], transport: Transport,
                policy: Policy = Policy.EDF) -> list[dict]:
    """정책 선택, 요청 적재, 시작 뒤 응답을 request ID로 맞춘다."""
    if not requests:
        raise ValueError("a session must have at least one request")
    expected = {request.request_id: request for request in requests}
    if len(expected) != len(requests):
        raise ValueError("duplicate request ID in session")
    received: dict[int, Response] = {}
    received_pc_us: dict[int, int] = {}
    try:
        transport.set_policy(policy)
        for request in requests:
            transport.load(request)
        transport.start(len(requests))
        # Host 시계. 보드 시계와 동기화하지 않는다
        host_start_ack_ns = time.monotonic_ns()
        for _ in requests:
            try:
                reply = transport.receive()
            except TimeoutError:
                break  # 받은 결과는 남기고 나머지는 TIMEOUT
            host_receipt_ns = time.monotonic_ns()
            if reply.request_id not in expected or reply.request_id in received:
                raise ValueError(f"unknown or duplicate response ID: {reply.request_id}")
            if reply.status in ("OK", "SIMULATED"):
                if reply.image_id != expected[reply.request_id].image_id:
                    reply = replace(reply, status="IMAGE_ID_MISMATCH", class_idx=None,
                                    batch_size=None, batch_id=None, arrival_us=None,
                                    processing_us=None, completion_us=None)
                elif reply.policy_used != policy:
                    reply = replace(reply, status="POLICY_MISMATCH", class_idx=None,
                                    batch_size=None, batch_id=None, arrival_us=None,
                                    processing_us=None, completion_us=None)
            received[reply.request_id] = reply
            received_pc_us[reply.request_id] = max(
                0, (host_receipt_ns - host_start_ack_ns) // 1000)
    finally:
        transport.close()

    return _result_rows(requests, received, received_pc_us, policy)


def run_live_session(requests: list[Request], board: BoardLink, manifest: dict,
                     policy: Policy = Policy.EDF, response_timeout: float = 5.0,
                     max_batch: int = 16
                     ) -> list[dict]:
    """예정 시각에 요청을 보내면서 별도 스레드로 RESULT를 받는다."""
    if not requests or len({r.request_id for r in requests}) != len(requests):
        raise ValueError("live session needs unique, nonempty requests")
    if response_timeout <= 0:
        raise ValueError("response timeout must be positive")
    if not 1 <= max_batch <= 16:
        raise ValueError("max_batch must be in 1..16")
    expected = {request.request_id: request for request in requests}
    received: dict[int, Response] = {}
    received_pc_us: dict[int, int] = {}
    send_lags: dict[int, int] = {}
    incoming: queue.Queue = queue.Queue()
    sends_done = threading.Event()
    stop = threading.Event()
    reader = None
    try:
        board.check_ready(manifest["model_crc32"], manifest["images_crc32"],
                          manifest["image_count"], manifest["config_crc32"])
        board.set_policy(int(policy), max_batch)

        def collect() -> None:
            while not stop.is_set():
                try:
                    request_id, fields = board.receive_result()
                    incoming.put((decode_result(request_id, fields), time.monotonic_ns()))
                except TimeoutError as exc:
                    if sends_done.is_set():
                        incoming.put(exc)
                        return
                except Exception as exc:
                    if not stop.is_set():
                        incoming.put(exc)
                    return

        reader = threading.Thread(target=collect, name="uart-result-reader", daemon=True)
        reader.start()
        started_ns = time.monotonic_ns()
        for request in sorted(requests, key=lambda r: (r.arrival_us, r.request_id)):
            target_ns = started_ns + request.arrival_us * 1000
            while time.monotonic_ns() < target_ns:
                time.sleep(min((target_ns - time.monotonic_ns()) / 1e9, 0.1))
            before_send = time.monotonic_ns()
            send_lags[request.request_id] = max(0, (before_send - target_ns) // 1000)
            board.submit(request.request_id, request.image_id, request.deadline_us)
        sends_done.set()
        while len(received) < len(requests):
            try:
                entry = incoming.get(timeout=response_timeout + 1)
            except queue.Empty:
                break
            if isinstance(entry, TimeoutError):
                break  # 받은 결과는 남기고 나머지는 TIMEOUT
            if isinstance(entry, Exception):
                raise entry
            reply, received_ns = entry
            if reply.request_id not in expected or reply.request_id in received:
                raise ValueError(f"unknown or duplicate response ID: {reply.request_id}")
            match = expected[reply.request_id]
            if reply.status == "OK":
                if reply.image_id != match.image_id:
                    reply = replace(reply, status="IMAGE_ID_MISMATCH", class_idx=None,
                                    batch_size=None, batch_id=None, arrival_us=None,
                                    processing_us=None, completion_us=None)
                elif reply.policy_used != policy:
                    reply = replace(reply, status="POLICY_MISMATCH", class_idx=None,
                                    batch_size=None, batch_id=None, arrival_us=None,
                                    processing_us=None, completion_us=None)
                elif reply.batch_size is not None and reply.batch_size > max_batch:
                    reply = replace(reply, status="BATCH_LIMIT_MISMATCH", class_idx=None,
                                    batch_size=None, batch_id=None, arrival_us=None,
                                    processing_us=None, completion_us=None)
            received[reply.request_id] = reply
            received_pc_us[reply.request_id] = max(0, (received_ns - started_ns) // 1000)
    finally:
        sends_done.set()
        stop.set()
        board.close()
        if reader is not None:
            reader.join(timeout=1.0)

    return _result_rows(requests, received, received_pc_us, policy, send_lags,
                        max_batch)


def _result_rows(requests: list[Request], received: dict[int, Response],
                 received_pc_us: dict[int, int], policy: Policy,
                 send_lags: dict[int, int] | None = None,
                 max_batch: int = 16) -> list[dict]:
    live = send_lags is not None
    send_lags = send_lags or {}
    for request in requests:
        if request.request_id not in received:
            received[request.request_id] = Response(
                request.request_id, request.image_id, None, None, None,
                None, None, None, "TIMEOUT")

    rows = []
    for request in requests:  # trace 순서
        reply = received[request.request_id]
        success = reply.status in ("OK", "SIMULATED")
        timing_valid = (success and reply.arrival_us is not None and
                        reply.completion_us is not None and
                        reply.processing_us is not None)
        latency = reply.completion_us - reply.arrival_us if timing_valid else None
        if timing_valid and (latency < 0 or not 0 <= reply.processing_us <= latency):
            raise ValueError(f"invalid board timings for ID {request.request_id}")
        rows.append({
            "request_id": request.request_id,
            "image_id": request.image_id,
            "reported_image_id": reply.image_id,
            "actual_digit": request.actual_digit if request.actual_digit is not None else "",
            "selected_policy": policy.name,
            "configured_max_batch": max_batch,
            "experiment_mode": f"{policy.name}_B{max_batch}",
            "used_policy": reply.policy_used.name if reply.policy_used is not None else "",
            "status": reply.status,
            "error": int(not success),
            "predicted_class": reply.class_idx if success else "",
            "correct": (int(reply.class_idx == request.actual_digit)
                        if success and request.actual_digit is not None else ""),
            "reference_class": (request.golden_class if request.golden_class is not None
                                else ""),
            "reference_match": (int(reply.class_idx == request.golden_class)
                                if reply.status == "OK" and request.golden_class is not None
                                else ""),
            "deadline_us": request.deadline_us,
            "scheduled_arrival_us": request.arrival_us,
            "board_arrival_us": reply.arrival_us if timing_valid else "",
            "board_completion_us": reply.completion_us if timing_valid else "",
            "processing_us": reply.processing_us if timing_valid else "",
            "host_receive_elapsed_after_start_ack_us": (
                "" if live else received_pc_us.get(request.request_id, "")),
            "host_receive_elapsed_after_run_start_us": (
                received_pc_us.get(request.request_id, "") if live else ""),
            "host_submit_lag_us": send_lags.get(request.request_id, ""),
            "queue_wait_us": (latency - reply.processing_us
                              if latency is not None else ""),
            "latency_us": latency if latency is not None else "",
            "deadline_met": (int(latency <= request.deadline_us)
                             if latency is not None else ""),
            "deadline_violation": (int(latency > request.deadline_us)
                                   if latency is not None else ""),
            "correct_on_time": (int(reply.class_idx == request.actual_digit and
                                    latency <= request.deadline_us)
                                if latency is not None and
                                request.actual_digit is not None else ""),
            "batch_size": reply.batch_size if reply.batch_size is not None else "",
            "batch_id": reply.batch_id if reply.batch_id is not None else "",
            "estimated_logical_weight_bytes": (
                LOGICAL_MODEL_WEIGHT_BYTES / reply.batch_size
                if success and reply.batch_size is not None else ""),
        })
    return rows


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--images", required=True, type=Path,
                        help="flat INT8 image file; 784 bytes per image, in image_id order")
    parser.add_argument("--trace", required=True, type=Path,
                        help="CSV: request_id,image_id,arrival_us,deadline_us,actual_digit"
                             "[,golden_class]")
    parser.add_argument("--labels", type=Path,
                        help="optional image_id,actual_digit CSV from model team")
    parser.add_argument("--sw-pred", type=Path,
                        help="optional image_id,sw_pred CSV; stays on Host")
    parser.add_argument("--out", default=Path("results.csv"), type=Path)
    parser.add_argument("--summary", default=Path("summary.json"), type=Path)
    parser.add_argument("--transport", choices=("mock", "uart-draft", "uart-live"),
                        default="mock")
    parser.add_argument("--policy", choices=("edf", "fifo", "sjf"), default="edf",
                        help="select experiment policy; firmware still decides B")
    parser.add_argument("--max-batch", type=int, default=16,
                        help="UART v4 live batch cap (1..16); FIFO B=1: 1, FIFO B<=16: 16")
    parser.add_argument("--port", help="serial port, e.g. COM3 or /dev/ttyUSB0")
    parser.add_argument("--baud", type=int, default=115200,
                        help="draft value; agree with firmware before using")
    parser.add_argument("--timeout", type=float, default=5.0)
    parser.add_argument("--manifest", type=Path,
                        help="board_preload.py manifest; required for uart-live")
    parser.add_argument("--mock-latency-us", type=int, default=1300)
    args = parser.parse_args()
    if not 1 <= args.max_batch <= 16:
        parser.error("--max-batch must be in 1..16")
    if args.transport != "uart-live" and args.max_batch != 16:
        parser.error("--max-batch != 16 requires --transport uart-live; "
                     "the mock/draft modes do not implement batch caps")
    requests = load_requests(args.images, args.trace, args.labels, args.sw_pred)
    policy = Policy[args.policy.upper()]
    if args.transport == "mock":
        print("[MOCK] Classes/timestamps are synthetic. Policy is displayed, "
              "not simulated; this is not FPGA inference.")
        transport: Transport = MockTransport(args.mock_latency_us)
    elif args.transport == "uart-draft":
        if not args.port:
            parser.error("uart-draft requires --port")
        if any(request.actual_digit is None for request in requests):
            parser.error("UART evaluation needs actual_digit for every image; "
                         "add it to --trace or provide --labels")
        print("[UART DRAFT] Requires matching firmware: SET_POLICY/LOAD_IMAGE/"
              "ACK/START_REPLAY/RESULT (v3).")
        transport = UartDraftTransport(args.port, args.baud, args.timeout)
    else:
        if not args.port or not args.manifest:
            parser.error("uart-live requires --port and --manifest")
        if any(request.actual_digit is None for request in requests):
            parser.error("UART evaluation needs actual_digit from --trace or --labels")
        manifest = checked_preload_manifest(args.manifest, args.images, requests)
        print("[UART LIVE] v4: verify DDR ready, set policy, submit metadata-only "
              "requests; board timestamps arrival when each frame is received.")
        board = BoardLink(args.port, args.baud, args.timeout)
        rows = run_live_session(requests, board, manifest, policy, args.timeout,
                                args.max_batch)
    if args.transport != "uart-live":
        rows = run_session(requests, transport, policy)
    source = {"mock": "MOCK", "uart-draft": "BOARD_UART_DRAFT",
              "uart-live": "BOARD_UART_LIVE"}[args.transport]
    summary = summarize_results(rows, source, workload_hash(requests))
    args.out.parent.mkdir(parents=True, exist_ok=True)
    with args.out.open("w", newline="", encoding="utf-8") as fp:
        writer = csv.DictWriter(fp, fieldnames=rows[0].keys())
        writer.writeheader()
        writer.writerows(rows)
    args.summary.parent.mkdir(parents=True, exist_ok=True)
    args.summary.write_text(json.dumps(summary, ensure_ascii=False, indent=2) + "\n",
                            encoding="utf-8")
    for row in rows:
        print(f"ID={row['request_id']} image={row['image_id']} "
          f"policy={row['used_policy']} mode={row['experiment_mode']} "
          f"class={row['predicted_class']} "
              f"actual={row['actual_digit']} correct={row['correct']} "
              f"status={row['status']} processing={row['processing_us']} us "
              f"completion={row['board_completion_us']} us "
              f"deadline_violation={row['deadline_violation']}")
    prefix = "[MOCK STATISTICS: SYNTHETIC ONLY]" if args.transport == "mock" \
        else "[BOARD STATISTICS]"
    print(f"{prefix} q={summary['total_requests']} "
          f"accuracy_all_q={summary['accuracy_pct_all_q']}% "
          f"deadline_miss_valid={summary['deadline_violation_pct_valid']}% "
          f"error_all_q={summary['error_rate_pct_all_q']}% "
          f"board_latency_mean={summary['board_latency_mean_us']} us "
          f"p99={summary['board_latency_p99_us']} us")
    print(f"Saved {len(rows)} result(s) to {args.out} and run summary to "
          f"{args.summary}")


if __name__ == "__main__":
    main()

"""UART v4 프레임과 명령의 Host 쪽 구현. 명세는 UART_v4_RTL_firmware_handoff.md

WRITE_CHUNK ACK는 DDR 쓰기가 끝난 뒤에 온다.
COMMIT ACK의 detail은 보드가 DDR을 다시 읽어 계산한 CRC32다.
"""

from __future__ import annotations

import struct
import zlib


MAGIC = b"\xA5\x5A"
VERSION = 4
MAX_PAYLOAD = 4096
CONTROL_ID = 0xFFFFFFFF

ACK = 2
SET_POLICY = 3
RESULT = 5
BEGIN_REGION = 6
WRITE_CHUNK = 7
COMMIT_REGION = 8
CHECK_READY = 9
SUBMIT_REQUEST = 10
CONFIG_MODEL = 11

REGION_MODEL = 0
REGION_IMAGES = 1

FRAME_FIELDS = struct.Struct("<BBHI")  # version, command, payload 길이, ID
ACK_FIELDS = struct.Struct("<BBI")  # 응답한 command, status, detail
SET_POLICY_FIELDS = struct.Struct("<BB")  # policy, B 상한 (1..16)
BEGIN_FIELDS = struct.Struct("<BIII")  # region, DDR 오프셋, 크기, CRC32
CHUNK_FIELDS = struct.Struct("<BI")  # region, region 안 오프셋
COMMIT_FIELDS = struct.Struct("<BII")  # region, 크기, CRC32
READY_FIELDS = struct.Struct("<IIII")  # 모델 CRC, 이미지 CRC, 이미지 수, 설정 CRC
SUBMIT_FIELDS = struct.Struct("<II")  # image ID, 상대 데드라인 (us)
RESULT_FIELDS = struct.Struct("<IBBBBIQQQ")
# image ID, policy, class, status, B, batch ID, 도착, 처리 시간, 완료 (보드 시계, us)


def crc32(data: bytes) -> int:
    return zlib.crc32(data) & 0xFFFFFFFF


def pack_frame(command: int, request_id: int, payload: bytes = b"") -> bytes:
    if not 0 <= command <= 255 or not 0 <= request_id <= CONTROL_ID:
        raise ValueError("invalid command or ID")
    if len(payload) > MAX_PAYLOAD:
        raise ValueError("payload exceeds the UART v4 maximum")
    body = FRAME_FIELDS.pack(VERSION, command, len(payload), request_id) + payload
    return MAGIC + body + struct.pack("<I", crc32(body))


def read_exact(port, count: int) -> bytes:
    data = bytearray()
    while len(data) < count:
        part = port.read(count - len(data))
        if not part:
            raise TimeoutError(f"UART read timed out waiting for {count} bytes")
        data.extend(part)
    return bytes(data)


def read_frame(port) -> tuple[int, int, bytes]:
    tail = b""
    for _ in range(4096):
        tail = (tail + read_exact(port, 1))[-len(MAGIC):]
        if tail == MAGIC:
            break
    else:
        raise ValueError("UART v4 frame start not found")
    header = read_exact(port, FRAME_FIELDS.size)
    version, command, length, request_id = FRAME_FIELDS.unpack(header)
    if version != VERSION or length > MAX_PAYLOAD:
        raise ValueError("unexpected UART version or payload size")
    payload = read_exact(port, length)
    received_crc, = struct.unpack("<I", read_exact(port, 4))
    if received_crc != crc32(header + payload):
        raise ValueError("UART v4 frame CRC mismatch")
    return command, request_id, payload


class BoardLink:
    """제어 명령은 ACK까지 기다린다. submit과 receive_result는 다른 스레드에서 쓴다."""

    def __init__(self, port_name: str | None = None, baud: int = 115200,
                 timeout: float = 5.0, io=None):
        if io is not None:
            self.port = io
        else:
            if not port_name:
                raise ValueError("UART mode needs --port")
            try:
                import serial
            except ImportError as exc:
                raise RuntimeError("UART needs pyserial: python -m pip install pyserial") from exc
            self.port = serial.Serial(
                port_name, baudrate=baud, bytesize=serial.EIGHTBITS,
                parity=serial.PARITY_NONE, stopbits=serial.STOPBITS_ONE,
                timeout=timeout, write_timeout=timeout)

    def send(self, command: int, request_id: int, payload: bytes = b"") -> None:
        frame = pack_frame(command, request_id, payload)
        if self.port.write(frame) != len(frame):
            raise TimeoutError("UART write did not transmit the complete frame")

    def expect_ack(self, command: int, request_id: int) -> int:
        kind, echoed_id, payload = read_frame(self.port)
        if kind != ACK or echoed_id != request_id or len(payload) != ACK_FIELDS.size:
            raise ValueError(f"unexpected ACK for command {command}, ID {request_id}")
        echoed_command, status, detail = ACK_FIELDS.unpack(payload)
        if echoed_command != command:
            raise ValueError(f"ACK command mismatch for ID {request_id}")
        if status:
            raise RuntimeError(f"board rejected command {command}, ID {request_id}, "
                               f"status={status}, detail={detail}")
        return detail

    def control(self, command: int, payload: bytes, expected_detail: int) -> None:
        self.send(command, CONTROL_ID, payload)
        detail = self.expect_ack(command, CONTROL_ID)
        if detail != expected_detail:
            raise ValueError(f"board detail mismatch for command {command}: "
                             f"got {detail}, expected {expected_detail}")

    def begin_region(self, region: int, ddr_offset: int, size: int,
                     expected_crc32: int) -> None:
        if not 0 <= ddr_offset <= 0xFFFFFFFF or not 0 < size <= 0xFFFFFFFF:
            raise ValueError("DDR region offset or size exceeds u32")
        self.control(BEGIN_REGION,
                     BEGIN_FIELDS.pack(region, ddr_offset, size, expected_crc32), 0)

    def write_chunk(self, region: int, offset: int, data: bytes) -> None:
        if not data or offset + len(data) > 0xFFFFFFFF:
            raise ValueError("invalid chunk offset or length")
        self.send(WRITE_CHUNK, offset, CHUNK_FIELDS.pack(region, offset) + data)
        detail = self.expect_ack(WRITE_CHUNK, offset)
        if detail != offset + len(data):
            raise ValueError(f"DDR write ACK offset mismatch at {offset}")

    def commit_region(self, region: int, size: int, expected_crc32: int) -> None:
        self.control(COMMIT_REGION,
                     COMMIT_FIELDS.pack(region, size, expected_crc32), expected_crc32)

    def config_model(self, packed_config: bytes) -> int:
        fingerprint = crc32(packed_config)
        self.control(CONFIG_MODEL, packed_config, fingerprint)
        return fingerprint

    def check_ready(self, model_crc32: int, image_crc32: int,
                    image_count: int, config_crc32: int) -> None:
        # detail 3 = 모델(1) + 이미지(2) 준비
        self.control(CHECK_READY, READY_FIELDS.pack(
            model_crc32, image_crc32, image_count, config_crc32), 3)

    def set_policy(self, policy: int, max_batch: int = 16) -> None:
        if policy not in (0, 1, 2):
            raise ValueError("policy must be FIFO=0, SJF=1, or EDF=2")
        if not 1 <= max_batch <= 16:
            raise ValueError("max_batch must be in 1..16")
        self.control(SET_POLICY, SET_POLICY_FIELDS.pack(policy, max_batch),
                     policy | (max_batch << 8))

    def submit(self, request_id: int, image_id: int, deadline_us: int) -> None:
        if not 0 <= request_id < CONTROL_ID:
            raise ValueError("invalid request ID")
        if not 0 <= image_id <= 0xFFFFFFFF or not 0 < deadline_us <= 0xFFFFFFFF:
            raise ValueError("invalid image ID or relative deadline")
        # 요청별 ACK는 없다. 잘못된 요청은 status가 0이 아닌 RESULT로 온다
        self.send(SUBMIT_REQUEST, request_id,
                  SUBMIT_FIELDS.pack(image_id, deadline_us))

    def receive_result(self):
        kind, request_id, payload = read_frame(self.port)
        if kind != RESULT or len(payload) != RESULT_FIELDS.size:
            raise ValueError("expected a UART v4 RESULT frame")
        return request_id, RESULT_FIELDS.unpack(payload)

    def close(self) -> None:
        self.port.close()

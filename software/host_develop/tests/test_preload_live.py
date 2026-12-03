"""가짜 UART/DDR 보드로 적재와 실시간 요청을 시험한다."""

import io
import json
import struct
import tempfile
import threading
import unittest
from pathlib import Path

from analysis import summarize_results
from board_preload import Source, preload
from board_protocol import (
    ACK, ACK_FIELDS, BEGIN_FIELDS, BEGIN_REGION, CHECK_READY, CHUNK_FIELDS,
    COMMIT_FIELDS, COMMIT_REGION, CONFIG_MODEL, CONTROL_ID, REGION_IMAGES,
    REGION_MODEL, RESULT, RESULT_FIELDS, SET_POLICY, SET_POLICY_FIELDS, SUBMIT_FIELDS,
    SUBMIT_REQUEST, VERSION, WRITE_CHUNK, BoardLink, crc32, pack_frame,
    read_frame,
)
from host_demo import (Policy, Request, checked_preload_manifest,
                       run_live_session, workload_hash)


class FakeDdrBoard:
    """프레임에 응답하고 ACK한 바이트만 DDR에 남긴다."""

    def __init__(self):
        self.condition = threading.Condition()
        self.output = bytearray()
        self.regions = {}
        self.base = {}
        self.committed = {}
        self.config = None
        self.policy = None
        self.max_batch = None
        self.requests = []
        self.frames = []
        self.closed = False

    def read(self, size):
        with self.condition:
            if not self.output and not self.closed:
                self.condition.wait(0.1)
            if not self.output:
                return b""
            size = min(size, len(self.output))
            data = bytes(self.output[:size])
            del self.output[:size]
            return data

    def _reply(self, command, request_id, payload):
        with self.condition:
            self.output.extend(pack_frame(command, request_id, payload))
            self.condition.notify_all()

    def _ack(self, command, request_id, detail, status=0):
        self._reply(ACK, request_id, ACK_FIELDS.pack(command, status, detail))

    def write(self, data):
        kind, request_id, payload = read_frame(io.BytesIO(data))
        self.frames.append((kind, request_id, payload, len(data)))
        if kind == BEGIN_REGION:
            region, base, length, expected_crc = BEGIN_FIELDS.unpack(payload)
            self.regions[region] = bytearray(length)
            self.base[region] = base
            self.committed.pop(region, None)
            self._ack(kind, request_id, 0)
        elif kind == WRITE_CHUNK:
            region, offset = CHUNK_FIELDS.unpack(payload[:CHUNK_FIELDS.size])
            chunk = payload[CHUNK_FIELDS.size:]
            self.regions[region][offset:offset + len(chunk)] = chunk
            self._ack(kind, request_id, offset + len(chunk))
        elif kind == COMMIT_REGION:
            region, length, expected_crc = COMMIT_FIELDS.unpack(payload)
            checksum = crc32(self.regions[region])
            if checksum == expected_crc and length == len(self.regions[region]):
                self.committed[region] = checksum
            self._ack(kind, request_id, checksum, int(checksum != expected_crc))
        elif kind == CONFIG_MODEL:
            self.config = payload
            self._ack(kind, request_id, crc32(payload))
        elif kind == CHECK_READY:
            model, images, count, config = struct.unpack("<IIII", payload)
            okay = (self.committed.get(REGION_MODEL) == model and
                    self.committed.get(REGION_IMAGES) == images and
                    self.config is not None and crc32(self.config) == config and
                    len(self.regions[REGION_IMAGES]) == count * 784)
            self._ack(kind, request_id, 3 if okay else 0, 0 if okay else 1)
        elif kind == SET_POLICY:
            self.policy, self.max_batch = SET_POLICY_FIELDS.unpack(payload)
            self._ack(kind, request_id, self.policy | (self.max_batch << 8))
        elif kind == SUBMIT_REQUEST:
            image_id, deadline = SUBMIT_FIELDS.unpack(payload)
            self.requests.append((request_id, image_id, deadline))
            if len(self.requests) == 2:
                for rid, img, _ in reversed(self.requests):
                    arrival = 1_000_000 + rid * 100
                    result = RESULT_FIELDS.pack(img, self.policy, img % 10,
                                                0, min(2, self.max_batch), 7,
                                                arrival, 100, arrival + 200)
                    self._reply(RESULT, rid, result)
        else:
            raise AssertionError(f"unexpected command: {kind}")
        return len(data)

    def close(self):
        with self.condition:
            self.closed = True
            self.condition.notify_all()


def make_fixture(directory: Path):
    model = bytes((i * 7) % 256 for i in range(192))
    images = bytes([0x80]) * 784 + bytes([0x7f]) * 784
    model_path, images_path = directory / "model.bin", directory / "images.bin"
    model_path.write_bytes(model)
    images_path.write_bytes(images)
    layers = {}
    for index, name in enumerate(("fc1", "fc2", "fc3")):
        layers[name] = dict(in_dim=1, rows=1, row_bytes=32,
                            w_offset=index * 64, w_bytes=32,
                            b_offset=index * 64 + 32, b_count=1, b_bytes=32,
                            requant_shift=11 - index, relu=index < 2)
    meta = dict(model="M_big", endianness="Little-Endian", dims=[1, 1, 1, 1],
                ddr3_image_bytes=len(model), alignment_bytes=32,
                memory_map={"IMAGE_QUEUE_OFFSET": "0x00300000 (reserved)"},
                layers=layers)
    return model_path, images_path, model, images, meta


class PreloadLiveTests(unittest.TestCase):
    def test_fifo_batch_cap_config_is_echoed_and_bounded(self):
        fake = FakeDdrBoard()
        board = BoardLink(io=fake)
        board.set_policy(Policy.FIFO, 1)
        board.set_policy(Policy.FIFO, 16)
        frames = [row for row in fake.frames if row[0] == SET_POLICY]
        self.assertEqual([row[2] for row in frames], [b"\x00\x01", b"\x00\x10"])
        self.assertEqual([row[3] for row in frames], [16, 16])
        with self.assertRaisesRegex(ValueError, "max_batch"):
            board.set_policy(Policy.FIFO, 0)
        with self.assertRaisesRegex(ValueError, "max_batch"):
            board.set_policy(Policy.FIFO, 17)
        class WrongAck(FakeDdrBoard):
            def _ack(self, command, request_id, detail, status=0):
                if command == SET_POLICY:
                    detail = 0  # B 상한 1을 무시한 응답
                super()._ack(command, request_id, detail, status)
        with self.assertRaisesRegex(ValueError, "detail mismatch"):
            BoardLink(io=WrongAck()).set_policy(Policy.FIFO, 1)

    def test_preload_then_only_send_short_request_ids_and_deadlines(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            model_path, images_path, model, images, meta = make_fixture(root)
            fake = FakeDdrBoard()
            manifest_path = root / "manifest.json"
            manifest = preload(Source(len(model), lambda: model_path.open("rb")),
                               Source(len(images), lambda: images_path.open("rb")),
                               meta, BoardLink(io=fake), 64, manifest_path)
            self.assertEqual(bytes(fake.regions[REGION_MODEL]), model)
            self.assertEqual(bytes(fake.regions[REGION_IMAGES]), images)
            self.assertEqual(fake.base[REGION_IMAGES], 0x00300000)
            self.assertEqual(manifest["model_crc32"], crc32(model))
            self.assertEqual(manifest["images_crc32"], crc32(images))
            self.assertEqual(manifest["image_count"], 2)
            self.assertEqual(json.loads(manifest_path.read_text()), manifest)
            requests = [Request(10, 0, 0, 150, images[:784], actual_digit=0),
                        Request(11, 1, 50, 500, images[784:], actual_digit=1)]
            checked_preload_manifest(manifest_path, images_path, requests)
            rows = run_live_session(requests, BoardLink(io=fake), manifest,
                                    Policy.EDF, response_timeout=0.5)
            self.assertEqual([r["request_id"] for r in rows], [10, 11])
            self.assertEqual([r["predicted_class"] for r in rows], [0, 1])
            self.assertEqual([r["deadline_met"] for r in rows], [0, 1])
            self.assertTrue(all(r["status"] == "OK" for r in rows))
            self.assertEqual({r["experiment_mode"] for r in rows}, {"EDF_B16"})
            self.assertEqual({r["configured_max_batch"] for r in rows}, {16})
            self.assertEqual(fake.requests, [(10, 0, 150), (11, 1, 500)])
            submit_frames = [frame for frame in fake.frames if frame[0] == SUBMIT_REQUEST]
            self.assertEqual([frame[3] for frame in submit_frames], [22, 22])
            self.assertEqual([len(frame[2]) for frame in submit_frames], [8, 8])
            summary = summarize_results(rows, "BOARD_UART_LIVE", workload_hash(requests))
            self.assertEqual(summary["deadline_violation_pct_valid"], 50.0)
            self.assertEqual(summary["experiment_mode"], "EDF_B16")
            # 도착, 완료 시각은 보드 부팅 기준
            self.assertEqual(summary["throughput_completed_images_per_s"], 6666.667)

    def test_live_fifo_b1_rejects_out_of_limit_result(self):
        class IgnoresBatchLimit(FakeDdrBoard):
            def _reply(self, command, request_id, payload):
                if command == RESULT:
                    fields = list(RESULT_FIELDS.unpack(payload))
                    fields[4] = 2  # 상한 1인데 B = 2
                    payload = RESULT_FIELDS.pack(*fields)
                super()._reply(command, request_id, payload)

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            model_path, images_path, model, images, meta = make_fixture(root)
            board = IgnoresBatchLimit()
            manifest = preload(Source(len(model), lambda: model_path.open("rb")),
                               Source(len(images), lambda: images_path.open("rb")),
                               meta, BoardLink(io=board), 64, root / "manifest.json")
            requests = [Request(10, 0, 0, 150, images[:784]),
                        Request(11, 1, 50, 500, images[784:])]
            rows = run_live_session(requests, BoardLink(io=board), manifest,
                                    Policy.FIFO, response_timeout=0.5, max_batch=1)
            self.assertEqual([r["status"] for r in rows],
                             ["BATCH_LIMIT_MISMATCH", "BATCH_LIMIT_MISMATCH"])
            self.assertEqual({r["experiment_mode"] for r in rows}, {"FIFO_B1"})

    def test_live_refuses_different_images_and_missing_board_data(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            model_path, images_path, model, images, meta = make_fixture(root)
            fake = FakeDdrBoard()
            manifest_path = root / "manifest.json"
            manifest = preload(Source(len(model), lambda: model_path.open("rb")),
                               Source(len(images), lambda: images_path.open("rb")),
                               meta, BoardLink(io=fake), 64, manifest_path)
            req = [Request(8, 0, 0, 5000, images[:784])]
            images_path.write_bytes(bytes(len(images)))
            with self.assertRaisesRegex(ValueError, "differs"):
                checked_preload_manifest(manifest_path, images_path, req)
            # 재부팅한 보드(적재 기록 없음)
            other_board = FakeDdrBoard()
            with self.assertRaisesRegex(RuntimeError, "rejected"):
                run_live_session(req, BoardLink(io=other_board), manifest,
                                 response_timeout=0.5)

    def test_ddr_corruption_prevents_commit_and_manifest(self):
        class BrokenDdr(FakeDdrBoard):
            def write(self, data):
                kind, _, payload = read_frame(io.BytesIO(data))
                if kind == COMMIT_REGION:
                    region, _, _ = COMMIT_FIELDS.unpack(payload)
                    self.regions[region][0] ^= 1
                return super().write(data)

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            model_path, images_path, model, images, meta = make_fixture(root)
            path = root / "manifest.json"
            with self.assertRaisesRegex(RuntimeError, "rejected"):
                preload(Source(len(model), lambda: model_path.open("rb")),
                        Source(len(images), lambda: images_path.open("rb")),
                        meta, BoardLink(io=BrokenDdr()), 64, path)
            self.assertFalse(path.exists())


if __name__ == "__main__":
    unittest.main()

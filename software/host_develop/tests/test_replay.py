"""재생 프레임, 결과 기록 회수, 비교 유효성 판정 시험."""

import argparse
import csv
import io
import json
import struct
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from board_preload import Source, preload
from board_protocol import ACK, CONTROL_ID, BoardLink, crc32, read_frame
from host_replay import (ARM, ARM_FIELDS, DATA, DONE, DONE_FIELDS, READ,
                         READ_FIELDS, REGION_TRACE, RESULT, START, TRACE,
                         NO_COUNTER, parse_trace, run)
from test_preload_live import FakeDdrBoard, make_fixture


class FakeReplayBoard(FakeDdrBoard):
    """가짜 보드. 정책과 관계없이 같은 결과를 돌려준다."""

    def __init__(self, arrival_shift=0, bad_crc=False):
        super().__init__()
        self.arrival_shift = arrival_shift
        self.bad_crc = bad_crc
        self.armed = None
        self.log = b""

    def write(self, data):
        kind, request_id, payload = read_frame(io.BytesIO(data))
        if kind not in (ARM, START, READ):
            return super().write(data)
        self.frames.append((kind, request_id, payload, len(data)))
        if kind == ARM:
            trace_crc, count, trace_base, result_base, policy, cap, mask, flags = ARM_FIELDS.unpack(payload)
            assert self.committed[REGION_TRACE] == trace_crc
            assert count * TRACE.size == len(self.regions[REGION_TRACE])
            assert (policy, cap, mask, flags) in (
                (0, 1, 1, 1), (0, 16, 1, 1), (1, 16, 1, 1), (2, 16, 1, 1))
            self.armed = (count, cap)
            self._ack(ARM, request_id, crc32(payload))
        elif kind == START:
            run_id, = struct.unpack("<I", payload)
            self._ack(START, request_id, run_id)
            count, cap = self.armed
            rows = []
            for i in range(count):
                rid, image_id, arrival, deadline, model = TRACE.unpack_from(
                    self.regions[REGION_TRACE], i * TRACE.size)
                arrival += self.arrival_shift
                rows.append(RESULT.pack(rid, image_id, model, image_id % 10,
                                        0, min(2, cap), i, arrival,
                                        arrival + 20, arrival + 4000))
            self.log = b"".join(rows)
            checksum = crc32(self.log) ^ int(self.bad_crc)
            self._reply(DONE, run_id, DONE_FIELDS.pack(
                run_id, count, checksum, 16000))
        elif kind == READ:
            first, count, reserved = READ_FIELDS.unpack(payload)
            assert reserved == 0 and request_id == first
            chunk = self.log[first * RESULT.size:(first + count) * RESULT.size]
            self._reply(DATA, first, READ_FIELDS.pack(first, count, 0) + chunk)
        return len(data)


def setup_case(root, fake):
    model_file, images_file, model, images, meta = make_fixture(root)
    base = root / "preload_manifest.json"
    preload(Source(len(model), lambda: model_file.open("rb")),
            Source(len(images), lambda: images_file.open("rb")),
            meta, BoardLink(io=fake), 64, base)
    labels = root / "labels.csv"
    labels.write_text("image_id,actual_digit\n0,0\n1,1\n", encoding="utf-8")
    trace = root / "trace.csv"
    trace.write_text("request_id,image_id,arrival_us,deadline_us\n"
                     "41,0,0,5000\n42,1,100,2500\n43,0,300,5000\n",
                     encoding="utf-8")
    args = argparse.Namespace(
        trace=trace, images=images_file, labels=labels, sw_pred=None,
        manifest=base, port="fake", baud=115200, timeout=1,
        run_timeout=3, chunk_size=64, chunk_records=2,
        policies="fifo_b1,fifo_b16,sjf_b16,edf_dynamic",
        model1_fraction=0, seed=1, arrival_tolerance_us=100,
        prepare_only=False, out_dir=root / "run")
    return args


class TimedReplayTests(unittest.TestCase):
    def test_prepare_only_binary_is_reproducible_and_has_no_board_results(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            fake = FakeReplayBoard()
            args = setup_case(root, fake)
            args.prepare_only = True
            args.port = None
            args.manifest = None
            plan = run(args)
            self.assertEqual(plan["board_runs"], 0)
            self.assertEqual(plan["trace_count"], 3)
            self.assertEqual((args.out_dir / "replay_trace.bin").stat().st_size, 96)
            self.assertFalse((args.out_dir / "comparison.csv").exists())
            self.assertFalse(any(frame[0] == ARM for frame in fake.frames))

    def test_same_trace_preloaded_once_and_four_runs_read_after_done(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            fake = FakeReplayBoard()
            args = setup_case(root, fake)
            with patch("host_replay.BoardLink", return_value=BoardLink(io=fake)):
                summary = run(args)
            self.assertTrue(summary["comparison_valid"])
            self.assertEqual([f[0] for f in fake.frames].count(ARM), 4)
            self.assertEqual([f[0] for f in fake.frames].count(START), 4)
            self.assertEqual([f[0] for f in fake.frames].count(READ), 8)
            self.assertEqual(fake.base[REGION_TRACE], 0x01000000)
            self.assertEqual(fake.committed[REGION_TRACE],
                             crc32(fake.regions[REGION_TRACE]))
            with (args.out_dir / "comparison.csv").open(newline="") as fp:
                rows = list(csv.DictReader(fp))
            self.assertEqual([r["policy"] for r in rows],
                             list(("fifo_b1", "fifo_b16", "sjf_b16", "edf_dynamic")))
            self.assertEqual(rows[0]["deadline_miss_pct_valid"], "33.333")
            for policy in ("fifo_b1", "fifo_b16", "sjf_b16", "edf_dynamic"):
                data = json.loads((args.out_dir / f"{policy}_summary.json").read_text())
                self.assertEqual(data["measured_weight_bytes_per_image"], 5333.333)
                self.assertEqual(data["latency_p99_us"], 4000)

    def test_reject_comparison_when_board_arrivals_shift(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            fake = FakeReplayBoard(arrival_shift=250)
            args = setup_case(root, fake)
            with patch("host_replay.BoardLink", return_value=BoardLink(io=fake)):
                summary = run(args)
            self.assertFalse(summary["comparison_valid"])
            self.assertFalse((args.out_dir / "comparison.csv").exists())
            self.assertEqual(json.loads((args.out_dir / "fifo_b1_summary.json").read_text())
                             ["arrival_fidelity"], "INVALID")

    def test_reject_wrong_result_log_checksum(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            fake = FakeReplayBoard(bad_crc=True)
            args = setup_case(root, fake)
            with patch("host_replay.BoardLink", return_value=BoardLink(io=fake)):
                with self.assertRaisesRegex(ValueError, "CRC disagrees"):
                    run(args)
            self.assertFalse((args.out_dir / "comparison.csv").exists())

    def test_mixed_model_assignments_deterministic_without_fabricated_reference(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            args = setup_case(root, FakeReplayBoard())
            jobs1 = parse_trace(args.trace, args.images, args.labels,
                                model1_fraction=0.5, seed=7)
            jobs2 = parse_trace(args.trace, args.images, args.labels,
                                model1_fraction=0.5, seed=7)
            self.assertEqual(jobs1, jobs2)
            self.assertEqual(sum(job.model_id for job in jobs1), 2)
            args.model1_fraction = 0.5
            args.prepare_only = True
            plan = run(args)
            self.assertEqual(plan["models_mask"], 3)
            self.assertFalse((args.out_dir / "comparison.csv").exists())


if __name__ == "__main__":
    unittest.main()

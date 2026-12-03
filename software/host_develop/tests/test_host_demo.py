import io
import tempfile
import unittest
from pathlib import Path

from host_demo import (
    ACK, ACK_FIELDS, CONTROL_ID, LOAD_IMAGE, RESULT, SET_POLICY,
    START_REPLAY, MockTransport, Policy, Request, RESULT_FIELDS,
    UartDraftTransport, load_requests, pack_frame, read_frame, run_session,
    workload_hash,
)
from analysis import LOGICAL_MODEL_WEIGHT_BYTES, summarize_results
from compare_policies import compare_summaries


class FakePort:
    def __init__(self, replies=b""):
        self.input = io.BytesIO(replies)
        self.writes = []

    def read(self, size):
        # 시리얼 읽기는 요청한 것보다 적게 올 수 있다
        return self.input.read(min(size, 3))

    def write(self, data):
        self.writes.append(data)
        return len(data)

    def close(self):
        pass


class HostDemoTests(unittest.TestCase):
    def test_image_id_selects_784_bytes_without_changing_int8_bits(self):
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            (base / "images.bin").write_bytes(bytes(784) + bytes([0x80]) * 784)
            (base / "trace.csv").write_text(
                "request_id,image_id,arrival_us,deadline_us,actual_digit\n"
                "9,1,123,5000,8\n",
                encoding="utf-8",
            )
            request, = load_requests(base / "images.bin", base / "trace.csv")
            self.assertEqual(request.pixels, bytes([0x80]) * 784)
            self.assertEqual(request.arrival_us, 123)
            self.assertEqual(request.actual_digit, 8)

    def test_labels_and_sw_predictions_join_by_image_id_without_uart_labels(self):
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            (base / "images.bin").write_bytes(bytes(784) + bytes([127]) * 784)
            (base / "labels.csv").write_text(
                "image_id,actual_digit\n0,7\n1,2\n", encoding="utf-8")
            (base / "sw_pred.csv").write_text(
                "image_id,sw_pred\n0,7\n1,1\n", encoding="utf-8")
            trace = base / "trace.csv"
            trace.write_text("request_id,image_id,arrival_us,deadline_us\n"
                             "42,1,100,5000\n", encoding="utf-8")
            request, = load_requests(base / "images.bin", trace,
                                     base / "labels.csv", base / "sw_pred.csv")
            self.assertEqual(request.pixels, bytes([127]) * 784)
            self.assertEqual((request.actual_digit, request.golden_class), (2, 1))
            self.assertEqual(request.request_id, 42)
            trace.write_text("request_id,image_id,arrival_us,deadline_us,golden_class\n"
                             "42,1,100,5000,3\n", encoding="utf-8")
            with self.assertRaisesRegex(ValueError, "conflicting SW prediction"):
                load_requests(base / "images.bin", trace,
                              base / "labels.csv", base / "sw_pred.csv")

    def test_out_of_order_results_are_matched_by_id_and_deadline(self):
        requests = [Request(100, 0, 0, 5000, bytes(784), actual_digit=0),
                    Request(101, 1, 500, 1000, bytes(784), actual_digit=1)]
        rows = run_session(requests, MockTransport(1300, reverse_results=True),
                           Policy.SJF)
        self.assertEqual([r["request_id"] for r in rows], [100, 101])
        self.assertEqual([r["latency_us"] for r in rows], [1300, 2100])
        self.assertEqual([r["deadline_met"] for r in rows], [1, 0])
        self.assertEqual([r["processing_us"] for r in rows], [1300, 1300])
        self.assertEqual([r["queue_wait_us"] for r in rows], [0, 800])
        self.assertEqual([r["used_policy"] for r in rows], ["SJF", "SJF"])
        self.assertEqual([r["correct"] for r in rows], [1, 1])
        self.assertEqual([r["correct_on_time"] for r in rows], [1, 0])
        self.assertEqual([r["reference_match"] for r in rows], ["", ""])
        self.assertEqual([r["estimated_logical_weight_bytes"] for r in rows],
                         [LOGICAL_MODEL_WEIGHT_BYTES] * 2)
        self.assertEqual([r["status"] for r in rows], ["SIMULATED", "SIMULATED"])

    def test_frame_detects_crc_corruption(self):
        packed = pack_frame(LOAD_IMAGE, 42, bytes([0x80]) * 784)
        self.assertEqual(read_frame(FakePort(packed)),
                         (LOAD_IMAGE, 42, bytes([0x80]) * 784))
        damaged = bytearray(packed)
        damaged[-1] ^= 1
        with self.assertRaisesRegex(ValueError, "CRC"):
            read_frame(FakePort(bytes(damaged)))

    def test_draft_uart_policy_load_ack_replay_and_result(self):
        # 보드 도착 시각은 예정 시각과 다르다
        reply_payload = RESULT_FIELDS.pack(3, Policy.EDF, 7, 0, 2, 55,
                                           100, 1350, 2400)
        replies = (pack_frame(ACK, CONTROL_ID, ACK_FIELDS.pack(SET_POLICY, 0))
                   + pack_frame(ACK, 42, ACK_FIELDS.pack(LOAD_IMAGE, 0))
                   + pack_frame(ACK, CONTROL_ID, ACK_FIELDS.pack(START_REPLAY, 0))
                   + pack_frame(RESULT, 42, reply_payload))
        port = FakePort(replies)
        transport = UartDraftTransport(io=port)
        request = Request(42, 3, 0, 5000, bytes([0xFF]) * 784)
        transport.set_policy(Policy.EDF)
        transport.load(request)
        transport.start(1)
        response = transport.receive()
        self.assertEqual(response.request_id, 42)
        self.assertEqual(response.image_id, 3)
        self.assertEqual(response.policy_used, Policy.EDF)
        self.assertEqual(response.class_idx, 7)
        self.assertEqual(response.batch_id, 55)
        self.assertEqual(response.processing_us, 1350)
        self.assertEqual(response.completion_us - response.arrival_us, 2300)
        self.assertEqual(read_frame(FakePort(port.writes[0])),
                         (SET_POLICY, CONTROL_ID, b"\x02"))
        self.assertEqual(len(port.writes[1]), 814)
        self.assertEqual(read_frame(FakePort(port.writes[1]))[0:2],
                         (LOAD_IMAGE, 42))
        self.assertEqual(read_frame(FakePort(port.writes[2]))[0:2],
                         (START_REPLAY, CONTROL_ID))
        transport.close()

        # 데드라인은 처리 시간이 아니라 보드 도착부터 완료까지로 판정한다
        short_deadline = Request(42, 3, 0, 2200, bytes([0xFF]) * 784,
                                 golden_class=7, actual_digit=2)
        row, = run_session([short_deadline], UartDraftTransport(io=FakePort(replies)),
                           Policy.EDF)
        self.assertEqual(row["processing_us"], 1350)
        self.assertEqual(row["latency_us"], 2300)
        self.assertEqual(row["deadline_met"], 0)
        self.assertEqual(row["correct"], 0)  # 정답은 7이 아니다
        self.assertEqual(row["reference_match"], 1)  # SW INT8 예측은 7

    def test_board_error_is_logged_without_using_invalid_class_or_timestamps(self):
        error_payload = RESULT_FIELDS.pack(3, 255, 255, 2, 0, 0, 0, 0, 0)
        replies = (pack_frame(ACK, CONTROL_ID, ACK_FIELDS.pack(SET_POLICY, 0))
                   + pack_frame(ACK, 42, ACK_FIELDS.pack(LOAD_IMAGE, 0))
                   + pack_frame(ACK, CONTROL_ID, ACK_FIELDS.pack(START_REPLAY, 0))
                   + pack_frame(RESULT, 42, error_payload))
        row, = run_session([Request(42, 3, 0, 5000, bytes(784))],
                           UartDraftTransport(io=FakePort(replies)))
        self.assertEqual(row["status"], "BOARD_ERROR_2")
        self.assertEqual(row["predicted_class"], "")
        self.assertEqual(row["deadline_met"], "")
        self.assertEqual(row["reported_image_id"], 3)

    def test_result_image_mismatch_is_an_error_in_q_summary(self):
        class WrongBoard(MockTransport):
            def receive(self):
                original = super().receive()
                return type(original)(original.request_id, original.image_id + 1,
                                      original.policy_used, original.class_idx,
                                      original.batch_size, original.arrival_us,
                                      original.processing_us, original.completion_us,
                                      original.status)

        request = Request(7, 1, 0, 5000, bytes(784), actual_digit=1)
        row, = run_session([request], WrongBoard())
        self.assertEqual(row["status"], "IMAGE_ID_MISMATCH")
        self.assertEqual(row["reported_image_id"], 2)
        self.assertEqual(row["correct"], "")
        summary = summarize_results([row], "MOCK", workload_hash([request]))
        self.assertEqual(summary["error_rate_pct_all_q"], 100.0)
        self.assertEqual(summary["deadline_violation_pct_valid"], None)

    def test_summary_keeps_distinct_denominators_for_error_and_deadline(self):
        reqs = [Request(1, 0, 0, 5000, bytes(784), actual_digit=0),
                Request(2, 1, 500, 1000, bytes(784), actual_digit=9),
                Request(3, 2, 3000, 5000, bytes(784), actual_digit=2)]

        class PartialBoard(MockTransport):
            def receive(self):
                if len(self.results) == 1:
                    raise TimeoutError("missing final result")
                return super().receive()

        rows = run_session(reqs, PartialBoard(1300))
        summary = summarize_results(rows, "MOCK", workload_hash(reqs))
        self.assertEqual([row["status"] for row in rows],
                         ["SIMULATED", "SIMULATED", "TIMEOUT"])
        self.assertEqual(summary["total_requests"], 3)
        self.assertEqual(summary["completed_count"], 2)
        self.assertEqual(summary["error_count"], 1)
        self.assertEqual(summary["error_rate_pct_all_q"], 33.33)
        self.assertEqual(summary["accuracy_pct_all_q"], 33.33)
        self.assertEqual(summary["accuracy_pct_valid_labeled"], 50.0)
        self.assertEqual(summary["deadline_violation_pct_valid"], 50.0)
        self.assertEqual(summary["deadline_failure_pct_all_q"], 66.67)
        self.assertEqual(summary["board_latency_p99_us"], 2100.0)
        self.assertIsNone(summary["throughput_completed_images_per_s"])

    def test_compare_requires_same_trace_and_real_runs(self):
        base = {"source": "BOARD_UART_DRAFT", "workload_sha256": "abc",
                "selected_policy": "FIFO", "total_requests": 40}
        edf = {**base, "selected_policy": "EDF"}
        compared = compare_summaries([edf, base])
        self.assertEqual([row["selected_policy"] for row in compared],
                         ["FIFO", "EDF"])
        two_fifo = compare_summaries([
            {**base, "configured_max_batch": 16, "experiment_mode": "FIFO_B16"},
            {**base, "configured_max_batch": 1, "experiment_mode": "FIFO_B1"}])
        self.assertEqual([row["experiment_mode"] for row in two_fifo],
                         ["FIFO_B1", "FIFO_B16"])
        with self.assertRaisesRegex(ValueError, "different"):
            compare_summaries([base, {**edf, "workload_sha256": "xyz"}])
        with self.assertRaisesRegex(ValueError, "actual board"):
            compare_summaries([{**base, "source": "MOCK"},
                               {**edf, "source": "MOCK"}])


if __name__ == "__main__":
    unittest.main()

"""trace 재현성과 도착 왜곡 판정 시험."""

from __future__ import annotations

import csv
import json
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from make_workloads import derived_rng, generate_plan, make_arrivals, peak_in_window
from run_campaign import (inspect_arrivals, run_experiment, same_arrivals_across_policies,
                          wire_check)


class CampaignTests(unittest.TestCase):
    def test_fixed_seed_preserves_random_arrivals_and_burst_load(self):
        poisson = make_arrivals(10000, 1000, "poisson", derived_rng(44, "p"))
        self.assertEqual(poisson, make_arrivals(10000, 1000, "poisson",
                                                derived_rng(44, "p")))
        self.assertNotEqual(poisson, make_arrivals(10000, 1000, "poisson",
                                                   derived_rng(45, "p")))
        burst = make_arrivals(10000, 1000, "bursty", derived_rng(44, "b"))
        self.assertTrue(940 < (len(poisson) - 1) * 1e6 / poisson[-1] < 1060)
        self.assertTrue(940 < (len(burst) - 1) * 1e6 / burst[-1] < 1060)
        # 100 ms 주기의 앞 20 ms에 요청이 몰린다
        first_cycle = [t for t in burst if t < 100_000]
        self.assertGreater(sum(t < 20_000 for t in first_cycle),
                           sum(20_000 <= t < 100_000 for t in first_cycle))
        self.assertEqual(3, peak_in_window([990, 0, 1000, 999], 1000))

    def test_same_trace_reused_for_deadline_modes_and_all_policies(self):
        with tempfile.TemporaryDirectory() as temp:
            base = Path(temp)
            images = base / "images.bin"
            images.write_bytes(bytes(784 * 20))
            labels = base / "labels.csv"
            labels.write_text("image_id,actual_digit\n" +
                              "".join(f"{i},{i % 10}\n" for i in range(20)),
                              encoding="utf-8")
            plan = generate_plan(images, base / "traces", [75], [7], 40,
                                 ["poisson", "bursty"], ["fixed", "mixed"])
            self.assertEqual(4, len(plan["scenarios"]))
            fixed = base / "traces" / "poisson_rate75_seed7_fixed.csv"
            mixed = base / "traces" / "poisson_rate75_seed7_mixed.csv"
            with fixed.open(newline="") as fp:
                f_rows = list(csv.DictReader(fp))
            with mixed.open(newline="") as fp:
                m_rows = list(csv.DictReader(fp))
            self.assertEqual([(r["image_id"], r["arrival_us"]) for r in f_rows],
                             [(r["image_id"], r["arrival_us"]) for r in m_rows])
            self.assertTrue(all(int(r["deadline_us"]) == 5000 for r in f_rows))
            self.assertGreater(len({r["deadline_us"] for r in m_rows}), 1)
            status = run_experiment(base / "traces" / "plan.json", images, labels,
                                    None, None, None, 115200, 5.0,
                                    ["fifo", "sjf", "edf"], base / "dry", dry_run=True)
            self.assertEqual(status["mode"], "PLAN_ONLY")
            self.assertFalse((base / "dry" / "aggregate.csv").exists())
            with (base / "dry" / "plan_link_check.csv").open() as fp:
                self.assertEqual(4, len(list(csv.DictReader(fp))))

    def test_link_serialization_and_arrival_fidelity_guard(self):
        trace = [{"request_id": str(i + 1), "arrival_us": str(i * 5000)}
                 for i in range(4)]
        mk_results = lambda observed: [
            {"request_id": str(i + 1), "board_arrival_us": str(t), "status": "OK"}
            for i, t in enumerate(observed)]
        a = inspect_arrivals(trace, mk_results([90000, 95000, 100000, 105000]),
                             115200, 300)
        b = inspect_arrivals(trace, mk_results([78000, 83030, 88030, 93030]),
                             115200, 300)
        self.assertEqual((a["arrival_verdict"], b["arrival_verdict"]),
                         ("VALID", "VALID"))
        same, spread = same_arrivals_across_policies({"fifo": a, "edf": b}, 300)
        self.assertTrue(same)
        self.assertEqual(spread, 30)
        distorted = inspect_arrivals(trace, mk_results([90000, 97000, 104000, 111000]),
                                     115200, 300)
        self.assertEqual(distorted["arrival_verdict"], "INVALID")
        close = [{"request_id": str(i + 1), "arrival_us": str(i * 200)}
                 for i in range(4)]
        self.assertEqual(wire_check(close, 115200)["planned_short_gaps"], 3)
        self.assertTrue(wire_check(close, 115200)["output_rate_exceeded"])
        self.assertEqual(inspect_arrivals(close, mk_results([0, 1909, 3818, 5727]),
                                          115200, 10000)["arrival_verdict"], "INVALID")

    def test_explicit_serial_shaping_changes_documented_workload(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            images = root / "images.bin"
            images.write_bytes(bytes(784 * 2))
            plan = generate_plan(images, root / "traces", [50], [1], 50,
                                 ["poisson"], ["fixed"], min_gap_us=3000)
            self.assertEqual(plan["min_gap_us"], 3000)
            with (root / "traces" / plan["scenarios"][0]["trace"]).open() as fp:
                stamps = [int(row["arrival_us"]) for row in csv.DictReader(fp)]
            self.assertTrue(all(b - a >= 3000 for a, b in zip(stamps, stamps[1:])))
            self.assertEqual(plan, json.loads(
                (root / "traces" / "plan.json").read_text()))

    def test_campaign_compares_only_same_board_arrivals_and_pools_repetitions(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            images, labels, manifest = (root / "images.bin", root / "labels.csv",
                                        root / "manifest.json")
            images.write_bytes(bytes(784 * 4))
            labels.write_text("image_id,actual_digit\n" +
                              "".join(f"{i},{i}\n" for i in range(4)))
            manifest.write_text("{}")  # 포트는 열지 않는다
            generate_plan(images, root / "traces", [25], [1, 2], 8,
                          ["poisson"], ["fixed"], fixed_deadline_us=2000,
                          min_gap_us=5000)

            def fake_host_call(command, **unused):
                flag = lambda name: command[command.index(name) + 1]
                policy = flag("--policy")
                with Path(flag("--trace")).open() as fp:
                    trace = list(csv.DictReader(fp))
                result = Path(flag("--out"))
                batch_cap = int(flag("--max-batch"))
                latency = ({"fifo": 3000 if batch_cap == 1 else 1900,
                            "sjf": 1700, "edf": 1500}[policy])
                with result.open("w", newline="") as fp:
                    writer = csv.DictWriter(fp, fieldnames=("request_id", "status",
                                                            "board_arrival_us", "batch_size"))
                    writer.writeheader()
                    for row in trace:
                        writer.writerow({"request_id": row["request_id"],
                                         "status": "OK",
                                         "batch_size": str(min(2, batch_cap)),
                                         "board_arrival_us": 1_000_000 + int(row["arrival_us"])})
                Path(flag("--summary")).write_text(json.dumps({
                    "source": "BOARD_UART_LIVE", "selected_policy": policy.upper(),
                    "configured_max_batch": batch_cap,
                    "experiment_mode": f"{policy.upper()}_B{batch_cap}",
                    "workload_sha256": "same pixels and trace for all policies",
                    "total_requests": len(trace), "error_count": 0,
                    "deadline_evaluable_count": len(trace),
                    "deadline_miss_count": len(trace) if latency > 2000 else 0,
                    "deadline_violation_pct_valid": 100 if latency > 2000 else 0,
                    "deadline_failure_pct_all_q": 100 if latency > 2000 else 0,
                    "error_rate_pct_all_q": 0,
                    "board_latency_mean_us": latency, "board_latency_p99_us": latency,
                    "throughput_completed_images_per_s": 25,
                }))
                return SimpleNamespace(returncode=0)

            with patch("run_campaign.subprocess.run", side_effect=fake_host_call):
                outcome = run_experiment(root / "traces" / "plan.json", images,
                                         labels, None, manifest, "fake-port", 1_000_000,
                                         5.0, ["fifo_b1", "fifo_b16", "sjf", "edf"],
                                         root / "board")
            self.assertEqual((outcome["board_runs"], outcome["invalid_runs"]),
                             (8, 0))
            with (root / "board" / "paired_differences.csv").open() as fp:
                paired = list(csv.DictReader(fp))
            self.assertEqual(len(paired), 10)
            self.assertEqual({row["comparison"] for row in paired},
                             {"FIFO_B16 - FIFO_B1", "SJF_B16 - FIFO_B1",
                              "EDF_B16 - FIFO_B1", "SJF_B16 - FIFO_B16",
                              "EDF_B16 - FIFO_B16"})
            self.assertTrue(all(float(row["miss_rate_delta_pp"]) == -100
                                for row in paired if row["comparison"].endswith("FIFO_B1")))
            self.assertTrue(all(float(row["miss_rate_delta_pp"]) == 0
                                for row in paired if row["comparison"].endswith("FIFO_B16")))
            with (root / "board" / "aggregate.csv").open() as fp:
                aggregate = list(csv.DictReader(fp))
            self.assertEqual(len(aggregate), 4)
            self.assertEqual({row["policy"] for row in aggregate},
                             {"FIFO_B1", "FIFO_B16", "SJF_B16", "EDF_B16"})
            self.assertTrue(all(row["valid_repetitions"] == "2"
                                for row in aggregate))


if __name__ == "__main__":
    unittest.main()

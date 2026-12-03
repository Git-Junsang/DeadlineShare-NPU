"""trace를 정책마다 한 번씩 보드(UART v4 실시간)에서 돌리고 비교표를 만든다.

workload 해시가 같고 보드 도착 시각이 맞는 실행만 비교하고 나머지는 INVALID로 남긴다.
"""

from __future__ import annotations

import argparse
import csv
import json
import math
import random
import statistics
import subprocess
import sys
from collections import defaultdict
from pathlib import Path

from compare_policies import compare_summaries
from make_workloads import peak_in_window


REQUEST_FRAME_BYTES = 22  # 헤더와 CRC 포함
RESULT_FRAME_BYTES = 50
# 실험 이름 -> (정책, B 상한). fifo는 fifo_b16과 같다
POLICY_CONFIGS = {
    "fifo_b1": ("fifo", 1), "fifo_b16": ("fifo", 16),
    "fifo": ("fifo", 16), "sjf": ("sjf", 16), "edf": ("edf", 16),
}


def trace_rows(path: Path) -> list[dict]:
    with path.open(newline="", encoding="utf-8-sig") as fp:
        rows = list(csv.DictReader(fp))
    if not rows or any(not {"request_id", "image_id", "arrival_us", "deadline_us"}
                       <= row.keys() for row in rows):
        raise ValueError(f"missing trace columns or requests in {path}")
    ids = [int(row["request_id"]) for row in rows]
    arrivals = [int(row["arrival_us"]) for row in rows]
    if len(set(ids)) != len(ids) or any(b < a for a, b in zip(arrivals, arrivals[1:])):
        raise ValueError(f"duplicate request ID or unsorted arrival times in {path}")
    return rows


def wire_check(trace: list[dict], baud: int) -> dict:
    """이 baud로 보낼 수 있는 부하인지 계산한다. 요청과 결과는 방향이 달라 따로 본다."""
    if baud <= 0:
        raise ValueError("baud must be positive")
    times = [int(row["arrival_us"]) for row in trace]
    min_request_us = REQUEST_FRAME_BYTES * 10_000_000 / baud
    sustained_result_limit = baud / (RESULT_FRAME_BYTES * 10)
    short_gaps = sum(b - a < min_request_us - 1e-9
                     for a, b in zip(times, times[1:]))
    planned_rate = ((len(times) - 1) * 1_000_000 / (times[-1] - times[0])
                    if len(times) > 1 and times[-1] > times[0] else None)
    return {"request_wire_time_us": round(min_request_us, 2),
            "result_wire_time_us": round(RESULT_FRAME_BYTES * 10_000_000 / baud, 2),
            "planned_short_gaps": short_gaps,
            "planned_peak_1ms": peak_in_window(times),
            "planned_peak_10ms": peak_in_window(times, 10_000),
            "planned_observed_rate_per_s": round(planned_rate, 3) if planned_rate else None,
            "sustained_result_limit_per_s": round(sustained_result_limit, 3),
            "output_rate_exceeded": bool(planned_rate and
                                         planned_rate > sustained_result_limit)}


def inspect_arrivals(trace: list[dict], result_rows: list[dict],
                     baud: int, tolerance_us: int) -> dict:
    """첫 도착을 0으로 놓고 보드 도착 시각을 trace와 비교한다."""
    if tolerance_us < 0:
        raise ValueError("arrival tolerance must be >= 0")
    wire = wire_check(trace, baud)
    expected = {int(row["request_id"]): int(row["arrival_us"]) for row in trace}
    observed = {}
    issues = []
    for row in result_rows:
        request_id = int(row["request_id"])
        if request_id not in expected or request_id in observed:
            raise ValueError(f"unknown or duplicate result request ID: {request_id}")
        if row["board_arrival_us"] != "":
            observed[request_id] = int(row["board_arrival_us"])
    if len(result_rows) != len(trace) or len(observed) != len(trace):
        issues.append("missing board arrival times or responses")
    if any(row["status"] != "OK" for row in result_rows):
        issues.append("board error or response timeout")
    if wire["planned_short_gaps"]:
        issues.append("planned bursts exceed UART request serialization")
    if wire["output_rate_exceeded"]:
        issues.append("planned mean rate exceeds UART RESULT link capacity")
    relative = {}
    drift = None
    actual_rate = None
    actual_peak = None
    actual_peak_10ms = None
    if len(observed) == len(expected) and expected:
        ordered = list(expected)
        first = observed[ordered[0]]
        relative = {rid: observed[rid] - first for rid in ordered}
        if any(relative[b] < relative[a] for a, b in zip(ordered, ordered[1:])):
            issues.append("board arrival order differs from request order")
        first_expected = expected[ordered[0]]
        drift = max(abs(relative[rid] - (expected[rid] - first_expected))
                    for rid in ordered)
        actual_peak = peak_in_window(list(relative.values()))
        actual_peak_10ms = peak_in_window(list(relative.values()), 10_000)
        span = relative[ordered[-1]] - relative[ordered[0]]
        actual_rate = ((len(ordered) - 1) * 1_000_000 / span if span > 0
                       else None)
        if drift > tolerance_us:
            issues.append("board arrivals drift from planned arrivals")
    return {**wire, "board_peak_1ms": actual_peak,
            "board_peak_10ms": actual_peak_10ms,
            "board_observed_rate_per_s": (round(actual_rate, 3)
                                          if actual_rate is not None else None),
            "max_relative_arrival_error_us": drift,
            "board_arrivals_recorded": len(observed),
            "arrival_verdict": "VALID" if not issues else "INVALID",
            "arrival_reasons": "; ".join(issues),
            "_relative_board_times": relative}


def same_arrivals_across_policies(quality_by_policy: dict[str, dict],
                                  tolerance_us: int) -> tuple[bool, int | None]:
    if len(quality_by_policy) < 2 or any(
            entry["arrival_verdict"] != "VALID" for entry in quality_by_policy.values()):
        return False, None
    vectors = [entry["_relative_board_times"] for entry in quality_by_policy.values()]
    if any(set(v) != set(vectors[0]) for v in vectors[1:]):
        return False, None
    spread = max(max(vector[rid] for vector in vectors) -
                 min(vector[rid] for vector in vectors) for rid in vectors[0])
    return spread <= tolerance_us, spread


def write_csv(path: Path, rows: list[dict], fields: tuple[str, ...] | None = None) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    if fields is None:
        fields = tuple(dict.fromkeys(key for row in rows for key in row))
    with path.open("w", newline="", encoding="utf-8") as fp:
        writer = csv.DictWriter(fp, fieldnames=fields)
        writer.writeheader()
        writer.writerows(rows)


def make_aggregate(run_records: list[dict]) -> list[dict]:
    """VALID 실행만 seed별로 모아 평균과 표준편차를 낸다."""
    grouped: dict[tuple, list] = defaultdict(list)
    for record in run_records:
        if record["comparison_verdict"] != "VALID":
            continue
        key = (record["pattern"], record["target_rate_per_s"],
               record["deadline_mode"], record["policy"])
        grouped[key].append(record)
    result = []
    for (pattern, rate, mode, policy), entries in sorted(grouped.items()):
        summaries = [entry["summary"] for entry in entries]
        total = sum(s["total_requests"] for s in summaries)
        evaluable = sum(s["deadline_evaluable_count"] for s in summaries)
        misses = sum(s["deadline_miss_count"] for s in summaries)
        failures = sum(s["deadline_miss_count"] + s["error_count"] for s in summaries)
        latency = [entry["summary"]["board_latency_mean_us"] for entry in entries]
        valid_pcts = [s["deadline_violation_pct_valid"] for s in summaries]
        result.append({
            "pattern": pattern, "target_rate_per_s": rate, "deadline_mode": mode,
            "policy": policy, "valid_repetitions": len(entries),
            "configured_max_batch": entries[0]["configured_max_batch"],
            "requests": total, "deadline_miss_count": misses,
            "deadline_violation_pct_valid": (round(100 * misses / evaluable, 2)
                                             if evaluable else ""),
            "deadline_failure_pct_all_q": round(100 * failures / total, 2),
            "miss_rate_std_pct_across_seeds": (round(statistics.stdev(valid_pcts), 3)
                                               if len(valid_pcts) > 1 else ""),
            "board_latency_mean_us": round(statistics.mean(latency), 3),
            "board_latency_p99_us_per_seed": ";".join(
                str(s["board_latency_p99_us"]) for s in summaries),
            "mean_B_across_results": round(statistics.mean(
                entry["mean_B"] for entry in entries), 3),
            "board_rate_mean_per_s": round(statistics.mean(
                entry["board_observed_rate_per_s"] for entry in entries), 3),
        })
    return result


def run_experiment(plan_path: Path, images: Path, labels: Path,
                   sw_pred: Path | None, preload_manifest: Path | None,
                   port: str | None, baud: int, timeout: float,
                   policies: list[str], out_dir: Path,
                   tolerance_us: int = 2000, dry_run: bool = False) -> dict:
    plan = json.loads(plan_path.read_text(encoding="utf-8"))
    if plan.get("format") != "host-uart-v4-workload-plan-1":
        raise ValueError("unsupported workload plan")
    if not images.is_file() or images.stat().st_size != plan["image_count"] * 784:
        raise ValueError("images.bin size differs from the generated workload plan")
    if not labels.is_file() or baud <= 0 or timeout <= 0:
        raise ValueError("labels.csv, positive baud and timeout are required")
    if not policies or any(policy not in POLICY_CONFIGS for policy in policies):
        raise ValueError("policies must be selected from fifo_b1,fifo_b16,sjf,edf")
    configurations = [POLICY_CONFIGS[policy] for policy in policies]
    if len(configurations) != len(set(configurations)):
        raise ValueError("duplicate experiment configuration (fifo is fifo_b16)")
    if not dry_run and (not port or preload_manifest is None or
                        not preload_manifest.is_file()):
        raise ValueError("real board runs require --port and --manifest")
    if tolerance_us < 0:
        raise ValueError("arrival tolerance must be >= 0")
    out_dir.mkdir(parents=True, exist_ok=True)
    runs = []
    pairs = []
    planning = []
    for scenario in plan["scenarios"]:
        trace_file = plan_path.parent / scenario["trace"]
        trace = trace_rows(trace_file)
        if len(trace) != scenario["request_count"]:
            raise ValueError(f"request count changed since plan creation: {trace_file}")
        link = wire_check(trace, baud)
        planning.append({**scenario, **link})
        print(f"{scenario['trace']}: planned_peak_1ms={link['planned_peak_1ms']} "
              f"planned_peak_10ms={link['planned_peak_10ms']} "
              f"short_gaps={link['planned_short_gaps']} "
              f"planned_rate={link['planned_observed_rate_per_s']} requests/s "
              f"RESULT_limit={link['sustained_result_limit_per_s']} requests/s")
        if dry_run:
            continue
        # 실행 순서의 영향을 줄이려고 trace마다 정책 순서를 섞는다
        execution_order = policies[:]
        random.Random(f"{scenario['seed']}:{scenario['trace']}").shuffle(execution_order)
        case = out_dir / scenario["trace"].removesuffix(".csv")
        case.mkdir(parents=True, exist_ok=True)
        quality = {}
        summaries = {}
        case_runs = []
        for policy in execution_order:
            scheduler, batch_cap = POLICY_CONFIGS[policy]
            experiment_mode = f"{scheduler.upper()}_B{batch_cap}"
            result_csv = case / f"{policy}_results.csv"
            summary_json = case / f"{policy}_summary.json"
            cmd = [sys.executable, str(Path(__file__).with_name("host_demo.py")),
                   "--transport", "uart-live", "--policy", scheduler,
                   "--max-batch", str(batch_cap),
                   "--port", port, "--baud", str(baud), "--timeout", str(timeout),
                   "--manifest", str(preload_manifest.resolve()),
                   "--images", str(images.resolve()), "--labels", str(labels.resolve()),
                   "--trace", str(trace_file.resolve()), "--out", str(result_csv.resolve()),
                   "--summary", str(summary_json.resolve())]
            if sw_pred:
                cmd.extend(("--sw-pred", str(sw_pred.resolve())))
            print(f"  Running {experiment_mode} on the same trace")
            with (case / f"{policy}_console.log").open("w", encoding="utf-8") as fp:
                proc = subprocess.run(cmd, stdout=fp, stderr=subprocess.STDOUT,
                                      check=False)
            if proc.returncode:
                raise RuntimeError(f"board run failed: see {case / f'{policy}_console.log'}")
            summary = json.loads(summary_json.read_text(encoding="utf-8"))
            if (summary["source"] != "BOARD_UART_LIVE" or
                    summary["selected_policy"] != scheduler.upper() or
                    summary.get("configured_max_batch", batch_cap) != batch_cap or
                    summary.get("experiment_mode", experiment_mode) != experiment_mode):
                raise ValueError("policy, batch cap, or result source differs from the requested board run")
            with result_csv.open(newline="", encoding="utf-8") as fp:
                results = list(csv.DictReader(fp))
            checked = inspect_arrivals(trace, results, baud, tolerance_us)
            b_values = [int(row["batch_size"]) for row in results if row["batch_size"] != ""]
            record = {"pattern": scenario["pattern"],
                      "target_rate_per_s": scenario["target_rate_per_s"],
                      "deadline_mode": scenario["deadline_mode"],
                      "seed": scenario["seed"], "policy": experiment_mode,
                      "configured_max_batch": batch_cap,
                      "trace": scenario["trace"], "result_csv": str(result_csv),
                      "summary_json": str(summary_json), "summary": summary,
                      "mean_B": (statistics.mean(b_values) if b_values else None),
                      **{k: v for k, v in checked.items() if not k.startswith("_")}}
            case_runs.append(record)
            quality[policy] = checked
            summaries[policy] = summary
        # 픽셀까지 포함한 workload 해시가 같아야 한다
        compare_summaries(list(summaries.values())) if len(summaries) >= 2 else None
        comparable, spread = same_arrivals_across_policies(quality, tolerance_us)
        for record in case_runs:
            record["comparison_verdict"] = "VALID" if comparable else "INVALID"
            record["max_cross_policy_arrival_spread_us"] = spread
            if not comparable:
                record["comparison_reason"] = (record["arrival_reasons"] or
                                               "board arrival patterns differ between policies")
            else:
                record["comparison_reason"] = ""
            runs.append(record)
        if comparable:
            for baseline_name in ("fifo_b1", "fifo_b16", "fifo"):
                if baseline_name not in summaries:
                    continue
                baseline = summaries[baseline_name]
                base_mode = "FIFO_B1" if baseline_name == "fifo_b1" else "FIFO_B16"
                for policy in policies:
                    if policy == baseline_name or (baseline_name != "fifo_b1" and
                                                   policy == "fifo_b1"):
                        continue  # FIFO끼리는 한 번만
                    other = summaries[policy]
                    other_scheduler, other_cap = POLICY_CONFIGS[policy]
                    pairs.append({"pattern": scenario["pattern"],
                                  "target_rate_per_s": scenario["target_rate_per_s"],
                                  "deadline_mode": scenario["deadline_mode"],
                                  "seed": scenario["seed"],
                                  "comparison": (f"{other_scheduler.upper()}_B{other_cap}"
                                                 f" - {base_mode}"),
                                  "miss_rate_delta_pp": round(
                                      other["deadline_violation_pct_valid"] -
                                      baseline["deadline_violation_pct_valid"], 3),
                                  "failure_rate_delta_pp": round(
                                      other["deadline_failure_pct_all_q"] -
                                      baseline["deadline_failure_pct_all_q"], 3)})
        else:
            print(f"  INCOMPARABLE arrivals: {scenario['trace']} "
                  f"(max between-policy spread={spread} us)")
    write_csv(out_dir / "plan_link_check.csv", planning)
    if dry_run:
        return {"mode": "PLAN_ONLY", "scenarios": len(planning), "board_runs": 0}
    export_runs = [{key: val for key, val in record.items() if key != "summary"}
                   | {f"summary_{key}": record["summary"].get(key)
                      for key in ("deadline_miss_count", "deadline_violation_pct_valid",
                                  "deadline_failure_pct_all_q", "error_rate_pct_all_q",
                                  "board_latency_mean_us", "board_latency_p99_us",
                                  "throughput_completed_images_per_s")}
                   for record in runs]
    write_csv(out_dir / "runs.csv", export_runs)
    write_csv(out_dir / "paired_differences.csv", pairs,
              ("pattern", "target_rate_per_s", "deadline_mode", "seed",
               "comparison", "miss_rate_delta_pp", "failure_rate_delta_pp"))
    write_csv(out_dir / "aggregate.csv", make_aggregate(runs),
              ("pattern", "target_rate_per_s", "deadline_mode", "policy",
               "configured_max_batch", "valid_repetitions", "requests", "deadline_miss_count",
               "deadline_violation_pct_valid", "deadline_failure_pct_all_q",
               "miss_rate_std_pct_across_seeds", "board_latency_mean_us",
               "board_latency_p99_us_per_seed", "mean_B_across_results",
               "board_rate_mean_per_s"))
    campaign = {"mode": "BOARD_UART_LIVE", "scenarios": len(planning),
                "board_runs": len(runs), "comparable_cases": len(pairs),
                "invalid_runs": sum(r["comparison_verdict"] != "VALID" for r in runs),
                "note": "Only VALID repeated board runs enter aggregate.csv and paired_differences.csv. "
                        "SET_POLICY now sends policy+max_batch; firmware must enforce the cap. "
                        "Multi-model requests remain unsupported."}
    (out_dir / "campaign_summary.json").write_text(json.dumps(
        campaign, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    return campaign


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--plan", type=Path, required=True)
    parser.add_argument("--images", type=Path, required=True)
    parser.add_argument("--labels", type=Path, required=True)
    parser.add_argument("--sw-pred", type=Path)
    parser.add_argument("--manifest", type=Path, help="successful board_preload.py manifest")
    parser.add_argument("--port", help="FPGA serial port; required for real board")
    parser.add_argument("--baud", type=int, default=115200)
    parser.add_argument("--timeout", type=float, default=5.0)
    parser.add_argument("--policies", default="fifo_b1,fifo_b16,sjf,edf",
                        help="fifo_b1,fifo_b16,sjf,edf (fifo aliases fifo_b16)")
    parser.add_argument("--out-dir", type=Path, required=True)
    parser.add_argument("--arrival-tolerance-us", type=int, default=2000)
    parser.add_argument("--dry-run", action="store_true",
                        help="validate UART feasibility, do not contact board or compare policies")
    args = parser.parse_args()
    try:
        status = run_experiment(args.plan, args.images, args.labels,
                                args.sw_pred, args.manifest, args.port, args.baud,
                                args.timeout, [p.strip() for p in args.policies.split(",")],
                                args.out_dir, args.arrival_tolerance_us, args.dry_run)
    except (ValueError, OSError, RuntimeError) as exc:
        parser.error(str(exc))
    print(json.dumps(status, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()

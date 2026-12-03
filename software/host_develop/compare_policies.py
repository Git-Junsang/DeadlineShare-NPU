"""같은 trace로 실행한 정책별 summary.json을 표 하나로 모은다."""

from __future__ import annotations

import argparse
import csv
import json
from pathlib import Path


def compare_summaries(summaries: list[dict]) -> list[dict]:
    if len(summaries) < 2:
        raise ValueError("provide at least two policy run summaries")
    sources = {entry["source"] for entry in summaries}
    if len(sources) != 1 or not sources <= {"BOARD_UART_DRAFT", "BOARD_UART_LIVE"}:
        raise ValueError("policy performance comparison requires actual board runs, "
                         "not mock outputs or mixed sources")
    workloads = {entry["workload_sha256"] for entry in summaries}
    if len(workloads) != 1:
        raise ValueError("policy runs used different images, labels, arrivals, or D")
    modes = [entry.get("experiment_mode", entry["selected_policy"])
             for entry in summaries]
    if len(modes) != len(set(modes)):
        raise ValueError("there is more than one run for the same policy and batch cap")
    keys = (
        "experiment_mode", "selected_policy", "configured_max_batch",
        "total_requests", "completed_count",
        "accuracy_pct_all_q", "accuracy_pct_valid_labeled",
        "deadline_miss_count", "deadline_violation_pct_valid",
        "deadline_failure_pct_all_q", "error_rate_pct_all_q",
        "board_latency_mean_us", "board_latency_p99_us",
        "queue_wait_mean_us", "throughput_completed_images_per_s",
        "host_submit_lag_mean_us", "host_submit_lag_max_us",
        "estimated_logical_weight_bytes_per_image_mean",
        "measured_ddr_weight_bytes",
    )
    return [{**{key: entry.get(key) for key in keys},
             "experiment_mode": entry.get("experiment_mode", entry["selected_policy"])}
            for entry in sorted(summaries,
                                key=lambda s: ({"FIFO": 0, "SJF": 1,
                                                "EDF": 2}.get(s["selected_policy"], 3),
                                               s.get("configured_max_batch", 0)))]


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("summaries", nargs="+", type=Path,
                        help="summary.json files from runs with identical traces")
    parser.add_argument("--out", type=Path, default=Path("comparison.csv"))
    args = parser.parse_args()
    summaries = [json.loads(path.read_text(encoding="utf-8"))
                 for path in args.summaries]
    try:
        rows = compare_summaries(summaries)
    except ValueError as exc:
        parser.error(str(exc))
    args.out.parent.mkdir(parents=True, exist_ok=True)
    with args.out.open("w", newline="", encoding="utf-8") as fp:
        writer = csv.DictWriter(fp, fieldnames=rows[0].keys())
        writer.writeheader()
        writer.writerows(rows)
    for row in rows:
        print(f"{row['experiment_mode']}: "
              f"accuracy={row['accuracy_pct_all_q']}%, "
              f"deadline_miss={row['deadline_violation_pct_valid']}%, "
              f"error={row['error_rate_pct_all_q']}%, "
              f"board_p99={row['board_latency_p99_us']} us")
    print(f"Saved policy comparison to {args.out}")


if __name__ == "__main__":
    main()

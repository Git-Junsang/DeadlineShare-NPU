"""요청별 결과로 실행 하나의 통계를 낸다."""

from __future__ import annotations

from collections import Counter
from math import ceil


# M_big 논리 가중치 784*2048 + 2048*512 + 512*10 B. DDR 패딩은 뺀 값
LOGICAL_MODEL_WEIGHT_BYTES = 2_659_328


def _percent(numerator: int, denominator: int) -> float | None:
    return round(numerator * 100.0 / denominator, 2) if denominator else None


def _mean(values: list[int | float]) -> float | None:
    return round(sum(values) / len(values), 3) if values else None


def _p99(values: list[int | float]) -> float | None:
    """nearest-rank p99. 표본이 100개 미만이면 최댓값과 같다."""
    return float(sorted(values)[ceil(0.99 * len(values)) - 1]) if values else None


def summarize_results(rows: list[dict], source: str,
                      workload_sha256: str) -> dict:
    """요청 q건의 통계. 오류와 데드라인 위반은 따로 센다.

    accuracy_pct_all_q: 모든 요청에 정답이 있을 때만 내고 오류는 오답으로 친다
    deadline_violation_pct_valid: 시각이 유효한 정상 완료 건만, failure는 오류까지 포함
    """
    if not rows:
        raise ValueError("empty result list")
    q = len(rows)
    policies = {str(row["selected_policy"]) for row in rows}
    if len(policies) != 1:
        raise ValueError("one run must select exactly one policy")
    batch_caps = {int(row.get("configured_max_batch", 16)) for row in rows}
    modes = {str(row.get("experiment_mode", f"{row['selected_policy']}_B{row.get('configured_max_batch', 16)}"))
             for row in rows}
    if len(batch_caps) != 1 or len(modes) != 1:
        raise ValueError("one run must use one batch cap and one experiment mode")
    successful = [row for row in rows if row["status"] in ("OK", "SIMULATED")]
    errors = [row for row in rows if row["status"] not in ("OK", "SIMULATED")]
    labeled = [row for row in rows if row["actual_digit"] != ""]
    valid_labeled = [row for row in successful if row["actual_digit"] != ""]
    correct = sum(row["correct"] == 1 for row in valid_labeled)
    on_time_correct = sum(row["correct_on_time"] == 1 for row in valid_labeled)
    timed = [row for row in successful if row["deadline_met"] != ""]
    misses = sum(row["deadline_violation"] == 1 for row in timed)
    latencies = [row["latency_us"] for row in timed]
    processing = [row["processing_us"] for row in timed]
    waits = [row["queue_wait_us"] for row in timed]
    send_lags = [row.get("host_submit_lag_us", "") for row in rows]
    send_lags = [lag for lag in send_lags if lag != ""]
    references = [row for row in successful if row["reference_match"] != ""]
    batch_per_image = Counter(str(row["batch_size"]) for row in successful
                              if row["batch_size"] != "")
    unique_batches: dict[int, int] = {}
    for row in successful:
        if row["batch_id"] == "" or row["batch_size"] == "":
            continue
        batch_id, batch_size = int(row["batch_id"]), int(row["batch_size"])
        if batch_id in unique_batches and unique_batches[batch_id] != batch_size:
            raise ValueError(f"inconsistent size reported for batch ID {batch_id}")
        unique_batches[batch_id] = batch_size
    batches_by_size = Counter(str(size) for size in unique_batches.values())
    weights = [row["estimated_logical_weight_bytes"] for row in successful
               if row["estimated_logical_weight_bytes"] != ""]
    end_us = max((row["board_completion_us"] for row in successful
                  if row["board_completion_us"] != ""), default=None)
    first_arrival_us = min((row["board_arrival_us"] for row in successful
                            if row["board_arrival_us"] != ""), default=None)
    # 처리량은 모든 요청이 성공했을 때만 낸다
    if source == "BOARD_UART_LIVE":
        # 보드 시각은 부팅 기준이라 첫 도착을 뺀다
        duration_us = (end_us - first_arrival_us if end_us is not None and
                       first_arrival_us is not None else None)
    else:
        duration_us = end_us
    throughput = (round(q * 1_000_000 / duration_us, 3)
                  if len(successful) == q and duration_us and duration_us > 0
                  else None)
    return {
        "source": source,
        "selected_policy": policies.pop(),
        "configured_max_batch": batch_caps.pop(),
        "experiment_mode": modes.pop(),
        "workload_sha256": workload_sha256,
        "total_requests": q,
        "completed_count": len(successful),
        "error_count": len(errors),
        "timeout_count": sum(row["status"] == "TIMEOUT" for row in errors),
        "status_counts": dict(sorted(Counter(row["status"] for row in rows).items())),
        "error_rate_pct_all_q": _percent(len(errors), q),
        "labeled_count": len(labeled),
        "label_coverage_pct_all_q": _percent(len(labeled), q),
        "correct_count": correct,
        "accuracy_pct_all_q": (_percent(correct, q) if len(labeled) == q
                               else None),
        "accuracy_pct_valid_labeled": _percent(correct, len(valid_labeled)),
        "reference_match_pct_valid": _percent(
            sum(row["reference_match"] == 1 for row in references),
            len(references)),
        "on_time_correct_count": on_time_correct,
        "on_time_correct_pct_all_q": (
            _percent(on_time_correct, q) if len(labeled) == q else None),
        "deadline_evaluable_count": len(timed),
        "deadline_miss_count": misses,
        "deadline_violation_pct_valid": _percent(misses, len(timed)),
        "deadline_failure_pct_all_q": _percent(misses + len(errors), q),
        "board_latency_mean_us": _mean(latencies),
        "board_latency_p99_us": _p99(latencies),
        "board_latency_max_us": max(latencies) if latencies else None,
        "processing_mean_us": _mean(processing),
        "queue_wait_mean_us": _mean(waits),
        "host_submit_lag_mean_us": _mean(send_lags),
        "host_submit_lag_max_us": max(send_lags) if send_lags else None,
        "throughput_completed_images_per_s": throughput,
        "images_by_batch_size": dict(sorted(batch_per_image.items(),
                                             key=lambda item: int(item[0]))),
        "observed_batches_by_size": dict(sorted(batches_by_size.items(),
                                                key=lambda item: int(item[0]))),
        "estimated_logical_weight_bytes_per_image_mean": _mean(weights),
        "estimated_logical_weight_bytes_total_for_success": (
            round(sum(weights), 3) if weights else None),
        "measured_ddr_weight_bytes": None,
        "host_arrival_to_receipt_mean_us": None,
        "metric_note": (
            "board_latency measures arrival-to-board-completion, not arrival-"
            "to-PC-receipt; boards and PCs have unsynchronized clocks. "
            "weight bytes are theoretical M_big 2659328/B, not measured DDR. "
            "Mock policy selection changes labels only, never scheduling."
            if source == "MOCK" else
            "board_latency measures arrival-to-board-completion, not arrival-"
            "to-PC-receipt; boards and PCs have unsynchronized clocks. "
            "weight bytes are theoretical M_big 2659328/B, not measured DDR. "
            "Live throughput uses first board arrival to last board completion."
            if source == "BOARD_UART_LIVE" else
            "board_latency measures arrival-to-board-completion, not arrival-"
            "to-PC-receipt; boards and PCs have unsynchronized clocks. "
            "weight bytes are theoretical M_big 2659328/B, not measured DDR."
        ),
    }

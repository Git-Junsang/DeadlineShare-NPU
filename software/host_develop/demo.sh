#!/bin/bash
# demo.sh - 보드 상태, 실시간 10장, 같은 기록 3,000건 재생(FIFO B<=16과 Dynamic Batch EDF)
# 비트스트림을 굽고 board_preload.py를 마친 뒤 실행한다 (다시 굽거나 전원을 끄면 다시 적재)
#   UART_PORT=/dev/serial/by-id/<CP2102> bash demo.sh
# 다른 파일로 적재했으면 IMAGES, MANIFEST, DATA를 지정한다
set -euo pipefail
cd "$(dirname "$0")"
P=${UART_PORT:?set UART_PORT}
DATA=${DATA:-../data/host}
IMAGES=${IMAGES:-$DATA/images.bin}
MANIFEST=${MANIFEST:-preload_manifest.json}
OUT=${OUT:-demo_out}
mkdir -p "$OUT"

echo "== 1. board"
python3 board_info.py --port "$P" | head -1

echo "== 2. live: 10 requests, 5 ms apart, deadline 5 ms, EDF"
{ echo request_id,image_id,arrival_us,deadline_us
  for i in $(seq 0 9); do echo "$((i + 1)),$i,$((i * 5000)),5000"; done; } > "$OUT/live.csv"
python3 host_demo.py --transport uart-live --policy edf --port "$P" --manifest "$MANIFEST" \
  --images "$IMAGES" --labels "$DATA/labels.csv" --sw-pred "$DATA/sw_pred.csv" \
  --trace "$OUT/live.csv" --out "$OUT/live_result.csv" --summary "$OUT/live_summary.json" \
  | sed -E 's/ policy=.* class=/ class=/; s/ completion=.* deadline_violation=/ miss=/'

echo "== 3. replay: poisson 1,750 req/s, 3,000 requests, D 5 ms (board timer)"
python3 make_workloads.py --images "$IMAGES" --out-dir "$OUT/wl" --rates 1750 --seeds 1 --count 3000 \
  --patterns poisson --deadline-modes fixed > /dev/null
python3 host_replay.py --trace "$OUT/wl/poisson_rate1750_seed1_fixed.csv" --images "$IMAGES" \
  --labels "$DATA/labels.csv" --sw-pred "$DATA/sw_pred.csv" --manifest "$MANIFEST" --port "$P" \
  --policies fifo_b16,edf_dynamic --out-dir "$OUT/replay" | grep -E '^\[' || true
python3 - "$OUT/replay" <<'EOF'
import json, sys
for m in ("fifo_b16", "edf_dynamic"):
    s = json.load(open(f"{sys.argv[1]}/{m}_summary.json"))
    print(f"{m:12s} deadline miss {s['deadline_miss_pct_valid']:6}%  p99 {s['latency_p99_us']:>9,} us  "
          f"weight/image {s['measured_weight_bytes_per_image']:>11,.0f} B  ({s['arrival_fidelity']})")
EOF

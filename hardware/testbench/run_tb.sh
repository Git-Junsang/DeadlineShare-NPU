#!/bin/bash
# 하드웨어 단위 시험 (xsim). 아무 폴더에서나 실행해도 된다
#   bash hardware/testbench/run_tb.sh                 # 5종 전부
#   bash hardware/testbench/run_tb.sh wbuf_ring abuf  # 고른 것만
#   bash hardware/testbench/run_tb.sh mac_trial       # mac 파이프라인 시험
# 결과: hardware/sim/build_unit/<이름>/
# xvlog, xelab, xsim은 /usr/local/bin 래퍼를 쓴다 (settings64.sh를 source하지 않는다)
set -u
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="$ROOT/hardware/sim/build_unit"
# 프로젝트 경로에 공백이 있어 build_unit/<이름>/ 기준 상대 경로를 쓴다
SRC="../../../src"
TB="../../../testbench"

declare -A FILES=(
  [mac]="$SRC/mul.v $SRC/mac.v $SRC/qaunt.v $TB/tb_mac.v"
  [argmax10]="$SRC/argmax10.v $TB/tb_argmax10.v"
  [fc_engine]="$SRC/mul.v $SRC/mac.v $SRC/qaunt.v $SRC/argmax10.v $SRC/mac_fsm.v $TB/tb_fc_engine.v"
  [wbuf_ring]="$SRC/bias_table.v $SRC/wbuf_ring.v $TB/tb_wbuf_ring.v"
  [abuf]="$SRC/abuf.v $TB/tb_abuf.v"
  [mac_trial]="$SRC/mul.v $SRC/mac.v ../../buffer_exp/rtl/mac_pipe_trial.v ../../buffer_exp/tb/tb_mac_trial.v"
)
declare -A TOP=(
  [mac]=tb_mac_quant [argmax10]=tb_argmax10 [fc_engine]=tb_fc_engine_stream
  [wbuf_ring]=tb_wbuf_ring [abuf]=tb_abuf [mac_trial]=tb_mac_trial
)

status=0
for t in ${@:-mac argmax10 fc_engine wbuf_ring abuf}; do
  d="$OUT/$t"; mkdir -p "$d"; cd "$d" || exit 1
  top=${TOP[$t]}
  # shellcheck disable=SC2086
  if xvlog ${FILES[$t]} > xvlog.log 2>&1 && \
     xelab "$top" -s "$top" > xelab.log 2>&1 && \
     xsim "$top" -R > xsim.log 2>&1; then
    line=$(grep -aE "^SUMMARY|PASS|FAIL" xsim.log | tail -1)
  else
    line="build/run failed (see $d)"
  fi
  echo "[$t] $line"
  grep -q "PASS" <<< "$line" && ! grep -q "FAIL" <<< "$line" || status=1
done
exit $status

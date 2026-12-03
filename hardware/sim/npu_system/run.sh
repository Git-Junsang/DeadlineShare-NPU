#!/bin/bash
# npu_top 시스템 시험 (xsim): CSR -> NPU -> AXI -> DDR 모델, M_big 가중치와 MNIST 이미지
#   bash hardware/sim/npu_system/run.sh                     # SET=0 기능 시험
#   bash hardware/sim/npu_system/run.sh 1 4 6466 780 26 20  # SET=1 시간 측정: N RATE REFP REFL LAT
# $readmemh가 루트 기준 상대 경로라 루트에서 xsim을 돌린다
# 로그는 build/에 남기고, 새로 생긴 루트의 xsim 임시 파일은 끝나고 지운다
set -u
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
cd "$ROOT" || exit 1
D=hardware/sim/npu_system
mkdir -p $D/build
PRE=$(ls -A)
SET=${1:-0}; N=${2:-16}; RATE=${3:-10000}; REFP=${4:-0}; REFL=${5:-0}; LAT=${6:-20}
[ -f $D/data/images_tb.hex ] || python3 $D/gen_data.py
S=hardware/src
SRC="$S/mul.v $S/mac.v $S/qaunt.v $S/argmax10.v $S/mac_fsm.v $S/bias_table.v $S/wbuf_ring.v \
     $S/wbuf_fc_adapter.v $S/abuf.v $S/npu_axi_rd.v $S/npu_wdma.v $S/npu_idma.v $S/npu_core.v \
     $S/npu_top.v hardware/testbench/axi_ddr_model.v hardware/testbench/tb_npu_system.v"
TAG=set${SET}_N${N}_r${RATE}_lat${LAT}
# shellcheck disable=SC2086
xvlog --log $D/build/xvlog.log $SRC > /dev/null && \
xelab tb_npu_system -s tb_npu_system --log $D/build/xelab.log > /dev/null && \
xsim tb_npu_system -R --log $D/build/$TAG.log -testplusarg SET=$SET -testplusarg N=$N \
     -testplusarg RATE=$RATE -testplusarg REFP=$REFP -testplusarg REFL=$REFL \
     -testplusarg LAT=$LAT > /dev/null
grep -aE "^(BATCH|STATUS|RESULTS|SUMMARY|MISMATCH|ERROR)" $D/build/$TAG.log
for f in xsim.dir xvlog.pb xelab.pb xsim*.jou xsim*.backup.* webtalk*.jou webtalk*.log; do
  [ -e "$f" ] && ! grep -qxF "$f" <<< "$PRE" && rm -rf -- "$f"
done
grep -aq "SUMMARY tb_npu_system PASS" $D/build/$TAG.log

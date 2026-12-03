#!/bin/bash
# 버퍼 통합 시험 (xsim): DDR 모델 -> wbuf_ring -> 엔진 -> abuf, M_big 가중치
#   bash hardware/sim/buffer_exp/scripts/func_xsim.sh
# $readmemh가 루트 기준 상대 경로라 루트에서 xsim을 돌린다. 로그: build/xsim_func/
set -u
ROOT="$(cd "$(dirname "$0")/../../../.." && pwd)"
cd "$ROOT" || exit 1
E=hardware/sim/buffer_exp
L=$E/build/xsim_func
mkdir -p "$L"
# 끝나고 임시 파일을 지울 때 원래 있던 파일은 남긴다
PRE=$(ls -A)

SRC="hardware/src/mul.v hardware/src/mac.v hardware/src/qaunt.v hardware/src/argmax10.v \
     hardware/src/mac_fsm.v hardware/src/bias_table.v hardware/src/wbuf_ring.v \
     hardware/src/abuf.v hardware/src/wbuf_fc_adapter.v $E/rtl/fc_engine_pipe.v \
     $E/tb/ddr_model.v $E/tb/wdma_model.v $E/tb/tb_buf_sys.v"
# shellcheck disable=SC2086
xvlog --log $L/xvlog.log $SRC > /dev/null || { echo "xvlog failed"; exit 1; }
xelab tb_buf_sys -s func --log $L/xelab.log > /dev/null || { echo "xelab failed"; exit 1; }

read -r S0 S1 S2 < $E/data/shifts.txt
out=$L/functional.txt
: > "$out"
status=0
#        N  B  NB XPF LAT
CFGS=("1  1  1  0  20" "2  1  1  0  20" "4  2  1  0  20" "2  3  1  0  20" "16 16 1  0  20"
      "2  4  3  1  20" "16 8  3  1  100" "1  5  2  1  100" "3  16 2  0  60")
for c in "${CFGS[@]}"; do
  set -- $c
  xsim func -R --log $L/run.log -testplusarg N=$1 -testplusarg B=$2 -testplusarg NB=$3 \
       -testplusarg XPF=$4 -testplusarg LAT=$5 -testplusarg SH0=$S0 -testplusarg SH1=$S1 \
       -testplusarg SH2=$S2 -testplusarg DUMP=$L/dump.txt > /dev/null
  ld=$(grep -oE "LOADER stall_cycles=[0-9]+" $L/run.log)
  ring=$(grep -oE "RING err=[01]+" $L/run.log)
  r=$(python3 $E/scripts/gen_ref.py check $L/dump.txt $2 $3) || status=1
  grep -q "RING err=00" <<< "$ring" || status=1
  echo "eng=1 N=$1 B=$2 NB=$3 XPF=$4 LAT=$5 | $r | $ld | $ring" | tee -a "$out"
done

for f in xsim.dir xvlog.pb xelab.pb xsim*.jou xsim*.backup.* webtalk*.jou webtalk*.log; do
  [ -e "$f" ] && ! grep -qxF "$f" <<< "$PRE" && rm -rf -- "$f"
done
exit $status

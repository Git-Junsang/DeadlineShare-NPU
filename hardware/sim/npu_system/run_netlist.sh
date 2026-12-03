#!/bin/bash
# 합성한 npu_top 넷리스트로 시스템 시험 (SET=2: B=1, 5에서 class와 logit 검사)
# RTL 시험을 통과해도 합성 결과가 다를 수 있어 보드에 올리기 전에 돌린다
#   bash hardware/sim/npu_system/run_netlist.sh      # 합성 약 5분 + 시뮬레이션
set -u
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
cd "$ROOT" || exit 1
D=hardware/sim/npu_system
mkdir -p $D/build
PRE=$(ls -A)
[ -f $D/data/images_tb.hex ] || python3 $D/gen_data.py
vivado -mode batch -nojournal -log $D/build/synth_netlist.log -source $D/synth_netlist.tcl > /dev/null 2>&1 \
  || { echo "synthesis failed (see $D/build/synth_netlist.log)"; exit 1; }
grep -E "Synth 8-3848|does not have driver|multi-driven" $D/build/synth_netlist.log | head
GLBL=$(dirname "$(readlink -f "$(command -v xvlog)" 2>/dev/null || command -v xvlog)")/../data/verilog/src/glbl.v
[ -f "$GLBL" ] || GLBL=/tools/Xilinx/2026.1/Vivado/data/verilog/src/glbl.v
xvlog --log $D/build/xvlog_net.log -d NETLIST "$GLBL" $D/build/npu_top_funcsim.v \
      hardware/testbench/axi_ddr_model.v hardware/testbench/tb_npu_system.v > /dev/null && \
xelab -L unisims_ver tb_npu_system glbl -s tb_npu_net --log $D/build/xelab_net.log > /dev/null && \
xsim tb_npu_net -R --log $D/build/netlist.log -testplusarg SET=2 > /dev/null
grep -aE "^(BATCH|STATUS|RESULTS|SUMMARY|ERROR)" $D/build/netlist.log
for f in xsim.dir xvlog.pb xelab.pb xsim*.jou xsim*.backup.* webtalk*.jou webtalk*.log .Xil; do
  [ -e "$f" ] && ! grep -qxF "$f" <<< "$PRE" && rm -rf -- "$f"
done
grep -aq "SUMMARY tb_npu_system PASS" $D/build/netlist.log

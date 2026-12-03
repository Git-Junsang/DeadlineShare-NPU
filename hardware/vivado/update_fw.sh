#!/bin/bash
# 펌웨어만 바꿨을 때 비트스트림의 LMB 초기값만 교체한다
#   make -C software/firmware_develop mb && bash hardware/vivado/update_fw.sh
set -eu
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
O="$ROOT/hardware/vivado/out"
updatemem -force -meminfo "$O/system.mmi" -data "$ROOT/software/firmware_develop/build/fw.elf" \
          -proc system_i/microblaze_0 -bit "$O/system.bit" -out "$O/system_fw.bit"
cp "$ROOT/software/firmware_develop/build/fw.elf" "$O/fw.elf"
echo "새 비트스트림: $O/system_fw.bit  (program.tcl에 경로를 넘긴다)"

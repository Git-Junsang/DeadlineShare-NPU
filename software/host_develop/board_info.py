"""보드 상태와 T_exec 보정 표를 읽는다 (UART v4 INFO 0x11 -> 0x12).

T_exec는 CHECK_READY 때 보드가 잰 값이다. 보드 상태는 바꾸지 않는다.
"""
# python board_info.py --port /dev/serial/by-id/... [--json board_info.json]
from __future__ import annotations

import argparse
import json
import struct

from board_protocol import BoardLink, CONTROL_ID, read_frame

INFO, INFO_DATA = 0x11, 0x12
NAMES = (["fw_version", "npu_ready", "n_active_slots", "npu_init_error"] +
         [f"T_exec_us_B{b}" for b in range(1, 17)] +
         [f"npu_cycles_B{b}" for b in range(1, 17)] +
         ["last_batch_weight_bytes", "decision_max_us", "decision_mean_us",
          "replay_inject_late_max_us", "rx_crc_errors", "rx_drops", "rx_bad_header",
          "batches_run", "npu_status", "mode"])


def query(board: BoardLink) -> dict:
    board.send(INFO, CONTROL_ID)
    kind, _, payload = read_frame(board.port)
    if kind != INFO_DATA or len(payload) != 4 * len(NAMES):
        raise ValueError("board did not answer the info query (old firmware?)")
    return dict(zip(NAMES, struct.unpack(f"<{len(NAMES)}I", payload)))


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", required=True)
    parser.add_argument("--baud", type=int, default=115200)
    parser.add_argument("--timeout", type=float, default=5.0)
    parser.add_argument("--json", help="also write the values to this file")
    args = parser.parse_args()
    board = BoardLink(args.port, args.baud, args.timeout)
    try:
        info = query(board)
    finally:
        board.close()
    print(f"firmware 0x{info['fw_version']:08x}, NPU ready={info['npu_ready']}, "
          f"slots N={info['n_active_slots']}, init error={info['npu_init_error']}")
    print(" B  T_exec(us)  NPU cycles  (board calibration at CHECK_READY)")
    for b in range(1, 17):
        print(f"{b:2d}  {info[f'T_exec_us_B{b}']:9d}  {info[f'npu_cycles_B{b}']:10d}")
    for key in NAMES[36:]:
        print(f"{key}: {info[key]}")
    if args.json:
        with open(args.json, "w", encoding="utf-8") as stream:
            json.dump(info, stream, indent=2)


if __name__ == "__main__":
    main()

"""돌연변이 검사: RTL에 결함을 하나씩 넣고 테스트벤치가 FAIL을 내는지 본다 (xsim)

  python3 hardware/sim/buffer_exp/scripts/mutation.py

build/mutation/<이름>/의 사본을 고쳐서 돌린다. 모두 FAIL(검출)이면 종료 코드 0
"""
import shutil
import subprocess
import sys
from pathlib import Path

EXP = Path(__file__).resolve().parents[1]
HW = EXP.parents[1]
OUT = EXP / "build" / "mutation"

TESTS = {   # 이름: (최상위, [파일])
    "wbuf_ring": ("tb_wbuf_ring", [HW / "src/bias_table.v", HW / "src/wbuf_ring.v",
                                   HW / "testbench/tb_wbuf_ring.v"]),
    "abuf": ("tb_abuf", [HW / "src/abuf.v", HW / "testbench/tb_abuf.v"]),
    "mac_trial": ("tb_mac_trial", [HW / "src/mul.v", HW / "src/mac.v",
                                   EXP / "rtl/mac_pipe_trial.v", EXP / "tb/tb_mac_trial.v"]),
}

# (이름, 테스트, 파일 이름, 원문, 바꿀 문장, 설명)
MUTANTS = [
    ("m1_bias_lane", "wbuf_ring", "bias_table.v",
     "line_q[lane_q*ACC_W +: ACC_W]", "line_q[0 +: ACC_W]", "바이어스 lane 선택 오류"),
    ("m2_fill_addr", "wbuf_ring", "wbuf_ring.v",
     "wire [WORD_AW-1:0]        wr_word = fill_beat / BPW;",
     "wire [WORD_AW-1:0]        wr_word = fill_beat / BPW + (fill_beat == 7);", "채움 주소 오류"),
    ("m3_ready_nobias", "wbuf_ring", "wbuf_ring.v",
     "assign o_head_ready  = (used != 0) && s_filled[head] && s_bias_ok[head];",
     "assign o_head_ready  = (used != 0) && s_filled[head];", "ready가 바이어스를 기다리지 않음"),
    ("m4_csr_busy", "wbuf_ring", "wbuf_ring.v",
     "wire n_change = (used == 0) && (n_req != n_eff);",
     "wire n_change = (n_req != n_eff);", "바쁠 때 CSR 반영"),
    ("m5_h2_addr", "abuf", "abuf.v",
     "localparam integer BV = (BI == 1) ? BASE_H1 + BB * W_H1 :",
     "localparam integer BV = (BI == 1 || BI == 2) ? BASE_H1 + BB * W_H1 :", "H2를 H1 영역에 씀"),
    ("m6_ld_prio", "abuf", "abuf.v",
     "assign o_ld_ready = !i_res_valid;", "assign o_ld_ready = 1'b1;", "적재가 결과 쓰기에 양보하지 않음"),
    ("m7_logit_addr", "abuf", "abuf.v",
     "((BI == 3) ? W_H2 : 0)",
     "((BI == 3) ? W_H2 - 1 : 0)", "로짓 위치 오류"),
    ("m8_pipe_first", "mac_trial", "mac_pipe_trial.v",
     "wire signed [31:0] nxt = f3 ? ts_ext : bank[b3] + ts_ext;",
     "wire signed [31:0] nxt = bank[b3] + ts_ext;", "파이프라인 MAC이 행 첫 타일에서 누산기를 비우지 않음"),
]


def run(name, test, fname, old, new):
    d = OUT / name
    shutil.rmtree(d, ignore_errors=True)
    d.mkdir(parents=True)
    top, files = TESTS[test]
    local = []
    for f in files:
        dst = d / f.name
        shutil.copy(f, dst)
        local.append(dst.name)
    p = d / fname
    s = p.read_text(encoding="utf-8")
    assert old in s, f"{name}: 원문을 찾지 못함"
    p.write_text(s.replace(old, new), encoding="utf-8")
    for cmd in (["xvlog", *local], ["xelab", top, "-s", top]):
        if subprocess.run(cmd, cwd=d, capture_output=True).returncode:
            return "build failed"
    out = subprocess.run(["xsim", top, "-R"], cwd=d, capture_output=True, text=True,
                         errors="replace", timeout=1200).stdout
    line = [x for x in out.splitlines() if x.startswith("SUMMARY")]
    return line[-1] if line else "no summary"


def main():
    caught = 0
    for name, test, fname, old, new, desc in MUTANTS:
        res = run(name, test, fname, old, new)
        ok = "FAIL" in res
        caught += ok
        print(f"{name:16s} {'검출' if ok else '놓침':2s} | {desc} | {res}")
    print(f"검출 {caught}/{len(MUTANTS)}")
    return caught == len(MUTANTS)


if __name__ == "__main__":
    sys.exit(0 if main() else 1)

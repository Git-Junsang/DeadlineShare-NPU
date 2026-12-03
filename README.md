# DeadlineShare-NPU

**English** | [한국어](README.ko.md)

---

**FPGA accelerator with Dynamic Batch EDF for an MLP that does not fit in on-chip memory**

---

## 1. Background

When the weights of an MLP are larger than the FPGA's on-chip memory (BRAM), every inference has to read them from DDR3. Batching several requests lets them share the same weights, but a larger batch makes the earliest request wait longer.

DeadlineShare-NPU **chooses the size B of each batch from how much time is left before the deadline and how long the batch will take.**

- **Model**: 784 → 2048 → 512 → 10 MLP, 2,597.0 KiB of INT8 weights, 427% of the 607.5 KiB BRAM budget
- **Hardware**: the accelerator computes while it reads weights row by row, and all B images in a batch share each row
- **Scheduler**: MicroBlaze firmware takes requests in deadline order and chooses B (1 to 16)
- **Result**: on the board at 1,750 req/s (Poisson), the deadline miss rate drops from 2.975% (FIFO B≤16) to 0.935%

> Capstone design project, **Chung-Ang University, Fall 2026**.

---

## 2. System Overview

```text
 Host PC ──UART── MicroBlaze (firmware: request queue, deadlines, B) ──CSR──┐
                                                                  npu_top / npu_core (batch FSM)
 DDR3 ── MIG ── SmartConnect ── npu_axi_rd ─┬─ bias load ──▶ bias_table
 (AXI 256-bit)                              ├─ npu_wdma ───▶ wbuf_ring ──▶ wbuf_fc_adapter ──▶ fc_engine_stream ◀──▶ abuf
                                            └─ npu_idma ─────────────────────────────────────────────────────────▶ abuf
```

| Component | Role |
| --- | --- |
| Host PC (Python) | Loads the model and images into DDR3, sends requests, collects and analyzes results |
| MicroBlaze firmware (C) | UART v4 commands, request queue, policies, choice of B, NPU control |
| `npu_top` (RTL) | Batch control, weight and input DMA, buffers, 64-lane compute unit, counters |
| DDR3 1 GiB | Model, images, replay requests and results |

**Dynamic Batch EDF**

1. Collect up to 16 queued requests in deadline order.
2. Pick the largest B that satisfies the condition below.

```text
now + T_exec(B) ≤ earliest deadline in the batch
T_exec(B) ≈ max(weight transfer 929 µs, B × compute 430.9 µs)
```

The board fills in the `T_exec` table by timing its own batches at B = 1 to 16. Weight transfer is the bottleneck up to B = 2, and compute is the bottleneck from B = 3 (B* ≈ 2.16).

---

## 3. Model and Hardware Architecture

### 3.1 Model

| Item | Value |
| --- | --- |
| Structure | 784 → 2048 → 512 → 10, ReLU on hidden layers |
| Data | MNIST: 54,000 train, 6,000 validation, 10,000 test |
| Quantization | Per-layer symmetric INT8, INT32 bias, `clip((acc + bias) >>> shift)`, shifts 11, 9, 11 |
| Test accuracy | FP32 97.77%, INT8 97.78% |
| Weights | 2,659,328 B; 2,692,096 B in DDR3 with padding |

### 3.2 Hardware

| Item | Value |
| --- | --- |
| Board | ALINX AX7203B (XC7A200T), resources limited to the XC7A100T level |
| Clock | One 100 MHz clock (MIG `ui_clk`) |
| Compute unit | P = 64 lanes, 43,088 tiles per image, one tile per cycle |
| DDR3 | 32-bit 800 MT/s, 256-bit MIG interface, about 2.90 GB/s effective (measured on the board) |
| Weight buffer | Ring of 16 slots × 2 KiB, 8 BRAM36 |
| Bias table | 4,096 entries, 4 BRAM36 |
| Activation buffer | 928 words × 64 B, 16 BRAM36 |

| RTL (`hardware/src/`) | Role |
| --- | --- |
| `npu_top.v`, `npu_core.v` | CSRs, batch FSM, bias load, counters |
| `npu_axi_rd.v`, `npu_wdma.v`, `npu_idma.v` | AXI4 read master, weight DMA, input DMA |
| `wbuf_ring.v`, `bias_table.v` | Weight ring buffer, bias table |
| `wbuf_fc_adapter.v` | Connects the ring buffer to the compute unit's row-buffer protocol |
| `mac_fsm.v`, `mac.v`, `mul.v`, `qaunt.v` | Compute unit `fc_engine_stream`; 4-stage MAC and 3-stage requantization pipelines |
| `argmax10.v` | Classification result |
| `abuf.v` | Activation buffer |
| `board_led.v` | LED |

---

## 4. Directory Structure

```text
DeadlineShare-NPU/
├── documents/
│   ├── design_references/     # Technical reference (index.md, chapters 1-10)
│   ├── experiment_reports/    # Experiment reports 01-06
│   ├── reports/figures/       # Figures
│   ├── study_references/      # List of reference papers
│   └── check_docs.py          # Link checker
├── hardware/
│   ├── src/                   # RTL
│   ├── testbench/             # Unit TBs, system TB, DDR model
│   ├── sim/                   # System simulation, buffer experiments, MicroBlaze boot
│   ├── vivado/                # Block design, build and program scripts, bitstream (out/)
│   ├── constraints/           # Pin constraints, MIG settings
│   └── syn&imp/               # Implementation reports
├── software/
│   ├── model_develop/         # Training, quantization, host data generation
│   ├── model_weights/         # Weights, DDR3 image, golden data
│   ├── firmware_develop/      # MicroBlaze firmware, unit test, SIL
│   ├── host_develop/          # Host programs
│   ├── sched_sim/             # Scheduler simulation
│   ├── analysis_data/         # Training history, board results (board/)
│   └── data/                  # Images and labels for the host
├── README.md
└── README.ko.md
```

---

## 5. Getting Started

### 5.1 Requirements

| Tool | Use |
| --- | --- |
| Vivado and Vitis 2026.1 | RTL simulation (xsim), bitstream, MicroBlaze compiler |
| Python 3.10 or later | Host programs; `pyserial` for the board, `numpy` for simulation |
| PyTorch, torchvision | Only to redo training and quantization |

Create the Vivado project in a path without spaces or non-ASCII characters.

### 5.2 Simulation

```bash
# Five unit testbenches
bash hardware/testbench/run_tb.sh

# System TB: real weights and 27 MNIST images, all layer outputs checked against golden data
bash hardware/sim/npu_system/run.sh

# Firmware policy unit test
make -C software/firmware_develop test

# Scheduler simulation
python3 software/sched_sim/run_single.py

# Host unit tests (no board needed)
cd software/host_develop && python3 -m unittest discover -s tests
```

### 5.3 Build and Program

```bash
make -C software/firmware_develop mb
vivado -mode batch -nojournal -source hardware/vivado/build.tcl -tclargs -dir /tmp/dsnpu_vivado -jobs 4
vivado -mode batch -nojournal -source hardware/vivado/program.tcl
```

### 5.4 Run on the Board

```bash
cd software/host_develop
export UART_PORT=/dev/serial/by-id/<CP2102 device>
M=../model_weights/M_big; D=../data/host

# Load the model and 10,000 images into DDR3 (about 16 min at 115200 bps)
python3 board_preload.py --model-bin $M/ddr3_image.bin --images $D/images.bin \
  --metadata $M/quantization_metadata.json --port $UART_PORT --manifest preload_manifest.json

# Board status -> 10 live requests -> FIFO vs Dynamic Batch EDF (about 35 s)
bash demo.sh
```

The full procedure is in [HOW_TO_RUN.md](software/host_develop/HOW_TO_RUN.md) (Korean).

---

## 6. Results

### Functional verification

| Target | Result |
| --- | --- |
| System TB (27 MNIST images) | All 69,390 layer outputs and all classes match the golden data |
| Post-synthesis netlist simulation | PASS |
| Firmware policies | 120,000 decisions match a reference implementation |
| 10,000 MNIST images on the board | All predictions match the software INT8 model, 97.78% accuracy |

### Deadline miss rate

Board replay at 1,750 req/s, 20,000 requests, in %.

| Request trace | FIFO B=1 | FIFO B≤16 | Dynamic Batch EDF |
| --- | ---: | ---: | ---: |
| Poisson, D = 5 ms | 99.94 | 2.975 | **0.935** |
| Poisson, D = 2.5/5/8 ms | 99.94 | 10.7 | **2.77** |
| Bursty, D = 5 ms | 99.97 | 87.595 | **84.31** |
| Bursty, D = 2.5/5/8 ms | 99.965 | 87.61 | **86.585** |

- The board and the scheduler simulation differ by at most 0.75 percentage points.
- On the Poisson traces, FIFO B≤16 and Dynamic Batch EDF read 45 to 47% of the weight bytes that FIFO B=1 reads.
- A scheduling decision takes 6 µs on average and 60 µs at most.

### Resources and timing (post-route)

| Resource | Used | Budget (XC7A100T level) | Share |
| --- | ---: | ---: | ---: |
| LUT | 23,794 | 63,400 | 37.5% |
| FF | 24,211 | 126,800 | 19.1% |
| BRAM36 | 60 | 135 | 44.4% |
| DSP | 3 | 240 | 1.3% |

WNS is +0.565 ns at 100 MHz, and estimated power is 1.383 W.

---

## 7. Documents

The documents are in Korean.

| Document | Contents |
| --- | --- |
| [Technical reference](documents/design_references/index.md) | Design, ports and protocols, scheduler, verification, board procedure |
| [Experiment reports](documents/experiment_reports/index.md) | Experiments 01-06 behind the design decisions |
| [Board results](software/analysis_data/board/README.md) | Raw result files from the board |

---

## 8. References

[List of reference papers](documents/study_references/index.md)

1. Jouppi et al., *TPU*, ISCA 2017
2. Yu & Bouganis, *AutoWS*, 2023
3. Posewsky & Ziener, 2018
4. Xu et al., *SpikeX*, 2025
5. Fowers et al., *Brainwave*, ISCA 2018
6. Duarte et al., *hls4ml*, JINST 2018
7. Choi et al., *LazyBatching*, HPCA 2021
8. Kouris et al., *Fluid Batching*, ICCAD 2023

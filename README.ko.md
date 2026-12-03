# DeadlineShare-NPU

[English](README.md) | **한국어**

---

**온칩 메모리에 들어가지 않는 MLP를 데드라인에 맞춰 처리하는 Dynamic Batch EDF FPGA 가속기**

---

## 1. 배경

MLP의 가중치가 FPGA 온칩 메모리(BRAM)보다 크면 추론할 때마다 DDR3에서 가중치를 읽어야 한다. 요청 여러 개를 배치로 묶으면 읽어 온 가중치를 함께 쓸 수 있지만 배치가 커질수록 먼저 온 요청이 오래 기다린다.

DeadlineShare-NPU는 배치를 시작할 때마다 **남은 데드라인과 배치 처리 시간을 보고 배치 크기 B를 정한다.**

- **모델**: 784 → 2048 → 512 → 10 MLP, INT8 가중치 2,597.0 KiB. 자원 예산 BRAM 607.5 KiB의 427%다
- **하드웨어**: 가중치를 행 단위로 읽는 동시에 계산한다. 읽은 행 하나를 배치 안의 이미지 B장이 함께 쓴다
- **스케줄러**: MicroBlaze 펌웨어가 데드라인이 이른 순서로 요청을 고르고 B(1~16)를 정한다
- **결과**: 보드에서 1,750 req/s 포아송 요청의 데드라인 위반율이 FIFO B≤16의 2.975%에서 0.935%로 줄었다

> **중앙대학교 2026학년도 2학기 종합설계** 과제.

---

## 2. 시스템 구성

![시스템 구성](documents/reports/figures/fig2_system_final.svg)

| 구성 요소 | 역할 |
| --- | --- |
| Host PC (Python) | 모델과 이미지를 DDR3에 적재, 요청 전송, 결과 회수와 분석 |
| MicroBlaze 펌웨어 (C) | UART v4 명령, 요청 큐, 정책, B 결정, NPU 제어 |
| `npu_top` (RTL) | 배치 제어, 가중치·입력 DMA, 버퍼, 64-lane 연산부, 카운터 |
| DDR3 1 GiB | 모델, 이미지, 재생 요청과 결과 기록 |

**Dynamic Batch EDF**

1. 큐의 요청을 데드라인이 이른 순서로 최대 16개 모은다.
2. 아래 조건을 만족하는 가장 큰 B를 고른다.

```text
현재 시각 + T_exec(B) ≤ 배치 안에서 가장 이른 데드라인
T_exec(B) ≈ max(가중치 전송 929 µs, B × 연산 430.9 µs)
```

`T_exec` 표는 보드가 B = 1~16 배치를 직접 돌려 잰 값이다. B ≤ 2이면 전송이, B ≥ 3이면 연산이 병목이다(B* ≈ 2.16).

---

## 3. 모델 · 하드웨어 아키텍처

### 3.1 모델

| 항목 | 값 |
| --- | --- |
| 구조 | 784 → 2048 → 512 → 10, 은닉층 ReLU |
| 데이터 | MNIST. 학습 54,000장, 검증 6,000장, 테스트 10,000장 |
| 양자화 | 레이어별 대칭 INT8, bias INT32, `clip((acc + bias) >>> shift)`, shift 11·9·11 |
| 테스트 정확도 | FP32 97.77%, INT8 97.78% |
| 가중치 | 2,659,328 B. DDR3 저장은 패딩을 더해 2,692,096 B |

### 3.2 하드웨어

| 항목 | 값 |
| --- | --- |
| 보드 | ALINX AX7203B (XC7A200T), 자원은 XC7A100T 수준으로 제한 |
| 클럭 | 100 MHz 단일 클럭 (MIG `ui_clk`) |
| 연산부 | P = 64 lane, 이미지당 43,088 타일, 매 사이클 타일 1개 |
| DDR3 | 32-bit 800 MT/s, MIG 256-bit, 실효 약 2.90 GB/s (보드 실측) |
| 가중치 버퍼 | 2 KiB × 16슬롯 링 버퍼, BRAM36 8개 |
| bias 테이블 | 4,096개, BRAM36 4개 |
| activation 버퍼 | 928워드 × 64 B, BRAM36 16개 |

| RTL (`hardware/src/`) | 하는 일 |
| --- | --- |
| `npu_top.v`, `npu_core.v` | CSR, 배치 제어 FSM, bias 적재, 카운터 |
| `npu_axi_rd.v`, `npu_wdma.v`, `npu_idma.v` | AXI4 읽기 마스터, 가중치 DMA, 입력 DMA |
| `wbuf_ring.v`, `bias_table.v` | 가중치 링 버퍼, bias 테이블 |
| `wbuf_fc_adapter.v` | 링 버퍼와 연산부의 행 버퍼 규약 연결 |
| `mac_fsm.v`, `mac.v`, `mul.v`, `qaunt.v` | 연산부 `fc_engine_stream`, MAC 4단과 재양자화 3단 파이프라인 |
| `argmax10.v` | 분류 결과 |
| `abuf.v` | activation 버퍼 |
| `board_led.v` | LED |

---

## 4. 디렉토리 구조

```text
DeadlineShare-NPU/
├── documents/
│   ├── design_references/     # 기술문서 (index.md, 1~10장)
│   ├── experiment_reports/    # 실험 보고서 01~06
│   ├── reports/figures/       # 그림
│   ├── study_references/      # 참고 논문 목록
│   └── check_docs.py          # 문서 링크 검사
├── hardware/
│   ├── src/                   # RTL
│   ├── testbench/             # 단위 TB, 시스템 TB, DDR 모델
│   ├── sim/                   # 시스템 시뮬레이션, 버퍼 실험, MicroBlaze 부팅
│   ├── vivado/                # 블록 디자인, 빌드·굽기 스크립트, 비트스트림(out/)
│   ├── constraints/           # 핀 제약, MIG 설정
│   └── syn&imp/               # 구현 보고서
├── software/
│   ├── model_develop/         # 학습, 양자화, Host용 데이터 생성
│   ├── model_weights/         # 가중치, DDR3 이미지, 정답 데이터
│   ├── firmware_develop/      # MicroBlaze 펌웨어, 단위 시험, SIL
│   ├── host_develop/          # Host 프로그램
│   ├── sched_sim/             # 스케줄러 SW 시뮬레이션
│   ├── analysis_data/         # 학습 기록, 보드 실측 원본(board/)
│   └── data/                  # Host용 이미지·정답
├── README.md
└── README.ko.md
```

---

## 5. 시작하기

### 5.1 요구 사항

| 도구 | 용도 |
| --- | --- |
| Vivado·Vitis 2026.1 | RTL 시뮬레이션(xsim), 비트스트림, MicroBlaze 컴파일러 |
| Python 3.10 이상 | Host 프로그램. 보드 연결에 `pyserial`, 시뮬레이션에 `numpy` |
| PyTorch, torchvision | 학습과 양자화를 다시 할 때만 |

Vivado 프로젝트는 공백과 한글이 없는 경로에 만든다.

### 5.2 시뮬레이션

```bash
# 단위 테스트벤치 5종
bash hardware/testbench/run_tb.sh

# 시스템 TB: 실제 가중치와 MNIST 27장, 세 레이어 출력을 정답과 비교
bash hardware/sim/npu_system/run.sh

# 펌웨어 정책 단위 시험
make -C software/firmware_develop test

# 스케줄러 SW 시뮬레이션
python3 software/sched_sim/run_single.py

# Host 단위 시험 (보드 없이)
cd software/host_develop && python3 -m unittest discover -s tests
```

### 5.3 빌드와 굽기

```bash
make -C software/firmware_develop mb
vivado -mode batch -nojournal -source hardware/vivado/build.tcl -tclargs -dir /tmp/dsnpu_vivado -jobs 4
vivado -mode batch -nojournal -source hardware/vivado/program.tcl
```

### 5.4 보드 실행

```bash
cd software/host_develop
export UART_PORT=/dev/serial/by-id/<CP2102 장치>
M=../model_weights/M_big; D=../data/host

# 모델과 이미지 10,000장을 DDR3에 적재 (115200 bps에서 약 16분)
python3 board_preload.py --model-bin $M/ddr3_image.bin --images $D/images.bin \
  --metadata $M/quantization_metadata.json --port $UART_PORT --manifest preload_manifest.json

# 보드 상태 → 실시간 10장 → FIFO와 Dynamic Batch EDF 비교 (약 35초)
bash demo.sh
```

자세한 순서는 [HOW_TO_RUN.md](software/host_develop/HOW_TO_RUN.md)에 있다.

---

## 6. 검증 결과

### 기능

| 대상 | 결과 |
| --- | --- |
| 시스템 TB (MNIST 27장) | 세 레이어 출력 69,390개와 분류가 정답과 일치 |
| 합성 넷리스트 시뮬레이션 | PASS |
| 펌웨어 정책 | 기준 구현과 12만 회 결정 일치 |
| 보드 MNIST 10,000장 | SW INT8 예측과 모두 일치, 정확도 97.78% |

### 데드라인 위반율

보드 재생, 1,750 req/s, 요청 20,000건. 단위는 %다.

| 요청 기록 | FIFO B=1 | FIFO B≤16 | Dynamic Batch EDF |
| --- | ---: | ---: | ---: |
| 포아송, D = 5 ms | 99.94 | 2.975 | **0.935** |
| 포아송, D = 2.5·5·8 ms | 99.94 | 10.7 | **2.77** |
| 버스트, D = 5 ms | 99.97 | 87.595 | **84.31** |
| 버스트, D = 2.5·5·8 ms | 99.965 | 87.61 | **86.585** |

- 보드와 SW 시뮬레이션의 위반율 차이는 0.75%p 이하다.
- 포아송 기록에서 FIFO B≤16과 Dynamic Batch EDF의 가중치 전송량은 FIFO B=1의 45~47%다.
- 정책 결정 시간은 평균 6 µs, 최대 60 µs다.

![요청률별 데드라인 위반율 (SW 시뮬레이션)](documents/reports/figures/fig1_sched_final.svg)

### 자원·타이밍 (배치·배선 후)

| 항목 | 사용 | 예산(XC7A100T 수준) | 비율 |
| --- | ---: | ---: | ---: |
| LUT | 23,794 | 63,400 | 37.5% |
| FF | 24,211 | 126,800 | 19.1% |
| BRAM36 | 60 | 135 | 44.4% |
| DSP | 3 | 240 | 1.3% |

100 MHz에서 WNS +0.565 ns, 추정 전력 1.383 W다.

---

## 7. 문서

| 문서 | 내용 |
| --- | --- |
| [기술문서](documents/design_references/index.md) | 설계, 포트와 규약, 스케줄러, 검증, 보드 실행 |
| [실험 보고서](documents/experiment_reports/index.md) | 설계를 정하거나 확인한 실험 01~06 |
| [보드 실측 원본](software/analysis_data/board/README.md) | 보드에서 받은 결과 파일 |

---

## 8. 참고 자료

[참고 논문 목록](documents/study_references/index.md)

1. Jouppi et al., *TPU*, ISCA 2017
2. Yu & Bouganis, *AutoWS*, 2023
3. Posewsky & Ziener, 2018
4. Xu et al., *SpikeX*, 2025
5. Fowers et al., *Brainwave*, ISCA 2018
6. Duarte et al., *hls4ml*, JINST 2018
7. Choi et al., *LazyBatching*, HPCA 2021
8. Kouris et al., *Fluid Batching*, ICCAD 2023

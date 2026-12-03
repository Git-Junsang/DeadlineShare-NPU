# Host 프로그램

PC에서 FPGA 보드(AX7203B)에 MNIST 추론 요청을 보내고 결과를 모으는 Python 프로그램이다. 모델과 이미지는 UART로 보드 DDR에 먼저 올려 두고, 그다음 두 가지 방식으로 요청을 넣는다.

- 실시간: Host가 예정 시각마다 짧은 요청을 UART로 보낸다. 115200 bps에서 요청 하나에 약 1.9 ms가 걸린다.
- 재생: 요청 목록을 DDR에 올려 두고 보드 타이머가 정해진 시각에 큐에 넣는다. UART보다 빠른 1,750 req/s 같은 부하는 이 방식으로 만든다.

Host는 정책과 B 상한만 정하고, 처리 순서와 실제 배치 크기 B는 보드 펌웨어가 정한다. 두 방식 모두 2026-11-13에 보드에서 동작했다.

## 문서

| 문서 | 내용 |
| --- | --- |
| [HOW_TO_RUN.md](HOW_TO_RUN.md) | 준비부터 적재, 실시간, 재생까지 실행 순서와 결과 파일 |
| [UART_v4_RTL_firmware_handoff.md](UART_v4_RTL_firmware_handoff.md) | UART v4 프레임과 명령, DDR 배치 |
| [Host_UART_실시간_재생_동작과_결과_분석.md](Host_UART_실시간_재생_동작과_결과_분석.md) | 두 방식의 동작, 시간과 지표의 계산 |
| [기술문서 10장](../../documents/design_references/10_보드_통합과_호스트_연동.md) | 보드 쪽 RTL·펌웨어, 빌드와 굽기, 검증 결과 |

## 파일

| 파일 | 하는 일 |
| --- | --- |
| `demo.sh` | 보드 상태, 실시간 10장, 재생 3,000건을 이어서 돌리는 demo |
| `board_preload.py` | 모델과 이미지를 DDR에 올리고 `preload_manifest.json` 저장 |
| `board_info.py` | 보드 상태와 배치 시간표 `T_exec` 조회 |
| `make_workloads.py` | 요청 목록(trace)과 `plan.json` 생성 |
| `host_demo.py` | 실시간 요청 전송과 결과 수신. 보드 없는 mock 실행도 된다 |
| `run_campaign.py` | trace마다 정책을 바꿔 가며 `host_demo.py` 반복 실행 |
| `host_replay.py` | 재생 실행, 결과 회수, 정책 비교 |
| `analysis.py`, `compare_policies.py` | 실시간 결과의 통계와 정책 비교표 |
| `board_protocol.py` | UART v4 프레임과 명령 |
| `tests/` | 가짜 보드로 돌리는 단위 시험 |
| `sample_images.bin`, `sample_trace.csv` | mock 실행용 예시(이미지 3장) |

## 보드 없이 실행

Python 3.10 이상이면 추가 패키지 없이 돌아간다. `pyserial`은 보드에 연결할 때만 필요하다.

```bash
cd software/host_develop
python3 host_demo.py --transport mock --policy edf \
  --images sample_images.bin --trace sample_trace.csv \
  --out results.csv --summary summary.json
python3 -m unittest discover -s tests -v
```

mock은 파일 읽기, 요청과 응답 맞추기, 통계 계산만 확인하는 용도다. 예측 숫자(`image_id % 10`)와 시각은 지어낸 값이고 정책은 이름만 기록한다.

## 입력 파일

실제 실험에는 `software/data/host/`의 `images.bin`, `labels.csv`, `sw_pred.csv`를 쓴다.

- `images.bin`: signed INT8 이미지를 `image_id` 0번부터 784 B씩 이어 붙인 파일. 10,000장이면 7,840,000 B다.
- `labels.csv`: `image_id,actual_digit`. 정답이며 Host에만 둔다.
- `sw_pred.csv`: `image_id,sw_pred`. 같은 INT8 모델을 소프트웨어로 돌린 예측이며 Host에만 둔다.
- `trace.csv`: 요청 목록. `make_workloads.py`가 만들고 시간 단위는 µs다.

```csv
request_id,image_id,arrival_us,deadline_us,actual_digit,golden_class
100,0,0,5000,7,
101,1,500,5000,2,
```

| 열 | 뜻 |
| --- | --- |
| `request_id` | 요청마다 다른 번호. 결과도 이 번호로 돌아온다 |
| `image_id` | `images.bin` 안의 이미지 번호. 같은 이미지를 여러 번 요청해도 된다 |
| `arrival_us` | 실행 시작을 0으로 놓은 예정 시각. 실시간은 보낼 시각, 재생은 큐에 넣을 시각이다 |
| `deadline_us` | 도착부터 완료까지 허용하는 시간 D |
| `actual_digit` | 정답(선택). `--labels`를 주면 비워 둔다 |
| `golden_class` | SW 예측(선택). `--sw-pred`를 주면 비워 둔다 |

## 정책 이름

| 정책 | `host_demo.py` | `run_campaign.py` | `host_replay.py` |
| --- | --- | --- | --- |
| FIFO B=1 | `--policy fifo --max-batch 1` | `fifo_b1` | `fifo_b1` |
| FIFO B≤16 | `--policy fifo --max-batch 16` | `fifo_b16` | `fifo_b16` |
| Dynamic Batch EDF (제안) | `--policy edf` | `edf` | `edf_dynamic` |

SJF도 구현되어 있지만 모델이 하나라 FIFO와 같은 순서로 동작한다.

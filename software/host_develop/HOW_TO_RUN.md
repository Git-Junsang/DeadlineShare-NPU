# Host 실행 순서

모든 명령은 `software/host_develop/`에서 실행한다. 1절과 2절은 보드 없이 할 수 있고 3절부터 보드가 필요하다. 정책 이름과 입력 파일 형식은 [README](README.md)에 있다.

| 쓰는 파일 | 위치 |
| --- | --- |
| 모델(가중치와 bias) | `../model_weights/M_big/ddr3_image.bin`, 2,762,816 B |
| 모델 설정 | `../model_weights/M_big/quantization_metadata.json` |
| 이미지 | `../data/host/images.bin`, 10,000장 |
| 정답, SW 예측 | `../data/host/labels.csv`, `../data/host/sw_pred.csv` |
| 비트스트림 | `hardware/vivado/out/system.bit` (저장소 최상위 기준) |

## 1. Host 준비

```bash
cd software/host_develop
python3 -m venv .venv && . .venv/bin/activate
python -m pip install pyserial
python -m unittest discover -s tests -v

M=../model_weights/M_big
D=../data/host
```

## 2. 요청 목록 만들기

`poisson`은 요청 간격이 무작위이고, `bursty`는 100 ms마다 앞의 20 ms에 요청을 몰아 넣는다. 두 패턴의 평균 요청률은 같다. `fixed`는 모든 요청의 데드라인 D가 5 ms이고 `mixed`는 2.5, 5, 8 ms 중에서 고른다. 시드가 같으면 같은 목록이 나오며, 모든 정책이 같은 목록을 쓴다.

### 2-A. 재생용 (8절)

```bash
python make_workloads.py --images $D/images.bin --out-dir replay_workloads \
  --rates 1750,3000 --patterns poisson,bursty --seeds 1,2,3 \
  --count 20000 --deadline-modes fixed
```

`--min-gap-us`는 넣지 않는다. 간격을 벌리면 원래의 도착 패턴이 아니다.

### 2-B. 실시간용 (6절)

```bash
python make_workloads.py --images $D/images.bin --out-dir uart_workloads \
  --rates 25,75,150 --patterns poisson,bursty --seeds 1,2,3 \
  --count 200 --deadline-modes fixed,mixed --min-gap-us 3000

python run_campaign.py --plan uart_workloads/plan.json \
  --images $D/images.bin --labels $D/labels.csv \
  --baud 115200 --out-dir uart_link_check --dry-run
```

`--min-gap-us 3000`은 요청 하나를 UART로 보내는 시간(약 1.91 ms)보다 간격을 넓게 잡는다. `--dry-run`은 포트를 열지 않고 `plan_link_check.csv`만 만든다. 여기서 `planned_short_gaps`가 0이고 `output_rate_exceeded`가 `False`인지 본다.

## 3. 보드 연결

비트스트림을 굽는 명령은 [기술문서 10장](../../documents/design_references/10_보드_통합과_호스트_연동.md)에 있다. 굽고 나서 코어 보드 LED1이 켜지면 DDR을 쓸 수 있다.

```bash
python -m serial.tools.list_ports -v
ls -l /dev/serial/by-id/
export UART_PORT=/dev/serial/by-id/<CP2102 장치>
python board_info.py --port $UART_PORT        # 적재 전이면 NPU ready=0
```

JTAG 장치가 아니라 CP2102 UART 포트를 고른다. 속도는 115200 bps, 8N1이고 다른 속도로 빌드했으면 `--baud`를 맞춘다. `Permission denied`가 나오면 계정에 `dialout` 그룹 권한이 있는지 확인한다.

## 4. 모델과 이미지 적재

```bash
python board_preload.py --model-bin $M/ddr3_image.bin --images $D/images.bin \
  --metadata $M/quantization_metadata.json \
  --port $UART_PORT --manifest preload_manifest.json
python board_info.py --port $UART_PORT --json board_info.json
```

`[READY]`가 나오고 `preload_manifest.json`이 생기면 성공이다. 115200 bps에서 전송에만 약 15.3분이 걸린다. 이때 보드는 B = 1~16의 배치 시간을 재서 `T_exec` 표를 만들고, `board_info.py`가 그 표를 보여 준다(`NPU ready=1`).

정책을 바꿀 때는 다시 적재하지 않는다. 비트스트림을 다시 굽거나 전원을 끄면 다시 적재한다.

## 5. 한 장 실행

```bash
cat > one_request.csv <<'CSV'
request_id,image_id,arrival_us,deadline_us
1,0,0,5000
CSV

python host_demo.py --transport uart-live --policy edf \
  --port $UART_PORT --manifest preload_manifest.json \
  --images $D/images.bin --labels $D/labels.csv --sw-pred $D/sw_pred.csv \
  --trace one_request.csv --out one_result.csv --summary one_summary.json
```

`one_result.csv`에서 `status=OK`, `reference_match=1`(SW 예측과 같음)을 확인한다.

## 6. 실시간 정책 비교

```bash
python run_campaign.py --plan uart_workloads/plan.json \
  --images $D/images.bin --labels $D/labels.csv --sw-pred $D/sw_pred.csv \
  --manifest preload_manifest.json --port $UART_PORT \
  --policies fifo_b1,fifo_b16,edf --out-dir board_runs
```

2-B의 목록이면 trace 36개를 정책 3개로 돌려 모두 108회다. 짧게 확인하려면 2-B를 `--seeds 1 --count 20 --rates 25,75`로 바꿔 다른 폴더에 만든다. 이 요청률에서는 큐가 거의 비어 있어 정책 사이의 차이가 작다. 높은 부하의 비교는 8절로 한다.

정책 하나만 돌릴 때는 5절 명령의 `--policy`와 `--max-batch`를 바꾼다. 같은 trace로 만든 `summary.json`들은 `compare_policies.py`로 모은다.

```bash
python compare_policies.py fifo_summary.json edf_summary.json --out comparison.csv
```

## 7. 결과 파일

| 파일 | 내용 |
| --- | --- |
| `board_runs/<trace>/<정책>_results.csv` | 요청별 예측, 정답 여부, 실제 B, 도착·완료 시각, 데드라인 위반 |
| `board_runs/<trace>/<정책>_summary.json` | 정확도, 데드라인 위반율, 오류율, 평균·p99 응답 시간, B 분포 |
| `board_runs/<trace>/<정책>_console.log` | 실행 중 출력과 오류 |
| `board_runs/plan_link_check.csv` | UART로 보낼 수 있는 부하인지 검사한 결과 |
| `board_runs/runs.csv` | 모든 실행과 `VALID`/`INVALID` 판정. `INVALID`면 `comparison_reason`을 본다 |
| `board_runs/aggregate.csv` | `VALID` 실행만 시드별로 모은 값 |
| `board_runs/paired_differences.csv` | 같은 trace에서 FIFO와의 위반율 차이(%p). 음수면 FIFO보다 위반이 적다 |
| `board_runs/campaign_summary.json` | 실행 횟수와 제외된 실행 수 |
| `replay_run/<정책>_results.csv`, `_summary.json` | 재생의 요청별 결과와 정책별 통계 |
| `replay_run/comparison.csv` | 재생의 정책 비교. 모든 정책의 실행이 유효할 때만 생긴다 |
| `replay_run/campaign_summary.json` | `comparison_valid`가 `true`인지 확인한다 |

지표의 계산식은 [동작과 결과 분석](Host_UART_실시간_재생_동작과_결과_분석.md)에 있다.

## 8. 재생

```bash
# 보드 없이 변환만 확인
python host_replay.py --trace replay_workloads/poisson_rate1750_seed1_fixed.csv \
  --images $D/images.bin --labels $D/labels.csv --sw-pred $D/sw_pred.csv \
  --prepare-only --out-dir replay_check

# 보드 실행
python host_replay.py --trace replay_workloads/poisson_rate1750_seed1_fixed.csv \
  --images $D/images.bin --labels $D/labels.csv --sw-pred $D/sw_pred.csv \
  --manifest preload_manifest.json --port $UART_PORT \
  --policies fifo_b1,fifo_b16,edf_dynamic --out-dir replay_run
```

정책마다 같은 기록을 처음부터 다시 재생한다. 한 기록은 최대 26,214건이다. 재생이 끝난 뒤 결과를 UART로 받으므로 전송 시간은 데드라인에 들어가지 않는다. 20,000건을 정책 3개로 돌리면 결과를 받는 데만 약 3.5분이 걸린다.

`comparison_valid`가 `false`면 `<정책>_summary.json`의 `arrival_fidelity`와 `error_count`를 본다. 도착이 100 µs보다 많이 늦었으면 `INVALID`이며 허용값은 `--arrival-tolerance-us`로 정한다.

## 9. demo

4절까지 마쳤으면 5절, 6절, 8절을 줄인 demo를 한 번에 돌릴 수 있다. 약 35초 걸린다.

```bash
UART_PORT=$UART_PORT bash demo.sh
```

실행이 막히면 [기술문서 10장](../../documents/design_references/10_보드_통합과_호스트_연동.md)의 '막힐 때' 표를 본다.

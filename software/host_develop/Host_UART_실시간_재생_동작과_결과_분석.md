# 실시간·재생 동작과 결과 분석

두 실행 방식의 동작과, 결과 파일의 시간과 지표를 어떻게 계산하는지 설명한다. 실행 명령과 결과 파일 목록은 [HOW_TO_RUN.md](HOW_TO_RUN.md), 프레임과 DDR 배치는 [UART v4 명세](UART_v4_RTL_firmware_handoff.md)에 있다.

## 1. 전체 흐름

```mermaid
flowchart TD
    A["모델·이미지 DDR 적재 (board_preload.py)"] --> B{"요청 입력 방식"}
    B --> C["실시간: Host가 UART로 전송"]
    B --> D["재생: 보드 타이머가 큐에 투입"]
    C --> E["보드: 배치 결정, 추론"]
    D --> E
    E --> F["Host: 결과 확인, 통계"]
```

적재는 한 번만 하고 정책을 바꿀 때는 다시 하지 않는다. 실행할 때마다 Host는 로컬 `images.bin`이 적재한 파일과 같은지, 보드에 적재한 내용이 그대로인지(`CHECK_READY`) 확인한다.

정답과 SW 예측은 Host에만 있고 보드로 보내지 않는다.

## 2. 실시간

1. Host가 `SET_POLICY`로 정책과 B 상한을 정한다.
2. trace의 `arrival_us`마다 `SUBMIT_REQUEST`(22 B)를 보낸다. 이미지는 이미 DDR에 있어 번호만 보낸다.
3. 보드는 프레임의 마지막 바이트를 받은 시각을 도착 시각으로 적고 요청을 큐에 넣는다.
4. 배치가 끝나면 요청마다 `RESULT`(50 B)를 보낸다. Host는 요청 ID로 원래 요청과 맞춘다. 보드가 보고한 B가 상한을 넘으면 오류로 기록한다.

115200 bps에서 요청 22 B는 약 1.91 ms, 결과 50 B는 약 4.34 ms가 걸린다. 그래서 실시간 방식은 초당 약 230건을 넘는 부하를 계속 받을 수 없다. Host가 예정 시각보다 늦게 보낸 시간은 `host_submit_lag_us`에 남는다.

`run_campaign.py`는 같은 trace를 정책마다 돌린 뒤 보드 도착 시각을 비교한다. 오류가 없고 도착 시각 차이가 허용값(기본 2 ms) 안인 실행만 정책 비교에 넣는다.

## 3. 재생

1. Host가 trace를 요청당 32 B 기록으로 바꿔 DDR에 올린다.
2. 정책마다 `REPLAY_ARM`과 `REPLAY_START`를 보낸다. 보드는 매번 시작 시각 T0를 새로 잡는다.
3. 보드 타이머가 예정 시각에 요청을 큐에 넣는다. 실행 중에는 UART를 쓰지 않고 결과를 DDR에 쓴다.
4. 모두 끝나면 Host가 결과를 받아 CRC, 요청 ID, 이미지 ID를 확인한다.

도착 시각이 예정보다 허용값(기본 100 µs) 넘게 늦거나 오류가 있으면 그 실행은 `INVALID`이고 `comparison.csv`를 만들지 않는다.

## 4. 시간 계산

모든 시각은 보드 시계 하나로 잰다. PC 시계와 빼지 않는다.

| 값 | 계산 |
| --- | --- |
| 대기 시간 `queue_wait_us` | 배치 시작 − 도착 |
| 처리 시간 `processing_us` | 완료 − 배치 시작 |
| 응답 시간 `latency_us` | 완료 − 도착 |
| 데드라인 위반 | 응답 시간 > D |

도착 시각은 실시간에서는 요청 프레임을 다 받은 때, 재생에서는 요청을 큐에 넣은 때다. D도 이때부터 잰다. 완료 시각은 펌웨어가 배치 완료를 확인한 때이므로 결과를 UART로 보내는 시간은 들어가지 않는다.

예를 들어 도착 12,000 µs, 배치 시작 12,800 µs, 완료 14,300 µs, D 5,000 µs면 대기 800 µs, 처리 1,500 µs, 응답 2,300 µs이고 데드라인을 지킨 것이다.

## 5. 지표

q는 요청 수다. 같은 지표라도 실시간과 재생의 열 이름이 조금 다르다.

| 지표 | 실시간 이름 | 재생 이름 | 계산 |
| --- | --- | --- | --- |
| 정확도 | `accuracy_pct_all_q` | `accuracy_pct_all` | 정답 수 / q. 오류는 오답으로 친다 |
| 데드라인 위반율 | `deadline_violation_pct_valid` | `deadline_miss_pct_valid` | 위반 수 / 정상 완료 수 |
| 실패율 | `deadline_failure_pct_all_q` | `deadline_failure_pct_all` | (위반 수 + 오류 수) / q |
| 오류율 | `error_rate_pct_all_q` | `error_pct_all` | 오류 수 / q |
| 평균 응답 시간 | `board_latency_mean_us` | `latency_mean_us` | 응답 시간의 평균 |
| p99 응답 시간 | `board_latency_p99_us` | `latency_p99_us` | nearest-rank p99 |
| 처리량 | `throughput_completed_images_per_s` | `throughput_per_s` | q / (마지막 완료 − 첫 도착). 오류가 없을 때만 낸다 |
| B 분포 | `images_by_batch_size` | `observed_B_distribution` | B별 이미지 수 |
| 이미지당 가중치 읽기 | `estimated_logical_weight_bytes_per_image_mean` | `measured_weight_bytes_per_image` | 실시간은 2,659,328 B / B로 구한 추정, 재생은 보드 실측 |

위반율은 정상 완료한 요청만 보므로 오류가 많으면 낮게 나온다. 실패율을 함께 본다. `reference_match`(재생은 `sw_match`)는 SW 예측과 분류 결과가 같은지를 나타내며 정답 여부(`correct`)와 다르다.

## 6. 정책 비교

비교하는 정책은 FIFO B=1, FIFO B≤16, Dynamic Batch EDF(제안) 셋이다. 다음 순서로 본다.

1. `VALID`인지 확인한다(오류, 도착 시각, B 상한).
2. 정책마다 예측이 서로 같고 SW 예측과도 같은지 확인한다. 다르면 적재나 결과 연결을 점검한다.
3. 데드라인 위반율과 실패율, 평균·p99 응답 시간을 비교한다.
4. B 분포, 처리량, 이미지당 가중치 읽기로 차이가 난 이유를 찾는다.

FIFO B=1과 FIFO B≤16의 차이는 배칭에서 나온다. 모든 요청의 D가 같으면 EDF와 FIFO의 처리 순서가 같아서, 두 정책의 차이는 배치 크기를 정하는 방법에서 나온다. D가 섞인 `mixed` 조건에서는 처리 순서도 달라진다. 모델이 하나라 SJF는 FIFO와 같은 순서로 동작한다.

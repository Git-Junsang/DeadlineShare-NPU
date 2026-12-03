# 보드 재생 vs SW 시뮬레이션 (`2026-11-13_build7`)

같은 요청 기록, 배치 시간 표 = 보드 보정값 `board_info_before.json` (µs): 941, 943, 1309, 1740, 2171, 2605, 3036, 3467, 3900, 4331, 4762, 5192, 5626, 6057, 6487, 6919

| 기록 | 정책 | 보드 위반 % | SW 위반 % | 보드 평균 B | SW 평균 B | 보드 도착 충실도 |
|---|---|---:|---:|---:|---:|---|
| bursty_rate1750_seed1_fixed | fifo_b1 | 99.97 | 99.97 | 1.00 | 1.00 | VALID |
| bursty_rate1750_seed1_fixed | fifo_b16 | 87.9 | 87.44 | 14.11 | 14.03 | VALID |
| bursty_rate1750_seed1_fixed | sjf_b16 | 87.89 | 87.44 | 14.11 | 14.03 | VALID |
| bursty_rate1750_seed1_fixed | edf_dynamic | 84.89 | 83.90 | 13.20 | 13.07 | VALID |
| bursty_rate1750_seed1_mixed | fifo_b1 | 99.965 | 99.97 | 1.00 | 1.00 | VALID |
| bursty_rate1750_seed1_mixed | fifo_b16 | 87.985 | 87.43 | 14.12 | 14.03 | VALID |
| bursty_rate1750_seed1_mixed | sjf_b16 | 87.995 | 87.43 | 14.12 | 14.03 | VALID |
| bursty_rate1750_seed1_mixed | edf_dynamic | 87.37 | 85.86 | 13.09 | 12.91 | INVALID |
| poisson_rate1750_seed1_fixed | fifo_b1 | 99.94 | 99.94 | 1.00 | 1.00 | VALID |
| poisson_rate1750_seed1_fixed | fifo_b16 | 3.775 | 2.70 | 3.36 | 3.23 | VALID |
| poisson_rate1750_seed1_fixed | sjf_b16 | 3.79 | 2.70 | 3.36 | 3.23 | VALID |
| poisson_rate1750_seed1_fixed | edf_dynamic | 1.335 | 0.80 | 3.10 | 3.02 | VALID |
| poisson_rate1750_seed1_mixed | fifo_b1 | 99.94 | 99.94 | 1.00 | 1.00 | VALID |
| poisson_rate1750_seed1_mixed | fifo_b16 | 11.355 | 10.04 | 3.36 | 3.23 | VALID |
| poisson_rate1750_seed1_mixed | sjf_b16 | 11.32 | 10.04 | 3.36 | 3.23 | VALID |
| poisson_rate1750_seed1_mixed | edf_dynamic | 3.18 | 2.17 | 2.79 | 2.72 | VALID |

평균 B는 요청 단위다(요청이 속한 배치의 B 평균).

# 보드 재생 vs SW 시뮬레이션 (`2026-11-13_build6`)

같은 요청 기록, 배치 시간 표 = 보드 보정값 `board_info_full.json` (µs): 943, 941, 1309, 1740, 2171, 2605, 3036, 3467, 3900, 4331, 4762, 5192, 5626, 6057, 6487, 6921

| 기록 | 정책 | 보드 위반 % | SW 위반 % | 보드 평균 B | SW 평균 B | 보드 도착 충실도 |
|---|---|---:|---:|---:|---:|---|
| bursty_rate1750_seed1_fixed | fifo_b1 | 99.97 | 99.97 | 1.00 | 1.00 | INVALID |
| bursty_rate1750_seed1_fixed | fifo_b16 | 87.885 | 87.41 | 14.11 | 14.03 | INVALID |
| bursty_rate1750_seed1_fixed | sjf_b16 | 87.89 | 87.41 | 14.11 | 14.03 | INVALID |
| bursty_rate1750_seed1_fixed | edf_dynamic | 84.89 | 83.89 | 13.20 | 13.07 | INVALID |
| bursty_rate1750_seed1_mixed | fifo_b1 | 99.965 | 99.97 | 1.00 | 1.00 | INVALID |
| bursty_rate1750_seed1_mixed | fifo_b16 | 87.99 | 87.39 | 14.11 | 14.03 | INVALID |
| bursty_rate1750_seed1_mixed | sjf_b16 | 87.995 | 87.39 | 14.12 | 14.03 | INVALID |
| bursty_rate1750_seed1_mixed | edf_dynamic | 87.345 | 85.82 | 13.09 | 12.91 | INVALID |
| poisson_rate1750_seed1_fixed | fifo_b1 | 99.94 | 99.94 | 1.00 | 1.00 | INVALID |
| poisson_rate1750_seed1_fixed | fifo_b16 | 3.76 | 2.69 | 3.36 | 3.23 | INVALID |
| poisson_rate1750_seed1_fixed | sjf_b16 | 3.74 | 2.69 | 3.36 | 3.23 | INVALID |
| poisson_rate1750_seed1_fixed | edf_dynamic | 1.34 | 0.79 | 3.10 | 3.03 | VALID |
| poisson_rate1750_seed1_mixed | fifo_b1 | 99.94 | 99.94 | 1.00 | 1.00 | INVALID |
| poisson_rate1750_seed1_mixed | fifo_b16 | 11.46 | 10.04 | 3.36 | 3.23 | INVALID |
| poisson_rate1750_seed1_mixed | sjf_b16 | 11.42 | 10.04 | 3.36 | 3.23 | INVALID |
| poisson_rate1750_seed1_mixed | edf_dynamic | 3.165 | 2.22 | 2.79 | 2.73 | INVALID |

평균 B는 요청 단위다(요청이 속한 배치의 B 평균).

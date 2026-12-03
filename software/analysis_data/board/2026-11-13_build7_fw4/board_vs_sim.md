# 보드 재생 vs SW 시뮬레이션 (`2026-11-13_build7_fw4`)

같은 요청 기록, 배치 시간 표 = 보드 보정값 `board_info_before.json` (µs): 943, 943, 1309, 1740, 2171, 2605, 3036, 3467, 3898, 4331, 4762, 5193, 5626, 6057, 6488, 6921

| 기록 | 정책 | 보드 위반 % | SW 위반 % | 보드 평균 B | SW 평균 B | 보드 도착 충실도 |
|---|---|---:|---:|---:|---:|---|
| bursty_rate1750_seed1_fixed | fifo_b1 | 99.97 | 99.97 | 1.00 | 1.00 | VALID |
| bursty_rate1750_seed1_fixed | fifo_b16 | 87.595 | 87.42 | 14.05 | 14.04 | VALID |
| bursty_rate1750_seed1_fixed | sjf_b16 | 87.585 | 87.42 | 14.05 | 14.04 | VALID |
| bursty_rate1750_seed1_fixed | edf_dynamic | 84.31 | 83.89 | 13.12 | 13.07 | VALID |
| bursty_rate1750_seed1_mixed | fifo_b1 | 99.965 | 99.97 | 1.00 | 1.00 | VALID |
| bursty_rate1750_seed1_mixed | fifo_b16 | 87.61 | 87.38 | 14.06 | 14.04 | VALID |
| bursty_rate1750_seed1_mixed | sjf_b16 | 87.61 | 87.38 | 14.06 | 14.04 | VALID |
| bursty_rate1750_seed1_mixed | edf_dynamic | 86.585 | 85.84 | 12.99 | 12.91 | VALID |
| poisson_rate1750_seed1_fixed | fifo_b1 | 99.94 | 99.94 | 1.00 | 1.00 | VALID |
| poisson_rate1750_seed1_fixed | fifo_b16 | 2.975 | 2.70 | 3.26 | 3.23 | VALID |
| poisson_rate1750_seed1_fixed | sjf_b16 | 3.04 | 2.70 | 3.26 | 3.23 | VALID |
| poisson_rate1750_seed1_fixed | edf_dynamic | 0.935 | 0.75 | 3.05 | 3.03 | VALID |
| poisson_rate1750_seed1_mixed | fifo_b1 | 99.94 | 99.94 | 1.00 | 1.00 | VALID |
| poisson_rate1750_seed1_mixed | fifo_b16 | 10.7 | 10.18 | 3.29 | 3.23 | VALID |
| poisson_rate1750_seed1_mixed | sjf_b16 | 10.725 | 10.18 | 3.29 | 3.23 | VALID |
| poisson_rate1750_seed1_mixed | edf_dynamic | 2.77 | 2.23 | 2.76 | 2.73 | VALID |

평균 B는 요청 단위다(요청이 속한 배치의 B 평균).

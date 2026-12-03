# UART v4 연동 명세

Host와 보드(MicroBlaze 펌웨어)가 주고받는 프레임과 명령, DDR 배치를 정한다. Host 구현은 `board_protocol.py`, `board_preload.py`, `host_demo.py`, `host_replay.py`이고 펌웨어 구현은 `software/firmware_develop/src/main.c`다. 보드 쪽 구현과 큐 크기 같은 세부 값은 [기술문서 10장](../../documents/design_references/10_보드_통합과_호스트_연동.md)에 있다.

## 1. 역할과 물리 설정

- Host: 파일 확인, DDR 적재, 정책 선택, 요청 전송, 결과 수신과 집계
- MicroBlaze 펌웨어: 프레임 해석, DDR 쓰기와 CRC 확인, 요청 큐, 정책, 시각 기록, 결과 전송
- RTL: DDR에서 모델과 이미지를 읽어 추론하고, 가중치 읽기 바이트를 세어 CSR로 내놓는다
- UART: 115200 bps, 8N1, 흐름 제어 없음. 보드는 AXI UART Lite, PC 쪽은 CP2102다. 속도를 바꾸면 비트스트림과 Host의 `--baud`를 함께 바꾼다.

## 2. 공통 프레임

| 오프셋 | 크기(B) | 필드 | 값 |
| ---: | ---: | --- | --- |
| 0 | 2 | magic | `A5 5A` |
| 2 | 1 | version | `04` |
| 3 | 1 | command | 3절의 명령 번호 |
| 4 | 2 | payload_len | payload 길이, 최대 4096 |
| 6 | 4 | request_id | 제어 명령은 `FFFFFFFF` |
| 10 | payload_len | payload | 명령별 형식 |
| 10 + payload_len | 4 | CRC32 | version부터 payload 끝까지 |

전체 길이는 14 + payload_len B다. 모든 정수는 little endian이고 제어 필드는 부호가 없다. CRC32는 Python `zlib.crc32`와 같은 값이다. magic, version, 길이, CRC가 틀린 프레임은 응답 없이 버린다.

`SUBMIT_REQUEST`(request_id `01020304`, image_id 7, D 5000 µs)의 22 B는 다음과 같다.

    A5 5A 04 0A 08 00 04 03 02 01 07 00 00 00 88 13 00 00 16 77 FE D9

## 3. 명령

| 방향 | 명령 | payload(B) | request_id | 성공 응답 |
| --- | --- | ---: | --- | --- |
| Host→보드 | `06` BEGIN_REGION | 13 | `FFFFFFFF` | ACK detail = 0 |
| Host→보드 | `07` WRITE_CHUNK | 5 + 데이터 | 영역 안 offset | ACK detail = offset + 데이터 길이 |
| Host→보드 | `08` COMMIT_REGION | 9 | `FFFFFFFF` | ACK detail = DDR에서 다시 읽은 CRC32 |
| Host→보드 | `0B` CONFIG_MODEL | 51 | `FFFFFFFF` | ACK detail = payload의 CRC32 |
| Host→보드 | `09` CHECK_READY | 16 | `FFFFFFFF` | ACK detail = 3 |
| Host→보드 | `03` SET_POLICY | 2 | `FFFFFFFF` | ACK detail = policy + 256 × max_batch |
| Host→보드 | `0A` SUBMIT_REQUEST | 8 | 요청 ID | ACK 없음, 나중에 RESULT |
| 보드→Host | `05` RESULT | 36 | 요청 ID | |
| 보드→Host | `02` ACK | 6 | 받은 명령의 ID | |
| Host→보드 | `0C` REPLAY_ARM | 20 | `FFFFFFFF` | ACK detail = payload의 CRC32 |
| Host→보드 | `0D` REPLAY_START | 4 | `FFFFFFFF` | ACK detail = run_id |
| 보드→Host | `0E` REPLAY_DONE | 20 | run_id | |
| Host→보드 | `0F` REPLAY_READ | 8 | 첫 결과 인덱스 | REPLAY_DATA |
| 보드→Host | `10` REPLAY_DATA | 8 + 40 × 개수 | 첫 결과 인덱스 | |
| Host→보드 | `11` INFO | 0 | `FFFFFFFF` | `12` INFO_DATA 184 B |

ACK의 payload는 `[command:u8, status:u8, detail:u32]`이고 status 0이 성공이다.

### 적재

- BEGIN_REGION: `[region:u8, ddr_offset:u32, size:u32, crc32:u32]`. region 0은 모델, 1은 이미지, 2는 재생 요청 기록이다. `ddr_offset`은 DDR 시작 기준이며 32 B로 정렬한다. 이전 적재 표시를 지우고, 다른 영역과 겹치면 거부한다.
- WRITE_CHUNK: `[region:u8, offset:u32, 데이터]`. offset은 영역 안에서 0부터 이어진다. 보드는 DDR에 쓴 뒤 ACK를 보내고 Host는 ACK를 받고 다음 청크를 보낸다. 청크는 32 B의 배수로 최대 4064 B, 기본 3072 B다. 끊기면 처음부터 다시 적재한다.
- COMMIT_REGION: `[region:u8, size:u32, crc32:u32]`. 보드가 DDR을 처음부터 다시 읽어 계산한 CRC32가 같을 때만 적재 완료로 표시한다.
- CONFIG_MODEL: `[layer_count:u8=3, image_stride:u16=784]` 뒤에 FC1, FC2, FC3 설정이 16 B씩 온다. 한 층은 `[in_dim:u16, out_dim:u16, row_bytes:u16, w_offset:u32, b_offset:u32, shift:u8, relu:u8]`이고 오프셋은 모델 영역 시작 기준이다.
- CHECK_READY: `[model_crc:u32, image_crc:u32, image_count:u32, config_crc:u32]`. 보드에 적재된 값과 모두 같을 때만 성공한다. 적재 뒤 처음이면 NPU를 초기화하고 배치 시간표 `T_exec`를 잰다.

### 실시간 요청

- SET_POLICY: `[policy:u8, max_batch:u8]`. policy는 0 FIFO, 1 SJF, 2 EDF이고 max_batch는 1~16이다. 실행 전에 한 번 보낸다. 처리 중인 요청이나 보낼 결과가 남아 있으면 거부한다. 큐는 비우고 적재한 데이터는 그대로 둔다. 모델이 하나라 SJF는 FIFO와 같은 순서로 동작한다.
- SUBMIT_REQUEST: `[image_id:u32, deadline_us:u32]`. 도착 시각은 프레임의 마지막 바이트를 받은 시각이고 `deadline_us`는 도착부터 허용하는 시간 D다. 처리 중인 요청끼리는 request_id가 달라야 한다. 잘못된 요청은 같은 ID의 RESULT에 오류 status를 담아 알린다.
- RESULT: `[image_id:u32, policy:u8, class:u8, status:u8, B:u8, batch_id:u32, arrival_us:u64, processing_us:u64, completion_us:u64]`. 시각은 보드 시계이고 `processing_us`는 배치 시작부터 완료까지다. status가 0이 아니면 class와 시간은 쓰지 않는다. 결과는 요청 순서와 다르게 올 수 있다.

### 재생

레코드와 payload의 구조체는 `host_replay.py` 머리 주석에 있다.

- REPLAY_ARM: region 2의 기록, 정책, B 상한을 정한다. 펌웨어는 기록 전체를 먼저 검사한다. 모델 0만 받고, 이미지 번호가 범위 안이고, 도착 시각이 작은 것부터이며 2³² µs보다 작고, D가 8종 이하여야 한다. 이전 큐와 가중치 읽기 누계를 지운다.
- REPLAY_START: ACK를 다 보낸 뒤 시작 시각 T0를 잡는다. 보드 타이머가 예정 시각에 요청을 큐에 넣는다. 실행 중에는 UART로 보내지 않고 결과를 DDR에 쓴다.
- REPLAY_DONE: 결과 수, 결과 기록의 CRC32, 실행 전체의 가중치 DDR 읽기 바이트(실측)를 담는다.
- REPLAY_READ, REPLAY_DATA: 결과를 한 번에 최대 102건씩 trace 순서로 읽는다. DONE 뒤에만 받는다.

### INFO

보드 상태를 바꾸지 않고 u32 46개를 돌려준다. NPU 준비 여부, `T_exec` 표, 배치당 NPU 사이클, 마지막 배치의 가중치 읽기 바이트, 정책 결정 시간, 수신 오류 수가 들어 있다. 순서는 `board_info.py`의 `NAMES`와 같다.

### status 값

| 값 | ACK | RESULT |
| ---: | --- | --- |
| 0 | 성공 | 성공 |
| 1 | payload 길이 오류 | 준비 안 됨 |
| 2 | 값 범위 오류 | 이미지 번호 오류 |
| 3 | 순서·상태 오류 | 큐 가득 참 |
| 4 | 처리 중 | request_id 중복 |
| 5 | DDR CRC 불일치 | D = 0 |
| 6 | 청크 순서·크기 오류 | D 종류 8개 초과 |
| 7 | 지원하지 않음 | |
| 8 | NPU 초기화 실패 | NPU 오류 |

## 4. DDR 배치

| 영역 | 시작 오프셋 | 크기(B) | 내용 |
| --- | ---: | ---: | --- |
| 모델 (region 0) | `0x00000000` | 2,762,816 | `ddr3_image.bin` |
| FC1 weight | `0x00000000` | 1,638,400 | 2048행 × 800 B (입력 784 B와 패딩 16 B) |
| FC2 weight | `0x00190000` | 1,048,576 | 512행 × 2048 B |
| FC3 weight | `0x00290000` | 5,120 | 10행 × 512 B |
| FC1 bias | `0x002A0000` | 8,192 | INT32 2048개 |
| FC2 bias | `0x002A2000` | 2,048 | INT32 512개 |
| FC3 bias | `0x002A2800` | 64 | INT32 10개와 패딩 24 B |
| 이미지 (region 1) | `0x00300000` | 7,840,000 | 10,000장 × 784 B |
| 요청 기록 (region 2) | `0x01000000` | 최대 1 MiB | 요청당 32 B |
| 재생 결과 | `0x01100000` | 1 MiB | 요청당 40 B, 최대 26,214건 |
| 펌웨어 요청 큐 | `0x02000000` | 4 MiB | 적재 영역으로 쓸 수 없다 |

오프셋은 DDR 시작(보드 AXI 주소 `0x80000000`) 기준이다. 가중치는 signed INT8, bias는 signed INT32다. 이미지 주소는 `0x00300000 + image_id × 784`이고 784는 32의 배수가 아니어서 홀수 번 이미지는 32 B 경계에서 16 B 어긋난다.

| 층 | 입력→출력 | 행 크기 | shift | ReLU |
| --- | --- | ---: | ---: | --- |
| FC1 | 784→2048 | 800 B | 11 | 1 |
| FC2 | 2048→512 | 2048 B | 9 | 1 |
| FC3 | 512→10 | 512 B | 11 | 0 |

저장소 파일의 CRC32는 모델 `830DACD5`, 이미지 `34E3B684`, 설정 `50EF6024`다. 다른 파일로 바꾸면 Host가 다시 계산한다.

## 5. 적재와 실행 순서

1. 모델 BEGIN_REGION → WRITE_CHUNK 반복 → COMMIT_REGION
2. CONFIG_MODEL
3. 이미지 BEGIN_REGION → WRITE_CHUNK 반복 → COMMIT_REGION
4. CHECK_READY. 성공하면 Host가 `preload_manifest.json`을 저장한다.
5. 실시간: CHECK_READY → SET_POLICY → SUBMIT_REQUEST 반복. RESULT는 보내는 동안 별도 스레드로 받는다.
6. 재생: CHECK_READY → region 2 적재 → 정책마다 ARM → START → DONE → READ 반복

Host의 데드라인 판정과 시간 계산은 [동작과 결과 분석](Host_UART_실시간_재생_동작과_결과_분석.md)에 있다.

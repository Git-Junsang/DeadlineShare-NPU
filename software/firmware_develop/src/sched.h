/* sched.h - 요청 큐와 batch 정책 (documents/design_references/06_스케줄러와_펌웨어.md)
 * 상대 데드라인 D가 같은 요청은 도착 순서가 곧 데드라인 순서다
 * 그래서 D마다 FIFO를 하나씩(최대 8개) 두고, 각 FIFO의 맨 앞만 비교해 순서를 정한다
 * 시각은 실행 시작(origin) 기준 us */
#ifndef SCHED_H
#define SCHED_H
#include "board.h"

#define POL_FIFO 0
#define POL_SJF  1
#define POL_EDF  2
#define MAX_B    16
#define MAX_CLASSES 8

typedef struct {
    u32 rid;            /* 요청 번호 */
    u32 image;
    u32 arr;            /* 도착 시각 */
    u32 seq;            /* 도착 순번, 재생에서는 trace 인덱스 */
} req_t;

void sched_reset(void);
/* 0 정상, -1 큐가 참, -2 D가 8종을 넘음 */
int  sched_push(const req_t *r, u32 D);
u32  sched_count(void);
/* 다음 batch를 out[0..B-1]에 담고 B를 돌려준다. 큐가 비면 0. T[b-1]은 B = b의 실행 시간 */
u32  sched_pick(u32 now, int policy, u32 bcap, const u32 *T, req_t *out);
u32  sched_classes(void);
/* DDR의 요청을 최대 budget개까지 LMB로 옮긴다 */
void sched_refill(u32 budget);

#endif

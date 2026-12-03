/* npu.h - npu_top 드라이버 */
#ifndef NPU_H
#define NPU_H
#include "board.h"
#include "sched.h"

typedef struct {
    u16 in, out, row_bytes;
    u32 w_off, b_off;           /* 모델 region 시작 기준 */
    u8  shift, relu;
} layer_cfg_t;

typedef struct {
    u32 model_off, model_size;  /* DDR region 0 */
    u32 image_off, image_count; /* DDR region 1 */
    layer_cfg_t l[3];
} model_t;

#define NPU_OK          0
#define NPU_ERR_ID     -1
#define NPU_ERR_CALIB  -2       /* MIG 보정이 안 끝남 */
#define NPU_ERR_BIAS   -3
#define NPU_ERR_BATCH  -4
#define NPU_ERR_CFG    -5

/* 레이어 설정이 NPU 한도 안인지 검사 (P = 64, slot 2 KiB, bias 4096개) */
int  npu_check_model(const model_t *m);
/* 레이어 CSR 설정, bias 로드, 할당 시작, batch 시간 측정 */
int  npu_init(const model_t *m, u32 n_active);

/* batch는 한 번에 하나만 실행한다 */
void npu_issue(const req_t *r, u32 B);
int  npu_poll(void);                       /* 0 실행 중, 1 완료, 음수 오류 */
u32  npu_class(u32 i, s32 *logit);         /* 완료 뒤에 읽는다 */
u32  npu_last_cycles(void);
u32  npu_last_wbytes(void);
u64  npu_total_wbytes(void);
void npu_clear_totals(void);

/* EDF가 쓰는 batch 시간 표, us, 인덱스 B-1 */
extern u32 npu_T[MAX_B];
extern u32 npu_cal_cycles[MAX_B];          /* START에서 done까지 사이클 */
extern u32 npu_cal_wall[MAX_B];            /* 펌웨어가 잰 실행 시간, us */
extern u32 npu_status_last;

#endif

#include "npu.h"
#include "npu_csr.h"
#include "hal.h"
#include "link.h"

/* 초기값은 RTL 시뮬레이션(N = 4, DDR 2.0 GB/s, 실험 보고서 06), npu_init이 보드 측정값으로 바꾼다
 * 시뮬레이션하지 않은 B는 max(1346.0, B x 430.9) + 이미지당 약 0.45 us로 채웠다 */
u32 npu_T[MAX_B] = { 1347, 1348, 1349, 1726, 2158, 2590, 3022, 3452,
                     3884, 4316, 4748, 5180, 5612, 6044, 6476, 6902 };
u32 npu_cal_cycles[MAX_B], npu_cal_wall[MAX_B], npu_status_last;

static const model_t *M;
static u32 cur_B;

static u32 tiles_of(u32 in) { return (in + 63) / 64; }

int npu_check_model(const model_t *m)
{
    u32 bidx0 = m->l[0].b_off;
    for (int i = 0; i < 3; i++) {
        const layer_cfg_t *L = &m->l[i];
        u32 t = tiles_of(L->in), beats = L->row_bytes / 32;
        if (L->in == 0 || L->in > 2048 || L->out == 0 || L->out > 2048) return -1;
        if (L->row_bytes % 32 || L->row_bytes < L->in || beats > 64) return -1;
        if (beats + 1 < 2 * t) return -1;                /* 마지막 64 B는 반만 차도 된다 */
        if (L->w_off % 32 || L->b_off % 4 || L->shift > 63 || L->relu > 1) return -1;
        if (i && L->in != m->l[i - 1].out) return -1;
        if (L->b_off < bidx0) return -1;
        u32 idx = (L->b_off - bidx0) / 4;
        if (idx + L->out > 4096) return -1;
        if (i && idx < (m->l[i - 1].b_off - bidx0) / 4 + m->l[i - 1].out) return -1;
        if ((u64)L->w_off + (u64)L->out * L->row_bytes > m->model_size) return -1;
        if ((u64)L->b_off + 4u * L->out > m->model_size) return -1;
    }
    if (m->l[0].in != IMAGE_BYTES || m->l[2].out != 10) return -1;
    if (bidx0 % 32) return -1;
    u32 lines = (m->l[2].b_off + 4u * m->l[2].out - bidx0 + 31) / 32;
    if (lines > 512) return -1;
    return 0;
}

static int wait_status(u32 bit, u32 limit_us)
{
    u64 t0 = hal_now_us();
    while (!((npu_status_last = hal_npu_rd(NPU_STATUS)) & bit)) {
        link_service();
        if (hal_now_us() - t0 > limit_us) return -1;
    }
    return 0;
}

int npu_init(const model_t *m, u32 n_active)
{
    if (hal_npu_rd(NPU_ID) != NPU_ID_VALUE) return NPU_ERR_ID;
    if (wait_status(ST_CALIB, 1000000)) return NPU_ERR_CALIB;
    if (npu_check_model(m)) return NPU_ERR_CFG;
    M = m;
    hal_npu_wr(NPU_CFG, n_active);                       /* alloc_en = 0 */
    hal_npu_wr(NPU_CTRL, CTRL_ERR_CLR | CTRL_CNT_CLR);
    u32 base = DDR_AXI_BASE + m->model_off, bidx0 = m->l[0].b_off;
    for (int i = 0; i < 3; i++) {
        const layer_cfg_t *L = &m->l[i];
        u32 t = tiles_of(L->in), lanes = L->in - 64 * (t - 1);
        hal_npu_wr(NPU_L_WADDR(i), base + L->w_off);
        hal_npu_wr(NPU_L_NOUT(i), L->out);
        hal_npu_wr(NPU_L_SHAPE(i), t | (lanes << 8) | ((u32)(L->row_bytes / 32) << 16) |
                                   ((u32)L->shift << 24) | ((u32)L->relu << 31));
        hal_npu_wr(NPU_L_BIAS(i), (L->b_off - bidx0) / 4);
    }
    hal_npu_wr(NPU_BIAS_ADDR, base + bidx0);
    hal_npu_wr(NPU_BIAS_LINES, (m->l[2].b_off + 4u * m->l[2].out - bidx0 + 31) / 32);
    hal_npu_hint(m->image_off, m->image_count);
    hal_npu_wr(NPU_CTRL, CTRL_BIAS_LOAD);
    if (wait_status(ST_BIAS_DONE, 100000)) return NPU_ERR_BIAS;
    hal_npu_wr(NPU_CFG, n_active | (1u << 8));           /* alloc_en = 1 */

    /* batch 시간 측정: B마다 두 번 실행해 긴 쪽에 여유 10 us를 더한다 */
    req_t r[MAX_B];
    for (u32 i = 0; i < MAX_B; i++) { r[i].image = i % m->image_count; r[i].rid = i; }
    for (u32 b = 1; b <= MAX_B; b++) {
        u32 worst = 0;
        for (int k = 0; k < 2; k++) {
            u64 t0 = hal_now_us();
            npu_issue(r, b);
            int s;
            while ((s = npu_poll()) == 0) {
                link_service();
                if (hal_now_us() - t0 > 100000) return NPU_ERR_BATCH;
            }
            if (s < 0) return NPU_ERR_BATCH;
            u32 w = (u32)(hal_now_us() - t0);
            if (w > worst) worst = w;
            npu_cal_cycles[b - 1] = npu_last_cycles();
        }
        npu_cal_wall[b - 1] = worst;
        npu_T[b - 1] = worst + 10;
    }
    hal_npu_wr(NPU_CTRL, CTRL_CNT_CLR);
    return NPU_OK;
}

void npu_issue(const req_t *r, u32 B)
{
    u32 base = DDR_AXI_BASE + M->image_off;
    for (u32 i = 0; i < B; i++)
        hal_npu_wr(NPU_IMG(i), base + r[i].image * IMAGE_BYTES);
    hal_npu_wr(NPU_BATCH, B);
    cur_B = B;
    hal_npu_wr(NPU_CTRL, CTRL_START);
}

int npu_poll(void)
{
    u32 s = hal_npu_rd(NPU_STATUS);
    npu_status_last = s;
    if (s & ST_ERRORS) return -1;
    if (s & ST_BUSY) return 0;
    return (s & ST_DONE) ? 1 : 0;
}

u32 npu_class(u32 i, s32 *logit)
{
    u32 v = hal_npu_rd(NPU_RES(i));
    if (logit) *logit = (s32)(int8_t)((v >> 8) & 0xFF);
    return (v >> 31) ? (v & 0xF) : 0xFFu;
}

u32 npu_last_cycles(void) { return hal_npu_rd(NPU_BATCH_CYC); }
u32 npu_last_wbytes(void) { return hal_npu_rd(NPU_WBYTES); }
u64 npu_total_wbytes(void)
{
    u32 lo = hal_npu_rd(NPU_TOT_WB_LO);
    return ((u64)hal_npu_rd(NPU_TOT_WB_HI) << 32) | lo;
}
void npu_clear_totals(void) { hal_npu_wr(NPU_CTRL, CTRL_CNT_CLR); }

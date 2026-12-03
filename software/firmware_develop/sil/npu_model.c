/* npu_model.c - npu_top의 C 모델. 추론 결과가 RTL과 비트 단위로 같다
 * batch 사이클 = max(134675, 43129 x B + 75), 100 MHz (RTL 시뮬레이션, 실험 보고서 06)
 * 레이어 설정은 펌웨어가 쓴 CSR에서 읽는다. 잘못 쓰면 Host의 예측 비교에서 드러난다 */
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "hal.h"
#include "npu_csr.h"

extern u8 *sil_ddr;

static u32 regs[0x400];
static int busy, done, bias_done, desc_err;
static u64 t_finish, tot_wb, tot_batches;
static u32 last_cyc, last_wb, cur_B;
static u32 res[16];
static u32 time_hi, wb_hi;

static u32 *cls_cache;                 /* class | logit << 8 | valid << 31 */
static u32 cache_off, cache_n;

#define R(o) regs[(o) >> 2]

static u32 ddr_off(u32 axi) { return axi - DDR_AXI_BASE; }

static u32 infer(u32 img_off)
{
    static __thread int8_t a[2048], b[2048];
    const int8_t *x = (const int8_t *)(sil_ddr + img_off);
    for (int i = 0; i < 784; i++) a[i] = x[i];
    int8_t *in = a, *out = b;
    u32 bias_base = ddr_off(R(NPU_BIAS_ADDR));
    for (int l = 0; l < 3; l++) {
        u32 sh = R(NPU_L_SHAPE(l));
        u32 tiles = sh & 0xFF, lanes = (sh >> 8) & 0x7F, beats = (sh >> 16) & 0x7F;
        u32 shift = (sh >> 24) & 0x3F, relu = sh >> 31;
        u32 nin = (tiles - 1) * 64 + lanes, nout = R(NPU_L_NOUT(l)) & 0xFFF;
        const int8_t *w = (const int8_t *)(sil_ddr + ddr_off(R(NPU_L_WADDR(l))));
        const int32_t *bias = (const int32_t *)(sil_ddr + bias_base) + (R(NPU_L_BIAS(l)) & 0xFFF);
        for (u32 r = 0; r < nout; r++) {
            int32_t acc = 0;
            const int8_t *wr = w + (size_t)r * beats * 32;
            for (u32 k = 0; k < nin; k++) acc += (int32_t)wr[k] * in[k];
            int32_t v = (acc + bias[r]) >> shift;
            if (relu) v = v < 0 ? 0 : (v > 127 ? 127 : v);
            else      v = v < -128 ? -128 : (v > 127 ? 127 : v);
            out[r] = (int8_t)v;
        }
        int8_t *t = in; in = out; out = t;
    }
    u32 best = 0;
    for (u32 k = 1; k < 10; k++) if (in[k] > in[best]) best = k;
    return best | ((u32)(u8)in[best] << 8) | (1u << 31);
}

typedef struct { u32 lo, hi; } span_t;
static void *worker(void *p)
{
    span_t *s = p;
    for (u32 i = s->lo; i < s->hi; i++) cls_cache[i] = infer(cache_off + i * IMAGE_BYTES);
    return 0;
}

void sil_npu_hint(u32 image_off, u32 count)
{
    enum { T = 12 };
    pthread_t th[T];
    span_t sp[T];
    free(cls_cache);
    cls_cache = calloc(count, sizeof *cls_cache);
    cache_off = image_off; cache_n = count;
    for (int t = 0; t < T; t++) {
        sp[t].lo = count * t / T; sp[t].hi = count * (t + 1) / T;
        pthread_create(&th[t], 0, worker, &sp[t]);
    }
    for (int t = 0; t < T; t++) pthread_join(th[t], 0);
    fprintf(stderr, "[sil] NPU model: %u images precomputed\n", count);
}

static u32 batch_cycles(u32 B)
{
    u32 c = 43129u * B + 75u;
    return c > 134675u ? c : 134675u;
}

static void update(void)
{
    if (busy && hal_now_us() >= t_finish) { busy = 0; done = 1; }
}

void sil_npu_wr(u32 off, u32 v)
{
    if (off >= 0x1000) return;
    if (off != NPU_CTRL) { R(off) = v; return; }
    if (v & CTRL_ERR_CLR) desc_err = 0;
    if (v & CTRL_CNT_CLR) { tot_wb = 0; tot_batches = 0; }
    if ((v & CTRL_BIAS_LOAD) && !busy) bias_done = 1;
    if ((v & CTRL_START) && !busy) {
        u32 B = R(NPU_BATCH) & 0x1F;
        int bad = (B == 0 || B > 16);
        for (u32 i = 0; i < B && !bad; i++) if (R(NPU_IMG(i)) & 0xF) bad = 1;
        if (bad) { desc_err = 1; return; }
        u32 wb = 0;
        for (int l = 0; l < 3; l++) wb += (R(NPU_L_NOUT(l)) & 0xFFF) * ((R(NPU_L_SHAPE(l)) >> 16) & 0x7F) * 32;
        for (u32 i = 0; i < 16; i++) res[i] = 0;
        for (u32 i = 0; i < B; i++) {
            u32 o = ddr_off(R(NPU_IMG(i)));
            u32 k = (o - cache_off) / IMAGE_BYTES;
            res[i] = (cls_cache && o >= cache_off && (o - cache_off) % IMAGE_BYTES == 0 && k < cache_n)
                     ? cls_cache[k] : infer(o);
        }
        cur_B = B;
        last_cyc = batch_cycles(B);
        last_wb = wb;
        tot_wb += wb; tot_batches++;
        busy = 1; done = 0;
        t_finish = hal_now_us() + last_cyc / 100;
    }
}

u32 sil_npu_rd(u32 off)
{
    update();
    switch (off) {
    case NPU_ID:        return NPU_ID_VALUE;
    case NPU_VERSION:   return 0x00010000u;
    case NPU_STATUS:    return (u32)busy | (u32)done << 1 | (u32)bias_done << 3 | ST_CALIB |
                               (busy ? 0 : ST_RING_EMPTY) | (u32)desc_err << 9;
    case NPU_BATCH_CYC: return last_cyc;
    case NPU_WBYTES:    return last_wb;
    case NPU_TOT_WB_LO: wb_hi = (u32)(tot_wb >> 32); return (u32)tot_wb;
    case NPU_TOT_WB_HI: return wb_hi;
    case NPU_TOT_BATCH: return (u32)tot_batches;
    case NPU_TIME_LO:   { u64 t = hal_now_us(); time_hi = (u32)(t >> 32); return (u32)t; }
    case NPU_TIME_HI:   return time_hi;
    default:
        if (off >= NPU_RES(0) && off < NPU_RES(16)) return done ? res[(off - NPU_RES(0)) / 4] : 0;
        return off < 0x1000 ? R(off) : 0;
    }
}

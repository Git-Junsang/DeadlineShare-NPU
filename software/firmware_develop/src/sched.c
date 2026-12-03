#include "sched.h"
#include "hal.h"

#define CAP 32768u                    /* class마다 DDR에 두는 개수 */
#define ENT 16u
#define FB  MAX_B                     /* LMB에 두는 앞쪽 개수 */

/* class FIFO = LMB의 앞쪽(최대 FB개) + DDR의 [dh, dt)
 * 정책은 앞쪽만 읽고, 빈자리는 메인 루프가 sched_refill()로 조금씩 채운다
 * MicroBlaze의 DDR 읽기는 한 번에 약 1.3 us라, 후보를 DDR에서 읽으면 결정이 최대 101 us 걸린다 */
typedef struct { u32 D, dh, dt, fh, fn; req_t f[FB]; } cls_t;
static cls_t cls[MAX_CLASSES];
static u32 ncls, total;

static u32 ent_off(u32 c, u32 i) { return OFF_QUEUE + c * CAP * ENT + (i % CAP) * ENT; }

static void ent_wr(u32 c, u32 i, const req_t *r)
{
    u32 o = ent_off(c, i);
    hal_ddr_wr32(o, r->rid); hal_ddr_wr32(o + 4, r->image);
    hal_ddr_wr32(o + 8, r->arr); hal_ddr_wr32(o + 12, r->seq);
}

static void ent_rd(u32 c, u32 i, req_t *r)
{
    u32 o = ent_off(c, i);
    r->rid = hal_ddr_rd32(o); r->image = hal_ddr_rd32(o + 4);
    r->arr = hal_ddr_rd32(o + 8); r->seq = hal_ddr_rd32(o + 12);
}

/* class c에서 k번째로 오래된 요청 */
static void peek(u32 c, u32 k, req_t *r)
{
    if (k < cls[c].fn) *r = cls[c].f[(cls[c].fh + k) % FB];
    else ent_rd(c, cls[c].dh + (k - cls[c].fn), r);    /* 아직 안 옮긴 요청 */
}

static u32 ccount(u32 c) { return cls[c].fn + (cls[c].dt - cls[c].dh); }

/* class c에서 오래된 순서로 k개 제거 */
static void pop(u32 c, u32 k)
{
    u32 a = (k < cls[c].fn) ? k : cls[c].fn;
    cls[c].fh = (cls[c].fh + a) % FB;
    cls[c].fn -= a;
    cls[c].dh += k - a;
}

void sched_reset(void) { ncls = 0; total = 0; }
u32  sched_count(void) { return total; }
u32  sched_classes(void) { return ncls; }

int sched_push(const req_t *r, u32 D)
{
    u32 c;
    for (c = 0; c < ncls && cls[c].D != D; c++) ;
    if (c == ncls) {
        if (ncls == MAX_CLASSES) return -2;
        cls[c].D = D; cls[c].dh = cls[c].dt = 0; cls[c].fh = cls[c].fn = 0;
        ncls++;
    }
    if (cls[c].dt == cls[c].dh && cls[c].fn < FB) {
        cls[c].f[(cls[c].fh + cls[c].fn) % FB] = *r;    /* DDR이 비었을 때만 (순서 유지) */
        cls[c].fn++;
    } else {
        if (cls[c].dt - cls[c].dh >= CAP) return -1;
        ent_wr(c, cls[c].dt, r);
        cls[c].dt++;
    }
    total++;
    return 0;
}

void sched_refill(u32 budget)
{
    for (u32 c = 0; c < ncls && budget; c++)
        while (budget && cls[c].fn < FB && cls[c].dh != cls[c].dt) {
            ent_rd(c, cls[c].dh, &cls[c].f[(cls[c].fh + cls[c].fn) % FB]);
            cls[c].dh++;
            cls[c].fn++;
            budget--;
        }
}

/* 정렬 기준: EDF (데드라인, 도착, seq), FIFO/SJF (도착, seq) */
static int before(int edf, const req_t *a, u32 Da, const req_t *b, u32 Db)
{
    if (edf) {
        u32 da = a->arr + Da, db = b->arr + Db;
        if (da != db) return da < db;
    }
    if (a->arr != b->arr) return a->arr < b->arr;
    return a->seq < b->seq;
}

u32 sched_pick(u32 now, int policy, u32 bcap, const u32 *T, req_t *out)
{
    u32 cur[MAX_CLASSES], take[MAX_CLASSES], dl[MAX_B], src[MAX_B];
    req_t nx[MAX_CLASSES];
    int edf = (policy == POL_EDF);
    u32 n = 0, c;

    if (!total) return 0;
    if (bcap < 1) bcap = 1;
    if (bcap > MAX_B) bcap = MAX_B;
    /* 모델이 M_big 하나라 SJF는 FIFO와 같은 순서다 (sim.py sjf_fixed16) */
    for (c = 0; c < ncls; c++) {
        cur[c] = 0; take[c] = 0;
        if (ccount(c)) peek(c, 0, &nx[c]);
    }
    /* class FIFO를 병합해 정책 순서로 후보를 뽑는다 */
    while (n < bcap && n < total) {
        int best = -1;
        for (c = 0; c < ncls; c++)
            if (cur[c] < ccount(c) &&
                (best < 0 || before(edf, &nx[c], cls[c].D, &nx[best], cls[best].D)))
                best = (int)c;
        out[n] = nx[best];
        dl[n] = nx[best].arr + cls[best].D;
        src[n] = (u32)best;
        n++;
        if (++cur[best] < ccount(best)) peek(best, cur[best], &nx[best]);
    }
    /* EDF의 B: 가장 이른 데드라인 안에 끝나는 최대 크기 (sim.py edf_dyn)
     * B = 1로도 늦는 요청의 데드라인은 빼고 본다 */
    u32 B = n;
    if (edf) {
        u32 late = now + T[0];
        for (B = n; B > 1; B--) {
            u32 m = 0xFFFFFFFFu; int live = 0;
            for (u32 i = 0; i < B; i++)
                if (dl[i] >= late) { live = 1; if (dl[i] < m) m = dl[i]; }
            if (!live || now + T[B - 1] <= m) break;
        }
    }
    for (c = 0; c < ncls; c++) take[c] = 0;
    for (u32 i = 0; i < B; i++) take[src[i]]++;
    for (c = 0; c < ncls; c++) {
        pop(c, take[c]);
        total -= take[c];
    }
    return B;
}

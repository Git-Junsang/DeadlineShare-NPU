/* main.c - MicroBlaze 펌웨어 (UART v4 명령, 요청 큐, batch 실행)
 * live 규약: software/host_develop/UART_v4_RTL_firmware_handoff.md
 * 재생 규약: software/host_develop/host_replay.py 머리말
 * 정책과 batch 크기: documents/design_references/06_스케줄러와_펌웨어.md */
#include "board.h"
#include "hal.h"
#include "crc32.h"
#include "link.h"
#include "sched.h"
#include "npu.h"
#include "npu_csr.h"

#define FW_VERSION 0x00010000u

/* 명령 번호 */
#define C_ACK        2
#define C_SET_POLICY 3
#define C_RESULT     5
#define C_BEGIN      6
#define C_CHUNK      7
#define C_COMMIT     8
#define C_READY      9
#define C_SUBMIT     10
#define C_CONFIG     11
#define C_ARM        0x0C
#define C_START      0x0D
#define C_DONE       0x0E
#define C_READ       0x0F
#define C_DATA       0x10
#define C_INFO       0x11      /* 보드 상태와 측정값 조회 */
#define C_INFO_DATA  0x12
#define CONTROL_ID   0xFFFFFFFFu

/* ACK 상태 */
#define A_OK        0
#define A_LEN       1          /* payload 길이 오류 */
#define A_ARG       2          /* 값이 범위 밖 */
#define A_STATE     3          /* 준비가 안 됐거나 모드가 다름 */
#define A_BUSY      4          /* 처리 중인 요청이나 결과가 있음 */
#define A_CRC       5          /* DDR을 다시 읽은 CRC가 다름 */
#define A_ORDER     6          /* chunk 순서나 크기가 다름 */
#define A_UNSUP     7          /* 지원하지 않음 */
#define A_NPU       8          /* NPU 초기화 실패 */

/* RESULT 상태, 0이면 정상 */
#define R_NOT_READY 1
#define R_BAD_IMAGE 2
#define R_QUEUE     3
#define R_DUP_ID    4
#define R_BAD_D     5
#define R_CLASSES   6
#define R_NPU       8

#define N_ACTIVE    16u        /* weight slot 수. DDR 지연 20사이클에서 최소 3 */
#define BATCH_TIMEOUT_US 200000u

typedef struct { u32 off, size, crc_exp, next, crc; u8 begun, committed; } region_t;
static region_t reg[3];
static u8  cfg_raw[51];
static u8  cfg_ok;
static u32 cfg_crc;
static model_t model;
static u8  npu_ready;
static int npu_init_err;

enum { M_IDLE, M_LIVE, M_ARMED, M_RUN, M_DONE };
static int  mode = M_IDLE;
static u8   policy, bcap;
static u64  origin;                /* 실행 시작 시각, 보드 us */
static u32  batch_id;
static u32  seq;

/* 실행 중인 batch */
static u8   running;
static u32  run_B, t_start;
static req_t run_r[MAX_B];

/* live 요청 번호의 중복 검사용 해시 (선형 탐사)
 * 지울 때 뒤 항목을 당겨 빈칸을 남긴다. 삭제 표시(tombstone)를 쓰면 요청 2,048개 뒤부터
 * 찾을 때마다 표 전체를 훑는다 (요청당 약 270 us) */
#define HSZ 2048u
#define LIVE_MAX 1024u
static u32 hkey[HSZ];
static u8  hused[HSZ];          /* 0 빈칸, 1 사용 */
static u32 live_inflight;

/* 재생 */
static u32 rp_crc, rp_count, rp_trace, rp_result, rp_run;
static u32 rp_next, rp_done;
/* 재생 결과는 여기 모았다가 다음 batch가 도는 동안 DDR에 쓴다
 * batch 사이에 쓰면 B = 16에서 최대 350 us 동안 NPU가 쉰다 */
typedef struct { u32 w[10]; u32 off; } rrec_t;
#define PEND_N 64u
static rrec_t pend[PEND_N];
static u32 pend_h, pend_n;
static void pend_flush_one(void);
static u32 rp_arr, rp_rid, rp_img, rp_D;   /* 다음 trace 레코드 */

/* INFO 응답에 넣는 통계 */
static u32 dec_max_us, dec_sum_us, dec_n, inject_late_max;

static void ack(u8 cmd, u32 id, u8 status, u32 detail)
{
    u8 p[6];
    p[0] = cmd; p[1] = status; st32(p + 2, detail);
    link_send(C_ACK, id, p, 6);
}

static u32 now_rel(void) { return (u32)(hal_now_us() - origin); }

static u32 h_hash(u32 k) { return (k * 2654435761u) & (HSZ - 1); }
static int h_find(u32 k)
{
    u32 i = h_hash(k);
    for (u32 n = 0; n < HSZ && hused[i]; n++, i = (i + 1) & (HSZ - 1))
        if (hkey[i] == k) return (int)i;
    return -1;
}
static void h_add(u32 k)
{
    u32 i = h_hash(k);
    while (hused[i]) i = (i + 1) & (HSZ - 1);
    hused[i] = 1; hkey[i] = k;
}
static void h_del(u32 k)
{
    int f = h_find(k);
    if (f < 0) return;
    u32 i = (u32)f, j = i;
    for (;;) {
        hused[i] = 0;
        for (;;) {                       /* i로 당겨도 되는 항목을 찾는다 */
            j = (j + 1) & (HSZ - 1);
            if (!hused[j]) return;
            u32 h = h_hash(hkey[j]);
            int stays = (i <= j) ? (i < h && h <= j) : (i < h || h <= j);
            if (!stays) break;
        }
        hkey[i] = hkey[j]; hused[i] = 1; i = j;
    }
}
static void h_clear(void) { for (u32 i = 0; i < HSZ; i++) hused[i] = 0; }

static int busy(void) { return running || sched_count() || mode == M_RUN || !link_tx_empty(); }

static int overlaps(u32 a, u32 an, u32 b, u32 bn) { return a < b + bn && b < a + an; }

static u32 ddr_crc(u32 off, u32 n)
{
    u32 s = 0xFFFFFFFFu, i = 0;
    for (; i + 4 <= n; i += 4) {
        u32 w = hal_ddr_rd32(off + i);
        s = crc32_step(s, (u8)w); s = crc32_step(s, (u8)(w >> 8));
        s = crc32_step(s, (u8)(w >> 16)); s = crc32_step(s, (u8)(w >> 24));
        if ((i & 0xFFFF) == 0) link_service();
    }
    for (; i < n; i++) s = crc32_step(s, hal_ddr_rd8(off + i));
    return ~s;
}

/* DDR 적재 */
static void on_begin(const frame_t *f)
{
    const u8 *p = f->payload;
    if (f->len != 13) { ack(C_BEGIN, f->id, A_LEN, 0); return; }
    u32 r = p[0], off = ld32(p + 1), size = ld32(p + 5), crc = ld32(p + 9);
    if (r > 2) { ack(C_BEGIN, f->id, A_ARG, 0); return; }
    if (busy()) { ack(C_BEGIN, f->id, A_BUSY, 0); return; }
    if (!size || off % 32 || (u64)off + size > DDR_SIZE ||
        overlaps(off, size, OFF_QUEUE, QUEUE_BYTES) ||
        overlaps(off, size, OFF_RESULTS, REPLAY_BYTES) ||
        (r == 1 && size % IMAGE_BYTES) || (r == 2 && (size % 32 || size > REPLAY_BYTES))) {
        ack(C_BEGIN, f->id, A_ARG, 0); return;
    }
    for (u32 o = 0; o < 3; o++)
        if (o != r && (reg[o].begun || reg[o].committed) &&
            overlaps(off, size, reg[o].off, reg[o].size)) {
            ack(C_BEGIN, f->id, A_ARG, o); return;
        }
    reg[r].off = off; reg[r].size = size; reg[r].crc_exp = crc;
    reg[r].next = 0; reg[r].begun = 1; reg[r].committed = 0;
    if (r < 2) npu_ready = 0;        /* 모델이나 이미지가 바뀌면 다시 초기화 */
    mode = M_IDLE;                   /* live, 재생 준비 취소 */
    ack(C_BEGIN, f->id, A_OK, 0);
}

static void on_chunk(const frame_t *f)
{
    const u8 *p = f->payload;
    if (f->len < 6) { ack(C_CHUNK, f->id, A_LEN, 0); return; }
    u32 r = p[0], off = ld32(p + 1), n = f->len - 5u;
    if (r > 2 || !reg[r].begun) { ack(C_CHUNK, f->id, A_STATE, 0); return; }
    if (off != reg[r].next || f->id != off || off + n > reg[r].size) {
        ack(C_CHUNK, f->id, A_ORDER, reg[r].next); return;
    }
    u32 d = reg[r].off + off, i = 0;
    const u8 *s = p + 5;
    if ((d & 3) == 0)
        for (; i + 4 <= n; i += 4)
            hal_ddr_wr32(d + i, ld32(s + i));
    for (; i < n; i++) hal_ddr_wr8(d + i, s[i]);
    (void)hal_ddr_rd8(d + n - 1);          /* 쓰기가 DDR에 닿을 때까지 기다린다 */
    reg[r].next = off + n;
    ack(C_CHUNK, f->id, A_OK, off + n);
}

static void on_commit(const frame_t *f)
{
    const u8 *p = f->payload;
    if (f->len != 9) { ack(C_COMMIT, f->id, A_LEN, 0); return; }
    u32 r = p[0], size = ld32(p + 1), crc = ld32(p + 5);
    if (r > 2 || !reg[r].begun) { ack(C_COMMIT, f->id, A_STATE, 0); return; }
    if (size != reg[r].size || reg[r].next != size || crc != reg[r].crc_exp) {
        ack(C_COMMIT, f->id, A_ORDER, reg[r].next); return;
    }
    u32 got = ddr_crc(reg[r].off, size);
    reg[r].crc = got;
    reg[r].begun = 0;
    reg[r].committed = (got == crc);
    ack(C_COMMIT, f->id, got == crc ? A_OK : A_CRC, got);
}

static void on_config(const frame_t *f)
{
    const u8 *p = f->payload;
    if (f->len != 51) { ack(C_CONFIG, f->id, A_LEN, 0); return; }
    if (busy()) { ack(C_CONFIG, f->id, A_BUSY, 0); return; }
    if (p[0] != 3 || ld16(p + 1) != IMAGE_BYTES) { ack(C_CONFIG, f->id, A_ARG, 0); return; }
    model_t m = model;
    for (int i = 0; i < 3; i++) {
        const u8 *q = p + 3 + 16 * i;
        m.l[i].in = ld16(q); m.l[i].out = ld16(q + 2); m.l[i].row_bytes = ld16(q + 4);
        m.l[i].w_off = ld32(q + 6); m.l[i].b_off = ld32(q + 10);
        m.l[i].shift = q[14]; m.l[i].relu = q[15];
    }
    m.model_size = 0xFFFFFFFFu;               /* 크기는 CHECK_READY에서 검사 */
    if (npu_check_model(&m)) { ack(C_CONFIG, f->id, A_ARG, 1); return; }
    for (int i = 0; i < 51; i++) cfg_raw[i] = p[i];
    for (int i = 0; i < 3; i++) model.l[i] = m.l[i];
    cfg_crc = crc32_of(p, 51);
    cfg_ok = 1;
    npu_ready = 0;
    ack(C_CONFIG, f->id, A_OK, cfg_crc);
}

static void on_ready(const frame_t *f)
{
    const u8 *p = f->payload;
    if (f->len != 16) { ack(C_READY, f->id, A_LEN, 0); return; }
    u32 mcrc = ld32(p), icrc = ld32(p + 4), cnt = ld32(p + 8), ccrc = ld32(p + 12);
    if (busy()) { ack(C_READY, f->id, A_BUSY, 0); return; }
    if (!reg[0].committed || reg[0].crc != mcrc || !reg[1].committed || reg[1].crc != icrc ||
        reg[1].size / IMAGE_BYTES != cnt || !cfg_ok || cfg_crc != ccrc) {
        ack(C_READY, f->id, A_STATE, (reg[0].committed ? 1 : 0) | (reg[1].committed ? 2 : 0) |
                                     (cfg_ok ? 4 : 0));
        return;
    }
    if (!npu_ready) {
        model.model_off = reg[0].off; model.model_size = reg[0].size;
        model.image_off = reg[1].off; model.image_count = cnt;
        npu_init_err = npu_init(&model, N_ACTIVE);
        if (npu_init_err) {
            ack(C_READY, f->id, A_NPU, (u32)(-npu_init_err) | (npu_status_last << 8));
            return;
        }
        npu_ready = 1;
    }
    if (mode == M_DONE) mode = M_IDLE;
    ack(C_READY, f->id, A_OK, 3);
}

/* live 모드 */
static void on_policy(const frame_t *f)
{
    const u8 *p = f->payload;
    if (f->len != 2) { ack(C_SET_POLICY, f->id, A_LEN, 0); return; }
    if (p[0] > 2 || p[1] < 1 || p[1] > 16) { ack(C_SET_POLICY, f->id, A_ARG, 0); return; }
    if (busy()) { ack(C_SET_POLICY, f->id, A_BUSY, 0); return; }
    if (!npu_ready) { ack(C_SET_POLICY, f->id, A_STATE, 0); return; }
    policy = p[0]; bcap = p[1];
    sched_reset(); h_clear(); live_inflight = 0; seq = 0;
    origin = hal_now_us();
    mode = M_LIVE;
    ack(C_SET_POLICY, f->id, A_OK, (u32)policy | ((u32)bcap << 8));
}

static void result_frame(u32 rid, u32 image, u8 cls, u8 status, u8 B, u32 bid,
                         u64 arr, u64 proc, u64 done)
{
    u8 p[36];
    st32(p, image); p[4] = policy; p[5] = cls; p[6] = status; p[7] = B;
    st32(p + 8, bid); st64(p + 12, arr); st64(p + 20, proc); st64(p + 28, done);
    link_send(C_RESULT, rid, p, 36);
}

static void on_submit(const frame_t *f)
{
    const u8 *p = f->payload;
    if (f->len != 8) return;                  /* 응답할 요청 번호를 믿을 수 없다 */
    u32 image = ld32(p), D = ld32(p + 4);
    u64 t = f->t_us;
    u8 st = 0;
    if (mode != M_LIVE || !npu_ready) st = R_NOT_READY;
    else if (f->id == CONTROL_ID || image >= model.image_count) st = R_BAD_IMAGE;
    else if (!D) st = R_BAD_D;
    else if (h_find(f->id) >= 0) st = R_DUP_ID;
    else if (live_inflight >= LIVE_MAX) st = R_QUEUE;
    if (!st) {
        req_t r = { f->id, image, (u32)(t - origin), seq++ };
        int e = sched_push(&r, D);
        if (e == -1) st = R_QUEUE;
        else if (e == -2) st = R_CLASSES;
        else { h_add(f->id); live_inflight++; }
    }
    if (st) result_frame(f->id, image, 0, st, 0, 0, t, 0, t);
}

/* 재생 모드 */
static void rp_load(u32 i)
{
    u32 o = rp_trace + i * 32;
    rp_rid = hal_ddr_rd32(o); rp_img = hal_ddr_rd32(o + 4);
    rp_arr = hal_ddr_rd32(o + 8);            /* 상위 워드는 ARM에서 0인지 확인 */
    rp_D = hal_ddr_rd32(o + 16);
}

static void on_arm(const frame_t *f)
{
    const u8 *p = f->payload;
    if (f->len != 20) { ack(C_ARM, f->id, A_LEN, 0); return; }
    u32 crc = ld32(p), count = ld32(p + 4), tb = ld32(p + 8), rb = ld32(p + 12);
    u8 pol = p[16], cap = p[17], mask = p[18], flags = p[19];
    if (busy() || (mode == M_LIVE && live_inflight)) { ack(C_ARM, f->id, A_BUSY, 0); return; }
    if (!npu_ready || !reg[2].committed || reg[2].crc != crc) { ack(C_ARM, f->id, A_STATE, 0); return; }
    if (pol > 2 || cap < 1 || cap > 16 || flags != 1 || mask != 1 || !count ||
        tb != reg[2].off || (u64)count * 32 > reg[2].size || rb != OFF_RESULTS ||
        (u64)count * 40 > REPLAY_BYTES) {
        ack(C_ARM, f->id, mask & 2 ? A_UNSUP : A_ARG, 0); return;
    }
    /* trace 검사: 모델 0, 이미지 번호, 도착 순서, D 8종 이하 */
    u32 Ds[MAX_CLASSES], nd = 0, prev = 0;
    for (u32 i = 0; i < count; i++) {
        u32 o = tb + i * 32;
        u32 img = hal_ddr_rd32(o + 4), alo = hal_ddr_rd32(o + 8), ahi = hal_ddr_rd32(o + 12);
        u32 D = hal_ddr_rd32(o + 16), mid = hal_ddr_rd8(o + 20);
        u32 k;
        if (mid != 0 || img >= model.image_count || !D || ahi || alo < prev) {
            ack(C_ARM, f->id, mid ? A_UNSUP : A_ARG, i); return;
        }
        prev = alo;
        for (k = 0; k < nd && Ds[k] != D; k++) ;
        if (k == nd) {
            if (nd == MAX_CLASSES) { ack(C_ARM, f->id, A_UNSUP, i); return; }
            Ds[nd++] = D;
        }
        if ((i & 1023) == 0) link_service();
    }
    rp_crc = crc; rp_count = count; rp_trace = tb; rp_result = rb;
    policy = pol; bcap = cap;
    sched_reset(); h_clear(); live_inflight = 0;
    npu_clear_totals();
    mode = M_ARMED;
    ack(C_ARM, f->id, A_OK, crc32_of(p, 20));
}

static void on_start(const frame_t *f)
{
    if (f->len != 4) { ack(C_START, f->id, A_LEN, 0); return; }
    if (mode != M_ARMED || running) { ack(C_START, f->id, A_STATE, 0); return; }
    rp_run = ld32(f->payload);
    ack(C_START, f->id, A_OK, rp_run);
    while (!link_tx_empty()) link_service();   /* ACK를 다 보낸 뒤가 T0 */
    origin = hal_now_us();
    rp_next = 0; rp_done = 0; seq = 0; inject_late_max = 0;
    pend_h = 0; pend_n = 0;
    rp_load(0);
    mode = M_RUN;
}

static void replay_inject(void)
{
    if (mode != M_RUN) return;
    u32 now = now_rel();
    while (rp_next < rp_count && now >= rp_arr) {
        req_t r = { rp_rid, rp_img, now, rp_next };
        if (now - rp_arr > inject_late_max) inject_late_max = now - rp_arr;
        sched_push(&r, rp_D);                 /* D 종류와 개수는 ARM에서 확인 */
        if (++rp_next < rp_count) rp_load(rp_next);
        now = now_rel();
    }
}

static void replay_finish(void)
{
    while (pend_n) pend_flush_one();
    u32 crc = ddr_crc(rp_result, rp_count * 40);
    u8 p[20];
    st32(p, rp_run); st32(p + 4, rp_count); st32(p + 8, crc); st64(p + 12, npu_total_wbytes());
    link_send(C_DONE, rp_run, p, 20);
    mode = M_DONE;
}

static void on_read(const frame_t *f)
{
    const u8 *p = f->payload;
    if (f->len != 8) { ack(C_READ, f->id, A_LEN, 0); return; }
    u32 first = ld32(p), n = ld16(p + 4);
    if (mode != M_DONE) { ack(C_READ, f->id, A_STATE, 0); return; }
    if (!n || ld16(p + 6) || (u64)first + n > rp_count || 8 + 40 * n > MAX_PAYLOAD) {
        ack(C_READ, f->id, A_ARG, 0); return;
    }
    static u8 buf[MAX_PAYLOAD];
    st32(buf, first); st16(buf + 4, (u16)n); st16(buf + 6, 0);
    for (u32 i = 0; i < 40 * n; i += 4) st32(buf + 8 + i, hal_ddr_rd32(rp_result + first * 40 + i));
    link_send(C_DATA, first, buf, 8 + 40 * n);
}

/* INFO 응답. 워드 순서는 Host의 board_info.py와 맞춘다 */
static void on_info(const frame_t *f)
{
    static u8 b[4 * 64];
    u32 k = 0;
#define PUT(v) do { st32(b + 4 * k, (u32)(v)); k++; } while (0)
    PUT(FW_VERSION); PUT(npu_ready); PUT(N_ACTIVE); PUT((u32)npu_init_err);
    for (int i = 0; i < MAX_B; i++) PUT(npu_T[i]);
    for (int i = 0; i < MAX_B; i++) PUT(npu_cal_cycles[i]);
    PUT(npu_last_wbytes()); PUT(dec_max_us); PUT(dec_n ? dec_sum_us / dec_n : 0);
    PUT(inject_late_max); PUT(link_crc_errors); PUT(link_drops); PUT(link_bad_header);
    PUT(batch_id); PUT(npu_status_last); PUT(mode);
#undef PUT
    link_send(C_INFO_DATA, f->id, b, 4 * k);
}

static void replay_inject(void);

static void start_batch(void)
{
    u64 t0 = hal_now_us();
    u32 now = (u32)(t0 - origin);
    u32 B = sched_pick(now, policy, bcap, npu_T, run_r);
    if (!B) return;
    u32 dt = (u32)(hal_now_us() - t0);
    if (dt > dec_max_us) dec_max_us = dt;
    dec_sum_us += dt; dec_n++;
    run_B = B;
    t_start = now_rel();
    npu_issue(run_r, B);
    running = 1;
}

static void pend_flush_one(void)
{
    const rrec_t *q = &pend[pend_h];
    for (u32 k = 0; k < 10; k++) hal_ddr_wr32(q->off + 4 * k, q->w[k]);
    pend_h = (pend_h + 1) % PEND_N;
    pend_n--;
}

static void finish_batch(int ok)
{
    u32 t_done = now_rel();
    u32 bid = batch_id++;
    for (u32 i = 0; i < run_B; i++) {
        s32 lg;
        u32 c = ok ? npu_class(i, &lg) : 0xFF;
        u8 st = (c > 9) ? R_NPU : 0;
        const req_t *r = &run_r[i];
        if (mode == M_RUN) {
            if (pend_n == PEND_N) pend_flush_one();
            rrec_t *q = &pend[(pend_h + pend_n) % PEND_N];
            q->off = rp_result + r->seq * 40;
            q->w[0] = r->rid; q->w[1] = r->image;
            q->w[2] = (u32)(st ? 0 : c) << 8 | (u32)st << 16 | (u32)run_B << 24;
            q->w[3] = bid;
            q->w[4] = r->arr;   q->w[5] = 0;
            q->w[6] = t_start;  q->w[7] = 0;
            q->w[8] = t_done;   q->w[9] = 0;
            pend_n++;
            rp_done++;
        } else {
            result_frame(r->rid, r->image, st ? 0 : (u8)c, st, (u8)run_B, bid,
                         origin + r->arr, t_done - t_start, origin + t_done);
            h_del(r->rid);
            live_inflight--;
        }
    }
    if (!ok) hal_npu_wr(NPU_CTRL, CTRL_ERR_CLR);
    running = 0;
}

static void handle(const frame_t *f)
{
    switch (f->cmd) {
    case C_BEGIN:      on_begin(f);  break;
    case C_CHUNK:      on_chunk(f);  break;
    case C_COMMIT:     on_commit(f); break;
    case C_CONFIG:     on_config(f); break;
    case C_READY:      on_ready(f);  break;
    case C_SET_POLICY: on_policy(f); break;
    case C_SUBMIT:     on_submit(f); break;
    case C_ARM:        on_arm(f);    break;
    case C_START:      on_start(f);  break;
    case C_READ:       on_read(f);   break;
    case C_INFO:       on_info(f);   break;
    default:           ack(f->cmd, f->id, A_UNSUP, 0); break;
    }
}

int main(void)
{
    hal_init();
    crc32_init();
    link_init();
    {   /* MIG 보정을 최대 2초 기다린다 */
        u64 t0 = hal_now_us();
        while (!(hal_npu_rd(NPU_STATUS) & ST_CALIB) && hal_now_us() - t0 < 2000000u) ;
    }
    for (;;) {
        frame_t f;
        link_service();
        while (link_get(&f)) {
            handle(&f);
            link_release();
            link_service();
        }
        if (mode == M_RUN) replay_inject();
        sched_refill(2);
        if (running) {
            int s = npu_poll();
            if (!s && now_rel() - t_start > BATCH_TIMEOUT_US) s = -1;
            if (s) finish_batch(s > 0);
        }
        if (!running && (mode == M_LIVE || mode == M_RUN) && sched_count())
            start_batch();
        if (pend_n) pend_flush_one();        /* NPU가 도는 동안 쓴다 */
        if (mode == M_RUN && rp_done == rp_count && !running)
            replay_finish();
    }
}

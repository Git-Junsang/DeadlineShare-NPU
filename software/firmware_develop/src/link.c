#include "link.h"
#include "crc32.h"
#include "hal.h"

/* RX: payload 64 B 이하는 small slot, 그보다 크면 big slot에 받는다. 도착 순서는 order에 남긴다
 * Host가 큰 프레임마다 ACK를 기다리므로 big slot은 2개면 된다 */
#define SMALL_N   32u
#define SMALL_SZ  64u
#define BIG_N     2u
#define SLOTS     (SMALL_N + BIG_N)

static u8  small_buf[SMALL_N][SMALL_SZ];
static u8  big_buf[BIG_N][MAX_PAYLOAD];
static frame_t slot[SLOTS];
static u8  slot_busy[SLOTS];
static u8  order[SLOTS];
static u32 ord_head, ord_tail, ord_cnt;

u32 link_crc_errors, link_drops, link_bad_header;

enum { R_M0, R_M1, R_HDR, R_PAY, R_CRC };
static int  rs = R_M0;
static u8   hdr[8];
static u32  hcnt, pcnt, crc_state, crc_rx;
static int  cur = -1;               /* 채우는 중인 slot, -1이면 payload를 버린다 */
static u16  cur_len;

static int grab_slot(u16 len)
{
    u32 lo = (len <= SMALL_SZ) ? 0 : SMALL_N, hi = (len <= SMALL_SZ) ? SMALL_N : SLOTS;
    for (u32 i = lo; i < hi; i++)
        if (!slot_busy[i]) { slot_busy[i] = 1; return (int)i; }
    return -1;
}

static void rx_byte(u8 b)
{
    switch (rs) {
    case R_M0: if (b == 0xA5) rs = R_M1; break;
    case R_M1: rs = (b == 0x5A) ? R_HDR : (b == 0xA5 ? R_M1 : R_M0);
               hcnt = 0; crc_state = 0xFFFFFFFFu; break;
    case R_HDR:
        hdr[hcnt++] = b;
        crc_state = crc32_step(crc_state, b);
        if (hcnt == 8) {
            cur_len = ld16(hdr + 2);
            if (hdr[0] != 4 || cur_len > MAX_PAYLOAD) { link_bad_header++; rs = R_M0; break; }
            cur = grab_slot(cur_len);
            if (cur < 0) link_drops++;
            pcnt = 0; crc_rx = 0;
            rs = cur_len ? R_PAY : R_CRC;
        }
        break;
    case R_PAY:
        if (cur >= 0) slot[cur].payload[pcnt] = b;
        crc_state = crc32_step(crc_state, b);
        if (++pcnt == cur_len) { rs = R_CRC; pcnt = 0; }
        break;
    case R_CRC:
        crc_rx |= (u32)b << (8 * pcnt);
        if (++pcnt == 4) {
            rs = R_M0;
            if (cur < 0) break;
            if (crc_rx != ~crc_state) {
                link_crc_errors++;
                slot_busy[cur] = 0;
            } else {
                slot[cur].cmd  = hdr[1];
                slot[cur].len  = cur_len;
                slot[cur].id   = ld32(hdr + 4);
                slot[cur].t_us = hal_now_us();
                order[ord_tail] = (u8)cur;
                ord_tail = (ord_tail + 1) % SLOTS;
                ord_cnt++;
            }
            cur = -1;
        }
        break;
    }
}

/* TX 링 버퍼 */
#define TX_SZ 24576u
static u8  tx[TX_SZ];
static u32 tx_head, tx_cnt;

void link_service(void)
{
    u8 b;
    int n = 0;
    while (n < 64 && hal_uart_rx(&b)) { rx_byte(b); n++; }
    while (tx_cnt && hal_uart_tx_room()) {
        hal_uart_tx(tx[tx_head]);
        tx_head = (tx_head + 1) % TX_SZ;
        tx_cnt--;
    }
    hal_uart_flush();
}

void link_init(void)
{
    for (u32 i = 0; i < SMALL_N; i++) slot[i].payload = small_buf[i];
    for (u32 i = 0; i < BIG_N; i++) slot[SMALL_N + i].payload = big_buf[i];
}

int link_get(frame_t *f)
{
    if (!ord_cnt) return 0;
    *f = slot[order[ord_head]];
    return 1;
}

void link_release(void)
{
    slot_busy[order[ord_head]] = 0;
    ord_head = (ord_head + 1) % SLOTS;
    ord_cnt--;
}

int link_tx_empty(void) { return tx_cnt == 0; }
u32 link_tx_free(void) { return TX_SZ - tx_cnt; }

static void tx_put(const u8 *p, u32 n, u32 *crc)
{
    for (u32 i = 0; i < n; i++) {
        tx[(tx_head + tx_cnt) % TX_SZ] = p[i];
        tx_cnt++;
        if (crc) *crc = crc32_step(*crc, p[i]);
    }
}

void link_send2(u8 cmd, u32 id, const u8 *a, u32 na, const u8 *b, u32 nb)
{
    u8 h[10], c[4];
    u32 crc = 0xFFFFFFFFu, need = 14 + na + nb;
    while (link_tx_free() < need)          /* 자리가 날 때까지 보낸다 */
        link_service();
    h[0] = 0xA5; h[1] = 0x5A; h[2] = 4; h[3] = cmd;
    st16(h + 4, (u16)(na + nb));
    st32(h + 6, id);
    tx_put(h, 2, 0);
    tx_put(h + 2, 8, &crc);
    tx_put(a, na, &crc);
    tx_put(b, nb, &crc);
    st32(c, ~crc);
    tx_put(c, 4, 0);
    link_service();
}

void link_send(u8 cmd, u32 id, const u8 *payload, u32 len)
{
    link_send2(cmd, id, payload, len, 0, 0);
}

/* hal_sil.c - SIL용 Linux HAL. UART는 pty, DDR은 RAM 64 MiB, NPU는 npu_model.c
 * 시작할 때 "PTY <경로>"를 출력한다 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>
#include "hal.h"

#define SIL_DDR_BYTES (64u << 20)
u8 *sil_ddr;

void sil_npu_wr(u32 off, u32 v);
u32  sil_npu_rd(u32 off);
void sil_npu_hint(u32 image_off, u32 count);

static int mfd;
static u8  rxb[65536], txb[65536];
static int rxn, rxp, txn;
static struct timespec t0;

void hal_init(void)
{
    sil_ddr = calloc(SIL_DDR_BYTES, 1);
    mfd = posix_openpt(O_RDWR | O_NOCTTY);
    if (!sil_ddr || mfd < 0 || grantpt(mfd) || unlockpt(mfd)) { perror("pty"); exit(1); }
    const char *name = ptsname(mfd);
    int sfd = open(name, O_RDWR | O_NOCTTY);         /* 닫으면 raw 모드가 풀린다 */
    struct termios t;
    tcgetattr(sfd, &t);
    cfmakeraw(&t);
    tcsetattr(sfd, TCSANOW, &t);
    fcntl(mfd, F_SETFL, fcntl(mfd, F_GETFL) | O_NONBLOCK);
    clock_gettime(CLOCK_MONOTONIC, &t0);
    printf("PTY %s\n", name);
    fflush(stdout);
}

int hal_uart_rx(u8 *b)
{
    if (rxp == rxn) {
        int n = (int)read(mfd, rxb, sizeof rxb);
        if (n <= 0) { rxp = rxn = 0; return 0; }
        rxn = n; rxp = 0;
    }
    *b = rxb[rxp++];
    return 1;
}
int  hal_uart_tx_room(void) { return txn < (int)sizeof txb; }
void hal_uart_tx(u8 b)      { txb[txn++] = b; }
void hal_uart_flush(void)
{
    int off = 0, spins = 0;
    while (off < txn) {
        int n = (int)write(mfd, txb + off, (size_t)(txn - off));
        if (n > 0) { off += n; spins = 0; continue; }
        if (errno != EAGAIN || ++spins > 20000) {    /* 읽는 쪽이 없으면 약 1초 뒤 포기 */
            fprintf(stderr, "[sil] dropped %d TX bytes\n", txn - off);
            break;
        }
        usleep(50);
    }
    txn = 0;
}

u64 hal_now_us(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (u64)(t.tv_sec - t0.tv_sec) * 1000000u + (u64)((t.tv_nsec - t0.tv_nsec) / 1000);
}

static void ddr_check(u32 off, u32 n)
{
    if ((u64)off + n > SIL_DDR_BYTES) {
        fprintf(stderr, "[sil] DDR access outside the model: 0x%08x\n", off);
        exit(2);
    }
}
void hal_ddr_wr32(u32 off, u32 v) { ddr_check(off, 4); memcpy(sil_ddr + off, &v, 4); }
u32  hal_ddr_rd32(u32 off)        { u32 v; ddr_check(off, 4); memcpy(&v, sil_ddr + off, 4); return v; }
void hal_ddr_wr8(u32 off, u8 v)   { ddr_check(off, 1); sil_ddr[off] = v; }
u8   hal_ddr_rd8(u32 off)         { ddr_check(off, 1); return sil_ddr[off]; }

void hal_npu_wr(u32 off, u32 v) { sil_npu_wr(off, v); }
u32  hal_npu_rd(u32 off)        { return sil_npu_rd(off); }
void hal_npu_hint(u32 image_off, u32 count) { sil_npu_hint(image_off, count); }

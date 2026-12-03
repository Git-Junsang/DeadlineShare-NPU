/* hal.h - 하드웨어 접근 함수. 보드는 mb/hal_mb.c, SIL은 sil/hal_sil.c가 구현한다 */
#ifndef HAL_H
#define HAL_H
#include "board.h"

void hal_init(void);

/* UART, 기다리지 않는 바이트 입출력 */
int  hal_uart_rx(u8 *b);            /* 읽었으면 1 */
int  hal_uart_tx_room(void);        /* 1바이트 더 보낼 수 있으면 1 */
void hal_uart_tx(u8 b);
void hal_uart_flush(void);          /* SIL 전용 */

/* NPU CSR */
void hal_npu_wr(u32 off, u32 v);
u32  hal_npu_rd(u32 off);
/* SIL 모델이 이미지 결과를 미리 계산한다. 보드에서는 빈 함수 */
void hal_npu_hint(u32 image_off, u32 count);

/* DDR, 시작 주소 기준 바이트 오프셋 */
void hal_ddr_wr32(u32 off, u32 v);
u32  hal_ddr_rd32(u32 off);
void hal_ddr_wr8(u32 off, u8 v);
u8   hal_ddr_rd8(u32 off);

/* 현재 시각 us. 모든 시각은 NPU 타이머 하나로 잰다 */
u64  hal_now_us(void);

#endif

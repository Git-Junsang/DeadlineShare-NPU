/* hal_mb.c - 보드용 HAL. 데이터 캐시가 없어 DDR에 쓴 값을 NPU DMA가 바로 읽는다 */
#include "hal.h"
#include "npu_csr.h"

#define REG(a)    (*(volatile u32 *)(a))
#define UL_RX     (UART_BASE + 0x0)
#define UL_TX     (UART_BASE + 0x4)
#define UL_STAT   (UART_BASE + 0x8)   /* [0] RX 있음, [2] TX 빔, [3] TX 참 */
#define UL_CTRL   (UART_BASE + 0xC)   /* [0] TX FIFO 리셋, [1] RX FIFO 리셋 */

void hal_init(void) { REG(UL_CTRL) = 3; }

int  hal_uart_rx(u8 *b)
{
    if (!(REG(UL_STAT) & 1)) return 0;
    *b = (u8)REG(UL_RX);
    return 1;
}
int  hal_uart_tx_room(void) { return !(REG(UL_STAT) & 8); }
void hal_uart_tx(u8 b)      { REG(UL_TX) = b; }
void hal_uart_flush(void)   { }

void hal_npu_wr(u32 off, u32 v) { REG(NPU_BASE + off) = v; }
u32  hal_npu_rd(u32 off)        { return REG(NPU_BASE + off); }
void hal_npu_hint(u32 image_off, u32 count) { (void)image_off; (void)count; }

void hal_ddr_wr32(u32 off, u32 v) { REG(DDR_AXI_BASE + off) = v; }
u32  hal_ddr_rd32(u32 off)        { return REG(DDR_AXI_BASE + off); }
void hal_ddr_wr8(u32 off, u8 v)   { *(volatile u8 *)(DDR_AXI_BASE + off) = v; }
u8   hal_ddr_rd8(u32 off)         { return *(volatile u8 *)(DDR_AXI_BASE + off); }

u64  hal_now_us(void)
{
    u32 lo = REG(NPU_BASE + NPU_TIME_LO);           /* HI 래치 */
    return ((u64)REG(NPU_BASE + NPU_TIME_HI) << 32) | lo;
}

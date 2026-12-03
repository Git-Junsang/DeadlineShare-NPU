/* board.h - 주소 맵과 DDR 배치
 * hardware/vivado/bd_system.tcl, software/host_develop/UART_v4_RTL_firmware_handoff.md와 맞춘다 */
#ifndef BOARD_H
#define BOARD_H

#include <stdint.h>
typedef uint8_t  u8;
typedef uint16_t u16;
typedef uint32_t u32;
typedef uint64_t u64;
typedef int32_t  s32;

/* MicroBlaze 주소 맵 */
#define UART_BASE      0x40600000u      /* AXI UART Lite */
#define NPU_BASE       0x44A00000u      /* npu_top CSR, 64 KiB */
#define DDR_AXI_BASE   0x80000000u      /* MIG, 1 GiB */
#define DDR_SIZE       0x40000000u

/* DDR 오프셋 */
#define OFF_MODEL      0x00000000u      /* region 0 모델, Host 기본값 */
#define OFF_IMAGES     0x00300000u      /* region 1 이미지, Host 기본값 */
#define OFF_TRACE      0x01000000u      /* region 2 재생 trace */
#define OFF_RESULTS    0x01100000u      /* 재생 결과, 1 MiB */
#define REPLAY_BYTES   0x00100000u
#define OFF_QUEUE      0x02000000u      /* 요청 큐 */
#define QUEUE_BYTES    0x00400000u      /* class 8개 x 32768개 x 16 B */

#define IMAGE_BYTES    784u
#define CLK_HZ         100000000u

#endif

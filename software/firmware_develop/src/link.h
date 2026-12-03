/* link.h - UART v4 프레임 송수신
 *   A5 5A | ver=4 | cmd | len:u16 | id:u32 | payload | crc32
 * CRC가 맞는 프레임만 큐에 넣는다 */
#ifndef LINK_H
#define LINK_H
#include "board.h"

#define MAX_PAYLOAD 4096u

typedef struct {
    u8   cmd;
    u16  len;
    u32  id;
    u64  t_us;          /* 마지막 바이트를 받은 보드 시각 */
    u8  *payload;
} frame_t;

void link_init(void);
void link_service(void);                 /* RX/TX 바이트 처리, 자주 불러야 한다 */
int  link_get(frame_t *f);               /* 프레임이 있으면 1 */
void link_release(void);                 /* link_get으로 받은 프레임 반납 */
void link_send(u8 cmd, u32 id, const u8 *payload, u32 len);
void link_send2(u8 cmd, u32 id, const u8 *a, u32 na, const u8 *b, u32 nb);
int  link_tx_empty(void);
u32  link_tx_free(void);

/* INFO 응답에 넣는 통계 */
extern u32 link_crc_errors, link_drops, link_bad_header;

/* little-endian 읽기, 쓰기 */
static inline u16 ld16(const u8 *p) { return (u16)(p[0] | (p[1] << 8)); }
static inline u32 ld32(const u8 *p) { return (u32)p[0] | ((u32)p[1] << 8) | ((u32)p[2] << 16) | ((u32)p[3] << 24); }
static inline void st16(u8 *p, u16 v) { p[0] = (u8)v; p[1] = (u8)(v >> 8); }
static inline void st32(u8 *p, u32 v) { p[0] = (u8)v; p[1] = (u8)(v >> 8); p[2] = (u8)(v >> 16); p[3] = (u8)(v >> 24); }
static inline void st64(u8 *p, u64 v) { st32(p, (u32)v); st32(p + 4, (u32)(v >> 32)); }
#endif

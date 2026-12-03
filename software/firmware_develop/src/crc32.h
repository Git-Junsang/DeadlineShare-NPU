#ifndef CRC32_H
#define CRC32_H
#include "board.h"
/* CRC-32/IEEE (Python zlib.crc32와 같음). 초기 상태 0xFFFFFFFF, 최종값 ~state */
extern u32 crc32_table[256];
void crc32_init(void);
static inline u32 crc32_step(u32 s, u8 b) { return crc32_table[(s ^ b) & 0xFF] ^ (s >> 8); }
u32  crc32_buf(u32 state, const u8 *p, u32 n);
static inline u32 crc32_of(const u8 *p, u32 n) { return ~crc32_buf(0xFFFFFFFFu, p, n); }
#endif

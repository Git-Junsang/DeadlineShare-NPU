#include "crc32.h"

u32 crc32_table[256];

void crc32_init(void)
{
    for (u32 i = 0; i < 256; i++) {
        u32 c = i;
        for (int k = 0; k < 8; k++)
            c = (c & 1) ? (0xEDB88320u ^ (c >> 1)) : (c >> 1);
        crc32_table[i] = c;
    }
}

u32 crc32_buf(u32 s, const u8 *p, u32 n)
{
    while (n--)
        s = crc32_table[(s ^ *p++) & 0xFF] ^ (s >> 8);
    return s;
}

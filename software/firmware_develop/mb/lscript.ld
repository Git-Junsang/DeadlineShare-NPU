/* LMB 128 KiB, 0x0부터 */
ENTRY(_start)
_STACK_SIZE = 0x2000;

MEMORY
{
    lmb : ORIGIN = 0x00000050, LENGTH = 0x00020000 - 0x50
}

SECTIONS
{
    .vectors.reset        0x00000000 : { KEEP(*(.vectors.reset)) }
    .vectors.sw_exception 0x00000008 : { KEEP(*(.vectors.sw_exception)) }
    .vectors.interrupt    0x00000010 : { KEEP(*(.vectors.interrupt)) }
    .vectors.hw_exception 0x00000020 : { KEEP(*(.vectors.hw_exception)) }

    .text   : { *(.text .text.*) }                       > lmb
    .rodata : { . = ALIGN(4); *(.rodata .rodata.*) }     > lmb
    .sdata2 : { . = ALIGN(8); _SDA2_START = .; *(.sdata2 .sdata2.*) _SDA2_END = .; } > lmb
    .data   : { . = ALIGN(4); *(.data .data.*) }         > lmb
    .sdata  : { . = ALIGN(8); _SDA_START = .; *(.sdata .sdata.*) } > lmb
    .sbss (NOLOAD) : { . = ALIGN(4); __bss_start = .; *(.sbss .sbss.*) _SDA_END = .; } > lmb
    .bss  (NOLOAD) : { *(.bss .bss.*) *(COMMON) . = ALIGN(4); __bss_end = .; } > lmb
    .stack (NOLOAD) : { . = ALIGN(8); . += _STACK_SIZE; _stack_top = .; } > lmb

    _SDA_BASE_  = _SDA_START  + ((_SDA_END  - _SDA_START)  / 2);
    _SDA2_BASE_ = _SDA2_START + ((_SDA2_END - _SDA2_START) / 2);
    /DISCARD/ : { *(.comment) *(.note*) }
}

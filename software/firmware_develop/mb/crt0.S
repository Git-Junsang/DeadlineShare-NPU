/* crt0.S - MicroBlaze 시작 코드. Vitis 2026.1은 xsct 배치 모드가 막혀 BSP 없이 빌드한다
 * 벡터는 0x0(C_BASE_VECTORS = 0), 코드와 데이터는 LMB. 예외와 인터럽트는 쓰지 않는다 */
    .section .vectors.reset, "ax"
    .align  2
    .global _reset
_reset:
    brai    _start

    .section .vectors.sw_exception, "ax"
    .align  2
    brai    _trap

    .section .vectors.interrupt, "ax"
    .align  2
    brai    _trap

    .section .vectors.hw_exception, "ax"
    .align  2
    brai    _trap

    .text
    .align  2
    .global _start
_start:
    addik   r1, r0, _stack_top - 16
    addik   r2, r0, _SDA2_BASE_
    addik   r13, r0, _SDA_BASE_
    addik   r6, r0, __bss_start
    addik   r7, r0, __bss_end
1:  cmpu    r18, r7, r6          /* r6 < r7이면 최상위 비트 1 (부호 없음) */
    bgei    r18, 2f
    swi     r0, r6, 0
    brid    1b
    addik   r6, r6, 4
2:  brlid   r15, main
    nop
3:  bri     3b

    .global _trap
_trap:
    bri     _trap

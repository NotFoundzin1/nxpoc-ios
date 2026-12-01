// Module header of the synthetic guest, as Horizon modules have it: a branch at +0, the MOD0 offset at +4.
// The nxnative host replaces rtld: it never jumps to +0, it finds the module through MOD0 and calls the exported boot symbols.
    .section .text.crt0, "ax"
    .global _start
_start:
    b       .
    .word   __mod0 - _start

    // Linker-script symbols: local to the module (a shared object would otherwise export them, and MOD0's PC-relative words cannot refer to an exported symbol)
    .hidden __dynamic_start, __bss_start, __bss_end, __eh_frame_hdr_start, __eh_frame_hdr_end

    .section .rodata.mod0, "a"
    .balign 4
__mod0:
    .ascii  "MOD0"
    .word   __dynamic_start      - __mod0
    .word   __bss_start          - __mod0
    .word   __bss_end            - __mod0
    .word   __eh_frame_hdr_start - __mod0
    .word   __eh_frame_hdr_end   - __mod0
    .word   0                    // module object: unused by the host

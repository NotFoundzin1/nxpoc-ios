// Code prepared at build time, as nxnative's gen_embed.py does for a game module:
// executable bytes in a section of __TEXT (the only executable segment), data in a separate rw segment.
    .section __TEXT,__pocx0
    .p2align 14
    .globl _poc_code_start
_poc_code_start:
    add     w0, w0, #42
    ret
    .p2align 14

    .section __POCW,__img
    .p2align 14
    .globl _poc_data_start
_poc_data_start:
    .quad   0x1122334455667788
    .p2align 14

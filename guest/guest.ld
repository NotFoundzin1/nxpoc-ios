/* Synthetic guest layout: text, ro and data each on 4 KiB pages (Horizon's module page), MOD0 reachable from +4.
   .dynstr must follow .dynsym directly: the nxnative loader counts symbols as (dynstr - dynsym) / sizeof(Elf64_Sym). */
OUTPUT_FORMAT(elf64-littleaarch64)
OUTPUT_ARCH(aarch64)
ENTRY(_start)
PHDRS {
    text   PT_LOAD FLAGS(5);
    rodata PT_LOAD FLAGS(4);
    data   PT_LOAD FLAGS(6);
    dyn    PT_DYNAMIC;
}
SECTIONS {
    . = 0;
    .text : { KEEP(*(.text.crt0)) *(.text .text.*) } :text
    . = ALIGN(0x1000);
    .rodata : { KEEP(*(.rodata.mod0)) *(.rodata .rodata.*) } :rodata
    .dynsym : { *(.dynsym) } :rodata
    .dynstr : { *(.dynstr) } :rodata
    .hash : { *(.hash) } :rodata
    .rela.dyn : { *(.rela.dyn) *(.rela.plt) } :rodata
    .eh_frame_hdr : { __eh_frame_hdr_start = .; *(.eh_frame_hdr) __eh_frame_hdr_end = .; } :rodata
    .eh_frame : { KEEP(*(.eh_frame)) } :rodata
    . = ALIGN(0x1000);
    .dynamic : { __dynamic_start = .; *(.dynamic) } :data :dyn
    .got : { *(.got) *(.got.plt) } :data
    .data : { *(.data .data.*) } :data
    .bss (NOLOAD) : { __bss_start = .; *(.bss .bss.*) *(COMMON) . = ALIGN(16); __bss_end = .; } :data
    /DISCARD/ : { *(.comment) *(.note.*) *(.gnu.hash) }
}

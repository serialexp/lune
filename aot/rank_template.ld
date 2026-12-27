ENTRY(sieve)
SECTIONS {
    . = 0;
    .text : { *(.text*) }
    ASSERT(sieve == 0 && SIZEOF(.text) == 1447, "rank code changed: audit absolute relocations")
    .constants : ALIGN(32) { *(.rodata.cst32) *(.rodata.cst4) }
    ASSERT(SIZEOF(.constants) == 2500, "rank constants changed")
    .directory 3976 (NOLOAD) : { *(.counts) *(.small) *(.rodata) }
    ASSERT(SIZEOF(.directory) == 62952, "rank directory changed")
    /DISCARD/ : { *(.eh_frame*) *(.comment) *(.note*) }
    .unexpected : { *(.rodata*) *(.data*) *(.bss*) *(.got*) }
    ASSERT(SIZEOF(.unexpected) == 0, "unexpected rank stencil dependencies")
}

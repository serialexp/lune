/* A self-contained operation: entry at zero, immutable constants after code. */
SECTIONS {
    . = 0;
    .image : { *(.entry) *(.text*) *(.rodata*) }
    ASSERT(SIZEOF(.image) > 0, "missing native leaf")
    /DISCARD/ : { *(.eh_frame*) *(.comment) *(.note*) }
    .unexpected : { *(.data*) *(.bss*) *(.got*) *(.plt*) }
    ASSERT(SIZEOF(.unexpected) == 0, "unexpected native leaf dependencies")
}

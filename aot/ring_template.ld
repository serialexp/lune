/* All external data references must resolve to the one image-local plan.
   Reject implicit runtime helpers and unexpected allocated data. */
ENTRY(cyclic)
SECTIONS {
    . = 0;
    .text : { *(.text*) }
    ASSERT(cyclic == 0, "cyclic entry must start the image")
    ASSERT(SIZEOF(.text) <= 2048, "cyclic stencil too large")
    HIDDEN(cyclic_data = 2048);
    .bindings : { *(.bindings) SHORT(SIZEOF(.text)) }
    /DISCARD/ : { *(.eh_frame*) *(.comment) *(.note*) }
    .unexpected : { *(.rodata*) *(.data*) *(.bss*) *(.got*) }
    ASSERT(SIZEOF(.unexpected) == 0, "unexpected cyclic stencil dependencies")
}

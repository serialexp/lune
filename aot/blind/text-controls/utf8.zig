//! Adapted from the audited utf8-v1 synthesis 9882bab04b24. See numbers.md.
export fn utf8() linksection(".entry") callconv(.naked) void {
    asm volatile (
        \\  xorl %%eax, %%eax
        \\  cmpb %%al, (%%rdi)
        \\  jle .Lfirst
        \\  .irp i,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15
        \\  cmpb %%al, \i(%%rdi)
        \\  jle .Lprefix
        \\  .endr
        \\  jmp .Lascii16
        \\
        \\.Lfirst:
        \\  je .Lshortgood
        \\  movzbl (%%rdi), %%ecx
        \\  subl $194, %%ecx
        \\  cmpl $50, %%ecx
        \\  jbe .Lstart
        \\  ret
        \\.Lprefix:
        \\  jne .Lstart
        \\.Lshortgood:
        \\  movl $1, %%eax
        \\  ret
        \\
        \\.Lascii16:
        \\  .irp i,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
        \\  cmpb %%al, \i(%%rdi)
        \\  jle .Lprefix
        \\  .endr
        \\  movq %%rdi, %%rsi
        \\  addq $32, %%rdi
        \\  jmp .Lsetup
        \\
        \\.Lstart:
        \\  movq %%rdi, %%rsi
        \\.Lsetup:
        \\  movl $1, %%edx
        \\  vpxor %%xmm1, %%xmm1, %%xmm1
        \\  vpxor %%xmm7, %%xmm7, %%xmm7
        \\  vmovdqa .Lmask(%%rip), %%ymm8
        \\  vmovdqa .Lhi(%%rip), %%ymm9
        \\  vmovdqa .Llo(%%rip), %%ymm10
        \\  vmovdqa .Lcur(%%rip), %%ymm11
        \\  vmovdqa .L60(%%rip), %%ymm12
        \\  vmovdqa .L70(%%rip), %%ymm13
        \\  vmovdqa .Lbit(%%rip), %%ymm14
        \\
        \\  .p2align 6
        \\.Lscan:
        \\  .irp i,0,4,8
        \\  cmpb %%al, \i(%%rdi)
        \\  je 11f
        \\  cmpb %%dl, \i+1(%%rdi)
        \\  sbbq %%rcx, %%rcx
        \\  cmpb %%al, \i+2(%%rdi,%%rcx)
        \\  je 11f
        \\  cmpb %%al, \i+3(%%rdi)
        \\  je 11f
        \\  .endr
        \\  cmpb %%al, 12(%%rdi)
        \\  je 11f
        \\  cmpb %%dl, 13(%%rdi)
        \\  sbbq %%rcx, %%rcx
        \\  cmpb %%al, 14(%%rdi,%%rcx)
        \\  je 11f
        \\  cmpb %%al, 15(%%rdi)
        \\11:
        \\  je .Lx0
        \\  .irp i,16,20,24
        \\  cmpb %%al, \i(%%rdi)
        \\  je 12f
        \\  cmpb %%dl, \i+1(%%rdi)
        \\  sbbq %%rcx, %%rcx
        \\  cmpb %%al, \i+2(%%rdi,%%rcx)
        \\  je 12f
        \\  cmpb %%al, \i+3(%%rdi)
        \\  je 12f
        \\  .endr
        \\  cmpb %%al, 28(%%rdi)
        \\  je 12f
        \\  cmpb %%dl, 29(%%rdi)
        \\  sbbq %%rcx, %%rcx
        \\  cmpb %%al, 30(%%rdi,%%rcx)
        \\  je 12f
        \\  cmpb %%al, 31(%%rdi)
        \\12:
        \\  je .Lx16
        \\
        \\  vmovdqu (%%rdi), %%ymm0
        \\  vperm2i128 $0x21, %%ymm0, %%ymm1, %%ymm5
        \\  vpsrlw $4, %%ymm0, %%ymm6
        \\  vpalignr $15, %%ymm5, %%ymm0, %%ymm2
        \\  vpalignr $14, %%ymm5, %%ymm0, %%ymm3
        \\  vpalignr $13, %%ymm5, %%ymm0, %%ymm4
        \\  vpand %%ymm8, %%ymm6, %%ymm6
        \\  vpsrlw $4, %%ymm2, %%ymm5
        \\  vpand %%ymm8, %%ymm2, %%ymm2
        \\  vpsubusb %%ymm12, %%ymm3, %%ymm3
        \\  vpsubusb %%ymm13, %%ymm4, %%ymm4
        \\  vpand %%ymm8, %%ymm5, %%ymm5
        \\  vpshufb %%ymm6, %%ymm11, %%ymm6
        \\  vpshufb %%ymm2, %%ymm10, %%ymm2
        \\  vpshufb %%ymm5, %%ymm9, %%ymm5
        \\  vpor %%ymm4, %%ymm3, %%ymm3
        \\  vpand %%ymm6, %%ymm2, %%ymm2
        \\  vpand %%ymm14, %%ymm3, %%ymm3
        \\  vpand %%ymm5, %%ymm2, %%ymm2
        \\  vpxor %%ymm3, %%ymm2, %%ymm2
        \\  vpor %%ymm2, %%ymm7, %%ymm7
        \\
        \\  .irp i,32,36,40
        \\  cmpb %%al, \i(%%rdi)
        \\  je 13f
        \\  cmpb %%dl, \i+1(%%rdi)
        \\  sbbq %%rcx, %%rcx
        \\  cmpb %%al, \i+2(%%rdi,%%rcx)
        \\  je 13f
        \\  cmpb %%al, \i+3(%%rdi)
        \\  je 13f
        \\  .endr
        \\  cmpb %%al, 44(%%rdi)
        \\  je 13f
        \\  cmpb %%dl, 45(%%rdi)
        \\  sbbq %%rcx, %%rcx
        \\  cmpb %%al, 46(%%rdi,%%rcx)
        \\  je 13f
        \\  cmpb %%al, 47(%%rdi)
        \\13:
        \\  je .Lx32
        \\  .irp i,48,52,56
        \\  cmpb %%al, \i(%%rdi)
        \\  je 14f
        \\  cmpb %%dl, \i+1(%%rdi)
        \\  sbbq %%rcx, %%rcx
        \\  cmpb %%al, \i+2(%%rdi,%%rcx)
        \\  je 14f
        \\  cmpb %%al, \i+3(%%rdi)
        \\  je 14f
        \\  .endr
        \\  cmpb %%al, 60(%%rdi)
        \\  je 14f
        \\  cmpb %%dl, 61(%%rdi)
        \\  sbbq %%rcx, %%rcx
        \\  cmpb %%al, 62(%%rdi,%%rcx)
        \\  je 14f
        \\  cmpb %%al, 63(%%rdi)
        \\14:
        \\  je .Lx48
        \\
        \\  vmovdqu 32(%%rdi), %%ymm1
        \\  vperm2i128 $0x21, %%ymm1, %%ymm0, %%ymm5
        \\  vpsrlw $4, %%ymm1, %%ymm6
        \\  vpalignr $15, %%ymm5, %%ymm1, %%ymm2
        \\  vpalignr $14, %%ymm5, %%ymm1, %%ymm3
        \\  vpalignr $13, %%ymm5, %%ymm1, %%ymm4
        \\  vpand %%ymm8, %%ymm6, %%ymm6
        \\  vpsrlw $4, %%ymm2, %%ymm5
        \\  vpand %%ymm8, %%ymm2, %%ymm2
        \\  vpsubusb %%ymm12, %%ymm3, %%ymm3
        \\  vpsubusb %%ymm13, %%ymm4, %%ymm4
        \\  vpand %%ymm8, %%ymm5, %%ymm5
        \\  vpshufb %%ymm6, %%ymm11, %%ymm6
        \\  vpshufb %%ymm2, %%ymm10, %%ymm2
        \\  vpshufb %%ymm5, %%ymm9, %%ymm5
        \\  vpor %%ymm4, %%ymm3, %%ymm3
        \\  vpand %%ymm6, %%ymm2, %%ymm2
        \\  vpand %%ymm14, %%ymm3, %%ymm3
        \\  vpand %%ymm5, %%ymm2, %%ymm2
        \\  vpxor %%ymm3, %%ymm2, %%ymm2
        \\  vpor %%ymm2, %%ymm7, %%ymm7
        \\  addq $64, %%rdi
        \\  vptest %%ymm7, %%ymm7
        \\  je .Lscan
        \\
        \\.Lbad:
        \\  xorl %%eax, %%eax
        \\  vzeroupper
        \\  ret
        \\
        \\.Lx48:
        \\  addq $16, %%rdi
        \\.Lx32:
        \\  addq $16, %%rdi
        \\.Lx16:
        \\  addq $16, %%rdi
        \\.Lx0:
        \\  decq %%rdi
        \\.Lfind:
        \\  incq %%rdi
        \\  cmpb %%al, (%%rdi)
        \\  jne .Lfind
        \\
        \\  movq %%rdi, %%rcx
        \\  subq %%rsi, %%rcx
        \\  cmpq $34, %%rcx
        \\  jb .Lscalar
        \\
        \\  vmovdqu -31(%%rdi), %%ymm0
        \\  vmovdqu -32(%%rdi), %%ymm2
        \\  vmovdqu -33(%%rdi), %%ymm3
        \\  vmovdqu -34(%%rdi), %%ymm4
        \\  vpsrlw $4, %%ymm0, %%ymm6
        \\  vpsrlw $4, %%ymm2, %%ymm5
        \\  vpsubusb %%ymm12, %%ymm3, %%ymm3
        \\  vpsubusb %%ymm13, %%ymm4, %%ymm4
        \\  vpand %%ymm8, %%ymm6, %%ymm6
        \\  vpand %%ymm8, %%ymm5, %%ymm5
        \\  vpand %%ymm8, %%ymm2, %%ymm2
        \\  vpor %%ymm4, %%ymm3, %%ymm3
        \\  vpshufb %%ymm6, %%ymm11, %%ymm6
        \\  vpshufb %%ymm5, %%ymm9, %%ymm5
        \\  vpshufb %%ymm2, %%ymm10, %%ymm2
        \\  vpand %%ymm14, %%ymm3, %%ymm3
        \\  vpand %%ymm6, %%ymm5, %%ymm5
        \\  vpand %%ymm5, %%ymm2, %%ymm2
        \\  vpxor %%ymm3, %%ymm2, %%ymm2
        \\  vpor %%ymm7, %%ymm2, %%ymm2
        \\  vptest %%ymm2, %%ymm2
        \\  sete %%al
        \\  vzeroupper
        \\  ret
        \\
        \\.Lscalar:
        \\  movq %%rsi, %%rdi
        \\.Lsloop:
        \\  movzbl (%%rdi), %%eax
        \\  incq %%rdi
        \\  testb %%al, %%al
        \\  jg .Lsloop
        \\  je .Lgood
        \\  cmpb $0xc2, %%al
        \\  jb .Lbad
        \\  cmpb $0xf4, %%al
        \\  ja .Lbad
        \\
        \\  movzbl (%%rdi), %%ecx
        \\  incq %%rdi
        \\  addb $0x80, %%cl
        \\  cmpb $0x3f, %%cl
        \\  ja .Lbad
        \\  cmpb $0xe0, %%al
        \\  jb .Lsloop
        \\  je .Lse0
        \\  cmpb $0xed, %%al
        \\  je .Lsed
        \\  cmpb $0xf0, %%al
        \\  jb .Lsthree
        \\  je .Lsf0
        \\  cmpb $0xf4, %%al
        \\  jne .Lsfour
        \\  cmpb $0x0f, %%cl
        \\  ja .Lbad
        \\  jmp .Lsfour
        \\
        \\.Lse0:
        \\  cmpb $0x20, %%cl
        \\  jb .Lbad
        \\  jmp .Lsthree
        \\.Lsed:
        \\  cmpb $0x20, %%cl
        \\  jae .Lbad
        \\  jmp .Lsthree
        \\.Lsf0:
        \\  cmpb $0x10, %%cl
        \\  jb .Lbad
        \\.Lsfour:
        \\  movzbl (%%rdi), %%ecx
        \\  incq %%rdi
        \\  addb $0x80, %%cl
        \\  cmpb $0x3f, %%cl
        \\  ja .Lbad
        \\.Lsthree:
        \\  movzbl (%%rdi), %%ecx
        \\  incq %%rdi
        \\  addb $0x80, %%cl
        \\  cmpb $0x3f, %%cl
        \\  jbe .Lsloop
        \\  jmp .Lbad
        \\.Lgood:
        \\  movl $1, %%eax
        \\  vzeroupper
        \\  ret
        \\
        \\  .p2align 5
        \\.Lhi:
        \\  .byte 0x02,0x02,0x02,0x02,0x02,0x02,0x02,0x02,0x80,0x80,0x80,0x80,0x11,0x01,0x0d,0x61
        \\  .byte 0x02,0x02,0x02,0x02,0x02,0x02,0x02,0x02,0x80,0x80,0x80,0x80,0x11,0x01,0x0d,0x61
        \\.Llo:
        \\  .byte 0xd7,0x93,0x83,0x83,0xa3,0xe3,0xe3,0xe3,0xe3,0xe3,0xe3,0xe3,0xe3,0xeb,0xe3,0xe3
        \\  .byte 0xd7,0x93,0x83,0x83,0xa3,0xe3,0xe3,0xe3,0xe3,0xe3,0xe3,0xe3,0xe3,0xeb,0xe3,0xe3
        \\.Lcur:
        \\  .byte 0x01,0x01,0x01,0x01,0x01,0x01,0x01,0x01,0xd6,0xb6,0xba,0xba,0x01,0x01,0x01,0x01
        \\  .byte 0x01,0x01,0x01,0x01,0x01,0x01,0x01,0x01,0xd6,0xb6,0xba,0xba,0x01,0x01,0x01,0x01
        \\.Lmask:
        \\  .fill 32,1,15
        \\.L60:
        \\  .fill 32,1,96
        \\.L70:
        \\  .fill 32,1,112
        \\.Lbit:
        \\  .fill 32,1,128
    );
}

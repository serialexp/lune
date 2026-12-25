/* Operator reference, pi-v1. Divide four independent terms at once;
   consume the lanes in order, with a distinct rounding after every add. */
.intel_syntax noprefix
.section .rodata
.p2align 5
.Lodd:   .double 1, 3, 5, 7
.Lsign:  .double 1, -1, 1, -1
.Lstep:  .double 8
.Lscale: .double 4

.text
.p2align 6
.globl leibniz
.type leibniz, @function
leibniz:
    vxorpd xmm0, xmm0, xmm0
    vmovapd ymm1, [rip + .Lodd]
    vmovapd ymm2, [rip + .Lsign]
    vbroadcastsd ymm3, [rip + .Lstep]
    mov eax, edi
    shr eax, 2
    jz .Ltail

.p2align 5
.Lblock:
    vdivpd ymm4, ymm2, ymm1
    vaddpd ymm1, ymm1, ymm3
    vextractf128 xmm5, ymm4, 1
    vunpckhpd xmm6, xmm4, xmm4
    vunpckhpd xmm7, xmm5, xmm5
    vaddsd xmm0, xmm0, xmm4
    vaddsd xmm0, xmm0, xmm6
    vaddsd xmm0, xmm0, xmm5
    vaddsd xmm0, xmm0, xmm7
    dec eax
    jnz .Lblock

.Ltail:
    and edi, 3
    jz .Ldone
    vdivpd ymm4, ymm2, ymm1
    vaddsd xmm0, xmm0, xmm4
    dec edi
    jz .Ldone
    vunpckhpd xmm6, xmm4, xmm4
    vaddsd xmm0, xmm0, xmm6
    dec edi
    jz .Ldone
    vextractf128 xmm5, ymm4, 1
    vaddsd xmm0, xmm0, xmm5
.Ldone:
    vmulsd xmm0, xmm0, [rip + .Lscale]
    vzeroupper
    ret
.size leibniz, .-leibniz
.section .note.GNU-stack,"",@progbits

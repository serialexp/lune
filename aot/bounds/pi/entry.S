/* Sparse local rounding errors, not sums. See search.zig. */
.intel_syntax noprefix
.section .rodata
.p2align 5
.Lden:
    .double 5,-7,9,-11,13,-15,17,-19,21,-23,25,-27,29,-31,33,-35
    .double 37,-39,41,-43,45,-47,49,-51,53,-55,57,-59,61,-63,65,-67
.Lstep: .double 64, -64, 64, -64
.Lbias: .double 0.75
.Lone: .double 1
.Lfour: .double 4
.Ltwo: .double 2
.Lminus: .double -1
.Levents:
    .long 6, 1
    .long 28, -1
    .long 36, -1
    .long 40, -1
    .long 66, -1
    .long 92, 1
    .long 109, -1
    .long 199, -1
    .long 240, 1
    .long 272, 1
    .long 328, -1
    .long 693, -1
    .long 708, 1
    .long 985, -1
    .long 2016, 1
    .long 2299, -1
    .long 6241, -1
    .long 6898, -1
    .long 10082, 1
    .long 26214, 1
    .long 43605, -1
    .long 43690, -1
    .long 56173, -1
    .long 131071, -1
    .long 131328, -1
    .long 139536, 1
    .long 305238, -1
    .long 393214, -1
    .long 393985, -1
    .long 615602, 1
    .long 697682, 1
    .long 1177348, -1
    .long 1181956, -1
    .long 2495241, -1
    .long 2747146, -1
    .long 3183201, -1
    .long 7456540, -1
    .long 8273695, -1
    .long 9549604, -1
    .long 15209478, 1
    .long 22282410, -1
    .long 22369621, -1
    .long 22777292, 1
    .long 25814252, 1
    .long 28648813, -1
    .long 28760941, -1
    .long 50000000, 0
.text
.p2align 6
.globl leibniz
.type leibniz, @function
leibniz:
    vxorpd xmm0, xmm0, xmm0
    xor ecx, ecx
    cmp edi, 34
    jb .Ltail
    lea ecx, [rdi - 2]
    and ecx, -32
    mov eax, ecx
    shr eax, 5
    vmovapd ymm1, [rip + .Lstep]
    vbroadcastsd ymm2, [rip + .Lone]
    vbroadcastsd ymm3, [rip + .Lbias]
.irp reg,4,5,6,7,8,9,10,11
    vmovapd ymm\reg, [rip + .Lden + 32*(\reg-4)]
.endr
.p2align 6
.Lloop:
.irp reg,4,5,6,7,8,9,10,11
    vdivpd ymm12, ymm2, ymm\reg
    vaddpd ymm\reg, ymm\reg, ymm1
    vaddpd ymm12, ymm12, ymm3
    vpaddq ymm0, ymm0, ymm12
.endr
    dec eax
    jnz .Lloop
    vextracti128 xmm1, ymm0, 1
    vpaddq xmm0, xmm0, xmm1
    vpextrq rax, xmm0, 1
    vmovq rdx, xmm0
    add rax, rdx
    movabs rdx, 0x3fe8000000000000
    imul rdx, rcx
    sub rax, rdx
    movabs rdx, 0x3fe5555555555556
    add rax, rdx
    add ecx, 2
    lea rdx, [rip + .Levents]
.Lcorrect:
    cmp ecx, [rdx]
    jbe .Lready
    movsxd r8, DWORD PTR [rdx + 4]
    add rax, r8
    add rdx, 8
    jmp .Lcorrect
.Lready:
    vmovq xmm0, rax
.Ltail:
    cmp ecx, edi
    je .Ldone
    lea eax, [rcx + rcx + 1]
    vcvtsi2sd xmm1, xmm0, eax
    vmovsd xmm2, [rip + .Lone]
.Lscalar:
    vdivsd xmm3, xmm2, xmm1
    vaddsd xmm0, xmm0, xmm3
    vaddsd xmm1, xmm1, [rip + .Ltwo]
    vmulsd xmm2, xmm2, [rip + .Lminus]
    inc ecx
    cmp ecx, edi
    jb .Lscalar
.Ldone:
    vmulsd xmm0, xmm0, [rip + .Lfour]
    vzeroupper
    ret
.size leibniz, .-leibniz
.section .note.GNU-stack,"",@progbits

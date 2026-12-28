.equ DEFAULT_N, 1234200
.equ MAX_N, 1000000000
.equ OUTPUTS, 2
.include "process.inc"
.macro broadcast reg, value
    mov eax, \value
    vpbroadcastd \reg, eax
.endm
solve:
    # Six preceding samples in zmm1. Advance each modular sequence by
    # 16 at a time; lanes are consecutive time steps, not independent streams.
    vpxord zmm1, zmm1, zmm1
    vmovdqu32 zmm2, [rip+phases]
    vmovdqu32 zmm3, [rip+indices]
    vmovdqa32 zmm4, zmm3
    vpxord zmm5, zmm5, zmm5
    vpxord zmm6, zmm6, zmm6
    vpxord zmm7, zmm7, zmm7
    broadcast zmm10, 53
    broadcast zmm11, 23
    broadcast zmm12, 16
    broadcast zmm13, 29
    broadcast zmm14, 117
    broadcast zmm15, 80
    broadcast zmm16, 3
    broadcast zmm17, 6
    broadcast zmm18, 7
    broadcast zmm19, 2100
    broadcast zmm20, 49933
    broadcast zmm21, 100
    broadcast zmm22, 55
    vpxord zmm23, zmm23, zmm23
    broadcast zmm24, 1
    test r12, r12
    jz .Lreduce
.Lsamples:
    vpaddd zmm0, zmm2, zmm5
    vpcmpd k1, zmm3, zmm23, 0
    vpaddd zmm0{k1}, zmm0, zmm15
    # Symmetric FIR: -2*(x0+x6)+3*(x1+x5)+6*(x2+x4)+7*x3.
    valignd zmm8, zmm0, zmm1, 10
    vpaddd zmm8, zmm8, zmm0
    vpaddd zmm8, zmm8, zmm8
    valignd zmm9, zmm0, zmm1, 13
    vpmulld zmm9, zmm9, zmm18
    vpsubd zmm9, zmm9, zmm8
    valignd zmm25, zmm0, zmm1, 15
    valignd zmm26, zmm0, zmm1, 11
    vpaddd zmm25, zmm25, zmm26
    vpmulld zmm25, zmm25, zmm16
    valignd zmm27, zmm0, zmm1, 14
    valignd zmm28, zmm0, zmm1, 12
    vpaddd zmm27, zmm27, zmm28
    vpmulld zmm27, zmm27, zmm17
    vpaddd zmm9, zmm9, zmm25
    vpaddd zmm9, zmm9, zmm27
    # -992..6200; bias by 100*21 before exact unsigned reciprocal.
    vpaddd zmm9, zmm9, zmm19
    vpmulld zmm9, zmm9, zmm20
    vpsrld zmm9, zmm9, 20
    vpaddd zmm8, zmm0, zmm21
    vpsubd zmm8, zmm8, zmm9
    vmovdqa32 zmm1, zmm0
    vpbroadcastd zmm29, r12d
    vpcmpd k2, zmm29, [rip+indices], 5
    vpcmpd k1{k2}, zmm8, zmm22, 6
    vpaddd zmm7{k1}, zmm7, zmm24
    vpmulld zmm8{k2}{z}, zmm8, zmm8
    vextracti64x4 ymm9, zmm8, 1
    vpmovzxdq zmm8, ymm8
    vpmovzxdq zmm9, ymm9
    vpaddq zmm8, zmm8, zmm9
    vpaddq zmm6, zmm6, zmm8
    vpaddd zmm2, zmm2, zmm11
    vpcmpd k1, zmm2, zmm10, 5
    vpsubd zmm2{k1}, zmm2, zmm10
    vpaddd zmm3, zmm3, zmm12
    vpcmpd k1, zmm3, zmm11, 5
    vpsubd zmm3{k1}, zmm3, zmm11
    vpaddd zmm4, zmm4, zmm12
    vpcmpd k1, zmm4, zmm13, 5
    vpsubd zmm4{k1}, zmm4, zmm13
    vpaddd zmm5{k1}, zmm5, zmm24
    vpcmpd k1, zmm5, zmm14, 0
    vpsubd zmm5{k1}, zmm5, zmm14
    sub r12, 16
    jg .Lsamples
.Lreduce:
    sub rsp, 128
    vmovdqu64 [rsp], zmm6
    vmovdqu32 [rsp+64], zmm7
    xor eax, eax
    xor edx, edx
    mov ecx, 8
.Lfold:
    add rax, [rsp+8*rcx-8]
    add edx, [rsp+8*rcx+56]
    add edx, [rsp+8*rcx+60]
    loop .Lfold
    add rsp, 128
    ret
.section .rodata
indices: .long 1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16
phases: .long 18,36,1,19,37,2,20,38,3,21,39,4,22,40,5,23

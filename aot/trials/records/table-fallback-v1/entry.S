.intel_syntax noprefix
.text

# r15 anchors the call-owned arena. Small blocks start on the stack. Mapped
# segments are linked to the same lifetime and freed in reverse order. Each
# free block belongs to one power-of-two size class and links into it in place.
.equ FRAME, 30792
.equ DESCRIPTORS, 416
.equ FIRST_BLOCK, 1440
.equ STACK_END, 30784
.equ SCRATCH, 256
.equ SHARED, 272
.equ RESULT, 288
.equ OWNERS, 312
.equ OWNER_BYTES, 328

.macro enter
    push rbp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, FRAME
    mov r15, rsp
    mov r12, rdi
    mov r13, rsi
    mov rdi, r15
    xor eax, eax
    mov ecx, DESCRIPTORS / 8
    rep stosq
    lea rax, [r15+FIRST_BLOCK]
    mov [r15], rax
    lea rax, [r15+STACK_END]
    mov [r15+8], rax
    mov qword ptr [r15+24], 65536
.endm

.Lleave:
    mov ebx, eax
    mov r12, [r15+16]
.Lunmap:
    test r12, r12
    jz .Lreturn
    mov rdi, r12
    mov rsi, [r12+8]
    mov r12, [r12]
    mov eax, 11
    syscall
    jmp .Lunmap
.Lreturn:
    mov eax, ebx
    add rsp, FRAME
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret
.Lbad:
    mov eax, 3
    jmp .Lleave
.Loom:
    mov eax, 4
    jmp .Lleave
.Ldone:
    xor eax, eax
    jmp .Lleave

# alloc(power-of-two bytes >= 32) -> cleared block or null.
.Lalloc:
    push rbx
    mov rbx, rdi
    bsr rcx, rdi
    mov rax, [r15+rcx*8-8]
    test rax, rax
    jz .Lbump
    mov rdx, [rax]
    mov [r15+rcx*8-8], rdx
    jmp .Lclear
.Lbump:
    cmp ebx, 262144
    jae .Ldedicated
    mov rax, [r15]
    lea rdx, [rax+rbx]
    cmp rdx, [r15+8]
    jbe .Lclaim
    lea rsi, [rbx+32+4095]
    and rsi, -4096
    mov rdx, [r15+24]
    cmp rsi, rdx
    cmovb rsi, rdx
    jmp .Lmap
.Ldedicated:
    # Large classes get their own segment, leaving the small-block bump and
    # any unconsumed space in it available for the next small allocation.
    lea rsi, [rbx+32+4095]
    and rsi, -4096
.Lmap:
    xor edi, edi
    mov edx, 3
    mov r10d, 0x22
    mov r8, -1
    xor r9d, r9d
    mov eax, 9
    syscall
    cmp rax, -4095
    jae .Lalloc_fail
    mov rdx, [r15+16]
    mov [rax], rdx
    mov [rax+8], rsi
    mov [r15+16], rax
    cmp ebx, 262144
    jae .Ldedicated_return
    lea rdx, [rax+rsi]
    mov [r15+8], rdx
    cmp rsi, [r15+24]
    jne .Lsegment
    cmp esi, 1048576
    jae .Lsegment
    shl qword ptr [r15+24], 1
.Lsegment:
    add rax, 32
    lea rdx, [rax+rbx]
    mov [r15], rdx                # untouched anonymous pages are already zero
    pop rbx
    ret
.Ldedicated_return:
    add rax, 32
    pop rbx
    ret
.Lclaim:
    mov [r15], rdx
.Lclear:
    mov rdx, rax
    mov rdi, rax
    xor eax, eax
    mov rcx, rbx
    shr rcx, 3
    rep stosq
    mov rax, rdx
    pop rbx
    ret
.Lalloc_fail:
    xor eax, eax
    pop rbx
    ret

# A table descriptor is [buckets: u64, mask: u32, live: u32]; an occupied
# bucket is [key bits, key tag, value bits, value tag]. Key tag zero is empty.
.Ldrop:
    mov rax, [rdi]
    test rax, rax
    jz .Ldrop_done
    mov ecx, [rdi+8]
    bsr ecx, ecx
    mov rdx, [r15+rcx*8+40]
    mov [rax], rdx
    mov [r15+rcx*8+40], rax      # log2(mask+1)+5 = bsr(mask)+6
    vpxor xmm0, xmm0, xmm0
    vmovdqu [rdi], xmm0
.Ldrop_done:
    ret

.macro hash
    movabs rax, 0x9e3779b97f4a7c15
    imul rax, rdx
    xor rax, rsi
    mov r10, rax
    shr r10, 32
    xor rax, r10
    movabs r10, 0xd6e8feb86659fd93
    imul rax, r10
    mov r10, rax
    shr r10, 32
    xor eax, r10d
.endm

# find(table, key bits, key tag) -> hit or free bucket; preserves input args.
.Lfind:
    hash
    mov r11, [rdi]
    mov r9d, eax
.Lprobe:
    and r9d, [rdi+8]
    mov eax, r9d
    shl rax, 5
    add rax, r11
    cmp qword ptr [rax+8], 0
    je .Lfound
    cmp [rax+8], rdx
    jne .Lnext_probe
    cmp [rax], rsi
    je .Lfound
.Lnext_probe:
    inc r9d
    jmp .Lprobe
.Lfound:
    ret

# get returns (bits, tag) in (rax, rdx), or (0, 0).
.Lget:
    cmp qword ptr [rdi], 0
    je .Lmiss
    sub rsp, 8
    call .Lfind
    add rsp, 8
    cmp qword ptr [rax+8], 0
    je .Lmiss
    mov rdx, [rax+24]
    mov rax, [rax+16]
    ret
.Lmiss:
    xor eax, eax
    xor edx, edx
    ret

# Delete by moving the hole forward exactly when it lies on a later bucket's
# probe path. One scan regardless of cluster length; no accumulating tombstones.
.Ldelete:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    mov rbx, [rdi]
    mov ebp, [rdi+8]
    dec dword ptr [rdi+12]
    mov r12d, r9d
    mov r13d, r9d
    mov r14, rax
.Lshift:
    inc r13d
    and r13d, ebp
    mov ecx, r13d
    shl rcx, 5
    add rcx, rbx
    mov rdx, [rcx+8]
    test edx, edx
    jz .Lclose_hole
    mov rsi, [rcx]
    hash
    mov r8d, r12d
    sub r8d, eax
    and r8d, ebp
    mov r9d, r13d
    sub r9d, eax
    and r9d, ebp
    cmp r8d, r9d
    jae .Lshift
    vmovdqu ymm0, [rcx]
    vmovdqu [r14], ymm0
    mov r14, rcx
    mov r12d, r13d
    jmp .Lshift
.Lclose_hole:
    mov qword ptr [r14+8], 0
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    vzeroupper
    xor eax, eax
    ret

.Lgrow:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    mov r12, rdi
    mov r13, [rdi]
    mov ebp, [rdi+8]
    lea ebx, [2*rbp+2]
    test r13, r13
    mov eax, 8
    cmovz ebx, eax
    mov edi, ebx
    shl edi, 5
    call .Lalloc
    test rax, rax
    jz .Lgrow_fail
    mov [r12], rax
    dec ebx
    mov [r12+8], ebx
    test r13, r13
    jz .Lgrow_ok
    mov rbx, r13
    lea r14d, [rbp+1]
    shl r14, 5
    add r14, r13
.Lreinsert:
    mov rdx, [rbx+8]
    test edx, edx
    jz .Lreinsert_next
    mov rdi, r12
    mov rsi, [rbx]
    call .Lfind
    vmovdqu ymm0, [rbx]
    vmovdqu [rax], ymm0
.Lreinsert_next:
    add rbx, 32
    cmp rbx, r14
    jne .Lreinsert
    bsr ecx, ebp
    mov rax, [r15+rcx*8+40]
    mov [r13], rax
    mov [r15+rcx*8+40], r13
    vzeroupper
.Lgrow_ok:
    xor eax, eax
    jmp .Lgrow_return
.Lgrow_fail:
    mov eax, 4
.Lgrow_return:
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

# store(table, normalized key bits, key tag, value bits, value tag).
.Lstore:
    cmp qword ptr [rdi], 0
    jne .Lstore_find
    test r8d, r8d
    jz .Lstore_ok
    jmp .Lstore_grow
.Lstore_find:
    sub rsp, 8
    call .Lfind
    add rsp, 8
    cmp qword ptr [rax+8], 0
    jne .Lstore_hit
    test r8d, r8d
    jz .Lstore_ok
    mov r9d, [rdi+12]
    mov r10d, [rdi+8]
    lea r10d, [r10+r10*2+3]
    shl r9d, 2
    cmp r9d, r10d
    jae .Lstore_grow
    inc dword ptr [rdi+12]
    mov [rax], rsi
    mov [rax+8], rdx
    jmp .Lstore_value
.Lstore_hit:
    test r8d, r8d
    jz .Ldelete
.Lstore_value:
    mov [rax+16], rcx
    mov [rax+24], r8
.Lstore_ok:
    xor eax, eax
    ret
.Lstore_grow:
    push rdi
    push rsi
    push rdx
    push rcx
    push r8
    call .Lgrow
    pop r8
    pop rcx
    pop rdx
    pop rsi
    pop rdi
    test eax, eax
    jz .Lstore_find
    ret

# Validate an ABI value, then normalize by inspecting the binary64 encoding.
# This also works for signaling NaNs, subnormals, and arbitrary FP controls.
.Lvalid:
    cmp rdx, 5
    ja .Linvalid
    je .Lvalid_handle
    test edx, edx
    jz .Lvalid_nil
    cmp edx, 3
    jne .Lvalid_yes
    cmp rsi, 1
    ja .Linvalid
.Lvalid_yes:
    xor eax, eax
    ret
.Lvalid_nil:
    test rsi, rsi
    jz .Lvalid_yes
.Linvalid:
    mov eax, 3
    ret
.Lvalid_handle:
    mov eax, [r12+20]
    cmp rsi, rax
    jb .Lvalid_yes
    jmp .Linvalid
.Lcanon:
    test edx, edx
    jz .Lnil
    cmp edx, 2
    jne .Lvalid_yes
    mov rax, rsi
    btr rax, 63
    movabs rcx, 0x7ff0000000000000
    cmp rax, rcx
    ja .Lnan
    test rax, rax
    jz .Lcanon_int
    mov r9, rax
    shr r9, 52
    sub r9d, 1023
    cmp r9d, 63
    ja .Lvalid_yes
    je .Lcanon_min
    mov ecx, 52
    bzhi rax, rax, rcx
    bts rax, 52
    sub ecx, r9d
    jle .Lcanon_left
    shrx r10, rax, rcx
    shlx rcx, r10, rcx
    cmp rcx, rax
    jne .Lvalid_yes
    mov rax, r10
    jmp .Lcanon_sign
.Lcanon_left:
    neg ecx
    shlx rax, rax, rcx
.Lcanon_sign:
    test rsi, rsi
    jns .Lcanon_int
    neg rax
.Lcanon_int:
    mov rsi, rax
    mov edx, 1
    jmp .Lvalid_yes
.Lcanon_min:
    movabs rcx, 0xc3e0000000000000
    cmp rsi, rcx
    jne .Lvalid_yes
    movabs rax, 0x8000000000000000
    jmp .Lcanon_int
.Lnil:
    mov eax, 1
    ret
.Lnan:
    mov eax, 2
    ret

.globl table_dynamic_ops
.type table_dynamic_ops, @function
table_dynamic_ops:
    enter
    test r12, r12
    jz .Lbad
    mov ebx, [r12+16]
    cmp ebx, 524288
    ja .Lbad
    mov ecx, [r12+20]
    dec ecx
    cmp ecx, 63
    ja .Lbad
    test ebx, ebx
    jz .Ldone
    mov r13, [r12]
    mov r14, [r12+8]
    test r13, r13
    jz .Lbad
    test r14, r14
    jz .Lbad
    lea rdi, [r15+DESCRIPTORS]
    lea ecx, [2*rcx+2]
    xor eax, eax
    rep stosq
.Loperation:
    mov ebp, [r13]
    cmp ebp, [r12+20]
    jae .Lbad
    shl rbp, 4
    lea rbp, [r15+rbp+DESCRIPTORS]
    cmp dword ptr [r13+4], 1
    ja .Lbad
    jne .Lkey
    mov rsi, [r13+24]
    mov rdx, [r13+32]
    call .Lvalid
    test eax, eax
    jnz .Lbad
.Lkey:
    mov rsi, [r13+8]
    mov rdx, [r13+16]
    call .Lvalid
    test eax, eax
    jnz .Lbad
    call .Lcanon
    mov rdi, rbp
    cmp dword ptr [r13+4], 0
    je .Lread
    test eax, eax
    jnz .Lwrite_observation
    mov rcx, [r13+24]
    mov r8, [r13+32]
    call .Lstore
    test eax, eax
    jnz .Lleave
.Lwrite_observation:
    mov ecx, eax
    xor eax, eax
    xor edx, edx
    jmp .Lobserve
.Lread:
    test eax, eax
    jz .Lread_entry
    xor eax, eax
    xor edx, edx
    jmp .Lread_observation
.Lread_entry:
    call .Lget
.Lread_observation:
    xor ecx, ecx
.Lobserve:
    mov [r14], rax
    mov [r14+8], rdx
    mov [r14+16], rcx
    add r13, 40
    add r14, 24
    dec ebx
    jnz .Loperation
    jmp .Ldone
.size table_dynamic_ops, .-table_dynamic_ops

# Derive a mixed key from j. Only the value lane differs between fill and scan.
.Lmixed_key:
    mov rsi, rbx
    mov edx, 1
    mov eax, ebx
    and eax, 3
    jz .Lmixed_ret
    cmp eax, 2
    jb .Lmixed_sparse
    je .Lmixed_fraction
    mov edx, 4
.Lmixed_ret:
    ret
.Lmixed_sparse:
    imul rsi, rbx, -4099
    ret
.Lmixed_fraction:
    vcvtsi2sd xmm0, xmm0, ebx
    vaddsd xmm0, xmm0, [rip+.Lhalf]
    vmovq rsi, xmm0
    mov edx, 2
    ret

# Reserve an empty table with a known entry count at the same 3/4 load limit.
# The open-ended dynamic and alias sessions still grow on demand.
.Lreserve:
    test esi, esi
    jz .Lstore_ok
    push rbx
    push rbp
    sub rsp, 8
    mov rbp, rdi
    lea eax, [rsi*4+2]
    imul eax, eax, 0xaaab
    shr eax, 17                   # exact ceil(4*n/3) for the bounded width
    dec eax
    bsr ecx, eax
    mov edx, 2
    cmp ecx, edx
    cmovb ecx, edx
    mov ebx, 2
    shl ebx, cl
    mov edi, ebx
    shl edi, 5
    call .Lalloc
    test rax, rax
    jz .Lreserve_fail
    mov [rbp], rax
    dec ebx
    mov [rbp+8], ebx
    xor eax, eax
    jmp .Lreserve_return
.Lreserve_fail:
    mov eax, 4
.Lreserve_return:
    add rsp, 8
    pop rbp
    pop rbx
    ret

# fill(table, width, base, additional owned entries) and scan(table, width).
.Lfill:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    mov rbp, rdi
    mov r12d, esi
    mov r13d, edx
    add esi, ecx
    call .Lreserve
    test eax, eax
    jnz .Lfill_return
    mov ebx, 1
.Lfill_loop:
    cmp ebx, r12d
    ja .Lfill_ok
    call .Lmixed_key
    lea ecx, [rbx*8]
    sub ecx, ebx
    add ecx, r13d
    movzx ecx, cx
    mov r8d, 1
    test eax, eax
    jz .Lfill_store
    cmp eax, 2
    jb .Lfill_float
    je .Lfill_bool
    and ecx, 1023
    mov r8d, 4
    jmp .Lfill_store
.Lfill_bool:
    and ecx, 1
    mov r8d, 3
    jmp .Lfill_store
.Lfill_float:
    vcvtsi2sd xmm0, xmm0, ecx
    vaddsd xmm0, xmm0, [rip+.Lhalf]
    vmovq rcx, xmm0
    mov r8d, 2
.Lfill_store:
    mov rdi, rbp
    call .Lstore
    test eax, eax
    jnz .Lfill_return
    inc ebx
    jmp .Lfill_loop
.Lfill_ok:
    xor eax, eax
.Lfill_return:
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

.Lscan:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    mov rbp, rdi
    mov r12d, esi
    xor r13d, r13d
    mov ebx, 1
.Lscan_loop:
    cmp ebx, r12d
    ja .Lscan_return
    call .Lmixed_key
    mov rdi, rbp
    call .Lget
    shl rdx, 32
    add r13, rax
    add r13, rdx
    inc ebx
    jmp .Lscan_loop
.Lscan_return:
    mov rax, r13
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

# Observe a child through its owner descriptor, follow a nested identity
# through the parent's boolean entry, and then recycle both backings.
.Lobserve_drop:
    sub rsp, 8
    mov rdi, rbp
    mov esi, [r12+4]
    call .Lscan
    add [r15+RESULT+8], rax
    mov rdi, rbp
    mov esi, 1
    mov edx, 3
    call .Lget
    test edx, edx
    jz .Ldrop_parent
    dec rax
    shl rax, 5
    add rax, [r15+OWNERS]
    lea rdi, [rax+16]
    mov esi, 1
    mov edx, 1
    mov [rsp], rdi
    call .Lget
    add [r15+RESULT+8], rax
    mov rdi, [rsp]
    call .Ldrop
.Ldrop_parent:
    mov rdi, rbp
    add rsp, 8
    jmp .Ldrop

.globl table_lifetime_reclaim
.type table_lifetime_reclaim, @function
table_lifetime_reclaim:
    enter
    test r12, r12
    jz .Lbad
    test r13, r13
    jz .Lbad
    cmp dword ptr [r12], 65536
    ja .Lbad
    mov eax, [r12+4]
    cmp eax, 128
    ja .Lbad
    mov ecx, [r12+8]
    cmp ecx, 2048
    ja .Lbad
    cmp dword ptr [r12+12], 16384
    ja .Lbad
    cmp dword ptr [r12+20], 3
    ja .Lbad
    mov edx, [r12]
    imul ecx, eax
    add ecx, [r12+8]
    add ecx, eax
    imul rdx, rcx
    cmp rdx, 4194304
    ja .Lbad
    vpxor xmm0, xmm0, xmm0
    vmovdqu [r13], xmm0
    mov qword ptr [r13+16], 0

    mov r14d, 1
.Lscratch_loop:
    cmp r14d, [r12]
    ja .Lscratch_done
    lea rdi, [r15+SCRATCH]
    mov esi, [r12+4]
    imul edx, r14d, 131
    add edx, [r12+16]
    xor ecx, ecx
    call .Lfill
    test eax, eax
    jnz .Lleave
    lea rdi, [r15+SCRATCH]
    mov esi, [r12+4]
    call .Lscan
    add [r15+RESULT], rax
    lea rdi, [r15+SCRATCH]
    call .Ldrop
    inc r14d
    jmp .Lscratch_loop
.Lscratch_done:
    cmp dword ptr [r12+20], 1
    je .Lfault_nil
    cmp dword ptr [r12], 0
    je .Lowners_done
    mov ecx, [r12+8]
    test ecx, ecx
    jz .Lowners_done
    dec ecx
    shl ecx, 5
    add ecx, 31
    bsr ecx, ecx
    inc ecx
    mov edi, 1
    shl edi, cl
    mov [r15+OWNER_BYTES], edi
    call .Lalloc
    test rax, rax
    jz .Loom
    mov [r15+OWNERS], rax
    mov r14d, 1
.Lpass:
    mov ebx, 1
    mov rbp, [r15+OWNERS]
.Lowner_loop:
    cmp r14d, 1
    je .Lnew_child
    call .Lobserve_drop
.Lnew_child:
    imul edx, r14d, 131
    imul eax, ebx, 17
    add edx, eax
    add edx, [r12+16]
    mov [r15+320], edx
    mov rdi, rbp
    mov esi, [r12+4]
    mov ecx, ebx
    and ecx, 1
    call .Lfill
    test eax, eax
    jnz .Lleave
    test bl, 1
    jz .Lnext_owner
    mov rdi, rbp
    mov esi, 1
    mov edx, 3
    mov ecx, ebx
    mov r8d, 5
    call .Lstore
    test eax, eax
    jnz .Lleave
    lea rdi, [rbp+16]
    mov esi, 1
    mov edx, 1
    mov ecx, [r15+320]
    inc ecx
    movzx ecx, cx
    mov r8d, 1
    call .Lstore
    test eax, eax
    jnz .Lleave
.Lnext_owner:
    add rbp, 32
    inc ebx
    cmp ebx, [r12+8]
    jbe .Lowner_loop
    inc r14d
    cmp r14d, [r12]
    jbe .Lpass
    mov ebx, [r12+8]
    mov rbp, [r15+OWNERS]
.Ldrain:
    call .Lobserve_drop
    add rbp, 32
    dec ebx
    jnz .Ldrain
    bsr ecx, [r15+OWNER_BYTES]
    mov rax, [r15+OWNERS]
    mov rdx, [r15+rcx*8-8]
    mov [rax], rdx
    mov [r15+rcx*8-8], rax
.Lowners_done:
    cmp dword ptr [r12+20], 2
    je .Lfault_nan
    mov ebx, 1
.Lshared_set:
    cmp ebx, [r12+12]
    ja .Lshared_filled
    lea rdi, [r15+SHARED]
    mov esi, ebx
    mov edx, 5
    mov ecx, ebx
    mov r8d, 1
    call .Lstore
    test eax, eax
    jnz .Lleave
    inc ebx
    jmp .Lshared_set
.Lshared_filled:
    cmp dword ptr [r12+20], 3
    je .Lfault_nil
    dec ebx
.Lshared_scan:
    test ebx, ebx
    jz .Lpublish
    lea rdi, [r15+SHARED]
    mov esi, ebx
    mov edx, 5
    call .Lget
    imul rax, rbx
    add [r15+RESULT+16], rax
    dec ebx
    jmp .Lshared_scan
.Lpublish:
    vmovdqu xmm0, [r15+RESULT]
    vmovdqu [r13], xmm0
    mov rax, [r15+RESULT+16]
    mov [r13+16], rax
    jmp .Ldone
.Lfault_nil:
    xor esi, esi
    xor edx, edx
    call .Lcanon
    jmp .Lleave
.Lfault_nan:
    movabs rsi, 0x7ff8000000000000
    mov edx, 2
    call .Lcanon
    jmp .Lleave
.size table_lifetime_reclaim, .-table_lifetime_reclaim

.section .rodata,"a",@progbits
.p2align 3
.Lhalf: .double 0.5
.section .note.GNU-stack,"",@progbits

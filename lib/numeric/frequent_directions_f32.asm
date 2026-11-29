; frequent_directions_f32.asm - streaming covariance sketch.

format ELF64
use64

include 'frequent_directions_f32.inc'

public fd_init
public fd_update
public fd_covariance

extrn jacobi_eigen_f32

section '.text' executable

; xmm0 = dot(rdi, rsi) over edx f32 elements.
fd_dot:
    xorps xmm0, xmm0
    xor ecx, ecx
.loop:
    cmp ecx, edx
    jae .done
    movss xmm1, [rdi + rcx*4]
    mulss xmm1, [rsi + rcx*4]
    addss xmm0, xmm1
    inc ecx
    jmp .loop
.done:
    ret

; eax = FD_OK or error.  rdi=ctx.
fd_init:
    push rbx
    mov rbx, rdi
    test rbx, rbx
    jz .bad
    mov eax, [rbx + FD_D]
    test eax, eax
    jz .bad
    cmp eax, 16384
    ja .bad
    mov ecx, [rbx + FD_L]
    cmp ecx, 2
    jb .bad
    cmp ecx, FD_MAX_L
    ja .bad
    mov rax, [rbx + FD_SKETCH]
    test rax, rax
    jz .bad
    mov rax, [rbx + FD_WORK]
    test rax, rax
    jz .bad
    mov rax, [rbx + FD_COV]
    test rax, rax
    jz .bad
    mov rax, [rbx + FD_EIGV]
    test rax, rax
    jz .bad
    mov rax, [rbx + FD_EVAL]
    test rax, rax
    jz .bad
    mov rax, [rbx + FD_EWORK]
    test rax, rax
    jz .bad
    mov eax, [rbx + FD_D]
    imul eax, [rbx + FD_L]
    mov ecx, eax
    mov rdi, [rbx + FD_SKETCH]
    xor eax, eax
    rep stosd
    mov qword [rbx + FD_COUNT], 0
    mov dword [rbx + FD_STATUS], FD_OK
    xor eax, eax
    pop rbx
    ret
.bad:
    mov dword [rbx + FD_STATUS], FD_EINVAL
    mov eax, FD_EINVAL
    pop rbx
    ret

; eax = FD_OK or error.  rdi=ctx, rsi=x.
fd_update:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 88
    mov rbx, rdi
    mov rbp, rsi
    test rbx, rbx
    jz .bad
    test rbp, rbp
    jz .bad
    mov r12d, [rbx + FD_L]
    mov r13d, [rbx + FD_D]
    cmp r12d, 2
    jb .bad
    cmp r12d, FD_MAX_L
    ja .bad
    test r13d, r13d
    jz .bad
    lea r14d, [r12d + 1]
    mov [rsp + 0], r12d
    mov [rsp + 4], r13d
    mov [rsp + 8], r14d
    mov [rsp + 32], rbp
    ; Reject non-finite input before mutating the sketch.
    xor ecx, ecx
.finite:
    cmp ecx, r13d
    jae .covariance
    movss xmm0, [rbp + rcx*4]
    movd eax, xmm0
    and eax, 0x7FFFFFFF
    cmp eax, 0x7F800000
    jae .enan
    inc ecx
    jmp .finite

.covariance:
    ; C[r][s] = dot(row_r, row_s), where row_l is the new x.
    mov dword [rsp + 20], 0        ; r
.cov_r:
    mov eax, [rsp + 20]
    cmp eax, [rsp + 8]
    jae .eigen
    ; row_r pointer -> [rsp + 48]
    cmp eax, r12d
    jae .row_r_x
    imul eax, r13d
    shl rax, 2
    add rax, [rbx + FD_SKETCH]
    jmp .row_r_ready
.row_r_x:
    mov rax, [rsp + 32]
.row_r_ready:
    mov [rsp + 48], rax
    mov dword [rsp + 24], 0        ; s
.cov_s:
    mov eax, [rsp + 24]
    cmp eax, [rsp + 8]
    jae .cov_next_r
    cmp eax, r12d
    jae .row_s_x
    imul eax, r13d
    shl rax, 2
    add rax, [rbx + FD_SKETCH]
    jmp .row_s_ready
.row_s_x:
    mov rax, [rsp + 32]
.row_s_ready:
    mov rdi, [rsp + 48]
    mov rsi, rax
    mov edx, r13d
    call fd_dot
    mov eax, [rsp + 20]
    imul eax, r14d
    add eax, [rsp + 24]
    mov rdx, [rbx + FD_COV]
    movss [rdx + rax*4], xmm0
    inc dword [rsp + 24]
    jmp .cov_s
.cov_next_r:
    inc dword [rsp + 20]
    jmp .cov_r

.eigen:
    mov rdi, [rbx + FD_COV]
    mov esi, r14d
    mov rdx, [rbx + FD_EVAL]
    mov rcx, [rbx + FD_EIGV]
    mov r8, [rbx + FD_EWORK]
    call jacobi_eigen_f32
    test eax, eax
    jnz .internal
    ; Smallest eigenvalue and its index.
    mov rdx, [rbx + FD_EVAL]
    movss xmm0, [rdx]
    mov dword [rsp + 12], 0
    mov ecx, 1
.min_loop:
    cmp ecx, r14d
    jae .min_done
    movss xmm1, [rdx + rcx*4]
    comiss xmm1, xmm0
    jae .min_next
    movaps xmm0, xmm1
    mov [rsp + 12], ecx
.min_next:
    inc ecx
    jmp .min_loop
.min_done:
    ; Clamp tiny negative eigenvalues caused by rounding.
    xorps xmm2, xmm2
    comiss xmm0, xmm2
    jae .delta_ready
    movaps xmm0, xmm2
.delta_ready:
    movss [rsp + 40], xmm0         ; delta
    ; Validate all eigenvalues are finite.
    xor ecx, ecx
.eval_finite:
    cmp ecx, r14d
    jae .shrink_start
    movss xmm1, [rdx + rcx*4]
    movd eax, xmm1
    and eax, 0x7FFFFFFF
    cmp eax, 0x7F800000
    jae .internal
    inc ecx
    jmp .eval_finite

.shrink_start:
    mov dword [rsp + 16], 0        ; output row
    mov dword [rsp + 20], 0        ; eigenvalue index i
.shrink_i:
    mov eax, [rsp + 20]
    cmp eax, r14d
    jae .copy_back
    cmp eax, [rsp + 12]
    je .shrink_next
    mov rdx, [rbx + FD_EVAL]
    movss xmm1, [rdx + rax*4]      ; lambda
    movss xmm2, [rsp + 40]         ; delta
    subss xmm1, xmm2
    xorps xmm0, xmm0
    comiss xmm1, xmm0
    ja .scale
    ; Zero row.
    mov eax, [rsp + 16]
    imul eax, r13d
    mov rdi, [rbx + FD_WORK]
    shl rax, 2
    add rdi, rax
    mov ecx, r13d
    xor eax, eax
    rep stosd
    jmp .row_done
.scale:
    ; scale = sqrt((lambda-delta)/lambda)
    mov rdx, [rbx + FD_EVAL]
    mov eax, [rsp + 20]
    movss xmm3, [rdx + rax*4]
    sqrtss xmm4, xmm3
    sqrtss xmm5, xmm1
    divss xmm5, xmm4
    movss [rsp + 44], xmm5         ; scale
    mov dword [rsp + 24], 0        ; column j
.col:
    mov eax, [rsp + 24]
    cmp eax, r13d
    jae .row_done
    xorps xmm0, xmm0
    mov dword [rsp + 28], 0        ; row r
.dot:
    mov eax, [rsp + 28]
    cmp eax, r14d
    jae .dot_done
    ; B_r[j]
    cmp eax, r12d
    jae .brow_x
    imul eax, r13d
    add eax, [rsp + 24]
    mov rdx, [rbx + FD_SKETCH]
    movss xmm1, [rdx + rax*4]
    jmp .bval_ready
.brow_x:
    mov rdx, [rsp + 32]
    mov eax, [rsp + 24]
    movss xmm1, [rdx + rax*4]
.bval_ready:
    ; eigv[r*n + i]
    mov eax, [rsp + 28]
    imul eax, r14d
    add eax, [rsp + 20]
    mov rdx, [rbx + FD_EIGV]
    mulss xmm1, [rdx + rax*4]
    addss xmm0, xmm1
    inc dword [rsp + 28]
    jmp .dot
.dot_done:
    mulss xmm0, [rsp + 44]
    mov eax, [rsp + 16]
    imul eax, r13d
    add eax, [rsp + 24]
    mov rdx, [rbx + FD_WORK]
    movss [rdx + rax*4], xmm0
    inc dword [rsp + 24]
    jmp .col
.row_done:
    inc dword [rsp + 16]
.shrink_next:
    inc dword [rsp + 20]
    jmp .shrink_i

.copy_back:
    mov ecx, r12d
    imul ecx, r13d
    mov rdi, [rbx + FD_SKETCH]
    mov rsi, [rbx + FD_WORK]
    rep movsd
    inc qword [rbx + FD_COUNT]
    mov dword [rbx + FD_STATUS], FD_OK
    xor eax, eax
    jmp .out
.enan:
    mov eax, FD_ENAN
    jmp .fail
.internal:
    mov eax, FD_EINTERNAL
.fail:
    mov [rbx + FD_STATUS], eax
    mov eax, -1
    jmp .out
.bad:
    mov eax, FD_EINVAL
    test rbx, rbx
    jz .out
    mov [rbx + FD_STATUS], eax
    mov eax, -1
.out:
    add rsp, 88
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; eax = FD_OK or error.  rdi=ctx, rsi=out f32[d*d].
fd_covariance:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    mov rbx, rdi
    mov rbp, rsi
    test rbx, rbx
    jz .bad
    test rbp, rbp
    jz .bad
    mov r12d, [rbx + FD_D]
    mov r13d, [rbx + FD_L]
    test r12d, r12d
    jz .bad
    xor r14d, r14d                 ; i
.row:
    cmp r14d, r12d
    jae .ok
    xor r15d, r15d                 ; j
.col:
    cmp r15d, r12d
    jae .next_row
    xorps xmm0, xmm0
    xor r10d, r10d                 ; r
.rloop:
    cmp r10d, r13d
    jae .store
    mov eax, r10d
    imul eax, r12d
    add eax, r14d
    mov rdx, [rbx + FD_SKETCH]
    movss xmm1, [rdx + rax*4]
    mov eax, r10d
    imul eax, r12d
    add eax, r15d
    mulss xmm1, [rdx + rax*4]
    addss xmm0, xmm1
    inc r10d
    jmp .rloop
.store:
    mov eax, r14d
    imul eax, r12d
    add eax, r15d
    movss [rbp + rax*4], xmm0
    inc r15d
    jmp .col
.next_row:
    inc r14d
    jmp .row
.ok:
    mov dword [rbx + FD_STATUS], FD_OK
    xor eax, eax
    jmp .out
.bad:
    mov eax, FD_EINVAL
    test rbx, rbx
    jz .out
    mov [rbx + FD_STATUS], eax
    mov eax, -1
.out:
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

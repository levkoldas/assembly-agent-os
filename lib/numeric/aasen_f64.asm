include 'aasen_f64.inc'

format ELF64
use64

section '.text' executable

public aasen_f64_work_bytes
public aasen_f64

; aasen_f64_work_bytes(rdi=n) -> rax bytes, 0 for invalid n.
aasen_f64_work_bytes:
    test rdi, rdi
    jle .wb_zero
    mov rax, rdi
    mul rdi                     ; rdx:rax = n*n
    test rdx, rdx
    jnz .wb_zero
    shl rax, 3
    jc .wb_zero
    ret
.wb_zero:
    xor eax, eax
    ret

; aasen_f64(rdi=a, rsi=lda, rdx=n, r8=l, r9=t,
;           [rsp+8]=piv, [rsp+16]=info, [rsp+24]=work) -> eax
aasen_f64:
    mov r10, [rsp + 8]          ; piv
    mov r11, [rsp + 16]         ; info (optional)
    mov rax, [rsp + 24]         ; work
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 128
    mov [rsp + 0], r10          ; piv
    mov [rsp + 8], r11          ; info
    mov [rsp + 16], rax         ; work

    ; ---- argument validation -------------------------------------------
    test rdi, rdi               ; a
    jz .inv
    test r8, r8                 ; l
    jz .inv
    test r9, r9                 ; t
    jz .inv
    test r10, r10               ; piv
    jz .inv
    test rax, rax               ; work
    jz .inv
    test rdx, rdx               ; n
    jle .inv
    cmp rsi, rdx                ; lda >= n
    jl .inv
    mov rcx, rdx
    imul rcx, rdx               ; n*n must not overflow
    jo .inv
    cmp rdi, r8
    je .inv
    cmp rdi, r9
    je .inv
    cmp rdi, r10
    je .inv
    cmp rdi, rax
    je .inv
    cmp r8, r9
    je .inv
    cmp r8, r10
    je .inv
    cmp r8, rax
    je .inv
    cmp r9, r10
    je .inv
    cmp r9, rax
    je .inv
    cmp r10, rax
    je .inv

    mov r12, rdi                ; a
    mov r13, rdx                ; n
    mov r14, r8                 ; l
    mov r15, r9                 ; t
    mov rbx, [rsp + 16]         ; work = W
    mov rbp, r13
    shl rbp, 3                  ; W row stride in bytes
    mov [rsp + 56], rsi         ; lda

    ; ---- copy lower triangle of a into W and mirror; reject NaN/Inf ----
    mov r8, rsi
    shl r8, 3                   ; lda bytes
    mov rdi, 0x7FF0000000000000 ; exponent mask
    xor r9, r9                  ; i
.cp_i:
    cmp r9, r13
    jae .cp_done
    mov rax, r9
    imul rax, r8
    lea r10, [r12 + rax]        ; &a[i][0]
    mov rax, r9
    imul rax, rbp
    lea r11, [rbx + rax]        ; &W[i][0]
    xor rcx, rcx                ; j
.cp_j:
    cmp rcx, r9
    ja .cp_next
    mov rax, [r10 + rcx*8]      ; a[i][j]
    mov rdx, rax
    and rdx, rdi
    cmp rdx, rdi
    je .inv                     ; NaN or Inf
    mov [r11 + rcx*8], rax      ; W[i][j]
    mov rdx, rcx
    imul rdx, rbp
    lea rsi, [rdx + r9*8]
    mov [rbx + rsi], rax        ; W[j][i]
    inc rcx
    jmp .cp_j
.cp_next:
    inc r9
    jmp .cp_i
.cp_done:

    ; ---- clear packed L and set its unit diagonal ----------------------
    mov rax, r13
    inc rax
    mov rcx, r13
    imul rcx, rax
    shr rcx, 1                  ; n*(n+1)/2
    mov rdi, r14
    xor eax, eax
    rep stosq
    xor rcx, rcx                ; j
    xor r8, r8                  ; cb(j) = base(j) - j
.diagl:
    cmp rcx, r13
    jae .diagl_done
    mov rax, rcx
    add rax, r8
    mov rdx, 0x3FF0000000000000
    mov [r14 + rax*8], rdx      ; L[j][j] = 1
    mov rax, r13
    sub rax, rcx
    dec rax                     ; n - j - 1
    add r8, rax
    inc rcx
    jmp .diagl
.diagl_done:

    ; ---- main reduction ------------------------------------------------
    mov qword [rsp + 24], 0     ; k
    mov rax, r13
    dec rax
    mov [rsp + 64], rax         ; n-1
.main:
    mov r8, [rsp + 24]          ; k
    cmp r8, [rsp + 64]
    jae .main_done

    ; pivot search: p = argmax_{i in [k+1,n)} |W[i][k]|
    mov rcx, r8
    shl rcx, 3                  ; k*8
    mov [rsp + 72], rcx
    lea r9, [r8 + 1]            ; p
    mov rax, r9
    imul rax, rbp
    add rax, rcx
    movsd xmm0, [rbx + rax]
    andpd xmm0, [aasen_f64_abs]
    lea r10, [r9 + 1]           ; i
.psrch:
    cmp r10, r13
    jae .psdone
    mov rax, r10
    imul rax, rbp
    add rax, rcx
    movsd xmm1, [rbx + rax]
    andpd xmm1, [aasen_f64_abs]
    ucomisd xmm1, xmm0
    jbe .psnext
    movapd xmm0, xmm1
    mov r9, r10
.psnext:
    inc r10
    jmp .psrch
.psdone:
    mov rax, [rsp + 0]
    mov [rax + r8*4], r9d       ; piv[k] = p

    lea rdx, [r8 + 1]           ; a = k+1
    cmp r9, rdx
    je .noswap
    mov [rsp + 80], rdx         ; a
    mov [rsp + 88], r9          ; p
    ; swap rows a and p of W
    mov rax, rdx
    imul rax, rbp
    lea r10, [rbx + rax]
    mov rax, r9
    imul rax, rbp
    lea r11, [rbx + rax]
    mov rcx, r13
.sr:
    mov rax, [r10]
    mov rdx, [r11]
    mov [r10], rdx
    mov [r11], rax
    add r10, 8
    add r11, 8
    dec rcx
    jnz .sr
    ; swap columns a and p of W
    mov rax, [rsp + 80]
    shl rax, 3
    mov rcx, [rsp + 88]
    shl rcx, 3
    lea r10, [rbx + rax]
    lea r11, [rbx + rcx]
    mov rsi, r13
.sc:
    mov rax, [r10]
    mov rdx, [r11]
    mov [r10], rdx
    mov [r11], rax
    add r10, rbp
    add r11, rbp
    dec rsi
    jnz .sc
    ; swap rows a and p of packed L in columns 0..k
    xor rcx, rcx                ; j
    xor r8, r8                  ; cb
    mov r9, [rsp + 24]          ; k
    mov rax, [rsp + 80]         ; a
    mov rsi, [rsp + 88]         ; p
.lsw:
    cmp rcx, r9
    ja .lsw_done
    mov rdi, r8
    add rdi, rax
    lea rdi, [r14 + rdi*8]      ; &L[a][j]
    mov r11, r8
    add r11, rsi
    lea r11, [r14 + r11*8]      ; &L[p][j]
    mov r10, [rdi]
    mov rdx, [r11]
    mov [rdi], rdx
    mov [r11], r10
    mov rdi, r13
    sub rdi, rcx
    dec rdi                     ; n - j - 1
    add r8, rdi
    inc rcx
    jmp .lsw
.lsw_done:
.noswap:

    ; pv = W[k+1][k], t[k] = W[k][k]
    mov r8, [rsp + 24]
    lea rax, [r8 + 1]
    imul rax, rbp
    mov rcx, [rsp + 72]
    add rax, rcx
    movsd xmm7, [rbx + rax]     ; pv
    mov rax, r8
    imul rax, rbp
    add rax, rcx
    movsd xmm0, [rbx + rax]     ; t[k] = W[k][k]
    movsd [r15 + r8*8], xmm0
    xorpd xmm6, xmm6
    ucomisd xmm7, xmm6
    jp .sing_step
    je .zpiv

    ; t[n+k] = pv
    mov rax, r13
    add rax, r8
    movsd [r15 + rax*8], xmm7

    ; j = k+1, cb = j*(2n-j-1)/2
    lea r9, [r8 + 1]
    mov [rsp + 32], r9
    mov rax, r13
    shl rax, 1
    sub rax, r9
    dec rax
    imul rax, r9
    shr rax, 1
    mov [rsp + 40], rax         ; cb

    ; multipliers L[i][j] = W[i][k]/pv, i = j+1..n-1
    lea r10, [r9 + 1]
    mov rcx, [rsp + 72]         ; k*8
    lea r11, [r14 + rax*8]      ; &L[cb]
.mul:
    cmp r10, r13
    jae .mul_done
    mov rax, r10
    imul rax, rbp
    add rax, rcx
    movsd xmm0, [rbx + rax]
    divsd xmm0, xmm7
    movsd [r11 + r10*8], xmm0
    inc r10
    jmp .mul
.mul_done:

    ; d = W[j][j]
    mov rax, r9
    imul rax, rbp
    mov rcx, r9
    shl rcx, 3
    add rax, rcx
    movsd xmm5, [rbx + rax]     ; d

    ; Pass 1: update W[r][c], c = j+1..r, r = j+1..n-1
    lea r10, [r9 + 1]           ; r
    mov rax, r9
    imul rax, rbp
    lea r11, [rbx + rax]        ; &W[j][0]
    mov rdx, [rsp + 40]
    lea rdi, [r14 + rdx*8]      ; &L[cb]
.p1:
    cmp r10, r13
    jae .p1_done
    movsd xmm1, [rdi + r10*8]   ; lr
    mov rax, r10
    imul rax, rbp
    mov rcx, r9
    shl rcx, 3
    add rax, rcx
    movsd xmm2, [rbx + rax]     ; wrk = W[r][j]
    movapd xmm3, xmm1
    mulsd xmm3, xmm5            ; lr*d
    subsd xmm2, xmm3            ; t = wrk - lr*d
    mov rax, r10
    imul rax, rbp
    lea rsi, [rbx + rax]        ; &W[r][0]
    lea rcx, [r9 + 1]           ; c
.p1c:
    cmp rcx, r10
    ja .p1_next
    movsd xmm0, [rdi + rcx*8]   ; lc
    movsd xmm3, [r11 + rcx*8]   ; W[j][c]
    mulsd xmm3, xmm1            ; lr*W[j][c]
    movsd xmm4, [rsi + rcx*8]   ; W[r][c]
    subsd xmm4, xmm3
    mulsd xmm0, xmm2            ; lc*t
    subsd xmm4, xmm0
    movsd [rsi + rcx*8], xmm4
    cmp rcx, r10
    je .p1c_mirror_done
    mov rax, rcx
    imul rax, rbp
    mov rdx, r10
    shl rdx, 3
    add rax, rdx
    movsd [rbx + rax], xmm4     ; W[c][r]
.p1c_mirror_done:
    inc rcx
    jmp .p1c
.p1_next:
    inc r10
    jmp .p1

    ; Pass 2: W[r][j] = W[j][r] = W[r][j] - L[r][j]*d
.p1_done:
    lea r10, [r9 + 1]
.p2:
    cmp r10, r13
    jae .p2_done
    mov rax, r10
    imul rax, rbp
    lea rsi, [rbx + rax]        ; &W[r][0]
    mov rdx, r9
    shl rdx, 3
    movsd xmm2, [rsi + rdx]     ; W[r][j]
    movsd xmm1, [rdi + r10*8]   ; L[r][j]
    mulsd xmm1, xmm5
    subsd xmm2, xmm1
    movsd [rsi + rdx], xmm2
    mov rax, r9
    imul rax, rbp
    mov rcx, r10
    shl rcx, 3
    add rax, rcx
    movsd [rbx + rax], xmm2     ; W[j][r]
    inc r10
    jmp .p2

    ; zero column/row k below k+1 (not needed by later steps)
.p2_done:
    lea r10, [r9 + 1]
    mov rcx, [rsp + 72]         ; k*8
    xor eax, eax
.zcol:
    cmp r10, r13
    jae .nextk
    mov rdx, r10
    imul rdx, rbp
    add rdx, rcx
    mov [rbx + rdx], rax        ; W[i][k] = 0
    mov rdx, r8
    imul rdx, rbp
    mov rsi, r10
    shl rsi, 3
    add rdx, rsi
    mov [rbx + rdx], rax        ; W[k][i] = 0
    inc r10
    jmp .zcol

.zpiv:
    ; zero active column: t[k+1][k] = 0, L column k+1 = e_{k+1}
    mov rax, r13
    add rax, r8
    mov qword [r15 + rax*8], 0
    ucomisd xmm0, xmm6
    jp .sing_step
    je .sing_step
    jmp .nextk

.nextk:
    inc qword [rsp + 24]
    jmp .main

.main_done:
    ; last diagonal entry
    mov r8, r13
    dec r8
    mov rax, r8
    imul rax, rbp
    mov rcx, r8
    shl rcx, 3
    add rax, rcx
    movsd xmm0, [rbx + rax]
    movsd [r15 + r8*8], xmm0

    ; ---- exact singularity check on the assembled tridiagonal T -------
    cmp r13, 1
    je .det_one
    mov rax, 0x3FF0000000000000
    movq xmm1, rax              ; dm2 = 1
    movsd xmm0, [r15]           ; dm1 = T[0][0]
    mov rcx, 1
.det:
    cmp rcx, r13
    jae .det_done
    movsd xmm2, [r15 + rcx*8]
    mulsd xmm2, xmm0
    mov rax, r13
    add rax, rcx
    dec rax
    movsd xmm3, [r15 + rax*8]
    mulsd xmm3, xmm3
    mulsd xmm3, xmm1
    subsd xmm2, xmm3
    movapd xmm1, xmm0
    movapd xmm0, xmm2
    inc rcx
    jmp .det
.det_done:
    xorpd xmm6, xmm6
    ucomisd xmm0, xmm6
    jp .ok
    je .sing_final
    jmp .ok
.det_one:
    movsd xmm0, [r15]
    xorpd xmm6, xmm6
    ucomisd xmm0, xmm6
    jp .ok
    je .sing_final

.ok:
    mov rdx, [rsp + 8]
    test rdx, rdx
    jz .ok_ret
    mov dword [rdx], 0
.ok_ret:
    xor eax, eax
    jmp .done

.sing_step:
    lea eax, [r8d + 1]
    jmp .sing_common
.sing_final:
    mov eax, r13d
.sing_common:
    mov rdx, [rsp + 8]
    test rdx, rdx
    jz .sing_ret
    mov [rdx], eax
.sing_ret:
    mov eax, AASEN_F64_ESINGULAR
    jmp .done

.inv:
    mov rdx, [rsp + 8]
    test rdx, rdx
    jz .inv_ret
    mov dword [rdx], -1
.inv_ret:
    mov eax, AASEN_F64_EINVAL
.done:
    add rsp, 128
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

section '.rodata' align 16
aasen_f64_abs: dq 0x7FFFFFFFFFFFFFFF, 0x7FFFFFFFFFFFFFFF

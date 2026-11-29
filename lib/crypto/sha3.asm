; sha3.asm - Keccak-f1600, SHA-3-256/512 and SHAKE128/256.
;
; Moved from crypto_asym.asm so ML-KEM and other consumers share one
; implementation and constant table. Public entry points are declared in
; sha3.inc. All state is caller-owned; no allocation or global scratch.

format ELF64
use64

include 'sha3.inc'

section '.text' executable

public keccak_f1600
public keccak_init
public keccak_absorb
public keccak_final
public keccak_squeeze
public sha3_256
public sha3_512
public shake128
public shake256

keccak_f1600:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 0x140
    mov rbx, rdi
    xor r12d, r12d
.round:
    ; theta: C[x] at [rsp+x*8], D[x] at [rsp+40+x*8]
    xor r13d, r13d
.theta_c:
    mov rax, [rbx + r13*8]
    xor rax, [rbx + r13*8 + 40]
    xor rax, [rbx + r13*8 + 80]
    xor rax, [rbx + r13*8 + 120]
    xor rax, [rbx + r13*8 + 160]
    mov [rsp + r13*8], rax
    inc r13
    cmp r13, 5
    jb .theta_c
    xor r13d, r13d
.theta_d:
    ; D[x] = C[(x+4)%5] ^ rotl(C[(x+1)%5],1)
    mov eax, r13d
    add eax, 4
    cmp eax, 5
    jb .m1
    sub eax, 5
.m1:
    mov rax, [rsp + rax*8]
    mov edx, r13d
    add edx, 1
    cmp edx, 5
    jb .m2
    sub edx, 5
.m2:
    mov rcx, [rsp + rdx*8]
    rol rcx, 1
    xor rax, rcx
    mov [rsp + 40 + r13*8], rax
    ; apply D[x] to column x
    mov rcx, [rsp + 40 + r13*8]
    xor [rbx + r13*8], rcx
    xor [rbx + r13*8 + 40], rcx
    xor [rbx + r13*8 + 80], rcx
    xor [rbx + r13*8 + 120], rcx
    xor [rbx + r13*8 + 160], rcx
    inc r13
    cmp r13, 5
    jb .theta_d
    ; rho+pi into B at [rsp+80]
    lea r14, [sha3_rot]
    lea r15, [sha3_dest]
    xor r13d, r13d
.rpi:
    mov rax, [rbx + r13*8]
    movzx ecx, byte [r14 + r13]
    rol rax, cl
    movzx edx, byte [r15 + r13]
    mov [rsp + 80 + rdx*8], rax
    inc r13
    cmp r13, 25
    jb .rpi
    ; chi (row-major: index = 5y + x)
    xor r15d, r15d
.chirow:
    lea r8d, [r15d + r15d*4]    ; 5y
    xor ebp, ebp
.chix:
    lea r10d, [r8d + ebp]       ; 5y + x
    lea eax, [ebp + 1]
    cmp eax, 5
    jb .c2
    sub eax, 5
.c2:
    lea r9d, [r8d + eax]        ; 5y + (x+1)%5
    lea eax, [ebp + 2]
    cmp eax, 5
    jb .c3
    sub eax, 5
.c3:
    lea ecx, [r8d + eax]        ; 5y + (x+2)%5
    mov rax, [rsp + 80 + r10*8]
    mov rdx, [rsp + 80 + r9*8]
    not rdx
    and rdx, [rsp + 80 + rcx*8]
    xor rax, rdx
    mov [rbx + r10*8], rax
    inc ebp
    cmp ebp, 5
    jb .chix
    inc r15d
    cmp r15d, 5
    jb .chirow
    lea rax, [sha3_rc]
    mov rax, [rax + r12*8]
    xor [rbx], rax
    inc r12
    cmp r12, 24
    jb .round
    add rsp, 0x140
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; keccak_init - RDI = ctx, ESI = rate.
keccak_init:
    push rdi
    mov ecx, 25
    xor eax, eax
    rep stosq
    pop rdi
    mov [rdi + KEC_RATE], esi
    mov dword [rdi + KEC_POS], 0
    ret

; keccak_absorb - RDI = ctx, RSI = data, RDX = len.
keccak_absorb:
    mov r8d, [rdi + KEC_POS]
    mov r9d, [rdi + KEC_RATE]
    test rdx, rdx
    jz .done
.loop:
    mov al, [rsi]
    xor [rdi + KEC_STATE + r8], al
    inc r8
    inc rsi
    dec rdx
    cmp r8d, r9d
    jne .next
    push rdi
    push rsi
    push rdx
    push r8
    push r9
    call keccak_f1600
    pop r9
    pop r8
    pop rdx
    pop rsi
    pop rdi
    xor r8d, r8d
.next:
    test rdx, rdx
    jnz .loop
.done:
    mov [rdi + KEC_POS], r8d
    xor eax, eax
    ret

; keccak_final - RDI = ctx, ESI = domain separator.
keccak_final:
    mov r8d, [rdi + KEC_POS]
    mov r9d, [rdi + KEC_RATE]
    xor [rdi + KEC_STATE + r8], sil
    dec r9d
    mov al, 0x80
    xor [rdi + KEC_STATE + r9], al
    push rdi
    call keccak_f1600
    pop rdi
    mov dword [rdi + KEC_POS], 0
    xor eax, eax
    ret

; keccak_squeeze - RDI = ctx, RSI = out, RDX = len.
keccak_squeeze:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
.loop:
    test r13, r13
    jz .done
    mov eax, [rbx + KEC_POS]
    cmp eax, [rbx + KEC_RATE]
    jne .have
    mov rdi, rbx
    call keccak_f1600
    mov dword [rbx + KEC_POS], 0
    xor eax, eax
.have:
    mov al, [rbx + KEC_STATE + rax]
    mov [r12], al
    inc dword [rbx + KEC_POS]
    inc r12
    dec r13
    jmp .loop
.done:
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    ret

; sha3_256 - RDI = data, RSI = len, RDX = out32.
sha3_256:
    push rbx
    push r12
    push r13
    sub rsp, KEC_SIZE + 8
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov rdi, rsp
    mov esi, 136
    call keccak_init
    mov rdi, rsp
    mov rsi, rbx
    mov rdx, r12
    call keccak_absorb
    mov rdi, rsp
    mov esi, 0x06
    call keccak_final
    mov rdi, rsp
    mov rsi, r13
    mov edx, 32
    call keccak_squeeze
    add rsp, KEC_SIZE + 8
    pop r13
    pop r12
    pop rbx
    xor eax, eax
    ret

; sha3_512 - RDI = data, RSI = len, RDX = out64.
sha3_512:
    push rbx
    push r12
    push r13
    sub rsp, KEC_SIZE + 8
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov rdi, rsp
    mov esi, 72
    call keccak_init
    mov rdi, rsp
    mov rsi, rbx
    mov rdx, r12
    call keccak_absorb
    mov rdi, rsp
    mov esi, 0x06
    call keccak_final
    mov rdi, rsp
    mov rsi, r13
    mov edx, 64
    call keccak_squeeze
    add rsp, KEC_SIZE + 8
    pop r13
    pop r12
    pop rbx
    xor eax, eax
    ret

; shake128 - RDI = out, RSI = outlen, RDX = data, RCX = len.
shake128:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, KEC_SIZE + 8
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov rdi, rsp
    mov esi, 168
    call keccak_init
    mov rdi, rsp
    mov rsi, r13
    mov rdx, r14
    call keccak_absorb
    mov rdi, rsp
    mov esi, 0x1f
    call keccak_final
    mov rdi, rsp
    mov rsi, rbx
    mov rdx, r12
    call keccak_squeeze
    add rsp, KEC_SIZE + 8
    pop r14
    pop r13
    pop r12
    pop rbx
    xor eax, eax
    ret

; shake256 - RDI = out, RSI = outlen, RDX = data, RCX = len.
shake256:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, KEC_SIZE + 8
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov rdi, rsp
    mov esi, 136
    call keccak_init
    mov rdi, rsp
    mov rsi, r13
    mov rdx, r14
    call keccak_absorb
    mov rdi, rsp
    mov esi, 0x1f
    call keccak_final
    mov rdi, rsp
    mov rsi, rbx
    mov rdx, r12
    call keccak_squeeze
    add rsp, KEC_SIZE + 8
    pop r14
    pop r13
    pop r12
    pop rbx
    xor eax, eax
    ret


; Keccak round constants and rho/pi permutation tables.
sha3_rc:
    dq 0x0000000000000001,0x0000000000008082,0x800000000000808a,0x8000000080008000
    dq 0x000000000000808b,0x0000000080000001,0x8000000080008081,0x8000000000008009
    dq 0x000000000000008a,0x0000000000000088,0x0000000080008009,0x000000008000000a
    dq 0x000000008000808b,0x800000000000008b,0x8000000000008089,0x8000000000008003
    dq 0x8000000000008002,0x8000000000000080,0x000000000000800a,0x800000008000000a
    dq 0x8000000080008081,0x8000000000008080,0x0000000080000001,0x8000000080008008

sha3_rot:
    db 0,1,62,28,27,36,44,6,55,20,3,10,43,25,39,41,45,15,21,8,18,2,61,56,14

sha3_dest:
    db 0,10,20,5,15,16,1,11,21,6,7,17,2,12,22,23,8,18,3,13,14,24,9,19,4


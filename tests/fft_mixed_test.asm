; Independent mixed-radix FFT tests against a naive DFT and round trip.

format ELF64
use64
include '../lib/numeric/fft_mixed_f32.inc'
extrn fft_mixed_f32
extrn ifft_mixed_f32

section '.text' executable
public _start
_start:
    cld

    ; n=60 forward against the O(n^2) DFT.
    lea rdi, [fft_input60]
    mov esi, 60
    lea rdx, [fft_tw60]
    lea rcx, [out60]
    mov r8d, 60
    call fft_mixed_f32
    test eax, eax
    jnz fail8
    lea rdi, [fft_input60]
    mov esi, 60
    lea rdx, [fft_tw60]
    lea rcx, [ref60]
    mov r8d, 60
    call naive_dft
    test eax, eax
    jnz fail9
    lea rdi, [out60]
    lea rsi, [ref60]
    mov edx, 60
    call check_close
    test eax, eax
    jnz fail10
    lea rdi, [out60]
    lea rsi, [fft_ref60]
    mov edx, 60
    call check_close
    test eax, eax
    jnz fail10

    ; n=30 uses the same root-60 table with step 2.
    lea rdi, [fft_input60]
    mov esi, 30
    lea rdx, [fft_tw60]
    lea rcx, [out60]
    mov r8d, 60
    call fft_mixed_f32
    test eax, eax
    jnz fail2
    lea rdi, [fft_input60]
    mov esi, 30
    lea rdx, [fft_tw60]
    lea rcx, [ref60]
    mov r8d, 60
    call naive_dft
    test eax, eax
    jnz fail2
    lea rdi, [out60]
    lea rsi, [ref60]
    mov edx, 30
    call check_close
    test eax, eax
    jnz fail2
    lea rdi, [out60]
    lea rsi, [fft_ref30]
    mov edx, 30
    call check_close
    test eax, eax
    jnz fail2

    ; n=12 uses the same table with step 5.
    lea rdi, [fft_input60]
    mov esi, 12
    lea rdx, [fft_tw60]
    lea rcx, [out60]
    mov r8d, 60
    call fft_mixed_f32
    test eax, eax
    jnz fail3
    lea rdi, [fft_input60]
    mov esi, 12
    lea rdx, [fft_tw60]
    lea rcx, [ref60]
    mov r8d, 60
    call naive_dft
    test eax, eax
    jnz fail3
    lea rdi, [out60]
    lea rsi, [ref60]
    mov edx, 12
    call check_close
    test eax, eax
    jnz fail3
    lea rdi, [out60]
    lea rsi, [fft_ref12]
    mov edx, 12
    call check_close
    test eax, eax
    jnz fail3

    ; n=1 is the identity.
    lea rdi, [fft_input60 + 16]
    mov esi, 1
    lea rdx, [fft_tw60]
    lea rcx, [out60]
    mov r8d, 60
    call fft_mixed_f32
    test eax, eax
    jnz fail4
    mov rax, [fft_input60 + 16]
    cmp rax, [out60]
    jne fail4

    ; Forward then inverse recovers the input.
    lea rdi, [fft_input60]
    mov esi, 60
    lea rdx, [fft_tw60]
    lea rcx, [out60]
    mov r8d, 60
    call fft_mixed_f32
    test eax, eax
    jnz fail5
    lea rdi, [out60]
    mov esi, 60
    lea rdx, [fft_tw60]
    lea rcx, [rec60]
    mov r8d, 60
    lea r9, [scratch60]
    call ifft_mixed_f32
    test eax, eax
    jnz fail5
    lea rdi, [rec60]
    lea rsi, [fft_input60]
    mov edx, 60
    call check_close
    test eax, eax
    jnz fail5

    ; A prime length outside 2/3/5 is rejected without writing output.
    lea rdi, [fft_input60]
    mov esi, 7
    lea rdx, [fft_tw60]
    lea rcx, [out60]
    mov r8d, 7
    call fft_mixed_f32
    cmp eax, FFT_MIXED_EFACTOR
    jne fail6

    ; Invalid arguments and a non-multiple twiddle table.
    lea rdi, [fft_input60]
    xor esi, esi
    lea rdx, [fft_tw60]
    lea rcx, [out60]
    mov r8d, 60
    call fft_mixed_f32
    cmp eax, FFT_MIXED_EINVAL
    jne fail7
    lea rdi, [fft_input60]
    mov esi, 12
    lea rdx, [fft_tw60]
    lea rcx, [out60]
    mov r8d, 61
    call fft_mixed_f32
    cmp eax, FFT_MIXED_EINVAL
    jne fail7
    lea rdi, [fft_input60]
    mov esi, 12
    lea rdx, [fft_tw60]
    xor ecx, ecx
    mov r8d, 60
    call fft_mixed_f32
    cmp eax, FFT_MIXED_EINVAL
    jne fail7

    xor edi, edi
    mov eax, 60
    syscall

fail1:  mov eax, 1
        jmp fail
fail2:  mov eax, 2
        jmp fail
fail3:  mov eax, 3
        jmp fail
fail4:  mov eax, 4
        jmp fail
fail5:  mov eax, 5
        jmp fail
fail6:  mov eax, 6
        jmp fail
fail7:  mov eax, 7
        jmp fail
fail8:  mov eax, 8
        jmp fail
fail9:  mov eax, 9
        jmp fail
fail10: mov eax, 10
        jmp fail
fail:
    mov edi, eax
    mov eax, 60
    syscall

; rdi=in, rsi=n, rdx=tw, rcx=out, r8=tw_n.  eax=0.
naive_dft:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    mov r13, rcx
    mov r14, r8
    mov rax, r14
    xor edx, edx
    div rbp
    mov r15, rax                   ; step
    mov dword [rsp + 0], 0         ; k
.kloop:
    mov eax, [rsp + 0]
    cmp rax, rbp
    jae .done
    xorps xmm4, xmm4
    mov dword [rsp + 4], 0         ; t
.tloop:
    mov eax, [rsp + 4]
    cmp rax, rbp
    jae .store
    mov ecx, [rsp + 0]
    imul rax, rcx
    imul rax, r15
.reduce:
    cmp rax, r14
    jb .reduced
    sub rax, r14
    jmp .reduce
.reduced:
    lea rdx, [r12 + rax*8]
    mov eax, [rsp + 4]
    movsd xmm0, [rbx + rax*8]
    movsd xmm1, [rdx]
    fft_cmul xmm4, xmm0, xmm1, xmm2, xmm3, xmm5, xmm6, xmm7, xmm8
    inc dword [rsp + 4]
    jmp .tloop
.store:
    mov eax, [rsp + 0]
    movsd [r13 + rax*8], xmm4
    inc dword [rsp + 0]
    jmp .kloop
.done:
    xor eax, eax
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rdi=a, rsi=b, rdx=count.  eax=0 close, 1 not close.
; Fixed absolute tolerance 0.005 is well above accumulated f32 DFT error for
; the tested lengths and far below the signal scale.
check_close:
    xor ecx, ecx
.loop:
    cmp rcx, rdx
    jae .ok
    movsd xmm0, [rdi + rcx*8]
    movsd xmm1, [rsi + rcx*8]
    subps xmm0, xmm1
    andps xmm0, [abs_mask]
    movaps xmm1, xmm0
    shufps xmm1, xmm1, 0x55
    maxss xmm0, xmm1
    comiss xmm0, [close_tol]
    ja .bad
    inc rcx
    jmp .loop
.ok:
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

section '.rodata' align 16
neg_imag_mask:
    dd 0, 0x80000000, 0, 0
abs_mask:
    dd 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF
close_tol:
    dd 0.005

include 'fft_mixed_data.inc'

section '.bss' writeable align 16
out60:     rd 120
ref60:     rd 120
rec60:     rd 120
scratch60: rd 120

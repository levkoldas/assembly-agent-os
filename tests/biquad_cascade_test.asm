; Independent biquad-cascade tests against sequential Direct Form I biquads.

format ELF64
use64

include '../lib/numeric/biquad_cascade_f32.inc'
include '../lib/numeric/filter_f32.inc'
extrn biquad_cascade_init
extrn biquad_cascade_f32
extrn biquad_init
extrn biquad_f32

MAXN = 64
TOL = 0.001

section '.text' executable
public _start
_start:
    cld

    ; Build a ramp signal -1.0 .. ~0.97.
    xor ebx, ebx
.fill_ramp:
    cmp ebx, MAXN
    jae .ramp_done
    mov eax, ebx
    sub eax, 32
    cvtsi2ss xmm0, eax
    mulss xmm0, [scale]
    movss [inbuf + rbx*4], xmm0
    inc ebx
    jmp .fill_ramp
.ramp_done:

    ; Single-section cascade vs Direct Form I.
    mov rdi, 1
    mov esi, 1
    call run_case
    test eax, eax
    jnz fail1

    ; Three-section cascade vs sequential Direct Form I.
    mov rdi, 3
    mov esi, 1
    call run_case
    test eax, eax
    jnz fail2

    ; Split-call continuity must be bit-identical.
    mov rdi, 3
    mov esi, 1
    call run_split
    test eax, eax
    jnz fail3

    ; Channel independence: left ramp, right silence.
    mov rdi, 3
    mov esi, 2
    call run_stereo
    test eax, eax
    jnz fail4

    ; Zero frames is a successful no-op.
    lea rdi, [ctx]
    xor esi, esi
    xor edx, edx
    xor ecx, ecx
    call biquad_cascade_f32
    test eax, eax
    jnz fail5

    ; Invalid init arguments.
    lea rdi, [ctx]
    lea rsi, [sections]
    xor edx, edx
    mov ecx, 2
    lea r8, [state]
    call biquad_cascade_init
    cmp eax, BQC_EINVAL
    jne fail6
    lea rdi, [ctx]
    lea rsi, [sections]
    mov edx, 1
    xor ecx, ecx
    lea r8, [state]
    call biquad_cascade_init
    cmp eax, BQC_EINVAL
    jne fail7
    lea rdi, [ctx]
    lea rsi, [sections]
    mov edx, 1
    mov ecx, 2
    xor r8d, r8d
    call biquad_cascade_init
    cmp eax, BQC_EINVAL
    jne fail8

    xor edi, edi
    mov eax, 60
    syscall

; rdi=section count, rsi=channels; builds ctx, runs cascade and oracle.
run_case:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13, rsi
    lea rdi, [ctx]
    lea rsi, [sections]
    mov edx, r12d
    mov ecx, r13d
    lea r8, [state]
    call biquad_cascade_init
    test eax, eax
    jnz .bad
    ; Mono signal in the first channel.
    lea rdi, [ctx]
    lea rsi, [inbuf]
    lea rdx, [outbuf]
    mov ecx, MAXN
    call biquad_cascade_f32
    test eax, eax
    jnz .bad
    ; Sequential Direct Form I oracle.
    mov rdi, r12
    call oracle
    test eax, eax
    jnz .bad
    ; Compare outbuf with oracle output in tempA.
    xor ebx, ebx
.cmp:
    cmp ebx, MAXN
    jae .ok
    movss xmm0, [outbuf + rbx*4]
    subss xmm0, [tempA + rbx*4]
    movd eax, xmm0
    and eax, 0x7FFFFFFF
    movd xmm0, eax
    comiss xmm0, [tol]
    ja .bad
    inc ebx
    jmp .cmp
.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, 1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rdi=section count. Applies each section with biquad_f32 into tempA.
oracle:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    lea rdi, [tempA]
    lea rsi, [inbuf]
    mov ecx, MAXN
.copy:
    test rcx, rcx
    jz .copied
    mov eax, [rsi]
    mov [rdi], eax
    add rsi, 4
    add rdi, 4
    dec rcx
    jmp .copy
.copied:
    xor ebx, ebx
.section_loop:
    cmp rbx, r12
    jae .done
    mov rax, rbx
    imul rax, BQC_SECTION_BYTES
    lea r13, [sections + rax]
    lea rdi, [bqctx]
    mov esi, [r13 + 0]
    mov edx, [r13 + 4]
    mov ecx, [r13 + 8]
    mov r8d, [r13 + 12]
    mov r9d, [r13 + 16]
    call biquad_init
    test eax, eax
    jnz .bad
    lea rdi, [bqctx]
    lea rsi, [tempA]
    lea rdx, [tempB]
    mov ecx, MAXN
    call biquad_f32
    test eax, eax
    jnz .bad
    ; Copy the section output back to tempA for the next section.
    lea rdi, [tempA]
    lea rsi, [tempB]
    mov ecx, MAXN
.copy_back:
    test rcx, rcx
    jz .next
    mov eax, [rsi]
    mov [rdi], eax
    add rsi, 4
    add rdi, 4
    dec rcx
    jmp .copy_back
.next:
    inc rbx
    jmp .section_loop
.done:
    xor eax, eax
    jmp .out
.bad:
    mov eax, 1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; Split-call continuity: two contexts, one full call vs two half calls.
run_split:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13, rsi
    ; Full run.
    lea rdi, [ctx]
    lea rsi, [sections]
    mov edx, r12d
    mov ecx, r13d
    lea r8, [state]
    call biquad_cascade_init
    test eax, eax
    jnz .bad
    lea rdi, [ctx]
    lea rsi, [inbuf]
    lea rdx, [outbuf]
    mov ecx, MAXN
    call biquad_cascade_f32
    test eax, eax
    jnz .bad
    ; Two half runs.
    lea rdi, [ctx2]
    lea rsi, [sections]
    mov edx, r12d
    mov ecx, r13d
    lea r8, [state2]
    call biquad_cascade_init
    test eax, eax
    jnz .bad
    lea rdi, [ctx2]
    lea rsi, [inbuf]
    lea rdx, [out2]
    mov ecx, MAXN / 2
    call biquad_cascade_f32
    test eax, eax
    jnz .bad
    lea rdi, [ctx2]
    lea rsi, [inbuf + (MAXN/2)*4]
    lea rdx, [out2 + (MAXN/2)*4]
    mov ecx, MAXN - MAXN/2
    call biquad_cascade_f32
    test eax, eax
    jnz .bad
    xor ebx, ebx
.cmp:
    cmp ebx, MAXN
    jae .ok
    mov eax, [outbuf + rbx*4]
    cmp eax, [out2 + rbx*4]
    jne .bad
    inc ebx
    jmp .cmp
.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, 1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; Stereo: left=ramp, right=0; compare left output with mono and right with zero.
run_stereo:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13, rsi
    ; Build interleaved stereo input.
    xor ebx, ebx
.build:
    cmp ebx, MAXN
    jae .built
    mov eax, [inbuf + rbx*4]
    mov [stereo_in + rbx*8], eax
    mov dword [stereo_in + rbx*8 + 4], 0
    inc ebx
    jmp .build
.built:
    lea rdi, [ctx]
    lea rsi, [sections]
    mov edx, r12d
    mov ecx, r13d
    lea r8, [state]
    call biquad_cascade_init
    test eax, eax
    jnz .bad
    lea rdi, [ctx]
    lea rsi, [stereo_in]
    lea rdx, [stereo_out]
    mov ecx, MAXN
    call biquad_cascade_f32
    test eax, eax
    jnz .bad
    ; Extract left and compare with mono run.
    xor ebx, ebx
.extract:
    cmp ebx, MAXN
    jae .run_mono
    mov eax, [stereo_out + rbx*8]
    mov [left_out + rbx*4], eax
    mov eax, [stereo_out + rbx*8 + 4]
    mov [right_out + rbx*4], eax
    inc ebx
    jmp .extract
.run_mono:
    lea rdi, [ctx2]
    lea rsi, [sections]
    mov edx, r12d
    mov ecx, 1
    lea r8, [state2]
    call biquad_cascade_init
    test eax, eax
    jnz .bad
    lea rdi, [ctx2]
    lea rsi, [inbuf]
    lea rdx, [mono_out]
    mov ecx, MAXN
    call biquad_cascade_f32
    test eax, eax
    jnz .bad
    xor ebx, ebx
.cmp:
    cmp ebx, MAXN
    jae .ok
    mov eax, [left_out + rbx*4]
    cmp eax, [mono_out + rbx*4]
    jne .bad
    cmp dword [right_out + rbx*4], 0
    jne .bad
    inc ebx
    jmp .cmp
.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, 1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

fail1:  mov eax, 1
        jmp exit
fail2:  mov eax, 2
        jmp exit
fail3:  mov eax, 3
        jmp exit
fail4:  mov eax, 4
        jmp exit
fail5:  mov eax, 5
        jmp exit
fail6:  mov eax, 6
        jmp exit
fail7:  mov eax, 7
        jmp exit
fail8:  mov eax, 8
exit:
    mov edi, eax
    mov eax, 60
    syscall

section '.rodata'
scale:   dd 0.03125
tol:     dd 0.001
sections:
    dd 0.2, 0.1, 0.05, -0.5, 0.1
    dd 0.5, -0.1, 0.0, 0.1, 0.05
    dd 1.0, 0.0, 0.0, -0.2, 0.01

section '.bss' writeable align 16
ctx: rb BQC_SIZE
ctx2: rb BQC_SIZE
bqctx: rb BQ_SIZE
state: rb 3*2*2*4
state2: rb 3*2*2*4
inbuf: rb MAXN*4
outbuf: rb MAXN*4
out2: rb MAXN*4
tempA: rb MAXN*4
tempB: rb MAXN*4
stereo_in: rb MAXN*8
stereo_out: rb MAXN*8
left_out: rb MAXN*4
right_out: rb MAXN*4
mono_out: rb MAXN*4

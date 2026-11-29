; Ring specialization test: order, wrap, capacity, spans and 64-bit counters.
format ELF64
use64
include '../lib/containers/ring.inc'
extrn ring_input_event_init
extrn ring_input_event_push
extrn ring_input_event_pop
extrn ring_input_event_count
extrn ring_input_event_writable_span
extrn ring_input_event_readable_span
extrn ring_pcm_stereo_f32_init
extrn ring_pcm_stereo_f32_push
extrn ring_pcm_stereo_f32_pop
extrn ring_pcm_stereo_f32_count

CAP = 8
section '.text' executable
public _start
_start:
    cld
    ; non-power-of-two rejected
    lea rdi, [ctx]
    lea rsi, [events]
    mov edx, CAP - 1
    call ring_input_event_init
    cmp eax, 1
    jne fail1
    lea rdi, [ctx]
    lea rsi, [events]
    mov edx, CAP
    call ring_input_event_init
    test eax, eax
    jnz fail2

    ; empty pop
    lea rdi, [ctx]
    lea rsi, [tmp]
    call ring_input_event_pop
    cmp eax, 1
    jne fail3
    ; fill capacity
    xor ebx, ebx
.push:
    cmp ebx, CAP
    jae .full
    lea rdi, [incoming]
    mov [rdi], ebx           ; type
    mov eax, ebx
    imul eax, eax, 7
    mov [rdi + 4], eax
    mov rax, rbx
    add rax, 100
    mov [rdi + 8], rax
    lea rdi, [ctx]
    lea rsi, [incoming]
    call ring_input_event_push
    test eax, eax
    jnz fail4
    inc ebx
    jmp .push
.full:
    lea rdi, [ctx]
    lea rsi, [incoming]
    call ring_input_event_push
    cmp eax, 1
    jne fail5
    ; count
    lea rdi, [ctx]
    call ring_input_event_count
    cmp rax, CAP
    jne fail6
    ; writable span is empty at capacity
    lea rdi, [ctx]
    call ring_input_event_writable_span
    test rdx, rdx
    jnz fail7
    ; readable span contiguous is capacity
    lea rdi, [ctx]
    call ring_input_event_readable_span
    cmp rdx, CAP
    jne fail8
    ; pop four in order
    xor ebx, ebx
.popfirst:
    cmp ebx, 4
    jae .after
    lea rdi, [ctx]
    lea rsi, [tmp]
    call ring_input_event_pop
    test eax, eax
    jnz fail9
    mov eax, [tmp]
    cmp eax, ebx
    jne fail9
    inc ebx
    jmp .popfirst
.after:
    ; wrap: push four more with tags 8..11
    mov ebx, CAP
.push2:
    cmp ebx, CAP + 4
    jae .wrapcheck
    lea rdi, [incoming]
    mov [rdi], ebx
    mov dword [rdi + 4], 0
    mov qword [rdi + 8], 0
    lea rdi, [ctx]
    lea rsi, [incoming]
    call ring_input_event_push
    test eax, eax
    jnz fail10
    inc ebx
    jmp .push2
.wrapcheck:
    ; full after the wrap: writable span is zero and readable span starts at
    ; index 4 with four contiguous slots
    lea rdi, [ctx]
    call ring_input_event_writable_span
    test rdx, rdx
    jnz fail11
    lea rdi, [ctx]
    call ring_input_event_readable_span
    cmp rdx, 4
    jne fail11
    ; pop all eight in order 4..11
    mov ebx, 4
.popall:
    cmp ebx, 12
    jae .pcmsetup
    lea rdi, [ctx]
    lea rsi, [tmp]
    call ring_input_event_pop
    test eax, eax
    jnz fail12
    mov eax, [tmp]
    cmp eax, ebx
    jne fail12
    inc ebx
    jmp .popall
.pcmsetup:
    lea rdi, [pctx]
    lea rsi, [frames]
    mov edx, CAP
    call ring_pcm_stereo_f32_init
    test eax, eax
    jnz fail13
    ; push and pop 20 frames through the wrap
    xor ebx, ebx
.pcm_loop:
    cmp ebx, 20
    jae .done
    lea rdi, [pframe]
    cvtsi2ss xmm0, ebx
    movss [rdi], xmm0
    lea eax, [rbx + 1]
    cvtsi2ss xmm0, eax
    movss [rdi + 4], xmm0
    lea rdi, [pctx]
    lea rsi, [pframe]
    call ring_pcm_stereo_f32_push
    test eax, eax
    jnz fail14
    lea rdi, [pctx]
    lea rsi, [pframe]
    call ring_pcm_stereo_f32_pop
    test eax, eax
    jnz fail15
    movss xmm0, [pframe]
    cvttss2si eax, xmm0
    cmp eax, ebx
    jne fail15
    movss xmm0, [pframe + 4]
    cvttss2si eax, xmm0
    lea edx, [rbx + 1]
    cmp eax, edx
    jne fail15
    inc ebx
    jmp .pcm_loop
.done:
    xor eax, eax
    jmp report
fail1: mov eax, 1
    jmp report
fail2: mov eax, 2
    jmp report
fail3: mov eax, 3
    jmp report
fail4: mov eax, 4
    jmp report
fail5: mov eax, 5
    jmp report
fail6: mov eax, 6
    jmp report
fail7: mov eax, 7
    jmp report
fail8: mov eax, 8
    jmp report
fail9: mov eax, 9
    jmp report
fail10: mov eax, 10
    jmp report
fail11: mov eax, 11
    jmp report
fail12: mov eax, 12
    jmp report
fail13: mov eax, 13
    jmp report
fail14: mov eax, 14
    jmp report
fail15: mov eax, 15
report:
    mov [result], eax
    mov eax, 1
    mov edi, 1
    lea rsi, [result]
    mov edx, 4
    syscall
    mov eax, 60
    mov edi, [result]
    syscall

section '.bss' writeable align 16
result:  rd 1
ctx:     rb RING_SIZE
pctx:    rb RING_SIZE
events:  rb CAP * 16
frames:  rb CAP * 8
incoming: rb 16
tmp:     rb 16
pframe:  rb 8

; ring.asm - concrete SPSC ring specializations.
;
; The element width is resolved by the macro expansion; there is no runtime
; element size or per-element dispatch.  Each specialization has its own
; symbols and its own fixed copy sequence.

format ELF64
use64

include 'ring.inc'

public ring_input_event_init
public ring_input_event_push
public ring_input_event_pop
public ring_input_event_count
public ring_input_event_writable_span
public ring_input_event_readable_span
public ring_pcm_stereo_f32_init
public ring_pcm_stereo_f32_push
public ring_pcm_stereo_f32_pop
public ring_pcm_stereo_f32_count
public ring_pcm_stereo_f32_writable_span
public ring_pcm_stereo_f32_readable_span

section '.text' executable

macro RING_SPECIALIZE name, stride {
    ; init(rdi=ctx, rsi=buf, edx=capacity)
    name#_init:
        test rdi, rdi
        jz name#_init_bad
        test rsi, rsi
        jz name#_init_bad
        test edx, edx
        jz name#_init_bad
        mov eax, edx
        dec eax
        test eax, edx
        jnz name#_init_bad
        mov [rdi + RING_BUF], rsi
        dec edx
        mov [rdi + RING_MASK], edx
        mov qword [rdi + RING_HEAD], 0
        mov qword [rdi + RING_TAIL], 0
        xor eax, eax
        ret
    name#_init_bad:
        mov eax, 1
        ret

    ; count -> RAX
    name#_count:
        test rdi, rdi
        jz name#_count_zero
        mov rax, [rdi + RING_TAIL]
        sub rax, [rdi + RING_HEAD]
        ret
    name#_count_zero:
        xor eax, eax
        ret

    ; push(rdi=ctx, rsi=src)
    name#_push:
        test rdi, rdi
        jz name#_push_bad
        test rsi, rsi
        jz name#_push_bad
        mov r8, [rdi + RING_TAIL]
        mov r9, r8
        sub r9, [rdi + RING_HEAD]
        mov eax, [rdi + RING_MASK]
        inc eax
        cmp r9, rax
        jae name#_push_bad
        mov r10, [rdi + RING_BUF]
        and r8d, [rdi + RING_MASK]
        if stride = 16
            shl r8, 4
            mov rax, [rsi]
            mov [r10 + r8], rax
            mov rax, [rsi + 8]
            mov [r10 + r8 + 8], rax
        else
            shl r8, 3
            mov rax, [rsi]
            mov [r10 + r8], rax
        end if
        inc qword [rdi + RING_TAIL]
        xor eax, eax
        ret
    name#_push_bad:
        mov eax, 1
        ret

    ; pop(rdi=ctx, rsi=dst)
    name#_pop:
        test rdi, rdi
        jz name#_pop_bad
        test rsi, rsi
        jz name#_pop_bad
        mov r8, [rdi + RING_HEAD]
        cmp r8, [rdi + RING_TAIL]
        jae name#_pop_bad
        mov r10, [rdi + RING_BUF]
        mov r9, r8
        and r9d, [rdi + RING_MASK]
        if stride = 16
            shl r9, 4
            mov rax, [r10 + r9]
            mov [rsi], rax
            mov rax, [r10 + r9 + 8]
            mov [rsi + 8], rax
        else
            shl r9, 3
            mov rax, [r10 + r9]
            mov [rsi], rax
        end if
        inc qword [rdi + RING_HEAD]
        xor eax, eax
        ret
    name#_pop_bad:
        mov eax, 1
        ret

    ; writable_span -> RAX ptr, RDX contiguous slots
    name#_writable_span:
        test rdi, rdi
        jz name#_span_none
        mov r8, [rdi + RING_TAIL]
        mov r9, r8
        sub r9, [rdi + RING_HEAD]     ; used
        mov eax, [rdi + RING_MASK]
        inc eax                        ; capacity
        sub rax, r9                    ; free
        jz name#_span_none
        mov r9, r8
        and r9d, [rdi + RING_MASK]
        mov r10d, [rdi + RING_MASK]
        inc r10d
        sub r10, r9                    ; contiguous until wrap
        cmp rax, r10
        jbe name#_span_len
        mov rax, r10
    name#_span_len:
        mov rdx, rax
        mov rax, [rdi + RING_BUF]
        if stride = 16
            shl r9, 4
        else
            shl r9, 3
        end if
        add rax, r9
        ret

    ; readable_span -> RAX ptr, RDX contiguous slots
    name#_readable_span:
        test rdi, rdi
        jz name#_span_none2
        mov r8, [rdi + RING_HEAD]
        mov r9, [rdi + RING_TAIL]
        sub r9, r8
        jz name#_span_none2
        mov r10, r8
        and r10d, [rdi + RING_MASK]
        mov eax, [rdi + RING_MASK]
        inc eax
        sub rax, r10
        cmp r9, rax
        jbe name#_span_len2
        mov r9, rax
    name#_span_len2:
        mov rdx, r9
        mov rax, [rdi + RING_BUF]
        if stride = 16
            shl r10, 4
        else
            shl r10, 3
        end if
        add rax, r10
        ret

    name#_span_none:
        xor eax, eax
        xor edx, edx
        ret
    name#_span_none2:
        xor eax, eax
        xor edx, edx
        ret
}

RING_SPECIALIZE ring_input_event, 16
RING_SPECIALIZE ring_pcm_stereo_f32, 8

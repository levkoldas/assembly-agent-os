; bitstream_u8.asm - checked LSB-first bit reader and writer.

format ELF64
use64

include 'bitstream_u8.inc'

public bitreader_init
public bitreader_init_spans
public bitreader_read_bytes
public bitreader_at_end
public bitreader_read
public bitreader_position
public bitwriter_init
public bitwriter_write
public bitwriter_position

section '.text' executable

bitreader_init:
    test rdi, rdi
    jz .bad
    mov dword [rdi + BR_VALID], 0
    test rdx, rdx
    jz .empty
    test rsi, rsi
    jz .bad
.empty:
    mov rax, rsi
    add rax, rdx
    jc .bad
    mov [rdi + BR_SPAN + DSPAN_PTR], rsi
    mov [rdi + BR_SPAN + DSPAN_END], rax
    lea rax, [bitreader_span_end]
    mov [rdi + BR_SPAN + DSPAN_NEXT], rax
    lea rax, [rdi + BR_SPAN]
    mov [rdi + BR_ITER], rax
    mov qword [rdi + BR_POS], 0
    mov dword [rdi + BR_BIT], 0
    mov dword [rdi + BR_VALID], 1
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; NEXT of the inline single-span record: no input follows.
bitreader_span_end:
    mov eax, 1
    ret

; bitreader_init_spans(rdi=ctx, rsi=iterator)
bitreader_init_spans:
    test rdi, rdi
    jz .bad
    mov dword [rdi + BR_VALID], 0
    test rsi, rsi
    jz .bad
    mov [rdi + BR_ITER], rsi
    mov qword [rdi + BR_POS], 0
    mov dword [rdi + BR_BIT], 0
    mov dword [rdi + BR_VALID], 1
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; bitreader_read(rdi=ctx, rsi=count, rdx=out)
; Takes min(bits left in the current byte, bits still wanted) per step, so a
; read costs O(bytes touched), not O(bits).
bitreader_read:
    test rdi, rdi
    jz .bad
    test rdx, rdx
    jz .bad
    cmp rsi, 64
    ja .bad
    test rsi, rsi
    jnz .need_input
    cmp dword [rdi + BR_VALID], 0   ; a zero-bit read needs no input
    jne .zero
    jmp .bad
.need_input:
    cmp dword [rdi + BR_VALID], 1
    jne .bad
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, rsi                    ; bits still wanted
    mov r13, rdx                    ; out pointer
    xor r14d, r14d                  ; result
    xor r15d, r15d                  ; result bits filled
.loop:
    mov rdi, [rbx + BR_ITER]
    mov rsi, [rdi + DSPAN_PTR]
    cmp rsi, [rdi + DSPAN_END]
    jae .next
    movzx eax, byte [rsi]
    mov ecx, [rbx + BR_BIT]
    shr eax, cl
    mov edx, 8
    sub edx, ecx                    ; bits left in this byte
    cmp rdx, r12
    cmova edx, r12d
    mov r8d, 1
    mov ecx, edx
    shl r8d, cl
    dec r8d
    and eax, r8d
    mov ecx, r15d
    shl rax, cl
    or r14, rax
    add r15d, edx
    sub r12, rdx
    add [rbx + BR_POS], rdx
    add edx, [rbx + BR_BIT]
    cmp edx, 8
    jb .partial
    inc rsi
    mov [rdi + DSPAN_PTR], rsi
    xor edx, edx
.partial:
    mov [rbx + BR_BIT], edx
    test r12, r12
    jnz .loop
    mov [r13], r14
    xor eax, eax
    jmp .ret
.next:
    call qword [rdi + DSPAN_NEXT]
    test eax, eax
    jz .loop
    mov dword [rbx + BR_VALID], BR_EXHAUSTED
    mov eax, 1
.ret:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.zero:
    mov qword [rdx], 0
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; bitreader_read_bytes(rdi=ctx, rsi=dst or 0, rdx=n) -> eax 0/1
; Byte-aligned: copies (or skips, when dst is 0) the next n bytes with one
; block copy per span.
bitreader_read_bytes:
    test rdi, rdi
    jz .bad
    cmp dword [rdi + BR_VALID], 1
    jne .bad
    cmp dword [rdi + BR_BIT], 0
    jne .bad
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
.loop:
    test r13, r13
    jz .ok
    mov rdi, [rbx + BR_ITER]
    mov rsi, [rdi + DSPAN_PTR]
    mov rcx, [rdi + DSPAN_END]
    sub rcx, rsi
    jz .next
    cmp rcx, r13
    cmova rcx, r13
    sub r13, rcx
    lea rax, [rcx*8]
    add [rbx + BR_POS], rax
    lea rax, [rsi + rcx]
    mov [rdi + DSPAN_PTR], rax
    test r12, r12
    jz .loop
    mov rdi, r12
    rep movsb
    mov r12, rdi
    jmp .loop
.next:
    call qword [rdi + DSPAN_NEXT]
    test eax, eax
    jz .loop
    mov dword [rbx + BR_VALID], BR_EXHAUSTED
    mov eax, 1
    jmp .ret
.ok:
    xor eax, eax
.ret:
    pop r13
    pop r12
    pop rbx
    ret
.bad:
    mov eax, 1
    ret

; bitreader_at_end(rdi=ctx) -> eax 1 when no input byte remains, else 0.
bitreader_at_end:
    push rbx
    mov rbx, rdi
    xor eax, eax
    test rdi, rdi
    jz .ret
    cmp dword [rbx + BR_VALID], BR_EXHAUSTED
    je .exhausted
    cmp dword [rbx + BR_VALID], 1
    jne .ret
    cmp dword [rbx + BR_BIT], 0
    jne .ret
.loop:
    mov rdi, [rbx + BR_ITER]
    mov rax, [rdi + DSPAN_PTR]
    cmp rax, [rdi + DSPAN_END]
    jb .left
    call qword [rdi + DSPAN_NEXT]
    test eax, eax
    jz .loop
    mov eax, 1
    jmp .ret
.left:
    xor eax, eax
    jmp .ret
.exhausted:
    mov eax, 1
.ret:
    pop rbx
    ret

bitreader_position:
    test rdi, rdi
    jz .bad
    cmp dword [rdi + BR_VALID], 1
    jne .bad
    mov rax, [rdi + BR_POS]
    ret
.bad:
    mov rax, -1
    ret

bitwriter_init:
    test rdi, rdi
    jz .bad
    mov dword [rdi + BW_VALID], 0
    test rdx, rdx
    jz .empty
    test rsi, rsi
    jz .bad
.empty:
    test rsi, rsi
    jz .null_ok
    push rdi
    mov rdi, rsi
    mov rcx, rdx
    xor eax, eax
    rep stosb
    pop rdi
.null_ok:
    mov [rdi + BW_DATA], rsi
    mov [rdi + BW_CAP], rdx
    mov qword [rdi + BW_POS], 0
    mov dword [rdi + BW_VALID], 1
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; bitwriter_write(rdi=ctx, rsi=count, rdx=value)
bitwriter_write:
    test rdi, rdi
    jz .bad
    cmp dword [rdi + BW_VALID], 1
    jne .bad
    cmp rsi, 64
    ja .bad
    mov r8, [rdi + BW_CAP]
    mov rax, r8
    shr rax, 61
    jnz .bad
    shl r8, 3
    mov r9, [rdi + BW_POS]
    mov r10, r9
    add r10, rsi
    jc .bad
    cmp r10, r8
    ja .bad
    test rsi, rsi
    jz .done
    mov r10, rsi                    ; remaining bits
    mov r11, rdx                    ; remaining value
    mov r8, [rdi + BW_DATA]
.loop:
    test r10, r10
    jz .done
    mov rax, r11
    and eax, 1
    mov rcx, r9
    shr rcx, 3                      ; byte index
    mov rdx, r9
    and edx, 7                      ; bit offset
    push rcx
    mov ecx, edx
    shl eax, cl
    pop rcx
    or [r8 + rcx], al
    inc qword [rdi + BW_POS]
    mov r9, [rdi + BW_POS]
    shr r11, 1
    dec r10
    jmp .loop
.done:
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

bitwriter_position:
    test rdi, rdi
    jz .bad
    cmp dword [rdi + BW_VALID], 1
    jne .bad
    mov rax, [rdi + BW_POS]
    ret
.bad:
    mov rax, -1
    ret

; Search the immutable scalar-sorted strike emitted by tools/cozette_strike.c.
; EDI = scalar -> RAX = record, RDX = first packed row; both zero if absent.
cozette_lookup:
    lea r8, [cozette_records]
    xor ecx, ecx
    mov esi, (cozette_records_end - cozette_records) / 13
.next:
    cmp ecx, esi
    jae .absent
    lea eax, [rcx + rsi]
    shr eax, 1
    imul edx, eax, 13
    add rdx, r8
    cmp edi, [rdx]
    jb .lower
    ja .upper
    mov rax, rdx
    mov edx, [rax + 4]
    lea r8, [cozette_bitmaps]
    add rdx, r8
    ret
.lower:
    mov esi, eax
    jmp .next
.upper:
    lea ecx, [rax + 1]
    jmp .next
.absent:
    xor eax, eax
    xor edx, edx
    ret

; Write one glyph's ink as u8 coverage (255 per set bit) into a tile mask.
; RDI = mask byte of pixel (clip x0, clip y0), RSI = mask pitch, RDX record,
; RCX bitmap, R8D pen x, R9D baseline y, stack: clip pointer {left, right,
; top, bottom} (half-open).  Only set bits inside the clip are written; the
; caller clears the mask first.
cozette_coverage:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r10, [rsp + 48]
    movsx eax, byte [rdx + 8]
    add r8d, eax
    movsx eax, byte [rdx + 9]
    sub r9d, eax
    movzx r12d, byte [rdx + 10]
    movzx r13d, byte [rdx + 11]
    lea r14d, [r12 + 7]
    shr r14d, 3
    test r12d, r12d
    jz .done
.row:
    test r13d, r13d
    jz .done
    cmp r9d, [r10 + 12]
    jge .done
    cmp r9d, [r10 + 8]
    jl .advance
    mov eax, r9d
    sub eax, [r10 + 8]
    imul rax, rsi
    lea r15, [rdi + rax]
    movsxd rax, dword [r10]
    sub r15, rax                    ; byte of x = 0 on this row
    movzx ebx, byte [rcx]
    shl ebx, 8
    cmp r14d, 2
    jne .bits_ready
    mov bl, [rcx + 1]
.bits_ready:
    movsxd rdx, r8d
    mov eax, r12d
.column:
    test ebx, 0x8000
    jz .next_column
    cmp edx, [r10]
    jl .next_column
    cmp edx, [r10 + 4]
    jge .advance
    mov byte [r15 + rdx], 255
.next_column:
    shl ebx, 1
    inc rdx
    dec eax
    jnz .column
.advance:
    add rcx, r14
    inc r9d
    dec r13d
    jmp .row
.done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; gf2_matrix.asm - exact dense GF(2) linear algebra on packed rows.
;
; Pure library: caller-owned contexts, work arrays and outputs; no writable
; module state and no allocation.

format ELF64
use64

include 'gf2_matrix.inc'

public gf2_validate
public gf2_matmul
public gf2_echelon
public gf2_rank_work
public gf2_solve

section '.text' executable

; gf2_validate(rdi=ctx) -> eax 0 valid, 1 invalid
gf2_validate:
    test rdi, rdi
    jz .bad
    mov r8, [rdi + GF2_ROWS]
    mov r9, [rdi + GF2_COLS]
    mov r10, [rdi + GF2_WORDS]
    mov r11, [rdi + GF2_DATA]
    ; expected words = (cols >> 6) + ((cols & 63) != 0)
    mov rax, r9
    shr rax, 6
    mov rcx, r9
    and ecx, 63
    jz .rounded
    inc rax
.rounded:
    cmp rax, r10
    jne .bad
    ; No words: data is unused regardless of rows.
    test r10, r10
    jz .ok
    ; The byte span rows*words*8 must be representable.
    mov rax, r8
    mul r10
    test rdx, rdx
    jnz .bad
    ; Empty span: data is unused.
    test rax, rax
    jz .ok
    test r11, r11
    jz .bad
    ; Unused high bits of the final word of every row must be zero.
    mov ecx, r9d
    and ecx, 63
    jz .ok
    mov rdx, -1
    shl rdx, cl
    mov rsi, r10
    dec rsi                         ; last word offset in a row
    xor edi, edi                    ; row
.high_loop:
    cmp rdi, r8
    jae .ok
    mov rax, rdi
    imul rax, r10
    add rax, rsi
    test qword [r11 + rax*8], rdx
    jnz .bad
    inc rdi
    jmp .high_loop
.ok:
    xor eax, eax
    ret
.bad:
    mov eax, GF2_EINVAL
    ret

; gf2_overlap(rdi=start1, rsi=len1, rdx=start2, rcx=len2) -> eax 1 if the
; half-open byte ranges overlap. Lengths are nonnegative and fit 64 bits.
gf2_overlap:
    test rsi, rsi
    jz .no
    test rcx, rcx
    jz .no
    cmp rdi, rdx
    ja .above
    mov rax, rdx
    sub rax, rdi
    cmp rax, rsi
    jb .yes
.no:
    xor eax, eax
    ret
.above:
    mov rax, rdi
    sub rax, rdx
    cmp rax, rcx
    jb .yes
    xor eax, eax
    ret
.yes:
    mov eax, 1
    ret

; gf2_matmul(rdi=a, rsi=b, rdx=c) -> eax 0 ok, 1 invalid
gf2_matmul:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 128
    mov rbx, rdi                    ; a context
    mov rbp, rsi                    ; b context
    mov r12, rdx                    ; c raw output
    mov rdi, rbx
    call gf2_validate
    test eax, eax
    jnz .bad_out
    mov rdi, rbp
    call gf2_validate
    test eax, eax
    jnz .bad_out
    mov rax, [rbx + GF2_COLS]
    cmp rax, [rbp + GF2_ROWS]
    jne .bad_out
    mov r13, [rbx + GF2_ROWS]       ; a.rows
    mov r14, [rbx + GF2_WORDS]      ; a.words
    mov r15, [rbp + GF2_WORDS]      ; b.words = c words per row
    mov rax, [rbx + GF2_DATA]
    mov [rsp + 24], rax             ; a.data
    mov rax, [rbp + GF2_DATA]
    mov [rsp + 32], rax             ; b.data
    ; Word lengths: c = a.rows*b.words, a = a.rows*a.words,
    ; b = b.rows*b.words.
    mov rax, r13
    mul r15
    test rdx, rdx
    jnz .bad_out
    mov [rsp + 0], rax
    mov rax, r13
    mul r14
    test rdx, rdx
    jnz .bad_out
    mov [rsp + 8], rax
    mov rax, [rbp + GF2_ROWS]
    mul r15
    test rdx, rdx
    jnz .bad_out
    mov [rsp + 16], rax
    ; Convert to byte lengths, rejecting unrepresentable spans.
    mov rax, [rsp + 0]
    mov rdx, rax
    shr rdx, 61
    jnz .bad_out
    shl rax, 3
    mov [rsp + 0], rax
    mov rax, [rsp + 8]
    mov rdx, rax
    shr rdx, 61
    jnz .bad_out
    shl rax, 3
    mov [rsp + 8], rax
    mov rax, [rsp + 16]
    mov rdx, rax
    shr rdx, 61
    jnz .bad_out
    shl rax, 3
    mov [rsp + 16], rax
    ; Nonempty output requires c.
    mov rax, [rsp + 0]
    test rax, rax
    jz .len_ok
    test r12, r12
    jz .bad_out
.len_ok:
    ; c must not overlap a.data or b.data.
    mov rdi, r12
    mov rsi, [rsp + 0]
    mov rdx, [rsp + 24]
    mov rcx, [rsp + 8]
    call gf2_overlap
    test eax, eax
    jnz .bad_out
    mov rdi, r12
    mov rsi, [rsp + 0]
    mov rdx, [rsp + 32]
    mov rcx, [rsp + 16]
    call gf2_overlap
    test eax, eax
    jnz .bad_out
    ; Empty output (a.rows == 0 or b.cols == 0).
    cmp qword [rsp + 0], 0
    je .ok_out
    ; Strides in bytes.
    mov rax, r15
    shl rax, 3
    mov [rsp + 40], rax             ; c stride
    mov rax, r14
    shl rax, 3
    mov [rsp + 48], rax             ; a stride
    mov rax, r15
    shl rax, 3
    mov [rsp + 56], rax             ; b stride
    mov qword [rsp + 64], 0         ; i
.row:
    mov rax, [rsp + 64]
    cmp rax, r13
    jae .ok_out
    ; c row pointer
    mov rcx, [rsp + 40]
    imul rcx, rax
    add rcx, r12
    mov [rsp + 72], rcx
    ; a row pointer
    mov rcx, [rsp + 48]
    imul rcx, rax
    add rcx, [rsp + 24]
    mov [rsp + 80], rcx
    ; Zero the whole output row, including unused high bits.
    mov rdi, [rsp + 72]
    xor eax, eax
    mov rcx, r15
    rep stosq
    ; Accumulate rows of b selected by set bits of this a row.
    mov qword [rsp + 88], 0         ; word index in a row
.wa:
    mov rax, [rsp + 88]
    cmp rax, r14
    jae .next_row
    mov rcx, [rsp + 80]
    mov rax, [rcx + rax*8]
    mov [rsp + 96], rax             ; remaining set bits
.bits:
    mov rax, [rsp + 96]
    test rax, rax
    jz .next_wa
    bsf rcx, rax                    ; bit index in this word
    mov rdx, [rsp + 88]
    shl rdx, 6
    add rdx, rcx                    ; j = word*64 + bit
    mov [rsp + 104], rdx
    lea rcx, [rax - 1]
    and rax, rcx
    mov [rsp + 96], rax             ; clear lowest set bit
    ; b row pointer = b.data + j*b.stride
    mov rax, [rsp + 104]
    imul rax, [rsp + 56]
    add rax, [rsp + 32]
    mov rcx, [rsp + 72]             ; c row
    xor edx, edx
.xor_words:
    cmp rdx, r15
    jae .bits
    mov r8, [rax + rdx*8]
    xor [rcx + rdx*8], r8
    inc rdx
    jmp .xor_words
.next_wa:
    inc qword [rsp + 88]
    jmp .wa
.next_row:
    inc qword [rsp + 64]
    jmp .row
.ok_out:
    xor eax, eax
    jmp .out
.bad_out:
    mov eax, GF2_EINVAL
.out:
    add rsp, 128
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad:
    mov eax, GF2_EINVAL
    ret

; gf2_elim_core(rdi=rows, rsi=cols, rdx=words, rcx=data, r8=row_order)
;   -> rax rank. Performs forward row-echelon elimination in place on data.
;   row_order may be NULL; otherwise it must hold cols u32 entries and is
;   filled with pivot row positions or 0xFFFFFFFF. Only rows <= 0xFFFFFFFF
;   may be used when row_order is non-NULL.
gf2_elim_core:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 64
    mov r12, rdi                    ; rows
    mov r13, rsi                    ; cols
    mov r14, rdx                    ; words
    mov r15, rcx                    ; data
    mov rbx, r8                     ; row_order
    xor r10d, r10d                  ; next pivot row position
    ; Sentinel-fill every column first.
    test rbx, rbx
    jz .after_fill
    xor eax, eax
.fill:
    cmp rax, r13
    jae .after_fill
    mov dword [rbx + rax*4], GF2_NO_PIVOT
    inc rax
    jmp .fill
.after_fill:
    xor r11d, r11d                  ; column
.col_loop:
    cmp r10, r12
    jae .done
    cmp r11, r13
    jae .done
    ; Locate the word and bit mask for this column.
    mov r8, r11
    shr r8, 6                       ; word index
    mov rcx, r11
    and ecx, 63                     ; bit index
    mov r9, 1
    shl r9, cl                      ; mask
    mov [rsp + 8], r9
    mov [rsp + 16], r8
    ; Scan rows from the next pivot position for a set bit.
    mov rdx, r10
.scan:
    cmp rdx, r12
    jae .no_pivot
    mov rax, rdx
    imul rax, r14
    add rax, r8
    test qword [r15 + rax*8], r9
    jnz .found
    inc rdx
    jmp .scan
.no_pivot:
    inc r11
    jmp .col_loop
.found:
    ; Swap the pivot row into position r10.
    cmp rdx, r10
    je .swapped
    mov rax, rdx
    imul rax, r14
    lea rax, [r15 + rax*8]          ; row rdx base
    mov rcx, r10
    imul rcx, r14
    lea rcx, [r15 + rcx*8]          ; row r10 base
    mov r8, r14
.swap:
    test r8, r8
    jz .swapped
    mov r9, [rax]
    mov rdx, [rcx]
    mov [rax], rdx
    mov [rcx], r9
    add rax, 8
    add rcx, 8
    dec r8
    jmp .swap
.swapped:
    test rbx, rbx
    jz .ro_done
    mov [rbx + r11*4], r10d
.ro_done:
    mov rax, r10
    imul rax, r14
    lea rax, [r15 + rax*8]
    mov [rsp + 0], rax              ; pivot row base
    ; Eliminate this column from all rows below the pivot.
    mov r8, r10
    inc r8
.elim:
    cmp r8, r12
    jae .next_col
    mov rax, r8
    imul rax, r14
    lea rax, [r15 + rax*8]          ; row base
    mov rcx, [rsp + 16]
    mov r9, [rsp + 8]
    test qword [rax + rcx*8], r9
    jz .elim_next
    mov rdx, [rsp + 0]
    xor ecx, ecx
.xor_words:
    cmp rcx, r14
    jae .elim_next
    mov r9, [rdx + rcx*8]
    xor [rax + rcx*8], r9
    inc rcx
    jmp .xor_words
.elim_next:
    inc r8
    jmp .elim
.next_col:
    inc r10
    inc r11
    jmp .col_loop
.done:
    mov rax, r10
    add rsp, 64
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; gf2_echelon(rdi=mut_ctx, rsi=row_order_u32, rdx=out_rank) -> eax 0/1
gf2_echelon:
    test rdi, rdi
    jz .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    mov rdi, rbx
    call gf2_validate
    test eax, eax
    jnz .bad_out
    test r12, r12
    jz .bad_out
    mov r13, [rbx + GF2_ROWS]
    mov r14, [rbx + GF2_COLS]
    mov r15, [rbx + GF2_WORDS]
    mov rax, 0xFFFFFFFF
    cmp r13, rax
    ja .bad_out
    test r14, r14
    jz .ro_ok
    test rbp, rbp
    jz .bad_out
.ro_ok:
    mov rdi, r13
    mov rsi, r14
    mov rdx, r15
    mov rcx, [rbx + GF2_DATA]
    mov r8, rbp
    call gf2_elim_core
    mov [r12], rax
    xor eax, eax
    jmp .out
.bad_out:
    mov eax, GF2_EINVAL
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad:
    mov eax, GF2_EINVAL
    ret

; gf2_rank_work(rdi=ctx, rsi=work, rdx=out_rank) -> eax 0/1
gf2_rank_work:
    test rdi, rdi
    jz .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 16
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    mov rdi, rbx
    call gf2_validate
    test eax, eax
    jnz .bad_out
    test r12, r12
    jz .bad_out
    mov r13, [rbx + GF2_ROWS]
    mov r14, [rbx + GF2_COLS]
    mov r15, [rbx + GF2_WORDS]
    mov rax, r13
    mul r15
    test rdx, rdx
    jnz .bad_out
    test rax, rax
    jz .copied
    test rbp, rbp
    jz .bad_out
    mov [rsp + 0], rax              ; word count
    mov rdx, rax
    shr rdx, 61
    jnz .bad_out
    shl rax, 3
    mov [rsp + 8], rax              ; byte span
    ; The workspace must not overlap the read-only source.
    mov rdi, rbp
    mov rsi, rax
    mov rdx, [rbx + GF2_DATA]
    mov rcx, rax
    call gf2_overlap
    test eax, eax
    jnz .bad_out
    ; out_rank must not overlap the source or the workspace.
    mov rdi, r12
    mov esi, 8
    mov rdx, [rbx + GF2_DATA]
    mov rcx, [rsp + 8]
    call gf2_overlap
    test eax, eax
    jnz .bad_out
    mov rdi, r12
    mov esi, 8
    mov rdx, rbp
    mov rcx, [rsp + 8]
    call gf2_overlap
    test eax, eax
    jnz .bad_out
    mov rcx, [rsp + 0]
    mov rsi, [rbx + GF2_DATA]
    mov rdi, rbp
    rep movsq
.copied:
    mov rdi, r13
    mov rsi, r14
    mov rdx, r15
    mov rcx, rbp
    xor r8d, r8d
    call gf2_elim_core
    mov [r12], rax
    xor eax, eax
    jmp .out
.bad_out:
    mov eax, GF2_EINVAL
.out:
    add rsp, 16
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad:
    mov eax, GF2_EINVAL
    ret

; gf2_solve(rdi=a, rsi=b, rdx=x, rcx=work) -> eax 0 solved, 1 singular/invalid
gf2_solve:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test rdx, rdx
    jz .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 64
    mov rbx, rdi                    ; a context
    mov r12, rsi                    ; b bits
    mov r13, rdx                    ; x bits
    mov rbp, rcx                    ; work
    mov rdi, rbx
    call gf2_validate
    test eax, eax
    jnz .bad_out
    mov r14, [rbx + GF2_ROWS]
    cmp r14, [rbx + GF2_COLS]
    jne .bad_out
    cmp r14, 64
    ja .bad_out
    mov r15, [rbx + GF2_WORDS]
    test r14, r14
    jz .empty
    test rbp, rbp
    jz .bad_out
    ; work_words = ceil((n+1)/64), which is 1 for n < 64 and 2 for n = 64.
    lea rax, [r14 + 64]
    shr rax, 6
    mov [rsp + 0], rax              ; words per work row
    ; The workspace must not overlap the input matrix, b, or x.
    mov rax, r14
    imul rax, [rsp + 0]
    shl rax, 3
    mov rcx, r14
    shl rcx, 2
    add rax, rcx
    mov [rsp + 16], rax             ; work span in bytes
    mov rdi, rbp
    mov rsi, rax
    mov rdx, [rbx + GF2_DATA]
    mov rcx, r14
    shl rcx, 3
    call gf2_overlap
    test eax, eax
    jnz .bad_out
    mov rdi, rbp
    mov rsi, [rsp + 16]
    mov rdx, r12
    mov ecx, 8
    call gf2_overlap
    test eax, eax
    jnz .bad_out
    mov rdi, rbp
    mov rsi, [rsp + 16]
    mov rdx, r13
    mov ecx, 8
    call gf2_overlap
    test eax, eax
    jnz .bad_out
    ; x is an output and must not overwrite the read-only input matrix.
    mov rdi, r13
    mov esi, 8
    mov rdx, [rbx + GF2_DATA]
    mov rcx, r14
    shl rcx, 3
    call gf2_overlap
    test eax, eax
    jnz .bad_out
    ; Copy each input row and zero any extra work word.
    xor r8d, r8d
.copy:
    cmp r8, r14
    jae .copy_done
    mov rsi, [rbx + GF2_DATA]
    mov rcx, [rsi + r8*8]           ; a.words is 1 here
    mov rax, [rsp + 0]
    imul rax, r8
    lea rdi, [rbp + rax*8]
    mov [rdi], rcx
    mov rcx, 1
.zero_extra:
    cmp rcx, [rsp + 0]
    jae .extra_done
    mov qword [rdi + rcx*8], 0
    inc rcx
    jmp .zero_extra
.extra_done:
    inc r8
    jmp .copy
.copy_done:
    ; Append the right-hand-side bit as column n.
    mov rax, [r12]
    xor r8d, r8d
.aug:
    cmp r8, r14
    jae .aug_done
    bt rax, r8
    jnc .aug_next
    mov rdx, r14
    shr rdx, 6                      ; word index of column n
    mov rcx, r14
    and ecx, 63                     ; bit index of column n
    mov r10, 1
    shl r10, cl
    mov rcx, [rsp + 0]
    imul rcx, r8
    add rcx, rdx
    or qword [rbp + rcx*8], r10
.aug_next:
    inc r8
    jmp .aug
.aug_done:
    ; Pivot array follows n * work_words u64 words.
    mov rcx, r14
    imul rcx, [rsp + 0]
    shl rcx, 3
    lea rcx, [rbp + rcx]
    mov [rsp + 8], rcx              ; pivot row_order u32[n]
    mov rdi, r14
    mov rsi, r14
    mov rdx, [rsp + 0]
    mov rcx, rbp
    mov r8, [rsp + 8]
    call gf2_elim_core
    cmp rax, r14
    jb .singular
    ; Back substitution over the echelon rows.
    xor r8d, r8d                    ; solution bits
    mov r9, r14
    dec r9                          ; column c = n-1 .. 0
.bs:
    mov rax, [rsp + 8]
    mov edx, [rax + r9*4]           ; pivot row position
    mov rcx, [rsp + 0]
    imul rcx, rdx                   ; work row offset in words
    mov rax, [rbp + rcx*8]
    and rax, r8
    ; Parity of row & x by XOR folding; popcnt is not baseline SSE2.
    mov rsi, rax
    shr rsi, 32
    xor rax, rsi
    mov rsi, rax
    shr rsi, 16
    xor rax, rsi
    mov rsi, rax
    shr rsi, 8
    xor rax, rsi
    mov rsi, rax
    shr rsi, 4
    xor rax, rsi
    mov rsi, rax
    shr rsi, 2
    xor rax, rsi
    mov rsi, rax
    shr rsi, 1
    xor rax, rsi
    and eax, 1
    ; Right-hand-side bit stored at column n == augmented bit.
    mov rsi, r14
    shr rsi, 6
    add rcx, rsi
    mov rdi, [rbp + rcx*8]
    mov rsi, r14
    and esi, 63
    mov ecx, esi
    shr rdi, cl
    and edi, 1
    xor eax, edi
    jz .bs_next
    mov rax, 1
    mov ecx, r9d
    shl rax, cl
    or r8, rax
.bs_next:
    test r9, r9
    jz .bs_done
    dec r9
    jmp .bs
.bs_done:
    mov [r13], r8
    xor eax, eax
    jmp .out
.empty:
    mov qword [r13], 0
    xor eax, eax
    jmp .out
.singular:
    mov eax, GF2_ESINGULAR
    jmp .out
.bad_out:
    mov eax, GF2_EINVAL
.out:
    add rsp, 64
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad:
    mov eax, GF2_EINVAL
    ret

; column_scan_u32.asm - SIMD predicate scans and valid-value sums over typed
; u32 column spans.
;
; The three scan entry points share one core: the inner loop compares four
; values per SSE2 vector, folds the dword comparison mask into a 4-bit row
; mask, intersects it with the validity bitmap when present, and emits the
; set row IDs in ascending order. Rows left over (or a column with fewer than
; four rows in range) run through the exact scalar path. The sum kernel uses
; the same 4-row blocking with 64-bit packed accumulation.
;
; See column_scan_u32.inc for the record layouts and the full contract.

format ELF64
use64

include 'column_scan_u32.inc'

public column_u32_scan_eq
public column_u32_scan_lt
public column_u32_scan_ge
public column_u32_sum_valid

section '.text' executable

column_u32_scan_eq:
    mov r11d, CS_PRED_EQ
    jmp scan_core

column_u32_scan_lt:
    mov r11d, CS_PRED_LT
    jmp scan_core

column_u32_scan_ge:
    mov r11d, CS_PRED_GE
    jmp scan_core

; scan_core(rdi=col, esi=value, rdx=row_start, rcx=row_end, r8=out_ids,
;           r9=out_cap, [rsp+8]=out_state, r11d=predicate)
; Returns eax 0 on success, 1 on invalid arguments.
scan_core:
    mov r10, [rsp + 8]              ; out_state (seventh argument)
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15

    test rdi, rdi
    jz .bad
    mov rbx, [rdi + CS_VALUES]
    mov rbp, [rdi + CS_VALIDITY]
    mov r14, [rdi + CS_ROWS]
    cmp rdx, rcx
    ja .bad
    cmp rcx, r14
    ja .bad
    mov r15, 0x100000000
    cmp r14, r15                    ; packed u32 IDs cover [0, 2^32)
    ja .bad
    test r10, r10
    jz .bad
    test r8, r8
    jnz .ids_ok
    test r9, r9
    jnz .bad
.ids_ok:
    test r14, r14
    jz .col_ok
    test rbx, rbx
    jz .bad
.col_ok:
    mov qword [r10 + CSS_COUNT], 0
    mov qword [r10 + CSS_TRUNCATED], 0

    mov edi, esi                    ; column base no longer needed
    movd xmm1, edi
    pshufd xmm1, xmm1, 0            ; value broadcast
    mov eax, 0x80000000
    movd xmm7, eax
    pshufd xmm7, xmm7, 0            ; unsigned-compare sign flip
    movdqa xmm6, xmm1
    pxor xmm6, xmm7                 ; value with sign bit flipped

    mov r12, rdx                    ; row cursor
    xor r13d, r13d                  ; produced IDs
    mov r14, rcx                    ; row_end
    cmp r12, r14
    jae .done
    jmp .vec

.vec:
    mov rax, r14
    sub rax, r12
    cmp rax, 4
    jb .tail
    movdqu xmm0, [rbx + r12*4]
    cmp r11d, CS_PRED_EQ
    je .p_eq
    cmp r11d, CS_PRED_LT
    je .p_lt
    ; ge: (x > value) | (x == value), unsigned.
    movdqa xmm2, xmm0
    pxor xmm2, xmm7
    movdqa xmm3, xmm2
    pcmpgtd xmm3, xmm6
    pcmpeqd xmm0, xmm1
    por xmm3, xmm0
    movdqa xmm0, xmm3
    jmp .mask
.p_lt:
    pxor xmm0, xmm7
    movdqa xmm2, xmm6
    pcmpgtd xmm2, xmm0
    movdqa xmm0, xmm2
    jmp .mask
.p_eq:
    pcmpeqd xmm0, xmm1

.mask:
    packssdw xmm0, xmm0
    packsswb xmm0, xmm0
    pmovmskb eax, xmm0
    and eax, 15
    test rbp, rbp
    jz .emit
    ; Extract the four validity bits covering rows [r12, r12+4).
    mov edx, r12d
    and edx, 31
    mov rsi, r12
    shr rsi, 5
    mov esi, [rbp + rsi*4]
    cmp edx, 28
    jbe .one_word
    mov rcx, r12
    shr rcx, 5
    mov ecx, [rbp + rcx*4 + 4]
    shl rcx, 32
    or rsi, rcx
    mov ecx, edx
    shr rsi, cl
    and esi, 15
    jmp .valid_done
.one_word:
    mov ecx, edx
    shr esi, cl
    and esi, 15
.valid_done:
    test esi, esi
    jz .advance4
    and eax, esi

.emit:
    test eax, eax
    jz .advance4
.emit_loop:
    bsf edx, eax
    cmp r13, r9
    jae .truncated
    lea rdx, [r12 + rdx]
    mov [r8 + r13*4], edx
    inc r13
    mov ecx, eax
    dec ecx
    and eax, ecx
    jnz .emit_loop
.advance4:
    add r12, 4
    jmp .vec

.tail:
    cmp r12, r14
    jae .done
.tail_loop:
    test rbp, rbp
    jz .t_value
    mov rax, r12
    shr rax, 5
    mov ecx, r12d
    and ecx, 31
    bt dword [rbp + rax*4], ecx
    jnc .t_next
.t_value:
    mov eax, [rbx + r12*4]
    cmp r11d, CS_PRED_EQ
    je .t_eq
    cmp r11d, CS_PRED_LT
    je .t_lt
    cmp eax, edi
    jae .t_hit
    jmp .t_next
.t_eq:
    cmp eax, edi
    je .t_hit
    jmp .t_next
.t_lt:
    cmp eax, edi
    jb .t_hit
    jmp .t_next
.t_hit:
    cmp r13, r9
    jae .truncated
    mov [r8 + r13*4], r12d
    inc r13
.t_next:
    inc r12
    cmp r12, r14
    jb .tail_loop
.done:
    mov [r10 + CSS_COUNT], r13
    xor eax, eax
    jmp .epilogue
.truncated:
    mov qword [r10 + CSS_TRUNCATED], 1
    jmp .done
.bad:
    mov eax, CS_EINVAL
.epilogue:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; column_u32_sum_valid(rdi=col, rsi=row_start, rdx=row_end, rcx=out_sum)
; -> eax 0 on success, 1 on invalid arguments.
column_u32_sum_valid:
    test rdi, rdi
    jz .invalid
    test rcx, rcx
    jz .invalid
    mov r8, [rdi + CS_VALUES]
    mov r9, [rdi + CS_VALIDITY]
    mov r10, [rdi + CS_ROWS]
    cmp rsi, rdx
    ja .invalid
    cmp rdx, r10
    ja .invalid
    test r10, r10
    jz .args_ok
    test r8, r8
    jz .invalid
.args_ok:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r15, rcx                    ; out_sum
    xor r14d, r14d                  ; scalar total (partial blocks and tail)
    pxor xmm2, xmm2                 ; 64-bit lane accumulator
    mov r12, rsi                    ; row cursor
    mov r13, rdx                    ; row_end

.vec:
    mov r11, r13
    sub r11, r12
    cmp r11, 4
    jb .reduce
    test r9, r9
    jnz .with_validity
    movdqu xmm0, [r8 + r12*4]
    movdqa xmm1, xmm0
    pxor xmm3, xmm3
    punpckldq xmm0, xmm3
    punpckhdq xmm1, xmm3
    paddq xmm2, xmm0
    paddq xmm2, xmm1
    add r12, 4
    jmp .vec

.with_validity:
    mov ebx, r12d
    and ebx, 31
    mov rbp, r12
    shr rbp, 5
    mov ebp, [r9 + rbp*4]
    cmp ebx, 28
    jbe .v_shift
    mov r11, r12
    shr r11, 5
    mov r11d, [r9 + r11*4 + 4]
    shl r11, 32
    or rbp, r11
.v_shift:
    mov ecx, ebx
    shr rbp, cl
    and ebp, 15
    test ebp, ebp
    jz .v_next
    cmp ebp, 15
    jne .v_scalar
    movdqu xmm0, [r8 + r12*4]
    movdqa xmm1, xmm0
    pxor xmm3, xmm3
    punpckldq xmm0, xmm3
    punpckhdq xmm1, xmm3
    paddq xmm2, xmm0
    paddq xmm2, xmm1
    jmp .v_next
.v_scalar:
    mov edx, ebp
    test dl, 1
    jz @f
    mov eax, [r8 + r12*4]
    add r14, rax
@@:
    test dl, 2
    jz @f
    mov eax, [r8 + r12*4 + 4]
    add r14, rax
@@:
    test dl, 4
    jz @f
    mov eax, [r8 + r12*4 + 8]
    add r14, rax
@@:
    test dl, 8
    jz @f
    mov eax, [r8 + r12*4 + 12]
    add r14, rax
@@:
.v_next:
    add r12, 4
    jmp .vec

.reduce:
    pshufd xmm1, xmm2, 0x4E
    paddq xmm2, xmm1
    movq rax, xmm2
    add r14, rax
    cmp r12, r13
    jae .finish
.tail:
    test r9, r9
    jz .t_add
    mov rax, r12
    shr rax, 5
    mov ebx, r12d
    and ebx, 31
    bt dword [r9 + rax*4], ebx
    jnc .t_next
.t_add:
    mov eax, [r8 + r12*4]
    add r14, rax
.t_next:
    inc r12
    cmp r12, r13
    jb .tail
.finish:
    mov [r15], r14
    xor eax, eax
    jmp .epilogue
.invalid:
    mov eax, CS_EINVAL
    ret
.epilogue:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

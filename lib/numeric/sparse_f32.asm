; sparse_f32.asm - canonical COO assembly, CSR validation and CSR SpGEMM.
;
; Pure library; every buffer is caller-owned, no writable module state.

format ELF64
use64

include 'sparse_f32.inc'
include 'csr_f32.inc'

public coo_to_csr_f32
public sparse_csr_validate_f32
public spgemm_csr_f32

assert CSR_SIZE = 48

section '.text' executable

; ---------------------------------------------------------------------------
; coo_to_csr_f32
; ---------------------------------------------------------------------------
CC_OUTVALS = 0
CC_CAP     = 8
CC_NNZP    = 16
CC_SCRATCH = 24
CC_PASS    = 32
CC_SORT    = 40
CC_COUNTS  = 48
CC_FRAME   = 1088

; Stack arguments after six pushes (48) and the frame (1088).
CC_ARG_VALS    = 1144
CC_ARG_CAP     = 1152
CC_ARG_NNZ     = 1160
CC_ARG_SCRATCH = 1168

coo_to_csr_f32:
 push rbx
 push rbp
 push r12
 push r13
 push r14
 push r15
 sub rsp, CC_FRAME
 mov rbx, rdi                    ; coo
 mov rbp, rsi                    ; count
 mov r12, rdx                    ; rows
 mov r13, rcx                    ; cols
 mov r14, r8                     ; out offsets
 mov r15, r9                     ; out columns
 mov rax, [rsp + CC_ARG_VALS]
 mov [rsp + CC_OUTVALS], rax
 mov rax, [rsp + CC_ARG_CAP]
 mov [rsp + CC_CAP], rax
 mov rax, [rsp + CC_ARG_NNZ]
 mov [rsp + CC_NNZP], rax
 mov rax, [rsp + CC_ARG_SCRATCH]
 mov [rsp + CC_SCRATCH], rax

 test r14, r14
 jz .bad
 cmp qword [rsp + CC_NNZP], 0
 je .bad
 mov rax, 0xFFFFFFFF
 cmp r12, rax
 ja .bad
 cmp r13, rax
 ja .bad

 test rbp, rbp
 jnz .nonempty
 ; Empty input: rows+1 zero offsets and nnz=0.
 mov rdi, r14
 lea rcx, [r12 + 1]
 xor eax, eax
 rep stosd
 mov rax, [rsp + CC_NNZP]
 mov qword [rax], 0
 xor eax, eax
 jmp .done

.nonempty:
 test rbx, rbx
 jz .bad
 cmp qword [rsp + CC_CAP], 0
 je .bad
 cmp qword [rsp + CC_OUTVALS], 0
 je .bad
 test r15, r15
 jz .bad
 cmp qword [rsp + CC_SCRATCH], 0
 je .bad
 mov rax, 0xFFFFFFFF
 cmp rbp, rax                    ; indices and merged nnz must fit u32
 ja .bad

 ; Validate every coordinate before touching any output.
 xor esi, esi
.validate:
 cmp rsi, rbp
 jae .validated
 mov rdx, rsi
 shl rdx, 4
 mov eax, [rbx + rdx + COO_ROW]
 mov ecx, [rbx + rdx + COO_COL]
 cmp rax, r12
 jae .bad
 cmp rcx, r13
 jae .bad
 inc rsi
 jmp .validate
.validated:

 ; Two index permutations: scratch[0..count) and scratch[count..2*count).
 mov r8, [rsp + CC_SCRATCH]
 lea r9, [r8 + rbp*4]
 xor esi, esi
.init_index:
 cmp rsi, rbp
 jae .sort_setup
 mov [r8 + rsi*4], esi
 inc rsi
 jmp .init_index

 ; Eight stable byte passes. Pass p reads key byte ((p xor 4)) of the
 ; little-endian (row,col) pair: p=0..3 sorts column bytes, p=4..7 row
 ; bytes, giving LSD order for row<<32|col.
.sort_setup:
 mov dword [rsp + CC_PASS], 0
.pass_loop:
 mov r11d, [rsp + CC_PASS]
 xor r11d, 4                     ; byte offset inside the 16-byte entry
 lea r10, [rsp + CC_COUNTS]
 mov ecx, 256
 mov rdi, r10
 xor eax, eax
 rep stosd
 xor esi, esi
.count_loop:
 cmp rsi, rbp
 jae .prefix
 mov edx, [r8 + rsi*4]
 shl rdx, 4
 add rdx, rbx
 movzx eax, byte [rdx + r11]
 inc dword [r10 + rax*4]
 inc rsi
 jmp .count_loop
.prefix:
 xor esi, esi
 xor edx, edx
.prefix_loop:
 cmp esi, 256
 jae .place
 mov eax, [r10 + rsi*4]
 mov [r10 + rsi*4], edx
 add edx, eax
 inc esi
 jmp .prefix_loop
.place:
 xor esi, esi
.place_loop:
 cmp rsi, rbp
 jae .pass_done
 mov edx, [r8 + rsi*4]
 mov rdi, rdx
 shl rdi, 4
 add rdi, rbx
 movzx eax, byte [rdi + r11]
 mov ecx, [r10 + rax*4]
 mov [r9 + rcx*4], edx
 inc ecx
 mov [r10 + rax*4], ecx
 inc rsi
 jmp .place_loop
.pass_done:
 xchg r8, r9
 inc dword [rsp + CC_PASS]
 cmp dword [rsp + CC_PASS], 8
 jb .pass_loop
 ; Eight passes leave the sorted permutation in the original scratch buffer.
 mov [rsp + CC_SORT], r8

 ; Count distinct coordinates and reject an undersized capacity before any
 ; output is written. Valid row/column values are <= 0xFFFFFFFE, so the
 ; 0xFFFFFFFF sentinel cannot collide.
 xor esi, esi
 xor r9d, r9d
 mov r10d, 0xFFFFFFFF
 mov r11d, 0xFFFFFFFF
.distinct:
 cmp rsi, rbp
 jae .distinct_done
 mov edx, [r8 + rsi*4]
 mov rdi, rdx
 shl rdi, 4
 mov eax, [rbx + rdi + COO_ROW]
 mov ecx, [rbx + rdi + COO_COL]
 cmp eax, r10d
 jne .dist_new
 cmp ecx, r11d
 je .dist_next
.dist_new:
 inc r9
 mov r10d, eax
 mov r11d, ecx
.dist_next:
 inc rsi
 jmp .distinct
.distinct_done:
 cmp r9, [rsp + CC_CAP]
 ja .bad
 mov rax, 0xFFFFFFFF
 cmp r9, rax
 ja .bad

 ; Emit canonical rows, summing duplicate coordinates in stable order.
 mov rdi, [rsp + CC_OUTVALS]
 mov dword [r14], 0
 xor esi, esi
 xor r9d, r9d                    ; output position
 xor r10d, r10d                  ; current filled offset row
 mov r11d, 0xFFFFFFFF            ; previous row sentinel
 mov r13d, 0xFFFFFFFF            ; previous column sentinel
.write:
 cmp rsi, rbp
 jae .write_done
 mov edx, [r8 + rsi*4]
 mov rcx, rdx
 shl rcx, 4
 mov eax, [rbx + rcx + COO_ROW]
 mov edx, [rbx + rcx + COO_COL]
 cmp eax, r11d
 jne .emit
 cmp edx, r13d
 jne .emit
 movss xmm0, [rdi + r9*4 - 4]
 addss xmm0, [rbx + rcx + COO_VAL]
 movss [rdi + r9*4 - 4], xmm0
 jmp .next
.emit:
 cmp r10, rax
 jae .row_ready
.advance_rows:
 inc r10
 mov [r14 + r10*4], r9d
 cmp r10, rax
 jb .advance_rows
.row_ready:
 mov [r15 + r9*4], edx
 movss xmm0, [rbx + rcx + COO_VAL]
 movss [rdi + r9*4], xmm0
 inc r9
 mov r11d, eax
 mov r13d, edx
.next:
 inc rsi
 jmp .write

.write_done:
 cmp r10, r12
 jae .fill_done
.fill_rows:
 inc r10
 mov [r14 + r10*4], r9d
 cmp r10, r12
 jb .fill_rows
.fill_done:
 mov rax, [rsp + CC_NNZP]
 mov [rax], r9
 xor eax, eax
.done:
 add rsp, CC_FRAME
 pop r15
 pop r14
 pop r13
 pop r12
 pop rbp
 pop rbx
 ret
.bad:
 mov eax, 1
 jmp .done

; ---------------------------------------------------------------------------
; sparse_csr_validate_f32
; ---------------------------------------------------------------------------
sparse_csr_validate_f32:
 test rdx, rdx
 jz .bad
 push rbx
 mov rax, 0xFFFFFFFF
 cmp rdi, rax
 ja .bad_pop
 cmp r9, rax
 ja .bad_pop
 cmp dword [rdx], 0
 jne .bad_pop
 cmp dword [rdx + rdi*4], r9d
 jne .bad_pop
 test r9, r9
 jnz .nonempty
 xor r10, r10
.empty_loop:
 cmp r10, rdi
 jae .ok_pop
 cmp dword [rdx + r10*4 + 4], 0
 jne .bad_pop
 inc r10
 jmp .empty_loop
.nonempty:
 test rdi, rdi
 jz .bad_pop
 test rcx, rcx
 jz .bad_pop
 test r8, r8
 jz .bad_pop
 xor r10, r10
.row_loop:
 cmp r10, rdi
 jae .ok_pop
 mov r11d, [rdx + r10*4]
 mov eax, [rdx + r10*4 + 4]
 cmp rax, r11
 jb .bad_pop
 cmp rax, r9
 ja .bad_pop
 cmp rax, r11
 je .row_next
 mov ebx, [rcx + r11*4]
 cmp rbx, rsi
 jae .bad_pop
 inc r11
.col_loop:
 cmp r11, rax
 jae .row_next
 mov ebx, [rcx + r11*4]
 cmp ebx, [rcx + r11*4 - 4]
 jbe .bad_pop
 cmp rbx, rsi
 jae .bad_pop
 inc r11
 jmp .col_loop
.row_next:
 inc r10
 jmp .row_loop
.ok_pop:
 pop rbx
 xor eax, eax
 ret
.bad_pop:
 pop rbx
.bad:
 mov eax, 1
 ret

; ---------------------------------------------------------------------------
; spgemm_csr_f32
; ---------------------------------------------------------------------------
SG_COFF  = 0
SG_CCOL  = 8
SG_CVAL  = 16
SG_AOFF  = 24
SG_ACOL  = 32
SG_AVAL  = 40
SG_BOFF  = 48
SG_BCOL  = 56
SG_BVAL  = 64
SG_ACC   = 72
SG_STAMP = 80
SG_TOUCH = 88
SG_CAP   = 96
SG_GEN   = 104
SG_TCNT  = 108
SG_PEND  = 112
SG_I     = 120
SG_FRAME = 128

spgemm_csr_f32:
 push rbx
 push rbp
 push r12
 push r13
 push r14
 push r15
 sub rsp, SG_FRAME
 mov rbx, rdi                    ; A context
 mov rbp, rsi                    ; B context
 mov r12, rdx                    ; C context
 mov r13, rcx                    ; dense scratch

 test rbx, rbx
 jz .bad
 test rbp, rbp
 jz .bad
 test r12, r12
 jz .bad

 mov rdi, [rbx + CSR_ROWS]
 mov rsi, [rbx + CSR_COLS]
 mov rdx, [rbx + CSR_ROW_OFFSETS]
 mov rcx, [rbx + CSR_COLUMN_IDS]
 mov r8, [rbx + CSR_VALUES]
 mov r9, [rbx + CSR_NNZ]
 call sparse_csr_validate_f32
 test eax, eax
 jnz .bad

 mov rdi, [rbp + CSR_ROWS]
 mov rsi, [rbp + CSR_COLS]
 mov rdx, [rbp + CSR_ROW_OFFSETS]
 mov rcx, [rbp + CSR_COLUMN_IDS]
 mov r8, [rbp + CSR_VALUES]
 mov r9, [rbp + CSR_NNZ]
 call sparse_csr_validate_f32
 test eax, eax
 jnz .bad

 mov rax, [rbx + CSR_COLS]
 cmp rax, [rbp + CSR_ROWS]
 jne .bad

 mov rax, [rbx + CSR_ROWS]
 mov rcx, 0xFFFFFFFF
 cmp rax, rcx
 ja .bad
 mov r14, rax                    ; output rows
 mov rax, [rbp + CSR_COLS]
 cmp rax, rcx
 ja .bad
 mov r15, rax                    ; dense dimension / output columns

 mov rax, [r12 + CSR_NNZ]
 mov [rsp + SG_CAP], rax
 mov rax, [r12 + CSR_ROW_OFFSETS]
 test rax, rax
 jz .bad
 mov [rsp + SG_COFF], rax
 mov rax, [r12 + CSR_COLUMN_IDS]
 mov [rsp + SG_CCOL], rax
 mov rcx, [r12 + CSR_VALUES]
 mov [rsp + SG_CVAL], rcx
 cmp qword [rsp + SG_CAP], 0
 je .cap_checked
 test rax, rax
 jz .bad
 test rcx, rcx
 jz .bad
.cap_checked:

 mov rax, [rbx + CSR_ROW_OFFSETS]
 mov [rsp + SG_AOFF], rax
 mov rax, [rbx + CSR_COLUMN_IDS]
 mov [rsp + SG_ACOL], rax
 mov rax, [rbx + CSR_VALUES]
 mov [rsp + SG_AVAL], rax
 mov rax, [rbp + CSR_ROW_OFFSETS]
 mov [rsp + SG_BOFF], rax
 mov rax, [rbp + CSR_COLUMN_IDS]
 mov [rsp + SG_BCOL], rax
 mov rax, [rbp + CSR_VALUES]
 mov [rsp + SG_BVAL], rax

 mov rax, r13
 mov [rsp + SG_ACC], rax
 lea rax, [r13 + r15*4]
 mov [rsp + SG_STAMP], rax
 lea rax, [r13 + r15*8]
 mov [rsp + SG_TOUCH], rax

 test r15, r15
 jz .stamps_ok
 test r13, r13
 jz .bad
 mov rdi, [rsp + SG_STAMP]
 mov rcx, r15
 xor eax, eax
 rep stosd
.stamps_ok:

 mov qword [rsp + SG_I], 0
 xor r9d, r9d                    ; output position
 mov dword [rsp + SG_GEN], 0
.row_loop:
 mov rcx, [rsp + SG_I]
 cmp rcx, r14
 jae .rows_done
 mov rax, [rsp + SG_COFF]
 mov [rax + rcx*4], r9d
 ; Advance the generation; clear stamps on 32-bit wrap.
 mov eax, [rsp + SG_GEN]
 inc eax
 jnz .gen_ok
 test r15, r15
 jz .gen_reset_done
 mov rdi, [rsp + SG_STAMP]
 mov rcx, r15
 xor eax, eax
 rep stosd
.gen_reset_done:
 mov eax, 1
.gen_ok:
 mov [rsp + SG_GEN], eax
 mov dword [rsp + SG_TCNT], 0
 mov rcx, [rsp + SG_I]
 mov rax, [rsp + SG_AOFF]
 mov esi, [rax + rcx*4]          ; p start
 mov edi, [rax + rcx*4 + 4]      ; p end
 mov [rsp + SG_PEND], rdi
.p_loop:
 cmp rsi, qword [rsp + SG_PEND]
 jae .p_done
 mov rax, [rsp + SG_ACOL]
 mov edx, [rax + rsi*4]          ; A column = B row
 mov rax, [rsp + SG_AVAL]
 movss xmm1, [rax + rsi*4]
 mov rax, [rsp + SG_BOFF]
 mov ecx, [rax + rdx*4]          ; q start
 mov edi, [rax + rdx*4 + 4]      ; q end
.q_loop:
 cmp rcx, rdi
 jae .p_next
 mov rax, [rsp + SG_BCOL]
 mov r10d, [rax + rcx*4]         ; output column
 mov rax, [rsp + SG_STAMP]
 mov r11d, [rsp + SG_GEN]
 cmp dword [rax + r10*4], r11d
 je .have
 mov dword [rax + r10*4], r11d
 mov rax, [rsp + SG_TOUCH]
 mov r11d, [rsp + SG_TCNT]
 mov [rax + r11*4], r10d
 inc r11d
 mov [rsp + SG_TCNT], r11d
 mov rax, [rsp + SG_ACC]
 mov dword [rax + r10*4], 0
.have:
 mov rax, [rsp + SG_BVAL]
 movss xmm2, [rax + rcx*4]
 mulss xmm2, xmm1
 mov rax, [rsp + SG_ACC]
 movss xmm0, [rax + r10*4]
 addss xmm0, xmm2
 movss [rax + r10*4], xmm0
 inc rcx
 jmp .q_loop
.p_next:
 inc rsi
 jmp .p_loop

.p_done:
 ; Canonical order: insertion sort the touched column list.
 mov rax, [rsp + SG_TOUCH]
 mov ecx, 1
 mov edx, [rsp + SG_TCNT]
.sort_outer:
 cmp rcx, rdx
 jae .sorted
 mov r8d, [rax + rcx*4]
 mov r10, rcx
.sort_inner:
 test r10, r10
 jz .insert
 mov r11d, [rax + r10*4 - 4]
 cmp r11d, r8d
 jbe .insert
 mov [rax + r10*4], r11d
 dec r10
 jmp .sort_inner
.insert:
 mov [rax + r10*4], r8d
 inc rcx
 jmp .sort_outer
.sorted:
 mov edx, [rsp + SG_TCNT]
 lea rax, [r9 + rdx]
 mov r11, 0xFFFFFFFF
 cmp rax, r11
 ja .bad
 cmp rax, qword [rsp + SG_CAP]
 ja .bad
 xor ecx, ecx
.emit:
 cmp rcx, rdx
 jae .row_done
 mov rax, [rsp + SG_TOUCH]
 mov r8d, [rax + rcx*4]
 mov rax, [rsp + SG_CCOL]
 mov [rax + r9*4], r8d
 mov rax, [rsp + SG_ACC]
 movss xmm0, [rax + r8*4]
 mov rax, [rsp + SG_CVAL]
 movss [rax + r9*4], xmm0
 inc r9
 inc rcx
 jmp .emit
.row_done:
 inc qword [rsp + SG_I]
 jmp .row_loop

.rows_done:
 mov rax, [rsp + SG_COFF]
 mov [rax + r14*4], r9d
 mov [r12 + CSR_NNZ], r9
 mov [r12 + CSR_ROWS], r14
 mov [r12 + CSR_COLS], r15
 xor eax, eax
.done:
 add rsp, SG_FRAME
 pop r15
 pop r14
 pop r13
 pop r12
 pop rbp
 pop rbx
 ret
.bad:
 mov eax, 1
 jmp .done

; csr_f32.asm - canonical CSR validation and merge-path SpMV parts.
;
; Pure library; caller-owned context, vectors and work memory, no writable
; module state. See csr_f32.inc for the contracts and references.

format ELF64
use64

include 'csr_f32.inc'
include 'repro_reduce_f64.inc'

extrn repro_reduce_f64_init
extrn repro_reduce_f64_reset
extrn repro_reduce_f64_accumulate
extrn repro_reduce_f64_merge
extrn repro_reduce_f64_value

public csr_validate_f32
public spmv_csr_f32_plan
public spmv_csr_f32_part
public spmv_csr_f32_merge
public spmv_csr_f32

SPMV_CHUNK = 64                     ; products per accumulate call
SPMV_PART_WORK = REPRO_F64_BYTES + SPMV_CHUNK * 8

section '.text' executable

; csr_validate_f32(rdi=context) -> eax 0 valid, 1 invalid
csr_validate_f32:
 test rdi, rdi
 jz .bad
 push rbx
 mov r8, [rdi + CSR_ROWS]
 mov r9, [rdi + CSR_COLS]
 mov r10, [rdi + CSR_NNZ]
 mov r11, [rdi + CSR_ROW_OFFSETS]
 test r11, r11
 jz .bad_pop
 mov rax, 0xFFFFFFFF
 cmp r10, rax
 ja .bad_pop
 test r10, r10
 jz .check_empty
 test r8, r8
 jz .bad_pop
 mov rbx, [rdi + CSR_COLUMN_IDS]
 test rbx, rbx
 jz .bad_pop
 cmp qword [rdi + CSR_VALUES], 0
 je .bad_pop
 cmp dword [r11], 0
 jne .bad_pop
 cmp dword [r11 + r8*4], r10d
 jne .bad_pop
 xor ecx, ecx                    ; row index
.row:
 cmp rcx, r8
 jae .ok_pop
 mov edx, [r11 + rcx*4]          ; start
 mov esi, [r11 + rcx*4 + 4]      ; end
 cmp rsi, rdx
 jb .bad_pop
 cmp rsi, r10
 ja .bad_pop
 cmp rsi, rdx
 je .row_next
 mov eax, [rbx + rdx*4]
 cmp rax, r9
 jae .bad_pop
 lea rdi, [rdx + 1]
.col:
 cmp rdi, rsi
 jae .row_next
 mov eax, [rbx + rdi*4]
 cmp eax, [rbx + rdi*4 - 4]
 jbe .bad_pop
 cmp rax, r9
 jae .bad_pop
 inc rdi
 jmp .col
.row_next:
 inc rcx
 jmp .row
.check_empty:
 cmp dword [r11], 0
 jne .bad_pop
 xor ecx, ecx
.zero_rows:
 cmp rcx, r8
 jae .ok_pop
 cmp dword [r11 + rcx*4 + 4], 0
 jne .bad_pop
 inc rcx
 jmp .zero_rows
.ok_pop:
 pop rbx
 xor eax, eax
 ret
.bad_pop:
 pop rbx
.bad:
 mov eax, 1
 ret

; csr_path_search - merge-path search (Merrill and Garland, SC16): the
; coordinate where diagonal d crosses the merge of the row ends off[1..rows]
; with the nonzero indices 0..nnz-1, row end i preceding nonzero j when
; off[i+1] <= j. i rows have ended and j = d - i nonzeros were consumed; for
; valid offsets off[i] <= j <= off[i+1]. Any offsets give some i in
; [max(d - nnz, 0), min(d, rows)] after O(log rows) probes of off[1..rows].
; Private convention: rdi = row offsets, rsi = rows, rdx = nnz, rcx = d with
; d <= rows + nnz. Returns rax = i, rdx = j. Clobbers r8-r11.
csr_path_search:
    xor r8d, r8d
    mov rax, rcx
    sub rax, rdx
    cmova r8, rax                   ; lo = max(d - nnz, 0)
    mov r9, rcx
    cmp r9, rsi
    cmova r9, rsi                   ; hi = min(d, rows)
.probe:
    cmp r8, r9
    jae .found
    lea r10, [r8 + r9]
    shr r10, 1                      ; pivot
    mov r11, rcx
    sub r11, r10
    dec r11                         ; nonzero d - pivot - 1
    mov eax, [rdi + r10*4 + 4]      ; row end off[pivot + 1]
    cmp rax, r11
    ja .left
    lea r8, [r10 + 1]               ; that row end comes first
    jmp .probe
.left:
    mov r9, r10
    jmp .probe
.found:
    mov rax, r8
    mov rdx, rcx
    sub rdx, r8
    ret

; csr_boundary - merge-path coordinate of the boundary before part t of P:
; diagonal floor(t * (rows + nnz) / P).
; Private convention: rdi = row offsets, rsi = rows, rdx = nnz, ecx = t,
; r8d = P with t <= P. Returns rax = i, rdx = j. Clobbers rcx, r8-r11.
csr_boundary:
    mov r9, rdx
    lea r10, [rsi + rdx]            ; path items; below 2^63 after plan
    mov eax, ecx
    mul r10
    mov r8d, r8d
    div r8                          ; t * total / P <= total
    mov rcx, rax
    mov rdx, r9
    jmp csr_path_search

; csr_piece - add the products of nonzeros [rsi, rdx) of one row whose first
; nonzero is rcx to the accumulator at rdi, checking every column ID is below
; cols and above its predecessor in the row. Each f32 product is formed in
; binary64, where it is exact (24 + 24 significant bits, exponent within
; [-298, 255]), so the accumulator receives the exact products. Accumulate
; cannot fail here: one product adds at most 2^60 to a bin and a row has
; fewer than 2^32 of them, far from the 128-bit bin limit.
; Private convention: r12 = column IDs, r13 = values, r14 = x, r15 = cols,
; rbp = product buffer of SPMV_CHUNK doubles; rbx, rbp and r12-r15 are
; preserved. Returns eax 0, or CSR_EINVAL for a bad column ID.
PC_FIRST = 8
PC_END = 16
PC_ACC = 24
csr_piece:
    push rbx
    push rdi
    push rdx
    push rcx
    sub rsp, 8
    mov rbx, rsi                    ; nonzero index
.chunk:
    cmp rbx, [rsp + PC_END]
    jae .done
    mov r8, -1                      ; predecessor column, none at the row start
    cmp rbx, [rsp + PC_FIRST]
    jbe .prev_ready
    mov r8d, [r12 + rbx*4 - 4]
.prev_ready:
    mov rcx, [rsp + PC_END]
    sub rcx, rbx
    mov eax, SPMV_CHUNK
    cmp rcx, rax
    cmova rcx, rax                  ; products in this chunk
    xor edx, edx
.product:
    mov eax, [r12 + rbx*4]
    cmp rax, r15
    jae .bad
    cmp rax, r8
    jle .bad                        ; signed: r8 = -1 admits the first column
    mov r8, rax
    cvtss2sd xmm0, [r14 + rax*4]
    cvtss2sd xmm1, [r13 + rbx*4]
    mulsd xmm0, xmm1
    movsd [rbp + rdx*8], xmm0
    inc rbx
    inc edx
    cmp edx, ecx
    jb .product
    mov rdi, [rsp + PC_ACC]
    mov rsi, rbp
    call repro_reduce_f64_accumulate
    jmp .chunk
.done:
    xor eax, eax
    jmp .out
.bad:
    mov eax, CSR_EINVAL
.out:
    add rsp, 8
    pop rcx
    pop rdx
    pop rdi
    pop rbx
    ret

; spmv_csr_f32_plan(rdi=ctx, esi=parts) -> eax status
spmv_csr_f32_plan:
    test rdi, rdi
    jz .bad
    test esi, esi
    jz .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    mov rbx, rdi
    mov r12d, esi
    mov rax, [rbx + SPMV_MATRIX]
    test rax, rax
    jz .bad_pop
    mov r13, [rax + CSR_ROWS]
    mov r14, [rax + CSR_NNZ]
    mov r15, [rax + CSR_ROW_OFFSETS]
    mov r8, [rax + CSR_COLS]
    test r15, r15
    jz .bad_pop
    ; Every addressable matrix and x have fewer than 2^62 rows and columns;
    ; the bound keeps 4*rows, 4*cols and rows + nnz exact.
    mov rcx, r13
    or rcx, r8
    shr rcx, 62
    jnz .bad_pop
    mov ecx, 0xFFFFFFFF
    cmp r14, rcx
    ja .bad_pop
    test r14, r14
    jz .ends
    cmp qword [rax + CSR_COLUMN_IDS], 0
    je .bad_pop
    cmp qword [rax + CSR_VALUES], 0
    je .bad_pop
.ends:
    cmp dword [r15], 0
    jne .bad_pop
    mov ecx, [r15 + r13*4]
    cmp rcx, r14
    jne .bad_pop
    ; y spans 4*rows bytes and x 4*cols; each is needed only when nonempty,
    ; and the two must not overlap.
    test r13, r13
    jz .vectors_ok
    mov r9, [rbx + SPMV_Y]
    test r9, r9
    jz .bad_pop
    test r8, r8
    jz .vectors_ok
    mov r10, [rbx + SPMV_X]
    test r10, r10
    jz .bad_pop
    lea r11, [r9 + r13*4]
    cmp r10, r11
    jae .vectors_ok                 ; x starts at or after the end of y
    lea r11, [r10 + r8*4]
    cmp r9, r11
    jb .bad_pop                     ; y starts before the end of x
.vectors_ok:
    lea rax, [r13 + r14]            ; path items
    mov ecx, r12d
    cmp rcx, rax
    jbe .parts_ok
    mov rcx, rax                    ; at most one part per path item
.parts_ok:
    test rcx, rcx
    jnz .parts_set
    mov ecx, 1                      ; an empty path still has one part
.parts_set:
    mov ebp, ecx
    ; Valid offsets make the boundaries a monotone staircase. Checking that
    ; here lets every part own disjoint rows and nonzeros even when a part
    ; will reject the offsets, so a bad matrix never makes parts race.
    mov qword [rsp], 0              ; previous i
    mov qword [rsp + 8], 0          ; previous j
    mov r12d, 1
.boundary:
    cmp r12d, ebp
    jae .boundaries_ok
    mov rdi, r15
    mov rsi, r13
    mov rdx, r14
    mov ecx, r12d
    mov r8d, ebp
    call csr_boundary
    cmp rax, [rsp]
    jb .bad_pop
    cmp rdx, [rsp + 8]
    jb .bad_pop
    mov [rsp], rax
    mov [rsp + 8], rdx
    inc r12d
    jmp .boundary
.boundaries_ok:
    mov [rbx + PT_PARTS], ebp
    mov dword [rbx + PT_PHASE], 0
    mov qword [rbx + PT_PART_WORK], SPMV_PART_WORK
    lea rax, [rbp - 1]
    imul rax, rax, 2 * REPRO_F64_BYTES
    mov [rbx + PT_SHARED_WORK], rax
    xor eax, eax
    jmp .pop
.bad_pop:
    mov eax, CSR_EINVAL
.pop:
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad:
    mov eax, CSR_EINVAL
    ret

; spmv_csr_f32_part(rdi=ctx, esi=part, rdx=part work) -> eax status
; Part work: the row accumulator (REPRO_F64_BYTES), then the product buffer.
; Shared work: carry accumulators, head of part p at slot 2p - 1 (p > 0) and
; tail of part p at slot 2p (p < P - 1).
P_CTX = 0
P_PART = 8
P_WORK = 16
P_OFF = 24
P_ROWS = 32
P_NNZ = 40
P_Y = 48
P_I0 = 56
P_J0 = 64
P_I1 = 72
P_J1 = 80
P_SLOT = 88
P_START = 96
P_FRAME = 104
spmv_csr_f32_part:
    cmp esi, [rdi + PT_PARTS]
    jae .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, P_FRAME
    mov [rsp + P_CTX], rdi
    mov eax, esi
    mov [rsp + P_PART], rax
    mov [rsp + P_WORK], rdx
    lea rbp, [rdx + REPRO_F64_BYTES] ; product buffer
    mov rax, [rdi + SPMV_MATRIX]
    mov r12, [rax + CSR_COLUMN_IDS]
    mov r13, [rax + CSR_VALUES]
    mov r15, [rax + CSR_COLS]
    mov rcx, [rax + CSR_ROW_OFFSETS]
    mov [rsp + P_OFF], rcx
    mov rcx, [rax + CSR_ROWS]
    mov [rsp + P_ROWS], rcx
    mov rcx, [rax + CSR_NNZ]
    mov [rsp + P_NNZ], rcx
    mov r14, [rdi + SPMV_X]
    mov rcx, [rdi + SPMV_Y]
    mov [rsp + P_Y], rcx
    ; Segment start (i0, j0) and end (i1, j1) on the merge path.
    mov rdi, [rsp + P_OFF]
    mov rsi, [rsp + P_ROWS]
    mov rdx, [rsp + P_NNZ]
    mov ecx, [rsp + P_PART]
    mov rax, [rsp + P_CTX]
    mov r8d, [rax + PT_PARTS]
    call csr_boundary
    mov [rsp + P_I0], rax
    mov [rsp + P_J0], rdx
    mov rdi, [rsp + P_OFF]
    mov rsi, [rsp + P_ROWS]
    mov rdx, [rsp + P_NNZ]
    mov ecx, [rsp + P_PART]
    inc ecx
    mov rax, [rsp + P_CTX]
    mov r8d, [rax + PT_PARTS]
    call csr_boundary
    mov [rsp + P_I1], rax
    mov [rsp + P_J1], rdx
    mov rdi, [rsp + P_WORK]
    call repro_reduce_f64_init
    mov rbx, [rsp + P_I0]           ; row
.row:
    ; Rows whose end lies in this segment: [i0, i1).
    cmp rbx, [rsp + P_I1]
    jae .tail
    mov rax, [rsp + P_OFF]
    mov ecx, [rax + rbx*4]          ; first nonzero
    mov edx, [rax + rbx*4 + 4]      ; end
    cmp rdx, rcx
    jb .bad_pop
    cmp rdx, [rsp + P_NNZ]
    ja .bad_pop
    cmp rbx, [rsp + P_I0]
    jne .whole
    cmp [rsp + P_J0], rcx
    ja .head
.whole:
    cmp rdx, rcx
    je .empty_row
    mov rdi, [rsp + P_WORK]
    mov rsi, rcx
    call csr_piece
    test eax, eax
    jnz .bad_pop
    mov rdi, [rsp + P_WORK]
    call repro_reduce_f64_value
    cvtsd2ss xmm0, xmm0
    mov rax, [rsp + P_Y]
    movss [rax + rbx*4], xmm0
    mov rdi, [rsp + P_WORK]
    call repro_reduce_f64_reset
    inc rbx
    jmp .row
.empty_row:
    mov rax, [rsp + P_Y]
    mov dword [rax + rbx*4], 0      ; an empty sum is +0
    inc rbx
    jmp .row
.head:
    ; Row i0 began in an earlier part: products [j0, end) go to the head
    ; slot and merge rounds the row.
    mov rax, [rsp + P_PART]
    lea rax, [rax*2 - 1]
    imul rax, rax, REPRO_F64_BYTES
    mov rdi, [rsp + P_CTX]
    mov rdi, [rdi + PT_SHARED]
    add rdi, rax
    mov [rsp + P_SLOT], rdi
    call repro_reduce_f64_init
    mov rax, [rsp + P_OFF]
    mov ecx, [rax + rbx*4]
    mov edx, [rax + rbx*4 + 4]
    mov rsi, [rsp + P_J0]
    mov rdi, [rsp + P_SLOT]
    call csr_piece
    test eax, eax
    jnz .bad_pop
    inc rbx
    jmp .row
.tail:
    ; Row i1 continues past this segment: products [max(j0, off[i1]), j1)
    ; go to the tail slot.
    mov rbx, [rsp + P_I1]
    cmp rbx, [rsp + P_ROWS]
    jae .ok
    mov rax, [rsp + P_OFF]
    mov ecx, [rax + rbx*4]
    mov rsi, [rsp + P_J0]
    cmp rsi, rcx
    cmovb rsi, rcx
    cmp rsi, [rsp + P_J1]
    jae .ok
    mov [rsp + P_START], rsi
    mov rax, [rsp + P_PART]
    imul rax, rax, 2 * REPRO_F64_BYTES
    mov rdi, [rsp + P_CTX]
    mov rdi, [rdi + PT_SHARED]
    add rdi, rax
    mov [rsp + P_SLOT], rdi
    call repro_reduce_f64_init
    mov rax, [rsp + P_OFF]
    mov ecx, [rax + rbx*4]
    mov rsi, [rsp + P_START]
    mov rdx, [rsp + P_J1]
    mov rdi, [rsp + P_SLOT]
    call csr_piece
    test eax, eax
    jnz .bad_pop
.ok:
    xor eax, eax
    jmp .pop
.bad_pop:
    mov eax, CSR_EINVAL
.pop:
    add rsp, P_FRAME
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad:
    mov eax, CSR_EINVAL
    ret

; spmv_csr_f32_merge(rdi=ctx) -> eax 0
; Walks the parts in order. A tail carry opens its row or joins the open
; row (a part lying inside one row); the next head carry joins the open row,
; which then holds every product of it and is rounded into y. By induction
; over parts, a row is open after part p exactly when j1(p) > off[i1(p)],
; and that row is i1(p), so heads and tails always meet their row.
M_OFF = 0
M_ROWS = 8
M_NNZ = 16
M_Y = 24
M_I0 = 32
M_J0 = 40
M_FRAME = 56
spmv_csr_f32_merge:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, M_FRAME
    mov ebp, [rdi + PT_PARTS]
    mov r12, [rdi + PT_SHARED]
    mov rax, [rdi + SPMV_Y]
    mov [rsp + M_Y], rax
    mov rax, [rdi + SPMV_MATRIX]
    mov rcx, [rax + CSR_ROW_OFFSETS]
    mov [rsp + M_OFF], rcx
    mov rcx, [rax + CSR_ROWS]
    mov [rsp + M_ROWS], rcx
    mov rcx, [rax + CSR_NNZ]
    mov [rsp + M_NNZ], rcx
    mov qword [rsp + M_I0], 0
    mov qword [rsp + M_J0], 0
    xor r13d, r13d                  ; open row's accumulator, 0 for none
    xor ebx, ebx                    ; part
.part:
    cmp ebx, ebp
    jae .done
    mov rdi, [rsp + M_OFF]
    mov rsi, [rsp + M_ROWS]
    mov rdx, [rsp + M_NNZ]
    lea ecx, [ebx + 1]
    mov r8d, ebp
    call csr_boundary
    mov r14, rax                    ; i1
    mov r15, rdx                    ; j1
    ; Head carry: i0 < i1 and j0 > off[i0].
    mov rax, [rsp + M_I0]
    cmp rax, r14
    jae .tail
    mov rcx, [rsp + M_OFF]
    mov ecx, [rcx + rax*4]
    cmp [rsp + M_J0], rcx
    jbe .tail
    lea rax, [rbx*2 - 1]
    imul rax, rax, REPRO_F64_BYTES
    lea rsi, [r12 + rax]
    mov rdi, r13
    call repro_reduce_f64_merge
    mov rdi, r13
    call repro_reduce_f64_value
    cvtsd2ss xmm0, xmm0
    mov rax, [rsp + M_Y]
    mov rcx, [rsp + M_I0]
    movss [rax + rcx*4], xmm0
    xor r13d, r13d
.tail:
    ; Tail carry: i1 < rows and j1 > max(j0, off[i1]).
    cmp r14, [rsp + M_ROWS]
    jae .next
    mov rax, [rsp + M_OFF]
    mov ecx, [rax + r14*4]
    mov rax, [rsp + M_J0]
    cmp rax, rcx
    cmovb rax, rcx
    cmp rax, r15
    jae .next
    mov eax, ebx
    imul rax, rax, 2 * REPRO_F64_BYTES
    lea rsi, [r12 + rax]
    test r13, r13
    jnz .join
    mov r13, rsi
    jmp .next
.join:
    mov rdi, r13
    call repro_reduce_f64_merge
.next:
    mov [rsp + M_I0], r14
    mov [rsp + M_J0], r15
    inc ebx
    jmp .part
.done:
    add rsp, M_FRAME
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    xor eax, eax
    ret

; spmv_csr_f32(rdi=matrix, rsi=x, rdx=y) -> eax status
; One part on the caller's stack: the context, then the part work.
SC_WORK = 64
SC_FRAME = SC_WORK + SPMV_PART_WORK + 8
spmv_csr_f32:
    sub rsp, SC_FRAME
    mov [rsp + SPMV_MATRIX], rdi
    mov [rsp + SPMV_X], rsi
    mov [rsp + SPMV_Y], rdx
    mov qword [rsp + PT_SHARED], 0  ; one part has no carries
    mov rdi, rsp
    mov esi, 1
    call spmv_csr_f32_plan
    test eax, eax
    jnz .out
    mov rdi, rsp
    xor esi, esi
    lea rdx, [rsp + SC_WORK]
    call spmv_csr_f32_part
    test eax, eax
    jnz .out
    mov rdi, rsp
    call spmv_csr_f32_merge
.out:
    add rsp, SC_FRAME
    ret

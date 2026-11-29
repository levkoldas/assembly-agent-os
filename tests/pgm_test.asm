; Independent PGM index tests: exact queries vs a binary-search oracle,
; per-segment certification replay, capacity failure, decreasing rejection,
; duplicates, empty input, and two live contexts.
; The exhaustive distribution/size/epsilon oracle is tests/pgm_u64_model_test.c.

format ELF64
use64
include '../lib/index/pgm_u64.inc'
extrn pgm_build_u64
extrn pgm_predecessor_u64

section '.text' executable
public _start

; oracle(rdi=keys, rsi=n, rdx=target) -> rax greatest index with key <= target
oracle:
    xor r8d, r8d
    mov r9, rsi
.loop:
    cmp r8, r9
    jae .done
    mov rcx, r8
    add rcx, r9
    shr rcx, 1
    mov rax, [rdi + rcx*8]
    cmp rax, rdx
    ja .left
    lea r8, [rcx + 1]
    jmp .loop
.left:
    mov r9, rcx
    jmp .loop
.done:
    lea rax, [r8 - 1]
    ret

; check_query(rdi=ctx, rsi=target) -> eax 0 when model matches the oracle
check_query:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    call pgm_predecessor_u64
    mov r13, rax
    mov rdi, [rbx + PG_KEYS]
    mov rsi, [rbx + PG_N]
    mov rdx, r12
    call oracle
    cmp rax, r13
    jne .bad
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    ret
.bad:
    mov eax, 1
    pop r13
    pop r12
    pop rbx
    ret

; certify(rdi=ctx) -> eax 0 when every construction key satisfies its segment
; record. Replays the shipped integer prediction and clamps at the segment end.
certify:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, [rbx + PG_SEG]
    mov r13, [rbx + PG_COUNT]
    xor r14d, r14d
.segment:
    cmp r14, r13
    jae .ok
    imul rax, r14, PG_SEG_SIZE
    lea r15, [r12 + rax]
    mov r8d, [r15 + PS_FIRST]
    mov r9d, [r15 + PS_LAST]
    mov rcx, [r15 + PS_DEN]
    mov edi, [r15 + PS_ERR]
    mov rsi, r8
.point:
    cmp rsi, r9
    ja .next_segment
    mov r10, [r15 + PS_KEY]
    mov r11, [r15 + PS_NUM]
    mov rax, [rbx + PG_KEYS]
    mov rdx, [rax + rsi*8]
    sub rdx, r10
    mov rax, rdx
    mul r11
    push rax
    push rdx
    mov rax, r9
    sub rax, r8
    inc rax
    mul rcx
    pop r11
    pop r10
    cmp r11, rdx
    ja .clamp
    jb .divide
    cmp r10, rax
    jae .clamp
.divide:
    mov rdx, r11
    mov rax, r10
    div rcx
    add rax, r8
    jmp .predicted
.clamp:
    mov rax, r9
.predicted:
    cmp rax, rsi
    jae .above
    mov rdx, rsi
    sub rdx, rax
    jmp .error
.above:
    mov rdx, rax
    sub rdx, rsi
.error:
    cmp rdx, rdi
    ja .bad
    inc rsi
    jmp .point
.next_segment:
    inc r14
    jmp .segment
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
    pop rbx
    ret

_start:
    cld
    ; keys[i] = 10*i
    lea rdi, [keys]
    xor ecx, ecx
.fill:
    mov rax, rcx
    imul rax, rax, 10
    mov [rdi + rcx*8], rax
    inc rcx
    cmp rcx, 200
    jb .fill

    lea rdi, [ctx]
    call pgm_build_u64
    test eax, eax
    jnz fail1
    cmp dword [ctx + PG_VALID], 1
    jne fail1
    cmp qword [ctx + PG_MAXERR], 8
    ja fail1
    mov rax, [ctx + PG_COUNT]
    cmp rax, [ctx + PG_CAP]
    ja fail1
    imul rcx, rax, PG_SEG_SIZE
    cmp [ctx + PG_BYTES], rcx
    jne fail1
    lea rdi, [ctx]
    call certify
    test eax, eax
    jnz fail2

    ; Exhaustive probes over every key and its neighbours/midpoint.
    lea r12, [ctx]
    lea r14, [keys]
    mov r15, 200
    xor r13d, r13d
.qloop:
    cmp r13, r15
    jae .qextras
    mov rdi, r12
    mov rsi, [r14 + r13*8]
    call check_query
    test eax, eax
    jnz fail3
    mov rsi, [r14 + r13*8]
    test rsi, rsi
    jz .no_below
    dec rsi
    mov rdi, r12
    call check_query
    test eax, eax
    jnz fail3
.no_below:
    mov rsi, [r14 + r13*8]
    inc rsi
    mov rdi, r12
    call check_query
    test eax, eax
    jnz fail3
    lea rax, [r13 + 1]
    cmp rax, r15
    jae .no_mid
    mov rdx, [r14 + r13*8]
    mov rax, [r14 + r13*8 + 8]
    sub rax, rdx
    shr rax, 1
    add rax, rdx
    mov rsi, rax
    mov rdi, r12
    call check_query
    test eax, eax
    jnz fail3
.no_mid:
    inc r13
    jmp .qloop
.qextras:
    mov rdi, r12
    xor esi, esi
    call check_query
    test eax, eax
    jnz fail3
    mov rdi, r12
    mov rsi, 1991
    call check_query
    test eax, eax
    jnz fail3
    mov rdi, r12
    mov rsi, -1
    call check_query
    test eax, eax
    jnz fail3

    ; Duplicate run: exact last matching index.
    lea rdi, [dups]
    mov qword [rdi], 5
    mov qword [rdi + 8], 5
    mov qword [rdi + 16], 5
    mov qword [rdi + 24], 9
    lea rdi, [ctx2]
    call pgm_build_u64
    test eax, eax
    jnz fail4
    lea rdi, [ctx2]
    call certify
    test eax, eax
    jnz fail4
    lea rdi, [ctx2]
    mov esi, 5
    call pgm_predecessor_u64
    cmp rax, 2
    jne fail4
    lea rdi, [ctx2]
    mov esi, 9
    call pgm_predecessor_u64
    cmp rax, 3
    jne fail4
    lea rdi, [ctx2]
    xor esi, esi
    call pgm_predecessor_u64
    cmp rax, -1
    jne fail4
    lea rdi, [ctx2]
    mov esi, 7
    call pgm_predecessor_u64
    cmp rax, 2
    jne fail4
    lea rdi, [ctx2]
    mov esi, 9
    call check_query
    test eax, eax
    jnz fail4

    ; Decreasing keys are rejected and invalidate the context.
    lea rdi, [badkeys]
    mov qword [rdi], 9
    mov qword [rdi + 8], 4
    lea rdi, [ctx3]
    call pgm_build_u64
    test eax, eax
    jz fail5
    cmp dword [ctx3 + PG_VALID], 0
    jne fail5
    cmp qword [ctx3 + PG_COUNT], 0
    jne fail5

    ; Capacity failure: epsilon 0 and a duplicate run need multiple segments.
    lea rdi, [dups4]
    mov qword [rdi], 5
    mov qword [rdi + 8], 5
    mov qword [rdi + 16], 5
    mov qword [rdi + 24], 9
    mov qword [ctx3 + PG_KEYS], dups4
    mov qword [ctx3 + PG_N], 4
    mov qword [ctx3 + PG_CAP], 1
    mov qword [ctx3 + PG_EPS], 0
    lea rdi, [ctx3]
    call pgm_build_u64
    cmp eax, PG_ECAP
    jne fail6
    cmp dword [ctx3 + PG_VALID], 0
    jne fail6
    cmp qword [ctx3 + PG_BYTES], 0
    jne fail6

    ; Empty index is valid and misses every target.
    mov qword [ctx3 + PG_N], 0
    lea rdi, [ctx3]
    call pgm_build_u64
    test eax, eax
    jnz fail7
    cmp dword [ctx3 + PG_VALID], 1
    jne fail7
    cmp qword [ctx3 + PG_COUNT], 0
    jne fail7
    cmp qword [ctx3 + PG_BYTES], 0
    jne fail7
    lea rdi, [ctx3]
    mov esi, 1
    call pgm_predecessor_u64
    cmp rax, -1
    jne fail7

    ; Two contexts stay independent after the third was reused.
    lea rdi, [ctx]
    mov esi, 100
    call pgm_predecessor_u64
    cmp rax, 10
    jne fail8
    lea rdi, [ctx2]
    mov esi, 8
    call pgm_predecessor_u64
    cmp rax, 2
    jne fail8
    lea rdi, [ctx2]
    mov esi, 10
    call pgm_predecessor_u64
    cmp rax, 3
    jne fail8
    lea rdi, [ctx]
    mov rsi, -1
    call pgm_predecessor_u64
    cmp rax, 199
    jne fail8

    xor edi, edi
    mov eax, 60
    syscall

fail1: mov eax, 1
    jmp fail
fail2: mov eax, 2
    jmp fail
fail3: mov eax, 3
    jmp fail
fail4: mov eax, 4
    jmp fail
fail5: mov eax, 5
    jmp fail
fail6: mov eax, 6
    jmp fail
fail7: mov eax, 7
    jmp fail
fail8: mov eax, 8
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.data' align 16
ctx:
    dq keys
    dq 200
    dq segs
    dq 200
    dq 0
    dd 0
    dd 0
    dq 8
    dq 0
    dq 0
ctx2:
    dq dups
    dq 4
    dq segs2
    dq 8
    dq 0
    dd 0
    dd 0
    dq 1
    dq 0
    dq 0
ctx3:
    dq badkeys
    dq 2
    dq segs3
    dq 8
    dq 0
    dd 0
    dd 0
    dq 0
    dq 0
    dq 0

dups: dq 5,5,5,9
dups4: dq 5,5,5,9
badkeys: dq 9,4

section '.bss' writeable align 16
keys: rq 200
segs: rb 200*PG_SEG_SIZE
segs2: rb 8*PG_SEG_SIZE
segs3: rb 8*PG_SEG_SIZE

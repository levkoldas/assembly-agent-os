; Independent roaring u32 set tests: array, bitmap and run containers.
format ELF64
use64
include '../lib/containers/roaring_u32.inc'
extrn roaring_build_u32
extrn roaring_contains_u32
extrn roaring_cardinality_u32
extrn roaring_to_values_u32
extrn roaring_union_u32
extrn roaring_intersection_u32
extrn roaring_difference_u32
extrn roaring_select_u32
extrn roaring_rank_u32

section '.text' executable
public _start
_start:
    cld
    ; Build mixed input: sparse array group, dense bitmap group, one run.
    lea rdi, [values]
    mov dword [rdi], 0x00010005
    mov dword [rdi + 4], 0x00010009
    mov dword [rdi + 8], 0x00010064
    mov r8d, 3
    xor r9d, r9d
.bitmap_fill:
    mov eax, r9d
    or eax, 0x00020000
    mov [rdi + r8*4], eax
    inc r8
    inc r9d
    cmp r9d, 5000
    jb .bitmap_fill
    xor r9d, r9d
.run_fill:
    mov eax, r9d
    or eax, 0x00030000
    mov [rdi + r8*4], eax
    inc r8
    inc r9d
    cmp r9d, 200
    jb .run_fill
    mov dword [rdi + r8*4], 0x00010005
    inc r8

    lea rdi, [ctx]
    lea rsi, [values]
    mov rdx, r8
    call roaring_build_u32
    test eax, eax
    jnz fail1
    cmp dword [ctx + RB_VALID], 1
    jne fail1
    cmp qword [ctx + RB_N], 3
    jne fail1
    cmp dword [keys], 1
    jne fail1
    cmp dword [keys + 4], 2
    jne fail1
    cmp dword [keys + 8], 3
    jne fail1
    cmp dword [cont + RBT_TYPE], RT_ARRAY
    jne fail2
    cmp dword [cont + RBT_CARD], 3
    jne fail2
    cmp dword [cont + RBT_SIZE + RBT_TYPE], RT_BITMAP
    jne fail2
    cmp dword [cont + RBT_SIZE + RBT_CARD], 5000
    jne fail2
    cmp dword [cont + 2*RBT_SIZE + RBT_TYPE], RT_RUN
    jne fail2
    cmp dword [cont + 2*RBT_SIZE + RBT_CARD], 200
    jne fail2
    cmp dword [cont + 2*RBT_SIZE + RBT_COUNT], 1
    jne fail2

    lea rdi, [ctx]
    call roaring_cardinality_u32
    cmp rax, 5203
    jne fail3

    lea rdi, [ctx]
    mov esi, 0x00010005
    call roaring_contains_u32
    cmp eax, 1
    jne fail4
    lea rdi, [ctx]
    mov esi, 0x00010064
    call roaring_contains_u32
    cmp eax, 1
    jne fail4
    lea rdi, [ctx]
    mov esi, 0x00010006
    call roaring_contains_u32
    test eax, eax
    jnz fail4
    lea rdi, [ctx]
    mov esi, 0x00020000
    call roaring_contains_u32
    cmp eax, 1
    jne fail4
    lea rdi, [ctx]
    mov esi, 0x00021387
    call roaring_contains_u32
    cmp eax, 1
    jne fail4
    lea rdi, [ctx]
    mov esi, 0x00021388
    call roaring_contains_u32
    test eax, eax
    jnz fail4
    lea rdi, [ctx]
    mov esi, 0x00030000
    call roaring_contains_u32
    cmp eax, 1
    jne fail4
    lea rdi, [ctx]
    mov esi, 0x000300c7
    call roaring_contains_u32
    cmp eax, 1
    jne fail4
    lea rdi, [ctx]
    mov esi, 0x000300c8
    call roaring_contains_u32
    test eax, eax
    jnz fail4

    ; Unsorted duplicates and capacity failure.
    lea rdi, [ctx2]
    lea rsi, [small]
    mov edx, 4
    call roaring_build_u32
    test eax, eax
    jnz fail5
    cmp qword [ctx2 + RB_N], 2
    jne fail5
    lea rdi, [ctx2]
    call roaring_cardinality_u32
    cmp rax, 3
    jne fail5
    lea rdi, [ctx2]
    mov esi, 0x00010009
    call roaring_contains_u32
    cmp eax, 1
    jne fail5

    lea rdi, [ctx_fail]
    lea rsi, [small]
    mov edx, 4
    call roaring_build_u32
    test eax, eax
    jz fail6
    cmp dword [ctx_fail + RB_VALID], 0
    jne fail6

    ; Set operations over two small sets.
    lea rdi, [ctxa]
    lea rsi, [avals]
    mov edx, 4
    call roaring_build_u32
    test eax, eax
    jnz fail8
    lea rdi, [ctxb]
    lea rsi, [bvals]
    mov edx, 3
    call roaring_build_u32
    test eax, eax
    jnz fail8
    lea rdi, [ctxo]
    lea rsi, [ctxa]
    lea rdx, [ctxb]
    lea rcx, [scratch]
    mov r8d, 100
    call roaring_union_u32
    test eax, eax
    jnz fail9
    lea rdi, [ctxo]
    call roaring_cardinality_u32
    cmp rax, 5
    jne fail9
    lea rdi, [ctxo]
    lea rsi, [vals_out]
    mov edx, 100
    call roaring_to_values_u32
    cmp rax, 5
    jne fail9
    cmp dword [vals_out], 0x00010001
    jne fail9
    cmp dword [vals_out + 16], 0x00020000
    jne fail9

    lea rdi, [ctxo]
    lea rsi, [ctxa]
    lea rdx, [ctxb]
    lea rcx, [scratch]
    mov r8d, 100
    call roaring_intersection_u32
    test eax, eax
    jnz fail10
    lea rdi, [ctxo]
    call roaring_cardinality_u32
    cmp rax, 2
    jne fail10
    lea rdi, [ctxo]
    lea rsi, [vals_out]
    mov edx, 2
    call roaring_to_values_u32
    cmp rax, 2
    jne fail10
    cmp dword [vals_out], 0x00010002
    jne fail10
    cmp dword [vals_out + 4], 0x00010003
    jne fail10

    lea rdi, [ctxo]
    lea rsi, [ctxa]
    lea rdx, [ctxb]
    lea rcx, [scratch]
    mov r8d, 100
    call roaring_difference_u32
    test eax, eax
    jnz fail11
    lea rdi, [ctxo]
    call roaring_cardinality_u32
    cmp rax, 2
    jne fail11
    lea rdi, [ctxo]
    lea rsi, [vals_out]
    mov edx, 1
    call roaring_to_values_u32
    cmp rax, -1
    jne fail11

    ; Rank selection across array, bitmap and run containers.
    lea rdi, [ctx]
    xor esi, esi
    call roaring_select_u32
    cmp rax, 0x00010005
    jne fail12
    lea rdi, [ctx]
    mov esi, 2
    call roaring_select_u32
    cmp rax, 0x00010064
    jne fail12
    lea rdi, [ctx]
    mov esi, 3
    call roaring_select_u32
    cmp rax, 0x00020000
    jne fail12
    lea rdi, [ctx]
    mov esi, 5002
    call roaring_select_u32
    cmp rax, 0x00021387
    jne fail12
    lea rdi, [ctx]
    mov esi, 5003
    call roaring_select_u32
    cmp rax, 0x00030000
    jne fail12
    lea rdi, [ctx]
    mov esi, 5202
    call roaring_select_u32
    cmp rax, 0x000300c7
    jne fail12
    lea rdi, [ctx]
    mov esi, 5203
    call roaring_select_u32
    cmp rax, -1
    jne fail12

    ; Rank counts values <= key across every container type.
    lea rdi, [ctx]
    mov esi, 0x00010004
    call roaring_rank_u32
    test rax, rax
    jnz fail13
    lea rdi, [ctx]
    mov esi, 0x00010005
    call roaring_rank_u32
    cmp rax, 1
    jne fail13
    lea rdi, [ctx]
    mov esi, 0x00010064
    call roaring_rank_u32
    cmp rax, 3
    jne fail13
    lea rdi, [ctx]
    mov esi, 0x00020000
    call roaring_rank_u32
    cmp rax, 4
    jne fail13
    lea rdi, [ctx]
    mov esi, 0x00021387
    call roaring_rank_u32
    cmp rax, 5003
    jne fail13
    lea rdi, [ctx]
    mov esi, 0x00021388
    call roaring_rank_u32
    cmp rax, 5003
    jne fail13
    lea rdi, [ctx]
    mov esi, 0x00030000
    call roaring_rank_u32
    cmp rax, 5004
    jne fail13
    lea rdi, [ctx]
    mov esi, 0x000300c7
    call roaring_rank_u32
    cmp rax, 5203
    jne fail13
    lea rdi, [ctx]
    mov esi, 0x99999999
    call roaring_rank_u32
    cmp rax, 5203
    jne fail13

    ; Empty set is valid.
    lea rdi, [ctx2]
    xor esi, esi
    xor edx, edx
    call roaring_build_u32
    test eax, eax
    jnz fail7
    cmp qword [ctx2 + RB_N], 0
    jne fail7
    lea rdi, [ctx2]
    call roaring_cardinality_u32
    test rax, rax
    jnz fail7

    xor edi, edi
    mov eax, 60
    syscall

fail1:
    mov eax, 1
    jmp fail
fail2:
    mov eax, 2
    jmp fail
fail3:
    mov eax, 3
    jmp fail
fail4:
    mov eax, 4
    jmp fail
fail5:
    mov eax, 5
    jmp fail
fail6:
    mov eax, 6
    jmp fail
fail7:
    mov eax, 7
    jmp fail
fail8:
    mov eax, 8
    jmp fail
fail9:
    mov eax, 9
    jmp fail
fail10:
    mov eax, 10
    jmp fail
fail11:
    mov eax, 11
    jmp fail
fail12:
    mov eax, 12
    jmp fail
fail13:
    mov eax, 13
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.data' align 16
small: dd 0x00030005, 0x00010009, 0x00030005, 0x00010005
avals: dd 0x00010001, 0x00010002, 0x00010003, 0x00020000
bvals: dd 0x00010002, 0x00010003, 0x00010004
ctx:
    dq keys
    dq cont
    dq lows
    dq runs
    dq bits
    dq 3
    dq 0
    dd 0
    dd 0
ctxa:
    dq keys_a
    dq cont_a
    dq lows_a
    dq runs_a
    dq bits_a
    dq 4
    dq 0
    dd 0
    dd 0
ctxb:
    dq keys_b
    dq cont_b
    dq lows_b
    dq runs_b
    dq bits_b
    dq 4
    dq 0
    dd 0
    dd 0
ctxo:
    dq keys_o
    dq cont_o
    dq lows_o
    dq runs_o
    dq bits_o
    dq 4
    dq 0
    dd 0
    dd 0
ctx2:
    dq keys2
    dq cont2
    dq lows2
    dq runs2
    dq bits2
    dq 2
    dq 0
    dd 0
    dd 0
ctx_fail:
    dq keys3
    dq cont3
    dq lows3
    dq runs3
    dq bits3
    dq 1
    dq 0
    dd 0
    dd 0

section '.bss' writeable align 16
values: rd 5204
keys: rd 3
cont: rb 3*RBT_SIZE
lows: rw 5204
runs: rd 6000
bits: rq 3*1024
keys2: rd 2
cont2: rb 2*RBT_SIZE
lows2: rw 4
runs2: rd 16
bits2: rq 2*1024
keys3: rd 1
cont3: rb RBT_SIZE
lows3: rw 4
runs3: rd 16
bits3: rq 1024
keys_a: rd 4
cont_a: rb 4*RBT_SIZE
lows_a: rw 8
runs_a: rd 32
bits_a: rq 4*1024
keys_b: rd 4
cont_b: rb 4*RBT_SIZE
lows_b: rw 8
runs_b: rd 32
bits_b: rq 4*1024
keys_o: rd 4
cont_o: rb 4*RBT_SIZE
lows_o: rw 64
runs_o: rd 64
bits_o: rq 4*1024
scratch: rd 100
vals_out: rd 100

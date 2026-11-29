; Independent e-graph equality-saturation tests.
;
; Each context owns its node arena, hash table, union-find arrays and extraction
; tables.  The tests build terms directly, saturate, check class equality and
; extract a postorder expression.  No module self-test is used as the oracle.

format ELF64
use64
include '../lib/optimization/egraph.inc'
include '../lib/containers/union_find_u32.inc'
extrn eg_init
extrn eg_add
extrn eg_const_i32
extrn eg_var
extrn eg_equal
extrn eg_saturate
extrn eg_extract
extrn uf_u32_init

NODECAP = 512
HASHCAP = 1024

section '.text' executable
public _start
_start:
    cld
    lea rdi, [uf1]
    call uf_u32_init
    cmp eax, 0
    jne fail1
    lea rdi, [ctx1]
    call eg_init
    cmp eax, 0
    jne fail2

    ; Hash-consing: the same variable and constant map to the same class.
    lea rdi, [ctx1]
    xor esi, esi
    call eg_var
    cmp eax, -1
    je fail3
    mov [x1], eax
    lea rdi, [ctx1]
    xor esi, esi
    call eg_var
    cmp eax, [x1]
    jne fail3
    lea rdi, [ctx1]
    xor esi, esi
    call eg_const_i32
    cmp eax, -1
    je fail3
    mov [z1], eax
    lea rdi, [ctx1]
    xor esi, esi
    call eg_const_i32
    cmp eax, [z1]
    jne fail3

    ; add(x, 0) == x; extraction chooses the one-node variable.
    lea rdi, [ctx1]
    mov esi, EG_OP_ADD
    mov edx, EG_T_I32
    mov ecx, [x1]
    mov r8d, [z1]
    call eg_add
    cmp eax, -1
    je fail4
    mov [t1], eax
    lea rdi, [ctx1]
    mov esi, 64
    call eg_saturate
    cmp eax, -1
    je fail4
    cmp edx, 1
    jne fail4
    lea rdi, [ctx1]
    mov esi, [t1]
    mov edx, [x1]
    call eg_equal
    cmp eax, 1
    jne fail4
    lea rdi, [ctx1]
    mov esi, [t1]
    lea rdx, [outbuf]
    mov ecx, 16
    call eg_extract
    cmp eax, 1
    jne fail4
    mov eax, [outbuf]
    shl rax, 4
    lea rdi, [nodes1]
    movzx ecx, word [rdi + rax + EGN_OP]
    cmp ecx, EG_OP_VAR
    jne fail4

    ; mul(x, 1) == x and mul(x, 0) == 0.
    lea rdi, [ctx1]
    mov esi, 1
    call eg_const_i32
    mov [one1], eax
    lea rdi, [ctx1]
    mov esi, EG_OP_MUL
    mov edx, EG_T_I32
    mov ecx, [x1]
    mov r8d, [one1]
    call eg_add
    mov [t2], eax
    lea rdi, [ctx1]
    mov esi, EG_OP_MUL
    mov edx, EG_T_I32
    mov ecx, [x1]
    mov r8d, [z1]
    call eg_add
    mov [t3], eax
    lea rdi, [ctx1]
    mov esi, 64
    call eg_saturate
    cmp eax, -1
    je fail5
    cmp edx, 1
    jne fail5
    lea rdi, [ctx1]
    mov esi, [t2]
    mov edx, [x1]
    call eg_equal
    cmp eax, 1
    jne fail5
    lea rdi, [ctx1]
    mov esi, [t3]
    mov edx, [z1]
    call eg_equal
    cmp eax, 1
    jne fail5
    lea rdi, [ctx1]
    mov esi, [t3]
    lea rdx, [outbuf]
    mov ecx, 16
    call eg_extract
    cmp eax, 1
    jne fail5
    mov eax, [outbuf]
    shl rax, 4
    lea rdi, [nodes1]
    movzx ecx, word [rdi + rax + EGN_OP]
    cmp ecx, EG_OP_CONST
    jne fail5
    cmp dword [rdi + rax + EGN_LEFT], 0
    jne fail5

    ; Commutativity: add(x,y) == add(y,x).
    lea rdi, [ctx1]
    mov esi, 1
    call eg_var
    mov [y1], eax
    lea rdi, [ctx1]
    mov esi, EG_OP_ADD
    mov edx, EG_T_I32
    mov ecx, [x1]
    mov r8d, [y1]
    call eg_add
    mov [a1], eax
    lea rdi, [ctx1]
    mov esi, EG_OP_ADD
    mov edx, EG_T_I32
    mov ecx, [y1]
    mov r8d, [x1]
    call eg_add
    mov [b1], eax
    lea rdi, [ctx1]
    mov esi, 64
    call eg_saturate
    cmp eax, -1
    je fail6
    lea rdi, [ctx1]
    mov esi, [a1]
    mov edx, [b1]
    call eg_equal
    cmp eax, 1
    jne fail6

    ; Associativity: (x+y)+3 == x+(y+3).
    lea rdi, [ctx1]
    mov esi, 3
    call eg_const_i32
    mov [three1], eax
    lea rdi, [ctx1]
    mov esi, EG_OP_ADD
    mov edx, EG_T_I32
    mov ecx, [a1]
    mov r8d, [three1]
    call eg_add
    mov [assoc1], eax
    lea rdi, [ctx1]
    mov esi, EG_OP_ADD
    mov edx, EG_T_I32
    mov ecx, [y1]
    mov r8d, [three1]
    call eg_add
    mov [inner1], eax
    lea rdi, [ctx1]
    mov esi, EG_OP_ADD
    mov edx, EG_T_I32
    mov ecx, [x1]
    mov r8d, [inner1]
    call eg_add
    mov [assoc2], eax
    lea rdi, [ctx1]
    mov esi, 96
    call eg_saturate
    cmp eax, -1
    je fail7
    lea rdi, [ctx1]
    mov esi, [assoc1]
    mov edx, [assoc2]
    call eg_equal
    cmp eax, 1
    jne fail7

    ; Constant folding: 2+3 == 5, 2*3 == 6, 5-2 == 3.
    lea rdi, [ctx1]
    mov esi, 2
    call eg_const_i32
    mov [two1], eax
    lea rdi, [ctx1]
    mov esi, 5
    call eg_const_i32
    mov [five1], eax
    lea rdi, [ctx1]
    mov esi, EG_OP_ADD
    mov edx, EG_T_I32
    mov ecx, [two1]
    mov r8d, [three1]
    call eg_add
    mov [fold1], eax
    lea rdi, [ctx1]
    mov esi, EG_OP_MUL
    mov edx, EG_T_I32
    mov ecx, [two1]
    mov r8d, [three1]
    call eg_add
    mov [fold2], eax
    lea rdi, [ctx1]
    mov esi, EG_OP_SUB
    mov edx, EG_T_I32
    mov ecx, [five1]
    mov r8d, [two1]
    call eg_add
    mov [fold3], eax
    lea rdi, [ctx1]
    mov esi, 128
    call eg_saturate
    cmp eax, -1
    je fail8
    lea rdi, [ctx1]
    mov esi, [fold1]
    mov edx, [five1]
    call eg_equal
    cmp eax, 1
    jne fail8
    lea rdi, [ctx1]
    mov esi, [fold2]
    mov edx, [two1]
    call eg_equal
    cmp eax, 0
    jne fail8
    lea rdi, [ctx1]
    mov esi, [fold2]
    lea rdx, [outbuf]
    mov ecx, 16
    call eg_extract
    cmp eax, 1
    jne fail8
    mov ecx, [outbuf]
    shl rcx, 4
    lea rdi, [nodes1]
    movzx eax, word [rdi + rcx + EGN_OP]
    cmp eax, EG_OP_CONST
    jne fail8
    cmp dword [rdi + rcx + EGN_LEFT], 6
    jne fail8
    lea rdi, [ctx1]
    mov esi, [fold3]
    mov edx, [three1]
    call eg_equal
    cmp eax, 1
    jne fail8

    ; Extraction of x+y is postorder VAR VAR ADD.
    lea rdi, [ctx1]
    mov esi, [a1]
    lea rdx, [outbuf]
    mov ecx, 16
    call eg_extract
    cmp eax, 3
    jne fail9
    mov ecx, [outbuf + 8]
    shl rcx, 4
    lea rdi, [nodes1]
    movzx eax, word [rdi + rcx + EGN_OP]
    cmp eax, EG_OP_ADD
    jne fail9
    mov ecx, [outbuf]
    shl rcx, 4
    movzx eax, word [rdi + rcx + EGN_OP]
    cmp eax, EG_OP_VAR
    jne fail9
    mov ecx, [outbuf + 4]
    shl rcx, 4
    movzx eax, word [rdi + rcx + EGN_OP]
    cmp eax, EG_OP_VAR
    jne fail9

    ; Invalid arguments.
    lea rdi, [ctx1]
    mov esi, 0
    mov edx, EG_T_I32
    mov ecx, [x1]
    mov r8d, [z1]
    call eg_add
    cmp eax, -1
    jne fail13
    lea rdi, [ctx1]
    mov esi, [x1]
    mov edx, 0xFFFFFFFE
    call eg_equal
    cmp eax, -1
    jne fail14
    lea rdi, [ctx1]
    mov esi, [x1]
    lea rdx, [outbuf]
    xor ecx, ecx
    call eg_extract
    cmp eax, -1
    jne fail15
    lea rdi, [ctx1]
    xor esi, esi
    call eg_saturate
    cmp eax, -1
    jne fail16
    xor edi, edi
    call eg_init
    cmp eax, EG_EINVAL
    jne fail10

    ; Capacity: a two-node arena rejects the third distinct node.
    lea rdi, [uf3]
    call uf_u32_init
    cmp eax, 0
    jne fail11
    lea rdi, [ctx3]
    call eg_init
    cmp eax, 0
    jne fail11
    lea rdi, [ctx3]
    xor esi, esi
    call eg_const_i32
    mov [tiny0], eax
    lea rdi, [ctx3]
    xor esi, esi
    call eg_var
    mov [tiny1], eax
    lea rdi, [ctx3]
    mov esi, EG_OP_ADD
    mov edx, EG_T_I32
    mov ecx, [tiny1]
    mov r8d, [tiny0]
    call eg_add
    cmp eax, -1
    jne fail11

    ; Two independent contexts can be used interleaved.
    lea rdi, [uf2]
    call uf_u32_init
    cmp eax, 0
    jne fail12
    lea rdi, [ctx2]
    call eg_init
    cmp eax, 0
    jne fail12
    lea rdi, [ctx2]
    xor esi, esi
    call eg_var
    mov [x2], eax
    lea rdi, [ctx1]
    mov esi, [t1]
    mov edx, [x1]
    call eg_equal
    cmp eax, 1
    jne fail17
    lea rdi, [ctx2]
    mov esi, 1
    call eg_const_i32
    mov [one2], eax
    lea rdi, [ctx2]
    mov esi, EG_OP_MUL
    mov edx, EG_T_I32
    mov ecx, [x2]
    mov r8d, [one2]
    call eg_add
    mov [t2b], eax
    lea rdi, [ctx2]
    mov esi, 64
    call eg_saturate
    cmp eax, -1
    je fail18
    lea rdi, [ctx2]
    mov esi, [t2b]
    mov edx, [x2]
    call eg_equal
    cmp eax, 1
    jne fail19
    ; The first context's nodes remain unchanged by the second.
    lea rdi, [ctx1]
    mov esi, [t1]
    mov edx, [x1]
    call eg_equal
    cmp eax, 1
    jne fail20

    xor edi, edi
    mov eax, 60
    syscall

fail1:  mov eax, 1
        jmp fail
fail2:  mov eax, 2
        jmp fail
fail3:  mov eax, 3
        jmp fail
fail4:  mov eax, 4
        jmp fail
fail5:  mov eax, 5
        jmp fail
fail6:  mov eax, 6
        jmp fail
fail7:  mov eax, 7
        jmp fail
fail8:  mov eax, 8
        jmp fail
fail9:  mov eax, 9
        jmp fail
fail10: mov eax, 10
        jmp fail
fail11: mov eax, 11
        jmp fail
fail12: mov eax, 12
        jmp fail
fail13: mov eax, 13
        jmp fail
fail14: mov eax, 14
        jmp fail
fail15: mov eax, 15
        jmp fail
fail16: mov eax, 16
        jmp fail
fail17: mov eax, 17
        jmp fail
fail18: mov eax, 18
        jmp fail
fail19: mov eax, 19
        jmp fail
fail20: mov eax, 20
        jmp fail
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.data' writeable align 16
ctx1:
    dq nodes1
    dd NODECAP
    dd 0
    dq hash1
    dd HASHCAP
    dd 0
    dq uf1
    dq best1
    dq cost1
    dd EG_INF
    dd 0

ctx2:
    dq nodes2
    dd NODECAP
    dd 0
    dq hash2
    dd HASHCAP
    dd 0
    dq uf2
    dq best2
    dq cost2
    dd EG_INF
    dd 0

ctx3:
    dq nodes3
    dd 2
    dd 0
    dq hash3
    dd 4
    dd 0
    dq uf3
    dq best3
    dq cost3
    dd EG_INF
    dd 0

uf1:
    dq NODECAP
    dq parent1
    dq size1
    dq 0
    dd 0
    dd 0
uf2:
    dq NODECAP
    dq parent2
    dq size2
    dq 0
    dd 0
    dd 0
uf3:
    dq 2
    dq parent3
    dq size3
    dq 0
    dd 0
    dd 0

x1:     dd 0
y1:     dd 0
z1:     dd 0
one1:   dd 0
two1:   dd 0
three1: dd 0
five1:  dd 0
t1:     dd 0
t2:     dd 0
t3:     dd 0
a1:     dd 0
b1:     dd 0
inner1: dd 0
assoc1: dd 0
assoc2: dd 0
fold1:  dd 0
fold2:  dd 0
fold3:  dd 0
x2:     dd 0
one2:   dd 0
t2b:    dd 0
tiny0:  dd 0
tiny1:  dd 0
outbuf: rd 32

align 16
nodes1:  rb NODECAP * EG_NODE_SIZE
hash1:   rd HASHCAP
best1:   rd NODECAP
cost1:   rd NODECAP
parent1: rd NODECAP
size1:   rd NODECAP

nodes2:  rb NODECAP * EG_NODE_SIZE
hash2:   rd HASHCAP
best2:   rd NODECAP
cost2:   rd NODECAP
parent2: rd NODECAP
size2:   rd NODECAP

nodes3:  rb 2 * EG_NODE_SIZE
hash3:   rd 4
best3:   rd 2
cost3:   rd 2
parent3: rd 2
size3:   rd 2

; Independent dictionary FST tests.

format ELF64
use64

include '../lib/text/dict_fst.inc'
extrn dict_fst_build
extrn dict_fst_find
extrn dict_fst_payload
extrn dict_fst_complete

NWORDS = 11

section '.text' executable
public _start
_start:
    cld
    lea rax, [payloads]
    mov [dict + D_PAYLOADS], rax
    mov dword [dict + D_PAYLOAD_CAP], 16
    lea rax, [nodes]
    mov [build + DB_NODES], rax
    mov dword [build + DB_NODE_CAP], 128
    lea rax, [tedges]
    mov [build + DB_TEDGES], rax
    mov dword [build + DB_TEDGE_CAP], 128
    lea rax, [class_of]
    mov [build + DB_CLASS], rax
    lea rax, [states]
    mov [build + DB_STATES], rax
    mov dword [build + DB_STATE_CAP], 128
    lea rax, [sedges]
    mov [build + DB_SEDGES], rax
    mov dword [build + DB_SEDGE_CAP], 128
    lea rax, [hash_slots]
    mov [build + DB_HASH], rax
    mov dword [build + DB_HASH_CAP], 512
    lea rax, [state_hash]
    mov [build + DB_STATE_HASH], rax
    lea rax, [cstack]
    mov [build + DB_STACK], rax
    mov dword [build + DB_STACK_CAP], 64

    lea rdi, [build]
    lea rsi, [words]
    mov edx, NWORDS
    lea rcx, [dict]
    call dict_fst_build
    test eax, eax
    jnz fail1
    cmp dword [dict + D_WORD_COUNT], NWORDS
    jne fail1
    cmp dword [dict + D_STATE_COUNT], 0
    je fail1

    ; Every word has its lexicographic rank and payload.
    xor r12d, r12d
.word_check:
    cmp r12d, NWORDS
    jae .missing_checks
    mov rax, r12
    shl rax, 4
    lea rbp, [words + rax]
    lea rdi, [dict]
    mov rsi, [rbp + DICT_WORD_PTR]
    mov edx, [rbp + DICT_WORD_LEN]
    call dict_fst_find
    cmp rax, r12
    jne fail2
    lea rdi, [dict]
    mov rsi, r12
    lea rdx, [tmp]
    call dict_fst_payload
    test eax, eax
    jnz fail2
    mov eax, [rbp + DICT_WORD_PAY]
    cmp [tmp], eax
    jne fail2
    cmp dword [payloads + r12*4], eax
    jne fail2
    inc r12d
    jmp .word_check

.missing_checks:
    lea rdi, [dict]
    lea rsi, [str_empty]
    xor edx, edx
    call dict_fst_find
    cmp rax, -1
    jne fail3
    lea rdi, [dict]
    lea rsi, [str_aa]
    mov edx, 2
    call dict_fst_find
    cmp rax, -1
    jne fail3
    lea rdi, [dict]
    lea rsi, [str_abcd]
    mov edx, 4
    call dict_fst_find
    cmp rax, -1
    jne fail3
    lea rdi, [dict]
    lea rsi, [str_z]
    mov edx, 1
    call dict_fst_find
    cmp rax, -1
    jne fail3

    ; Prefix completion.
    lea rdi, [dict]
    lea rsi, [pfx_ca]
    mov edx, 2
    lea rcx, [result]
    mov r8d, 8
    lea r9, [count]
    sub rsp, 16
    lea rax, [cstack]
    mov [rsp], rax
    mov qword [rsp + 8], 32
    call dict_fst_complete
    add rsp, 16
    cmp rax, -1
    je fail41
    cmp qword [count], 4
    jne fail42
    cmp dword [result + 0*4], 30
    jne fail43
    cmp dword [result + 1*4], 31
    jne fail43
    cmp dword [result + 2*4], 32
    jne fail43
    cmp dword [result + 3*4], 33
    jne fail43

    lea rdi, [dict]
    lea rsi, [pfx_do]
    mov edx, 2
    lea rcx, [result]
    mov r8d, 8
    lea r9, [count]
    sub rsp, 16
    lea rax, [cstack]
    mov [rsp], rax
    mov qword [rsp + 8], 32
    call dict_fst_complete
    add rsp, 16
    cmp rax, -1
    je fail4
    cmp qword [count], 2
    jne fail4
    cmp dword [result], 40
    jne fail4
    cmp dword [result + 4], 41
    jne fail4

    ; A terminal prefix is emitted before its descendants.
    lea rdi, [dict]
    lea rsi, [pfx_car]
    mov edx, 3
    lea rcx, [result]
    mov r8d, 8
    lea r9, [count]
    sub rsp, 16
    lea rax, [cstack]
    mov [rsp], rax
    mov qword [rsp + 8], 32
    call dict_fst_complete
    add rsp, 16
    cmp rax, -1
    je fail4
    cmp qword [count], 2
    jne fail4
    cmp dword [result], 30
    jne fail4
    cmp dword [result + 4], 31
    jne fail4

    ; Whole dictionary through the empty prefix.
    lea rdi, [dict]
    lea rsi, [str_empty]
    xor edx, edx
    lea rcx, [result]
    mov r8d, 16
    lea r9, [count]
    sub rsp, 16
    lea rax, [cstack]
    mov [rsp], rax
    mov qword [rsp + 8], 32
    call dict_fst_complete
    add rsp, 16
    cmp rax, -1
    je fail4
    cmp qword [count], NWORDS
    jne fail4
    xor ebx, ebx
.all:
    cmp ebx, NWORDS
    jae .not_found
    mov eax, [payloads + rbx*4]
    cmp eax, [result + rbx*4]
    jne fail4
    inc ebx
    jmp .all
.not_found:
    lea rdi, [dict]
    lea rsi, [pfx_zz]
    mov edx, 2
    lea rcx, [result]
    mov r8d, 8
    lea r9, [count]
    sub rsp, 16
    lea rax, [cstack]
    mov [rsp], rax
    mov qword [rsp + 8], 32
    call dict_fst_complete
    add rsp, 16
    cmp rax, -1
    je fail4
    cmp qword [count], 0
    jne fail4

    ; Capacity and stack limits.
    lea rdi, [dict]
    lea rsi, [pfx_ca]
    mov edx, 2
    lea rcx, [result]
    mov r8d, 3
    lea r9, [count]
    sub rsp, 16
    lea rax, [cstack]
    mov [rsp], rax
    mov qword [rsp + 8], 32
    call dict_fst_complete
    add rsp, 16
    cmp rax, -1
    jne fail5

    lea rdi, [dict]
    lea rsi, [str_empty]
    xor edx, edx
    lea rcx, [result]
    mov r8d, 16
    lea r9, [count]
    sub rsp, 16
    lea rax, [cstack]
    mov [rsp], rax
    mov qword [rsp + 8], 1
    call dict_fst_complete
    add rsp, 16
    cmp rax, -1
    jne fail5

    ; Unsorted and duplicate inputs.
    mov dword [build + DB_STATE_CAP], 128
    lea rdi, [build]
    lea rsi, [unsorted_words]
    mov edx, 2
    lea rcx, [dict]
    call dict_fst_build
    cmp eax, DICT_ESORTED
    jne fail6
    lea rdi, [build]
    lea rsi, [duplicate_words]
    mov edx, 2
    lea rcx, [dict]
    call dict_fst_build
    cmp eax, DICT_EDUP
    jne fail6

    ; Small state capacity.
    mov dword [build + DB_STATE_CAP], 1
    lea rdi, [build]
    lea rsi, [words]
    mov edx, NWORDS
    lea rcx, [dict]
    call dict_fst_build
    cmp eax, DICT_ECAP
    jne fail6
    mov dword [build + DB_STATE_CAP], 128

    ; Empty dictionary.
    lea rdi, [build]
    xor esi, esi
    xor edx, edx
    lea rcx, [dict]
    call dict_fst_build
    test eax, eax
    jnz fail7
    lea rdi, [dict]
    lea rsi, [str_empty]
    xor edx, edx
    call dict_fst_find
    cmp rax, -1
    jne fail7
    lea rdi, [dict]
    lea rsi, [str_empty]
    xor edx, edx
    lea rcx, [result]
    xor r8d, r8d
    lea r9, [count]
    sub rsp, 16
    lea rax, [cstack]
    mov [rsp], rax
    mov qword [rsp + 8], 32
    call dict_fst_complete
    add rsp, 16
    cmp rax, -1
    je fail7
    cmp qword [count], 0
    jne fail7

    ; Single empty word.
    lea rdi, [build]
    lea rsi, [empty_word]
    mov edx, 1
    lea rcx, [dict]
    call dict_fst_build
    test eax, eax
    jnz fail8
    lea rdi, [dict]
    lea rsi, [str_empty]
    xor edx, edx
    call dict_fst_find
    test rax, rax
    jnz fail8
    lea rdi, [dict]
    xor esi, esi
    lea rdx, [tmp]
    call dict_fst_payload
    test eax, eax
    jnz fail8
    cmp dword [tmp], 7
    jne fail8
    lea rdi, [dict]
    lea rsi, [str_empty]
    xor edx, edx
    lea rcx, [result]
    mov r8d, 1
    lea r9, [count]
    sub rsp, 16
    lea rax, [cstack]
    mov [rsp], rax
    mov qword [rsp + 8], 32
    call dict_fst_complete
    add rsp, 16
    cmp rax, -1
    je fail8
    cmp qword [count], 1
    jne fail8
    cmp dword [result], 7
    jne fail8

    xor edi, edi
    mov eax, 60
    syscall

fail1:  mov eax, 1
        jmp exit
fail2:  mov eax, 2
        jmp exit
fail3:  mov eax, 3
        jmp exit
fail4:  mov eax, 4
        jmp exit
fail41: mov eax, 41
        jmp exit
fail42: mov eax, 42
        jmp exit
fail43: mov eax, 43
        jmp exit
fail5:  mov eax, 5
        jmp exit
fail6:  mov eax, 6
        jmp exit
fail7:  mov eax, 7
        jmp exit
fail8:  mov eax, 8
        jmp exit
exit:
    mov edi, eax
    mov eax, 60
    syscall

section '.rodata'
str_empty: db 0
str_a: db 'a'
str_ab: db 'ab'
str_abc: db 'abc'
str_b: db 'b'
str_ba: db 'ba'
str_car: db 'car'
str_cart: db 'cart'
str_cat: db 'cat'
str_cats: db 'cats'
str_do: db 'do'
str_dog: db 'dog'
str_aa: db 'aa'
str_abcd: db 'abcd'
str_z: db 'z'
pfx_ca: db 'ca'
pfx_car: db 'car'
pfx_do: db 'do'
pfx_zz: db 'zz'

macro word p, l, pay {
    dq p
    dd l
    dd pay
}

section '.data' writeable
words:
    word str_a, 1, 10
    word str_ab, 2, 11
    word str_abc, 3, 12
    word str_b, 1, 20
    word str_ba, 2, 21
    word str_car, 3, 30
    word str_cart, 4, 31
    word str_cat, 3, 32
    word str_cats, 4, 33
    word str_do, 2, 40
    word str_dog, 3, 41
unsorted_words:
    word str_b, 1, 1
    word str_a, 1, 2
duplicate_words:
    word str_a, 1, 1
    word str_a, 1, 2
empty_word:
    word str_empty, 0, 7

build: rb DB_SIZE
dict: rb DICT_SIZE
payloads: rb 16*4
count: rq 1
tmp: rd 1

section '.bss' writeable align 16
nodes: rb 128*NODE_SIZE
tedges: rb 128*TRIE_EDGE_SIZE
class_of: rb 128*4
states: rb 128*STATE_SIZE
sedges: rb 128*STATE_EDGE_SIZE
hash_slots: rb 512*4
state_hash: rb 128*8
cstack: rb 64*8
result: rb 16*4

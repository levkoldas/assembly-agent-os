; Host benchmark for the packed STR R-tree.

format ELF64
use64

include '../lib/geometry/rtree_i32.inc'
extrn rtree_init
extrn rtree_point

N = 65536
M = 16
OUT_CAP = 64

section '.text' executable
public _start
_start:
    cld
    ; 256x256 grid of 10x10 rectangles on a 20-pixel pitch.
    xor ebx, ebx
.fill:
    cmp ebx, N
    jae .built
    mov rax, rbx
    xor edx, edx
    mov ecx, 256
    div rcx
    imul rax, rax, 20
    mov r8, rax                   ; y0
    mov rax, rdx
    imul rax, rax, 20
    mov r9, rax                   ; x0
    mov rax, rbx
    shl rax, 4
    lea rdi, [rects + rax]
    mov [rdi + RECT_X0], r9d
    mov [rdi + RECT_Y0], r8d
    lea rax, [r9 + 10]
    mov [rdi + RECT_X1], eax
    lea rax, [r8 + 10]
    mov [rdi + RECT_Y1], eax
    inc ebx
    jmp .fill
.built:
    ; Context.
    lea rax, [rects]
    mov [ctx + RT_RECTS], rax
    mov qword [ctx + RT_N], N
    mov qword [ctx + RT_M], M
    lea rax, [nodes]
    mov [ctx + RT_NODES], rax
    mov qword [ctx + RT_NODECAP], N
    lea rax, [children]
    mov [ctx + RT_CHILDREN], rax
    mov qword [ctx + RT_CHILDCAP], N*2
    lea rax, [entries_a]
    mov [ctx + RT_ENTRIES], rax
    lea rax, [entries_b]
    mov [ctx + RT_ENTRIES2], rax
    lea rax, [keys]
    mov [ctx + RT_KEYS], rax
    lea rax, [scratch]
    mov [ctx + RT_SCRATCH], rax
    lea rax, [qstack]
    mov [ctx + RT_STACK], rax
    mov qword [ctx + RT_STACKCAP], N

    lfence
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov r12, rax
    lea rdi, [ctx]
    call rtree_init
    test eax, eax
    jnz fail
    lfence
    rdtsc
    shl rdx, 32
    or rax, rdx
    sub rax, r12
    mov r13, rax

    lfence
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov r12, rax
    xor ebx, ebx
.query:
    cmp ebx, N
    jae .query_done
    mov rax, rbx
    xor edx, edx
    mov ecx, 256
    div rcx
    imul rax, rax, 20
    add rax, 5
    mov r8, rax                   ; y
    mov rax, rdx
    imul rax, rax, 20
    add rax, 5
    mov r9, rax                   ; x
    lea rdi, [ctx]
    mov esi, r9d
    mov edx, r8d
    lea rcx, [outbuf]
    mov r8d, OUT_CAP
    call rtree_point
    cmp rax, -1
    je fail
    test rax, rax
    jz fail
    inc ebx
    jmp .query
.query_done:
    lfence
    rdtsc
    shl rdx, 32
    or rax, rdx
    sub rax, r12

    mov rdi, r13
    push rax
    call print_u64
    pop rdi
    call print_u64
    xor edi, edi
    mov eax, 60
    syscall

print_u64:
    push rbx
    lea rbx, [hexbuf]
    mov rcx, 16
    mov rax, rdi
.digit:
    rol rax, 4
    mov rdx, rax
    and edx, 15
    mov dl, [hexdigits + rdx]
    mov [rbx], dl
    inc rbx
    dec rcx
    jnz .digit
    mov byte [rbx], 10
    inc rbx
    mov eax, 1
    mov edi, 1
    lea rsi, [hexbuf]
    mov rdx, rbx
    sub rdx, rsi
    syscall
    pop rbx
    ret

fail:
    mov edi, 1
    mov eax, 60
    syscall

section '.rodata'
hexdigits: db '0123456789abcdef'

section '.bss' writeable align 16
ctx: rb RT_SIZE
rects: rb N*16
nodes: rb N*32
children: rb N*2*4
entries_a: rb N*32
entries_b: rb N*32
keys: rb N*8
scratch: rb N*8
qstack: rb N*4
outbuf: rb OUT_CAP*4
hexbuf: rb 32

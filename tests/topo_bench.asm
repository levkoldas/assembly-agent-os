; Host benchmark for Kahn topological order and residual-cycle search.

format ELF64
use64

include '../lib/graph/topo_u32.inc'
extrn topo_u32

V       = 32768
EXTRA   = 4
ITERS   = 8
WORKSPACE_SIZE = 17 * V
EDGE_CAP = V * (1 + EXTRA)

section '.text' executable
public _start
_start:
    cld
    ; Degrees: one chain edge plus up to EXTRA forward edges per vertex.
    mov qword [off], 0
    xor ebx, ebx
.degree:
    cmp ebx, V
    jae .degree_done
    mov rax, [off + rbx*8]
    mov rcx, V
    sub rcx, rbx
    dec rcx                        ; available targets above u
    test rcx, rcx
    jz .store_off
    inc rax                        ; chain edge
    cmp rcx, EXTRA
    jbe .add_extra
    mov rcx, EXTRA
.add_extra:
    add rax, rcx
.store_off:
    mov [off + rbx*8 + 8], rax
    inc rbx
    jmp .degree
.degree_done:

    ; Fill targets in CSR order.
    xor ebx, ebx                   ; u
    xor r13, r13                   ; edge index
.fill_u:
    cmp ebx, V
    jae .fill_done
    mov rcx, V
    sub rcx, rbx
    dec rcx
    test rcx, rcx
    jz .next_u
    lea eax, [rbx + 1]
    mov [tgt + r13*4], eax
    inc r13
    mov r14, rcx                   ; available
    cmp r14, EXTRA
    jbe .extra_fill
    mov r14, EXTRA
.extra_fill:
    test r14, r14
    jz .next_u
    call random_u64
    xor edx, edx
    mov rcx, V
    sub rcx, rbx
    dec rcx
    div rcx
    lea eax, [rbx + 1]
    add eax, edx
    mov [tgt + r13*4], eax
    inc r13
    dec r14
    jmp .extra_fill
.next_u:
    inc ebx
    jmp .fill_u
.fill_done:

    ; One verified warm-up.
    call run_topo
    test eax, eax
    jnz fail
    call verify
    test eax, eax
    jnz fail

    lfence
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov r12, rax
    mov r15d, ITERS
.timed:
    call run_topo
    test eax, eax
    jnz fail
    dec r15d
    jnz .timed
    lfence
    rdtsc
    shl rdx, 32
    or rax, rdx
    sub rax, r12
    xor edx, edx
    mov ecx, ITERS
    div rcx
    mov rdi, rax
    call print_u64
    xor edi, edi
    mov eax, 60
    syscall

run_topo:
    mov qword [ctx + TOPO_V], V
    lea rax, [off]
    mov [ctx + TOPO_OFF], rax
    lea rax, [tgt]
    mov [ctx + TOPO_TGT], rax
    lea rax, [order]
    mov [ctx + TOPO_ORDER], rax
    mov qword [ctx + TOPO_ORDER_CAP], V
    lea rax, [work]
    mov [ctx + TOPO_WORK], rax
    mov qword [ctx + TOPO_WORKCAP], WORKSPACE_SIZE
    lea rax, [cycle]
    mov [ctx + TOPO_CYCLE], rax
    mov qword [ctx + TOPO_CYCLE_CAP], V
    lea rdi, [ctx]
    call topo_u32
    ret

verify:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    ; pos[vertex] = index in order.
    xor ebx, ebx
.init:
    cmp rbx, V
    jae .fill_pos
    mov dword [pos + rbx*4], -1
    inc rbx
    jmp .init
.fill_pos:
    xor ebx, ebx
.pos:
    cmp rbx, V
    jae .check_edges
    mov eax, [order + rbx*4]
    cmp rax, V
    jae .bad
    cmp dword [pos + rax*4], -1
    jne .bad
    mov [pos + rax*4], ebx
    inc rbx
    jmp .pos
.check_edges:
    xor ebx, ebx
.edge_u:
    cmp rbx, V
    jae .ok
    mov r12, [off + rbx*8]
    mov r13, [off + rbx*8 + 8]
.scan:
    cmp r12, r13
    jae .next
    mov edx, [tgt + r12*4]
    mov eax, [pos + rbx*4]
    cmp eax, [pos + rdx*4]
    jae .bad
    inc r12
    jmp .scan
.next:
    inc rbx
    jmp .edge_u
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
    pop rbp
    pop rbx
    ret

random_u64:
    mov rax, [seed]
    mov rdx, rax
    shl rdx, 13
    xor rax, rdx
    mov rdx, rax
    shr rdx, 7
    xor rax, rdx
    mov rdx, rax
    shl rdx, 17
    xor rax, rdx
    mov [seed], rax
    ret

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

section '.data' writeable
seed: dq 0x9e3779b97f4a7c15

section '.bss' writeable align 16
ctx: rb TOPO_SIZE
off: rb (V+1)*8
tgt: rb EDGE_CAP*4
order: rb V*4
cycle: rb V*4
pos: rb V*4
work: rb WORKSPACE_SIZE
hexbuf: rb 32

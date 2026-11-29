; host_arena.asm - vmap_alloc and bump-arena test doubles for host-linked
; guest objects (runtime/render.o in tests/render_bench*, tests/scene_test,
; tests/shape_render_test and tests/gfx_probe).
;
; vmap_alloc(rdi=pages) hands out page-aligned, zeroed pages from a static
; 96 MiB region and returns 0 once it is exhausted (no vmap_free: the render
; owner allocates once).  arena_init / arena_alloc / arena_reset follow
; runtime/mem.asm's contract: the record is the first 32 bytes of the region
; ({size, 0, next offset}), allocations are aligned (power of two up to
; 4096, 0 = 16) and fail with 0 past the size.
format ELF64
use64

public vmap_alloc
public arena_init
public arena_alloc
public arena_reset

HOST_VMAP_BYTES = 96 * 1024 * 1024
ARENA_HDR = 32

section '.text' executable
vmap_alloc:
    xor eax, eax
    test rdi, rdi
    jz .out
    mov rcx, rdi
    shl rcx, 12
    mov rdx, [host_vmap_used]
    lea r8, [rdx + rcx]
    cmp r8, HOST_VMAP_BYTES
    ja .out
    mov [host_vmap_used], r8
    lea rax, [host_vmap_region + rdx]
.out:
    ret

; rdi base, rsi size -> rax record
arena_init:
    xor eax, eax
    cmp rsi, ARENA_HDR
    cmovb rsi, rax
    mov [rdi + 0], rsi
    mov qword [rdi + 8], 0
    mov qword [rdi + 16], ARENA_HDR
    mov rax, rdi
    ret

; rdi arena, rsi bytes, rdx align -> rax block or 0
arena_alloc:
    test rdx, rdx
    jnz .align
    mov edx, 16
.align:
    cmp rdx, 4096
    ja .fail
    lea rax, [rdx - 1]
    test rax, rdx
    jnz .fail
    mov rax, [rdi + 16]
    add rax, rdx
    dec rax
    neg rdx
    and rax, rdx                    ; aligned offset
    mov rcx, rax
    add rcx, rsi
    jc .fail
    cmp rcx, [rdi + 0]
    ja .fail
    mov [rdi + 16], rcx
    add rax, rdi
    ret
.fail:
    xor eax, eax
    ret

arena_reset:
    mov qword [rdi + 16], ARENA_HDR
    ret

section '.bss' writeable align 4096
host_vmap_used:   rq 512
host_vmap_region: rb HOST_VMAP_BYTES

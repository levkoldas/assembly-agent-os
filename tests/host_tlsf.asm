; host_tlsf.asm - TLSF test double for host-linked guest objects that call
; tlsf_alloc/tlsf_free (runtime/glyph_cache.o in tests/gfx_probe, the AV1
; and AV2 work areas of apps/media_cmds.o / apps/media_av2.o in
; tests/media_cmds_test).
;
; A bump allocator over a static 64 MiB arena with the guest contract's
; 16-byte alignment and zero-request refusal.  It records every call
; (host_tlsf_allocs, host_tlsf_frees, host_tlsf_live) so a probe can assert
; that storage is released, and returns 0 once the arena is exhausted or
; while host_tlsf_fail is nonzero, so failure propagation is testable.
; Individual freed blocks are not reused; when the last live block is freed
; the whole arena is free again, so the blocks live at one time must fit.
format ELF64
use64

public tlsf_alloc
public tlsf_free
public host_tlsf_allocs
public host_tlsf_frees
public host_tlsf_live
public host_tlsf_fail

HOST_TLSF_ARENA = 64 * 1024 * 1024

section '.text' executable
; rdi=bytes -> rax 16-byte aligned block or 0
tlsf_alloc:
    inc qword [host_tlsf_allocs]
    xor eax, eax
    test rdi, rdi
    jz .out
    cmp dword [host_tlsf_fail], 0
    jne .out
    lea rcx, [rdi + 15]
    and rcx, -16
    mov rdx, [host_tlsf_used]
    lea r8, [rdx + rcx]
    cmp r8, HOST_TLSF_ARENA
    ja .out
    mov [host_tlsf_used], r8
    lea rax, [host_tlsf_arena + rdx]
    inc qword [host_tlsf_live]
.out:
    ret

; rdi=block or 0
tlsf_free:
    test rdi, rdi
    jz .out
    inc qword [host_tlsf_frees]
    dec qword [host_tlsf_live]
    jnz .out
    mov qword [host_tlsf_used], 0
.out:
    ret

section '.bss' writeable align 16
host_tlsf_allocs: rq 1
host_tlsf_frees:  rq 1
host_tlsf_live:   rq 1
host_tlsf_used:   rq 1
host_tlsf_fail:   rd 1
align 16
host_tlsf_arena:  rb HOST_TLSF_ARENA

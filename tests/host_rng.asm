; host_rng.asm - rng_bytes test double for host-linked guest objects
; (runtime/render.o's shaped-run cache key in tests/gfx_probe,
; tests/shape_render_test and tests/render_bench*).
;
; Deterministic: fills the buffer with bytes i * 0x9D + 0x3B (i = offset)
; and succeeds, matching the guest contract rdi buffer, rsi length -> eax 0.
format ELF64
use64

public rng_bytes

section '.text' executable
rng_bytes:
    xor ecx, ecx
.fill:
    cmp rcx, rsi
    jae .done
    imul eax, ecx, 0x9D
    add eax, 0x3B
    mov [rdi + rcx], al
    inc rcx
    jmp .fill
.done:
    xor eax, eax
    ret

format ELF64
use64
include 'layouts.inc'
include 'layouts.inc'
extrn span_sum_u32
public app_a_sum

section '.text' executable
app_a_sum:
    lea rdi, [span]
    jmp span_sum_u32

section '.rodata' align 8
values dd 1, 2, 3, 4
align 8
span dq values, 4
assert $ - span = SPAN_U32_SIZE
assert (span - $$) mod SPAN_U32_ALIGN = 0

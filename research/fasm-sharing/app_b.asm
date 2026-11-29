format ELF64
use64
include 'layouts.inc'
extrn span_sum_u32
extrn span_sum_u64
public app_b_sum_u32
public app_b_sum_u64

section '.text' executable
app_b_sum_u32:
    lea rdi, [small_span]
    jmp span_sum_u32
app_b_sum_u64:
    lea rdi, [wide_span]
    jmp span_sum_u64

section '.rodata' align 8
small_values dd 7, 8
small_span dq small_values, 2
assert $ - small_span = SPAN_U32_SIZE
wide_values dq 100000000h, 2, 3
wide_span dq wide_values, 3
assert $ - wide_span = SPAN_U64_SIZE
assert (wide_span - $$) mod SPAN_U64_ALIGN = 0

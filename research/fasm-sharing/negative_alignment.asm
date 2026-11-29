format ELF64
include 'layouts.inc'
section '.data' writeable align 8
db 0
bad dq 0, 0
assert (bad - $$) mod SPAN_U32_ALIGN = 0

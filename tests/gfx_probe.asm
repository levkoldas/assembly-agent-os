; Host probe for the maintained image and raster self-tests.  This executes
; the actual guest objects through Linux write/exit syscalls; it is not linked
; into the operating system.
format ELF64
use64
include 'graphics.inc'
include '../lib/graphics/font.inc'
public _start
extrn image_self_test
extrn raster_self_test
extrn render_self_test
extrn path_self_test
extrn font_work_init
extrn font_self_test_work
public cpu_count

section '.text' executable
_start:
    cld
    call image_self_test
    mov [results], eax
    call image_self_test
    mov [results + 4], eax
    call raster_self_test
    mov [results + 8], eax
    call render_self_test
    mov [results + 12], eax
    call path_self_test
    mov [results + 16], eax
    lea rdi, [probe_font_work]
    mov esi, FONT_WORK_SIZE
    call font_work_init
    test eax, eax
    jnz .font_done
    lea rdi, [probe_font_work]
    call font_self_test_work
.font_done:
    mov [results + 20], eax
    mov eax, 1
    mov edi, 1
    lea rsi, [results]
    mov edx, 24
    syscall
    cmp eax, 24
    jne .io
    mov eax, [results]
    or eax, [results + 4]
    or eax, [results + 8]
    or eax, [results + 12]
    or eax, [results + 16]
    or eax, [results + 20]
    jnz .test_fail
    mov eax, 60
    xor edi, edi
    syscall
.test_fail:
    mov eax, 60
    mov edi, 1
    syscall
.io:
    mov eax, 60
    mov edi, 2
    syscall

section '.data' writeable
results: rd 6
cpu_count: dd 1                     ; render_self_test's participants

section '.bss' writeable align 16
probe_font_work: rb FONT_WORK_SIZE

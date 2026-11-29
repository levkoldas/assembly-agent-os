; Independent HTTP byte-range parser tests.
format ELF64
use64
include '../lib/web/http.inc'
extrn http_range_parse

section '.text' executable
public _start
_start:
    cld
    lea rdi, [range1]
    mov esi, range1_len
    mov edx, 1000
    call run_ok
    cmp qword [start], 0
    jne fail1
    cmp qword [range_end], 499
    jne fail1

    lea rdi, [range2]
    mov esi, range2_len
    mov edx, 1000
    call run_ok
    cmp qword [start], 500
    jne fail2
    cmp qword [range_end], 999
    jne fail2

    lea rdi, [range3]
    mov esi, range3_len
    mov edx, 1000
    call run_ok
    cmp qword [start], 900
    jne fail3
    cmp qword [range_end], 999
    jne fail3

    ; End past representation is clamped.
    lea rdi, [range4]
    mov esi, range4_len
    mov edx, 1000
    call run_ok
    cmp qword [start], 0
    jne fail4
    cmp qword [range_end], 999
    jne fail4

    ; Suffix larger than representation selects the whole thing.
    lea rdi, [range5]
    mov esi, range5_len
    mov edx, 1000
    call run_ok
    cmp qword [start], 0
    jne fail5
    cmp qword [range_end], 999
    jne fail5

    ; Unsatisfiable and malformed forms.
    lea rdi, [range6]
    mov esi, range6_len
    mov edx, 1000
    call run_err
    cmp eax, HTTP_ERANGE
    jne fail6
    lea rdi, [range7]
    mov esi, range7_len
    mov edx, 1000
    call run_err
    cmp eax, HTTP_EMALFORMED
    jne fail7
    lea rdi, [range8]
    mov esi, range8_len
    mov edx, 1000
    call run_err
    cmp eax, HTTP_EMALFORMED
    jne fail8
    lea rdi, [range9]
    mov esi, range9_len
    mov edx, 1000
    call run_err
    cmp eax, HTTP_EMALFORMED
    jne fail9

    xor edi, edi
    mov eax, 60
    syscall

run_ok:
    sub rsp, 8
    lea rcx, [start]
    lea r8, [range_end]
    call http_range_parse
    add rsp, 8
    test eax, eax
    jnz fail0
    ret
run_err:
    sub rsp, 8
    lea rcx, [start]
    lea r8, [range_end]
    call http_range_parse
    add rsp, 8
    ret

fail0:
    mov edi, 10
    jmp report
fail1:
    mov edi, 1
    jmp report
fail2:
    mov edi, 2
    jmp report
fail3:
    mov edi, 3
    jmp report
fail4:
    mov edi, 4
    jmp report
fail5:
    mov edi, 5
    jmp report
fail6:
    mov edi, 6
    jmp report
fail7:
    mov edi, 7
    jmp report
fail8:
    mov edi, 8
    jmp report
fail9:
    mov edi, 9
report:
    mov eax, 60
    syscall

section '.rodata'
range1: db 'bytes=0-499'
range1_len = $ - range1
range2: db 'bytes=500-'
range2_len = $ - range2
range3: db 'bytes=-100'
range3_len = $ - range3
range4: db 'bytes=0-2000'
range4_len = $ - range4
range5: db 'bytes=-5000'
range5_len = $ - range5
range6: db 'bytes=1000-'
range6_len = $ - range6
range7: db 'bytes=5-2'
range7_len = $ - range7
range8: db 'bytes=0-1,4-5'
range8_len = $ - range8
range9: db 'items=0-1'
range9_len = $ - range9

section '.bss' writeable align 8
start: rq 1
range_end: rq 1

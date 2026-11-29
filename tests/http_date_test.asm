; Independent IMF-fixdate formatting and parsing tests.

format ELF64
use64

include '../lib/web/http_date.inc'
extrn http_date_format
extrn http_date_parse

section '.text' executable
public _start
_start:
    cld

    mov rdx, 784111777
    lea rsi, [d_1994]
    mov ecx, d_1994_len
    call check_format
    test eax, eax
    jnz fail1
    xor edx, edx
    lea rsi, [d_1970]
    mov ecx, d_1970_len
    call check_format
    test eax, eax
    jnz fail1
    mov rdx, 951782400
    lea rsi, [d_2000]
    mov ecx, d_2000_len
    call check_format
    test eax, eax
    jnz fail1
    mov rdx, 253402300799
    lea rsi, [d_9999]
    mov ecx, d_9999_len
    call check_format
    test eax, eax
    jnz fail1

    ; Parsing known dates.
    lea rdi, [d_1994]
    mov esi, d_1994_len
    mov rdx, 784111777
    call check_parse
    test eax, eax
    jnz fail2
    lea rdi, [d_1970]
    mov esi, d_1970_len
    xor edx, edx
    call check_parse
    test eax, eax
    jnz fail2
    lea rdi, [d_2000]
    mov esi, d_2000_len
    mov rdx, 951782400
    call check_parse
    test eax, eax
    jnz fail2
    lea rdi, [d_9999]
    mov esi, d_9999_len
    mov rdx, 253402300799
    call check_parse
    test eax, eax
    jnz fail2
    lea rdi, [d_rfc850]
    mov esi, d_rfc850_len
    mov rdx, 784111777
    call check_parse
    test eax, eax
    jnz fail2
    lea rdi, [d_rfc850_2000]
    mov esi, d_rfc850_2000_len
    mov rdx, 951782400
    call check_parse
    test eax, eax
    jnz fail2
    lea rdi, [d_asctime]
    mov esi, d_asctime_len
    mov rdx, 784111777
    call check_parse
    test eax, eax
    jnz fail2
    lea rdi, [d_asctime_2000]
    mov esi, d_asctime_2000_len
    mov rdx, 951782400
    call check_parse
    test eax, eax
    jnz fail2

    ; Round-trip representative epochs.
    xor ebx, ebx
.roundtrip:
    cmp ebx, values_count
    jae .invalid
    mov rdx, [values + rbx*8]
    lea rdi, [buf]
    mov esi, 64
    call http_date_format
    cmp rax, HTTP_DATE_LEN
    jne fail3
    lea rdi, [buf]
    mov rsi, rax
    call http_date_parse
    cmp rax, [values + rbx*8]
    jne fail3
    inc ebx
    jmp .roundtrip

.invalid:
    lea rdi, [bad_day]
    mov esi, HTTP_DATE_LEN
    call http_date_parse
    cmp rax, -1
    jne fail4
    lea rdi, [bad_feb]
    mov esi, HTTP_DATE_LEN
    call http_date_parse
    cmp rax, -1
    jne fail4
    lea rdi, [bad_month]
    mov esi, HTTP_DATE_LEN
    call http_date_parse
    cmp rax, -1
    jne fail4
    lea rdi, [bad_year]
    mov esi, HTTP_DATE_LEN
    call http_date_parse
    cmp rax, -1
    jne fail4
    lea rdi, [bad_len]
    mov esi, HTTP_DATE_LEN - 1
    call http_date_parse
    cmp rax, -1
    jne fail4
    lea rdi, [bad_rfc_day]
    mov esi, bad_rfc_day_len
    call http_date_parse
    cmp rax, -1
    jne fail4
    lea rdi, [bad_asctime]
    mov esi, bad_asctime_len
    call http_date_parse
    cmp rax, -1
    jne fail4
    lea rdi, [buf]
    mov esi, HTTP_DATE_LEN - 1
    xor edx, edx
    call http_date_format
    cmp rax, -1
    jne fail4

    xor edi, edi
    mov eax, 60
    syscall

; rdx=unix, rsi=expected, ecx=length. eax=0 pass/1 fail.
check_format:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rsi
    mov r12, rcx
    lea rdi, [buf]
    mov esi, 64
    call http_date_format
    cmp rax, r12
    jne .bad
    lea rdi, [buf]
    mov rsi, rbx
    mov rcx, rax
    repe cmpsb
    jne .bad
    xor eax, eax
    add rsp, 8
    pop r12
    pop rbx
    ret
.bad:
    mov eax, 1
    add rsp, 8
    pop r12
    pop rbx
    ret

; rdi=str, rsi=len, rdx=expected. eax=0 pass/1 fail.
check_parse:
    push rbx
    mov rbx, rdx
    call http_date_parse
    cmp rax, rbx
    jne .bad
    xor eax, eax
    pop rbx
    ret
.bad:
    mov eax, 1
    pop rbx
    ret

fail1:  mov eax, 1
        jmp exit
fail2:  mov eax, 2
        jmp exit
fail3:  mov eax, 3
        jmp exit
fail4:  mov eax, 4
        jmp exit
exit:
    mov edi, eax
    mov eax, 60
    syscall

section '.rodata'
d_1970: db 'Thu, 01 Jan 1970 00:00:00 GMT'
d_1970_len = $ - d_1970
d_1994: db 'Sun, 06 Nov 1994 08:49:37 GMT'
d_1994_len = $ - d_1994
d_2000: db 'Tue, 29 Feb 2000 00:00:00 GMT'
d_2000_len = $ - d_2000
d_9999: db 'Fri, 31 Dec 9999 23:59:59 GMT'
d_9999_len = $ - d_9999
d_rfc850: db 'Sunday, 06-Nov-94 08:49:37 GMT'
d_rfc850_len = $ - d_rfc850
d_rfc850_2000: db 'Tuesday, 29-Feb-00 00:00:00 GMT'
d_rfc850_2000_len = $ - d_rfc850_2000
d_asctime: db 'Sun Nov  6 08:49:37 1994'
d_asctime_len = $ - d_asctime
d_asctime_2000: db 'Tue Feb 29 00:00:00 2000'
d_asctime_2000_len = $ - d_asctime_2000
bad_day: db 'Sun, 32 Nov 1994 08:49:37 GMT'
bad_feb: db 'Tue, 30 Feb 2000 00:00:00 GMT'
bad_month: db 'Sun, 06 Foo 1994 08:49:37 GMT'
bad_year: db 'Sun, 06 Nov 1969 08:49:37 GMT'
bad_len: db 'Sun, 06 Nov 1994 08:49:37 GM'
bad_rfc_day: db 'Sunday, 32-Nov-94 08:49:37 GMT'
bad_rfc_day_len = $ - bad_rfc_day
bad_asctime: db 'Tue Feb 30 00:00:00 2000'
bad_asctime_len = $ - bad_asctime
values: dq 0, 1, 86399, 86400, 784111777, 951782400, 2147483647, 253402300799
values_count = ($ - values) / 8

section '.bss' writeable align 16
buf: rb 64

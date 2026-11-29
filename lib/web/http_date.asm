; http_date.asm - IMF-fixdate formatting and parsing.

format ELF64
use64

include 'http_date.inc'

public http_date_format
public http_date_parse

L_DAYS  = 0
L_SECS  = 8
L_Y     = 16
L_M     = 24
L_D     = 32
L_H     = 40
L_MIN   = 48
L_SEC   = 56
L_TMP   = 64
L_LOCAL = 88

section '.text' executable

; rdi=ptr, eax=0..99.  Writes two decimal digits.
date_two:
    xor edx, edx
    mov ecx, 10
    div ecx
    add al, '0'
    add dl, '0'
    mov [rdi], al
    mov [rdi + 1], dl
    ret

http_date_format:
    test rdi, rdi
    jz .bad
    cmp rsi, HTTP_DATE_LEN
    jb .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, L_LOCAL
    mov rbx, rdi
    mov r12, rdx
    mov rax, r12
    xor edx, edx
    mov rcx, 86400
    div rcx
    mov [rsp + L_DAYS], rax
    mov [rsp + L_SECS], rdx

    ; Civil date from days since 1970-01-01 (Howard Hinnant's algorithm).
    add rax, 719468
    xor edx, edx
    mov rcx, 146097
    div rcx
    mov r8, rax                    ; era
    mov r9, rdx                    ; day of era
    mov rax, r9
    xor edx, edx
    mov rcx, 1460
    div rcx
    mov r10, rax
    mov rax, r9
    xor edx, edx
    mov rcx, 36524
    div rcx
    mov r11, rax
    mov rax, r9
    xor edx, edx
    mov rcx, 146096
    div rcx
    mov rdx, rax
    mov rax, r9
    sub rax, r10
    add rax, r11
    sub rax, rdx
    xor edx, edx
    mov rcx, 365
    div rcx
    mov r11, rax                   ; year of era
    mov rax, r8
    imul rax, 400
    add rax, r11
    mov [rsp + L_Y], rax
    mov rcx, 9999
    cmp rax, rcx
    ja .bad_fmt
    mov r10, r11
    imul r10, 365
    mov rax, r11
    shr rax, 2
    add r10, rax
    mov rax, r11
    xor edx, edx
    mov rcx, 100
    div rcx
    sub r10, rax
    mov rax, r9
    sub rax, r10                   ; day of year
    mov r9, rax
    imul rax, 5
    add rax, 2
    xor edx, edx
    mov rcx, 153
    div rcx
    mov r10, rax                   ; month phase
    imul rax, r10, 153
    add rax, 2
    xor edx, edx
    mov rcx, 5
    div rcx
    mov r11, r9
    sub r11, rax
    inc r11
    mov [rsp + L_D], r11
    mov rax, r10
    cmp rax, 10
    jb .month_early
    sub rax, 9
    jmp .month_store
.month_early:
    add rax, 3
.month_store:
    mov [rsp + L_M], rax
    cmp rax, 2
    ja .year_done
    inc qword [rsp + L_Y]
.year_done:

    ; Weekday.
    mov rax, [rsp + L_DAYS]
    add rax, 4
    xor edx, edx
    mov rcx, 7
    div rcx
    mov r13, rdx                   ; weekday

    ; "Www, DD Mon YYYY HH:MM:SS GMT"
    lea rax, [weekday_names]
    lea rax, [rax + r13*4]
    mov edx, [rax]
    mov [rbx], edx
    mov byte [rbx + 3], ','
    mov byte [rbx + 4], ' '
    mov eax, [rsp + L_D]
    lea rdi, [rbx + 5]
    call date_two
    mov byte [rbx + 7], ' '
    mov rax, [rsp + L_M]
    dec rax
    lea rax, [month_names + rax*4]
    mov edx, [rax]
    mov [rbx + 8], edx
    mov byte [rbx + 11], ' '
    mov rax, [rsp + L_Y]
    mov rcx, 100
    xor edx, edx
    div rcx
    mov r13, rdx
    lea rdi, [rbx + 12]
    call date_two
    mov eax, r13d
    lea rdi, [rbx + 14]
    call date_two
    mov byte [rbx + 16], ' '
    mov rax, [rsp + L_SECS]
    xor edx, edx
    mov rcx, 3600
    div rcx
    mov r13, rax                   ; hour
    mov rax, rdx
    xor edx, edx
    mov rcx, 60
    div rcx
    mov r14, rax                   ; minute
    mov r15, rdx                   ; second
    mov eax, r13d
    lea rdi, [rbx + 17]
    call date_two
    mov byte [rbx + 19], ':'
    mov eax, r14d
    lea rdi, [rbx + 20]
    call date_two
    mov byte [rbx + 22], ':'
    mov eax, r15d
    lea rdi, [rbx + 23]
    call date_two
    mov byte [rbx + 25], ' '
    mov word [rbx + 26], 'GM'
    mov byte [rbx + 28], 'T'
    mov rax, HTTP_DATE_LEN
    jmp .out
.bad:
    mov rax, -1
    ret
.bad_fmt:
    mov rax, -1
    jmp .out
.out:
    add rsp, L_LOCAL
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rdi=ptr -> eax 0..99 or -1.
date_parse_two:
    movzx eax, byte [rdi]
    sub eax, '0'
    cmp eax, 9
    ja .bad
    movzx edx, byte [rdi + 1]
    sub edx, '0'
    cmp edx, 9
    ja .bad
    imul eax, eax, 10
    add eax, edx
    ret
.bad:
    mov eax, -1
    ret

; Public entry: accepts IMF-fixdate, RFC 850 and ANSI C asctime.
; Legacy forms are normalized to a stack-local IMF-fixdate.
http_date_parse:
    test rdi, rdi
    jz .bad
    cmp rsi, HTTP_DATE_LEN
    jne .legacy
    cmp byte [rdi + 3], ','
    jne .legacy
    cmp byte [rdi + 4], ' '
    jne .legacy
    jmp date_parse_imf
.legacy:
    cmp rsi, 24
    je .asctime
    cmp rsi, 30
    jb .bad
    cmp rsi, 33
    ja .bad
    xor ecx, ecx
.find_comma:
    cmp rcx, rsi
    jae .bad
    cmp byte [rdi + rcx], ','
    je .rfc
    inc rcx
    jmp .find_comma
.rfc:
    lea rax, [rcx + 24]
    cmp rax, rsi
    jne .bad
    lea rdx, [rdi + rcx + 2]
    cmp byte [rdx + 2], '-'
    jne .bad
    cmp byte [rdx + 6], '-'
    jne .bad
    sub rsp, 40
    mov byte [rsp + 0], 'S'
    mov byte [rsp + 1], 'u'
    mov byte [rsp + 2], 'n'
    mov byte [rsp + 3], ','
    mov byte [rsp + 4], ' '
    mov al, [rdx + 0]
    mov [rsp + 5], al
    mov al, [rdx + 1]
    mov [rsp + 6], al
    mov byte [rsp + 7], ' '
    mov al, [rdx + 3]
    mov [rsp + 8], al
    mov al, [rdx + 4]
    mov [rsp + 9], al
    mov al, [rdx + 5]
    mov [rsp + 10], al
    mov byte [rsp + 11], ' '
    mov al, [rdx + 7]
    sub al, '0'
    cmp al, 9
    ja .bad_pop
    cmp al, 7
    jae .year19
    mov byte [rsp + 12], '2'
    mov byte [rsp + 13], '0'
    jmp .year_done
.year19:
    mov byte [rsp + 12], '1'
    mov byte [rsp + 13], '9'
.year_done:
    mov al, [rdx + 7]
    mov [rsp + 14], al
    mov al, [rdx + 8]
    mov [rsp + 15], al
    mov byte [rsp + 16], ' '
    mov al, [rdx + 10]
    mov [rsp + 17], al
    mov al, [rdx + 11]
    mov [rsp + 18], al
    mov al, [rdx + 12]
    mov [rsp + 19], al
    mov al, [rdx + 13]
    mov [rsp + 20], al
    mov al, [rdx + 14]
    mov [rsp + 21], al
    mov al, [rdx + 15]
    mov [rsp + 22], al
    mov al, [rdx + 16]
    mov [rsp + 23], al
    mov al, [rdx + 17]
    mov [rsp + 24], al
    mov byte [rsp + 25], ' '
    mov byte [rsp + 26], 'G'
    mov byte [rsp + 27], 'M'
    mov byte [rsp + 28], 'T'
    lea rdi, [rsp]
    mov esi, HTTP_DATE_LEN
    call date_parse_imf
    add rsp, 40
    ret
.bad_pop:
    mov rax, -1
    add rsp, 40
    ret
.asctime:
    cmp byte [rdi + 3], ' '
    jne .bad
    cmp byte [rdi + 7], ' '
    jne .bad
    cmp byte [rdi + 10], ' '
    jne .bad
    cmp byte [rdi + 19], ' '
    jne .bad
    sub rsp, 40
    mov byte [rsp + 0], 'S'
    mov byte [rsp + 1], 'u'
    mov byte [rsp + 2], 'n'
    mov byte [rsp + 3], ','
    mov byte [rsp + 4], ' '
    mov al, [rdi + 8]
    cmp al, ' '
    jne .day_ready
    mov al, '0'
.day_ready:
    mov [rsp + 5], al
    mov al, [rdi + 9]
    mov [rsp + 6], al
    mov byte [rsp + 7], ' '
    mov al, [rdi + 4]
    mov [rsp + 8], al
    mov al, [rdi + 5]
    mov [rsp + 9], al
    mov al, [rdi + 6]
    mov [rsp + 10], al
    mov byte [rsp + 11], ' '
    mov al, [rdi + 20]
    mov [rsp + 12], al
    mov al, [rdi + 21]
    mov [rsp + 13], al
    mov al, [rdi + 22]
    mov [rsp + 14], al
    mov al, [rdi + 23]
    mov [rsp + 15], al
    mov byte [rsp + 16], ' '
    mov al, [rdi + 11]
    mov [rsp + 17], al
    mov al, [rdi + 12]
    mov [rsp + 18], al
    mov al, [rdi + 13]
    mov [rsp + 19], al
    mov al, [rdi + 14]
    mov [rsp + 20], al
    mov al, [rdi + 15]
    mov [rsp + 21], al
    mov al, [rdi + 16]
    mov [rsp + 22], al
    mov al, [rdi + 17]
    mov [rsp + 23], al
    mov al, [rdi + 18]
    mov [rsp + 24], al
    mov byte [rsp + 25], ' '
    mov byte [rsp + 26], 'G'
    mov byte [rsp + 27], 'M'
    mov byte [rsp + 28], 'T'
    lea rdi, [rsp]
    mov esi, HTTP_DATE_LEN
    call date_parse_imf
    add rsp, 40
    ret
.bad:
    mov rax, -1
    ret

date_parse_imf:
    test rdi, rdi
    jz .bad
    cmp rsi, HTTP_DATE_LEN
    jne .bad
    cmp byte [rdi + 3], ','
    jne .bad
    cmp byte [rdi + 4], ' '
    jne .bad
    cmp byte [rdi + 7], ' '
    jne .bad
    cmp byte [rdi + 11], ' '
    jne .bad
    cmp byte [rdi + 16], ' '
    jne .bad
    cmp byte [rdi + 19], ':'
    jne .bad
    cmp byte [rdi + 22], ':'
    jne .bad
    cmp byte [rdi + 25], ' '
    jne .bad
    cmp byte [rdi + 26], 'G'
    jne .bad
    cmp byte [rdi + 27], 'M'
    jne .bad
    cmp byte [rdi + 28], 'T'
    jne .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, L_LOCAL
    mov rbx, rdi

    lea rdi, [rbx + 5]
    call date_parse_two
    cmp eax, -1
    je .bad_pop
    mov [rsp + L_D], rax
    lea rdi, [rbx + 17]
    call date_parse_two
    cmp eax, -1
    je .bad_pop
    mov [rsp + L_H], rax
    lea rdi, [rbx + 20]
    call date_parse_two
    cmp eax, -1
    je .bad_pop
    mov [rsp + L_MIN], rax
    lea rdi, [rbx + 23]
    call date_parse_two
    cmp eax, -1
    je .bad_pop
    mov [rsp + L_SEC], rax

    ; Four-digit year.
    lea rdi, [rbx + 12]
    call date_parse_two
    cmp eax, -1
    je .bad_pop
    mov r13d, eax
    lea rdi, [rbx + 14]
    call date_parse_two
    cmp eax, -1
    je .bad_pop
    imul r13d, r13d, 100
    add r13d, eax
    cmp r13d, 1970
    jb .bad_pop
    cmp r13d, 9999
    ja .bad_pop
    mov [rsp + L_Y], r13

    ; Month name.
    xor r14d, r14d
.month_loop:
    cmp r14d, 12
    jae .bad_pop
    lea rax, [month_names + r14*4]
    mov cl, [rbx + 8]
    cmp cl, [rax]
    jne .month_next
    mov cl, [rbx + 9]
    cmp cl, [rax + 1]
    jne .month_next
    mov cl, [rbx + 10]
    cmp cl, [rax + 2]
    je .month_found
.month_next:
    inc r14d
    jmp .month_loop
.month_found:
    inc r14d
    mov [rsp + L_M], r14

    ; Range and calendar-day checks.
    mov rax, [rsp + L_D]
    test rax, rax
    jz .bad_pop
    cmp rax, 31
    ja .bad_pop
    mov rax, [rsp + L_H]
    cmp rax, 23
    ja .bad_pop
    mov rax, [rsp + L_MIN]
    cmp rax, 59
    ja .bad_pop
    mov rax, [rsp + L_SEC]
    cmp rax, 60
    ja .bad_pop
    lea rax, [month_days]
    mov rcx, [rsp + L_M]
    dec rcx
    movzx r15d, byte [rax + rcx]
    cmp rcx, 1
    jne .day_limit
    mov rax, [rsp + L_Y]
    test rax, 3
    jnz .day_limit
    xor edx, edx
    mov rcx, 100
    div rcx
    test rdx, rdx
    jnz .leap
    mov rax, [rsp + L_Y]
    xor edx, edx
    mov rcx, 400
    div rcx
    test rdx, rdx
    jnz .day_limit
.leap:
    inc r15d
.day_limit:
    cmp [rsp + L_D], r15
    ja .bad_pop

    ; Civil days and seconds.
    mov rax, [rsp + L_Y]
    mov rcx, [rsp + L_M]
    cmp rcx, 2
    ja .year_ready
    dec rax
.year_ready:
    xor edx, edx
    mov rcx, 400
    div rcx
    mov r14, rax                   ; era
    mov r15, rdx                   ; year of era
    mov rax, [rsp + L_M]
    cmp rax, 2
    jbe .mp_early
    sub rax, 3
    jmp .mp_ready
.mp_early:
    add rax, 9
.mp_ready:
    imul rax, rax, 153
    add rax, 2
    xor edx, edx
    mov rcx, 5
    div rcx
    add rax, [rsp + L_D]
    dec rax
    mov rbp, rax                   ; day of year
    mov rax, r15
    xor edx, edx
    mov rcx, 100
    div rcx
    mov r11, rax                   ; yoe/100
    mov rax, r15
    imul rax, rax, 365
    mov rcx, r15
    shr rcx, 2
    add rax, rcx
    sub rax, r11
    add rax, rbp
    mov rcx, r14
    imul rcx, rcx, 146097
    add rax, rcx
    sub rax, 719468
    mov rcx, 86400
    mul rcx
    mov r13, rax
    mov rax, [rsp + L_H]
    imul rax, rax, 3600
    add r13, rax
    mov rax, [rsp + L_MIN]
    imul rax, rax, 60
    add r13, rax
    add r13, [rsp + L_SEC]
    mov rax, r13
    jmp .out
.bad_pop:
    mov rax, -1
.out:
    add rsp, L_LOCAL
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad:
    mov rax, -1
    ret

section '.rodata'
weekday_names: db 'Sun',0,'Mon',0,'Tue',0,'Wed',0,'Thu',0,'Fri',0,'Sat',0
month_names:   db 'Jan',0,'Feb',0,'Mar',0,'Apr',0,'May',0,'Jun',0,'Jul',0,'Aug',0,'Sep',0,'Oct',0,'Nov',0,'Dec',0
month_days:    db 31,28,31,30,31,30,31,31,30,31,30,31


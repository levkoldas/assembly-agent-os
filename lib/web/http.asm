; http.asm - HTTP/1.x response-head parsing and chunked decoding.
;
; Pure library: all output spans point into the caller's input; no allocation.

format ELF64
use64

include 'http.inc'

public http_response_parse
public http_parse_headers
public http_header_find
public http_chunked_decode
public http_name_token
public http_value_valid

extrn hex_parse_u64

section '.text' executable

; http_response_parse: rdi buf, rsi len, rdx headers, rcx max_headers, r8 info
http_response_parse:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    test r8, r8
    jz .einval
    test rdi, rdi
    jz .einval
    test rdx, rdx
    jz .check_headers
    jmp .args_ok
.check_headers:
    test rcx, rcx
    jnz .einval
.args_ok:
    mov rbx, rdi
    mov r12, rdi
    add r12, rsi
    jc .einval
    mov r13, rdx
    mov r14, rcx
    mov r15, r8
    cmp rsi, 4
    jb .incomplete
    ; find the first CRLFCRLF
    mov rbp, rbx
.scan:
    lea rax, [rbp + 4]
    cmp rax, r12
    ja .incomplete
    cmp dword [rbp], 0x0A0D0A0D
    je .head_found
    inc rbp
    jmp .scan
.head_found:
    lea r10, [rbp + 4]               ; head end
    ; status line
    mov rbp, rbx
    lea rax, [rbp + 14]
    cmp rax, r10
    ja .malformed
    cmp dword [rbp], 'HTTP'
    jne .malformed
    cmp byte [rbp + 4], '/'
    jne .malformed
    movzx eax, byte [rbp + 5]
    sub eax, '0'
    cmp eax, 9
    ja .malformed
    mov [r15 + HTTP_INFO_MAJOR], eax
    cmp byte [rbp + 6], '.'
    jne .malformed
    movzx eax, byte [rbp + 7]
    sub eax, '0'
    cmp eax, 9
    ja .malformed
    mov [r15 + HTTP_INFO_MINOR], eax
    cmp byte [rbp + 8], ' '
    jne .malformed
    movzx eax, byte [rbp + 9]
    sub eax, '0'
    cmp eax, 9
    ja .malformed
    imul eax, eax, 100
    movzx ecx, byte [rbp + 10]
    sub ecx, '0'
    cmp ecx, 9
    ja .malformed
    imul ecx, ecx, 10
    add eax, ecx
    movzx ecx, byte [rbp + 11]
    sub ecx, '0'
    cmp ecx, 9
    ja .malformed
    add eax, ecx
    mov [r15 + HTTP_INFO_STATUS], eax
    ; find the status-line CRLF
    lea rbp, [rbp + 12]
    mov r8, rbp
.find_sl:
    lea rax, [r8 + 2]
    cmp rax, r10
    ja .malformed
    cmp word [r8], 0x0A0D
    je .sl_end
    inc r8
    jmp .find_sl
.sl_end:
    inc rbp                           ; allow one SP before the reason
    movzx eax, byte [rbp - 1]
    cmp al, ' '
    je .have_sl
    dec rbp
    cmp rbp, r8
    jne .malformed
.have_sl:
    lea rdi, [r8 + 2]
    mov rsi, r10
    mov rdx, r13
    mov rcx, r14
    call http_parse_headers
    test eax, eax
    jnz .ret
    mov [r15 + HTTP_INFO_COUNT], r8d
    mov rax, r9
    sub rax, rbx
    mov [r15 + HTTP_INFO_BODY], rax
    xor eax, eax
    jmp .ret
.einval:
    mov eax, HTTP_EINVAL
    jmp .ret
.incomplete:
    mov eax, HTTP_EINCOMPLETE
    jmp .ret
.malformed:
    mov eax, HTTP_EMALFORMED
.ret:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; http_parse_headers: rdi=first header, rsi=head end, rdx=headers,
;                     rcx=max headers -> eax status, r8=count, r9=body pointer
http_parse_headers:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    test rdx, rdx
    jz .h_check_max
    jmp .h_args_ok
.h_check_max:
    test rcx, rcx
    jnz .h_einval
.h_args_ok:
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    xor r15d, r15d
    mov rbp, rbx
.h_header_loop:
    lea rax, [rbp + 2]
    cmp rax, r12
    ja .h_malformed
    cmp word [rbp], 0x0A0D
    je .h_done
    mov r8, rbp
.h_find_line:
    lea rax, [r8 + 2]
    cmp rax, r12
    ja .h_malformed
    cmp word [r8], 0x0A0D
    je .h_line_end
    inc r8
    jmp .h_find_line
.h_line_end:
    mov r11, rbp
.h_name_loop:
    cmp r11, r8
    jae .h_malformed
    movzx eax, byte [r11]
    cmp al, ':'
    je .h_name_done
    lea rdx, [http_tchar]
    movzx eax, byte [rdx + rax]
    test eax, eax
    jz .h_malformed
    inc r11
    jmp .h_name_loop
.h_name_done:
    mov rsi, r11
    sub rsi, rbp
    test rsi, rsi
    jz .h_malformed
    inc r11
.h_skip_ows:
    cmp r11, r8
    jae .h_value_start
    movzx eax, byte [r11]
    cmp al, ' '
    je .h_skip_one
    cmp al, 9
    jne .h_value_start
.h_skip_one:
    inc r11
    jmp .h_skip_ows
.h_value_start:
    mov rcx, r8
.h_trim:
    cmp rcx, r11
    jbe .h_value_end
    movzx eax, byte [rcx - 1]
    cmp al, ' '
    je .h_trim_one
    cmp al, 9
    jne .h_value_end
.h_trim_one:
    dec rcx
    jmp .h_trim
.h_value_end:
    mov rax, r11
.h_val_loop:
    cmp rax, rcx
    jae .h_val_ok
    movzx edx, byte [rax]
    lea rdi, [http_value_char]
    movzx edx, byte [rdi + rdx]
    test edx, edx
    jz .h_malformed
    inc rax
    jmp .h_val_loop
.h_val_ok:
    cmp r15, r14
    jae .h_toomany
    mov rax, r15
    shl rax, 5
    add rax, r13
    mov [rax + HTTP_HDR_NAME], rbp
    mov [rax + HTTP_HDR_NAMELEN], rsi
    mov [rax + HTTP_HDR_VALUE], r11
    mov rdx, rcx
    sub rdx, r11
    mov [rax + HTTP_HDR_VALLEN], rdx
    inc r15
    lea rbp, [r8 + 2]
    jmp .h_header_loop
.h_done:
    lea rbp, [rbp + 2]
    mov r8, r15
    mov r9, rbp
    xor eax, eax
    jmp .h_out
.h_einval:
    mov eax, HTTP_EINVAL
    jmp .h_out
.h_toomany:
    mov eax, HTTP_ETOOMANY
    jmp .h_out
.h_malformed:
    mov eax, HTTP_EMALFORMED
.h_out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret


http_header_find:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    test rsi, rsi
    jz .none
    test rdi, rdi
    jz .none
    test rdx, rdx
    jz .none
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    xor r15d, r15d
.entry:
    cmp r15, r12
    jae .none
    mov rax, r15
    shl rax, 5
    add rax, rbx
    cmp qword [rax + HTTP_HDR_NAMELEN], r14
    jne .next
    mov rbp, [rax + HTTP_HDR_NAME]
    xor ecx, ecx
.cmp:
    cmp rcx, r14
    jae .found
    movzx eax, byte [rbp + rcx]
    movzx edx, byte [r13 + rcx]
    cmp al, 'A'
    jb .a_ready
    cmp al, 'Z'
    ja .a_ready
    add eax, 0x20
.a_ready:
    cmp dl, 'A'
    jb .b_ready
    cmp dl, 'Z'
    ja .b_ready
    add edx, 0x20
.b_ready:
    cmp eax, edx
    jne .next
    inc rcx
    jmp .cmp
.next:
    inc r15
    jmp .entry
.found:
    mov rax, r15
    jmp .ret
.none:
    mov rax, -1
.ret:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; http_chunked_decode: rdi src, rsi len, rdx dst, rcx cap, r8 out_len
http_chunked_decode:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    test r8, r8
    jz .einval
    test rdx, rdx
    jz .einval
    test rdi, rdi
    jz .einval
    mov rbx, rdi
    mov r12, rdi
    add r12, rsi
    jc .einval
    mov r13, rdx
    mov r14, rdx                     ; output cursor
    mov r15, rdx
    add r15, rcx
    jc .einval
    mov rbp, rdi                     ; input cursor
.chunk:
    cmp rbp, r12
    jae .malformed
    mov r10, rbp                     ; chunk-size digits start
.size_scan:
    cmp rbp, r12
    jae .malformed
    movzx eax, byte [rbp]
    cmp al, ';'
    je .size_parse
    cmp al, 13
    je .size_parse
    inc rbp
    jmp .size_scan
.size_parse:
    push r8
    push r8                          ; size slot
    mov rdi, r10
    mov rsi, rbp
    sub rsi, r10
    mov rdx, rsp
    call hex_parse_u64               ; 1*HEXDIG; > 64-bit sizes are malformed
    pop r9                           ; size
    pop r8
    test eax, eax
    jnz .malformed
    cmp byte [rbp], ';'
    jne .size_done
.ext:
    inc rbp
.ext_skip:
    cmp rbp, r12
    jae .malformed
    cmp byte [rbp], 13
    je .size_done
    inc rbp
    jmp .ext_skip
.size_done:
    lea rax, [rbp + 2]
    cmp rax, r12
    ja .malformed
    cmp word [rbp], 0x0A0D
    jne .malformed
    add rbp, 2
    test r9, r9
    jz .trailers
    ; output capacity
    mov rax, r15
    sub rax, r14
    cmp r9, rax
    ja .overflow
    ; enough input for the chunk and its CRLF
    mov rax, rbp
    add rax, r9
    jc .malformed
    add rax, 2
    jc .malformed
    cmp rax, r12
    ja .malformed
    ; copy
    mov rsi, rbp
    mov rdi, r14
    mov rcx, r9
    rep movsb
    mov rbp, rsi
    mov r14, rdi
    cmp word [rbp], 0x0A0D
    jne .malformed
    add rbp, 2
    jmp .chunk
.trailers:
    ; at least the final empty line
    lea rax, [rbp + 2]
    cmp rax, r12
    ja .malformed
    cmp word [rbp], 0x0A0D
    je .trailers_done
    ; skip one trailer line, rejecting folded continuations
    movzx eax, byte [rbp]
    cmp al, ' '
    je .malformed
    cmp al, 9
    je .malformed
.trailer_scan:
    lea rax, [rbp + 2]
    cmp rax, r12
    ja .malformed
    cmp word [rbp], 0x0A0D
    je .trailer_line_end
    inc rbp
    jmp .trailer_scan
.trailer_line_end:
    add rbp, 2
    jmp .trailers
.trailers_done:
    add rbp, 2
    cmp rbp, r12
    jne .malformed
    mov rax, r14
    sub rax, r13
    mov [r8], rax
    xor eax, eax
    jmp .ret
.einval:
    mov eax, HTTP_EINVAL
    jmp .ret
.overflow:
    mov eax, HTTP_EOVERFLOW
    jmp .ret
.malformed:
    mov eax, HTTP_EMALFORMED
.ret:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; http_name_token: rdi bytes, rsi len -> eax 1/0
http_name_token:
    test rsi, rsi
    jz .no
    xor rcx, rcx
    lea r8, [http_tchar]
.loop:
    cmp rcx, rsi
    jae .yes
    movzx eax, byte [rdi + rcx]
    movzx eax, byte [r8 + rax]
    test eax, eax
    jz .no
    inc rcx
    jmp .loop
.yes:
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret

; http_value_valid: rdi bytes, rsi len -> eax 1/0
http_value_valid:
    xor rcx, rcx
    lea r8, [http_value_char]
.loop:
    cmp rcx, rsi
    jae .yes
    movzx eax, byte [rdi + rcx]
    movzx eax, byte [r8 + rax]
    test eax, eax
    jz .no
    inc rcx
    jmp .loop
.yes:
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret

section '.rodata' align 64
http_tchar:
    times 33 db 0                    ; 0x00..0x20
    db 1                             ; !
    db 0                             ; "
    db 1,1,1,1                       ; # $ % &
    db 1                             ; '
    db 0,0                           ; ( )
    db 1,1                           ; * +
    db 0                             ; ,
    db 1,1                           ; - .
    db 0                             ; /
    db 1,1,1,1,1,1,1,1,1,1           ; 0-9
    times 7 db 0                     ; : ; < = > ? @
    db 1,1,1,1,1,1,1,1,1,1,1,1,1     ; A-M
    db 1,1,1,1,1,1,1,1,1,1,1,1,1     ; N-Z
    db 0,0,0,1,1,1                   ; [ \ ] ^ _ `
    db 1,1,1,1,1,1,1,1,1,1,1,1,1     ; a-m
    db 1,1,1,1,1,1,1,1,1,1,1,1,1     ; n-z
    db 1,1,1,1                       ; { | } ~
    db 0                             ; DEL
    times 128 db 0                   ; obs-text is not a name character

http_value_char:
    times 9 db 0
    db 1                             ; HTAB
    times 22 db 0                    ; 0x0A..0x1F
    times 95 db 1                    ; SP..~
    db 0                             ; DEL
    times 128 db 1                   ; obs-text

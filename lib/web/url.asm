; url.asm - minimal absolute HTTP(S) URL parser.
;
; Pure library: result spans point into the caller's input (or a static "/").

format ELF64
use64

include 'url.inc'

public url_parse

section '.text' executable

url_parse:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    test rdi, rdi
    jz .bad
    test rdx, rdx
    jz .bad
    mov rbx, rdi
    mov r12, rdi
    add r12, rsi
    jc .bad
    mov r13, rdx
    ; ASCII printable only
    xor ecx, ecx
.check_chars:
    cmp rcx, rsi
    jae .chars_ok
    movzx eax, byte [rbx + rcx]
    cmp al, 0x21
    jb .bad
    cmp al, 0x7E
    ja .bad
    inc rcx
    jmp .check_chars
.chars_ok:
    ; scheme
    cmp rsi, 7
    jb .bad
    mov rbp, rbx
    lea rdi, [s_http]
    mov ecx, 7
    call .prefix_ci
    test eax, eax
    jnz .http
    cmp rsi, 8
    jb .bad
    lea rdi, [s_https]
    mov ecx, 8
    call .prefix_ci
    test eax, eax
    jz .bad
    mov dword [r13 + U_SCHEME], URL_HTTPS
    lea rbp, [rbx + 8]
    mov r14d, 443
    jmp .authority
.http:
    mov dword [r13 + U_SCHEME], URL_HTTP
    lea rbp, [rbx + 7]
    mov r14d, 80
.authority:
    cmp rbp, r12
    jae .bad
    mov r8, rbp                       ; host start
    cmp byte [rbp], '['
    jne .reg_host
.ipv6:
    mov r9, rbp
.ipv6_scan:
    inc r9
    cmp r9, r12
    jae .bad
    cmp byte [r9], ']'
    jne .ipv6_scan
    inc r9                            ; after bracket
    lea r10, [r9]
    sub r10, r8                       ; host length including brackets
    jmp .after_host
.reg_host:
    mov r9, rbp
.reg_scan:
    cmp r9, r12
    jae .host_done
    movzx eax, byte [r9]
    cmp al, ':'
    je .host_done
    cmp al, '/'
    je .host_done
    cmp al, '?'
    je .host_done
    cmp al, '#'
    je .host_done
    cmp al, '@'
    je .bad
    inc r9
    jmp .reg_scan
.host_done:
    mov r10, r9
    sub r10, r8
    test r10, r10
    jz .bad
.after_host:
    cmp r10, 0
    jz .bad
    mov [r13 + U_HOST], r8
    mov [r13 + U_HOSTLEN], r10
    mov [r13 + U_PORT], r14d
    ; optional port
    cmp r9, r12
    jae .no_port
    cmp byte [r9], ':'
    jne .no_port
    inc r9
    xor eax, eax
    xor ecx, ecx
.port_loop:
    cmp r9, r12
    jae .port_done
    movzx edx, byte [r9]
    cmp dl, '0'
    jb .port_done
    cmp dl, '9'
    ja .port_done
    imul eax, eax, 10
    add eax, edx
    sub eax, '0'
    inc ecx
    cmp ecx, 5
    ja .bad
    inc r9
    jmp .port_loop
.port_done:
    test ecx, ecx
    jz .bad
    cmp eax, 1
    jb .bad
    cmp eax, 65535
    ja .bad
    mov [r13 + U_PORT], eax
.no_port:
    ; target: path or static "/"
    cmp r9, r12
    jae .slash
    movzx eax, byte [r9]
    cmp al, '#'
    je .slash
    cmp al, '/'
    je .path
    jmp .bad                          ; '?' without a path or stray byte
.path:
    mov [r13 + U_TARGET], r9
    mov r10, r9
.path_scan:
    cmp r10, r12
    jae .path_done
    cmp byte [r10], '#'
    je .path_done
    inc r10
    jmp .path_scan
.path_done:
    mov rax, r10
    sub rax, r9
    test rax, rax
    jz .bad
    mov [r13 + U_TARGETLEN], rax
    xor eax, eax
    jmp .ret
.slash:
    lea rax, [s_slash]
    mov [r13 + U_TARGET], rax
    mov qword [r13 + U_TARGETLEN], 1
    xor eax, eax
    jmp .ret
.bad:
    mov eax, 1
.ret:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; .prefix_ci: rbx text, rsi total len, rdi prefix, ecx len -> eax 1/0
.prefix_ci:
    cmp rsi, rcx
    jb .no
    xor edx, edx
.loop:
    cmp rdx, rcx
    jae .yes
    movzx eax, byte [rbx + rdx]
    movzx r8d, byte [rdi + rdx]
    cmp al, 'A'
    jb .a_ready
    cmp al, 'Z'
    ja .a_ready
    add eax, 0x20
.a_ready:
    cmp r8b, 'A'
    jb .b_ready
    cmp r8b, 'Z'
    ja .b_ready
    add r8d, 0x20
.b_ready:
    cmp eax, r8d
    jne .no
    inc rdx
    jmp .loop
.yes:
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret

section '.rodata'
s_http: db 'http://'
s_https: db 'https://'
s_slash: db '/'

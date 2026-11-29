; Independent HTTP(S) URL parser tests.
format ELF64
use64
include '../lib/web/url.inc'
extrn url_parse

section '.text' executable
public _start
_start:
    cld
    lea r12, [cases]
    xor r15d, r15d
.case:
    mov rdi, [r12]
    test rdi, rdi
    jz .done
    mov rsi, [r12 + 8]
    lea rdx, [res]
    call url_parse
    test eax, eax
    jnz fail1
    mov eax, [r12 + 16]               ; expected scheme
    cmp [res + U_SCHEME], eax
    jne fail2
    mov eax, [r12 + 24]               ; expected port
    cmp [res + U_PORT], eax
    jne fail3
    mov rax, [r12 + 40]               ; host len
    cmp [res + U_HOSTLEN], rax
    jne fail4
    mov rcx, rax
    mov rsi, [r12 + 32]               ; expected host bytes
    mov rdi, [res + U_HOST]
    repe cmpsb
    jne fail4
    mov rax, [r12 + 56]               ; target len
    cmp [res + U_TARGETLEN], rax
    jne fail5
    mov rcx, rax
    mov rsi, [r12 + 48]               ; expected target bytes
    mov rdi, [res + U_TARGET]
    repe cmpsb
    jne fail5
    add r12, 64
    jmp .case
.done:
    ; invalid URLs
    lea r12, [bad]
.bad_loop:
    mov rdi, [r12]
    test rdi, rdi
    jz .bad_done
    mov rsi, [r12 + 8]
    lea rdx, [res]
    call url_parse
    test eax, eax
    jz fail6
    add r12, 16
    jmp .bad_loop
.bad_done:
    xor eax, eax
    jmp report
fail1: mov eax, 1
    jmp report
fail2: mov eax, 2
    jmp report
fail3: mov eax, 3
    jmp report
fail4: mov eax, 4
    jmp report
fail5: mov eax, 5
    jmp report
fail6: mov eax, 6
report:
    mov [result], eax
    mov eax, 1
    mov edi, 1
    lea rsi, [result]
    mov edx, 4
    syscall
    mov eax, 60
    mov edi, [result]
    syscall

section '.rodata' align 16
u1: db 'http://example.com/'
u1_len = $ - u1
u2: db 'https://example.com:8443/a/b?x=1#frag'
u2_len = $ - u2
u3: db 'HTTP://Example.COM'
u3_len = $ - u3
u4: db 'http://[::1]:8080/p'
u4_len = $ - u4
u5: db 'https://h'
u5_len = $ - u5
u6: db 'http://h/path#frag'
u6_len = $ - u6
u7: db 'http://h/'
u7_len = $ - u7
h1: db 'example.com'
h_upper: db 'Example.COM'
h2: db '[::1]'
h3: db 'h'
t1: db '/'
t2: db '/a/b?x=1'
t3: db '/p'
t4: db '/path'

align 8
cases:
    dq u1, u1_len, URL_HTTP, 80, h1, 11, t1, 1
    dq u2, u2_len, URL_HTTPS, 8443, h1, 11, t2, 8
    dq u3, u3_len, URL_HTTP, 80, h_upper, 11, t1, 1
    dq u4, u4_len, URL_HTTP, 8080, h2, 5, t3, 2
    dq u5, u5_len, URL_HTTPS, 443, h3, 1, t1, 1
    dq u6, u6_len, URL_HTTP, 80, h3, 1, t4, 5
    dq u7, u7_len, URL_HTTP, 80, h3, 1, t1, 1
    dq 0, 0, 0, 0, 0, 0, 0, 0

b_ftp: db 'ftp://h/'
b_ftp_len = $ - b_ftp
b_nohost: db 'http://'
b_nohost_len = $ - b_nohost
b_emptyauth: db 'http:///p'
b_emptyauth_len = $ - b_emptyauth
b_port0: db 'http://h:0/'
b_port0_len = $ - b_port0
b_portbig: db 'http://h:65536/'
b_portbig_len = $ - b_portbig
b_portalpha: db 'http://h:abc/'
b_portalpha_len = $ - b_portalpha
b_user: db 'http://user@h/'
b_user_len = $ - b_user
b_query: db 'http://h?x'
b_query_len = $ - b_query
b_space: db 'http://h/a b'
b_space_len = $ - b_space
b_bracket: db 'http://[::1/p'
b_bracket_len = $ - b_bracket
b_ctrl: db 'http://h/a',9,'b'
b_ctrl_len = $ - b_ctrl

align 8
bad:
    dq b_ftp, b_ftp_len
    dq b_nohost, b_nohost_len
    dq b_emptyauth, b_emptyauth_len
    dq b_port0, b_port0_len
    dq b_portbig, b_portbig_len
    dq b_portalpha, b_portalpha_len
    dq b_user, b_user_len
    dq b_query, b_query_len
    dq b_space, b_space_len
    dq b_bracket, b_bracket_len
    dq b_ctrl, b_ctrl_len
    dq 0, 0

section '.bss' writeable align 16
res: rb U_SIZE
result: rd 1

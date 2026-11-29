; http_accept.asm - Accept-Encoding negotiation.
;
; Pure library: input spans are caller-owned and the result is a coding id.

format ELF64
use64

include 'http.inc'

public http_accept_encoding

QA_TOKEN_START = 0
QA_TOKEN_END = 8
QA_Q = 16
QA_QBR = 24
QA_QGZIP = 28
QA_QIDENTITY = 32
QA_QWILD = 36
QA_LOCAL = 72

section '.text' executable

http_accept_encoding:
 test rcx, rcx
 jz .bad
 test rdx, rdx
 jz .ecoding
 push rbx
 push rbp
 push r12
 push r13
 push r14
 push r15
 sub rsp, QA_LOCAL
 mov rbx, rdi
 mov r12, rsi
 mov r14, rdx
 mov r15, rcx
 mov dword [rsp+QA_QBR], -1
 mov dword [rsp+QA_QGZIP], -1
 mov dword [rsp+QA_QIDENTITY], -1
 mov dword [rsp+QA_QWILD], -1
 lea rax, [rbx+r12]
 mov r13, rbx
 cmp r13, rax
 jae .apply_defaults
 mov rbp, rax                   ; end
.token_loop:
 ; Skip leading OWS and separators.
.skip_ows:
 cmp r13, rbp
 jae .parse_done
 mov al, [r13]
 cmp al, ' '
 je .skip_one
 cmp al, 9
 je .skip_one
 cmp al, ','
 jne .token_start
 inc r13
 jmp .skip_ows
.skip_one:
 inc r13
 jmp .skip_ows
.token_start:
 mov [rsp+QA_TOKEN_START], r13
.scan_token:
 cmp r13, rbp
 jae .token_end
 mov al, [r13]
 cmp al, ','
 je .token_end
 cmp al, ';'
 je .token_end
 inc r13
 jmp .scan_token
.token_end:
 ; Trim trailing OWS.
.trim:
 cmp r13, [rsp+QA_TOKEN_START]
 jbe .trimmed
 mov al, [r13-1]
 cmp al, ' '
 je .trim_one
 cmp al, 9
 jne .trimmed
.trim_one:
 dec r13
 jmp .trim
.trimmed:
 mov [rsp+QA_TOKEN_END], r13
 mov dword [rsp+QA_Q], 1000
 ; Parse parameters until ',' or end.
.param_loop:
 cmp r13, rbp
 jae .classify
 mov al, [r13]
 cmp al, ','
 je .classify
 cmp al, ';'
 jne .param_skip
 inc r13
.param_ows:
 cmp r13, rbp
 jae .classify
 mov al, [r13]
 cmp al, ' '
 je .param_ows_one
 cmp al, 9
 jne .param_check_q
.param_ows_one:
 inc r13
 jmp .param_ows
.param_check_q:
 ; q must be followed by '='.
 lea rax, [r13+2]
 cmp rax, rbp
 ja .param_skip
 mov al, [r13]
 or al, 0x20
 cmp al, 'q'
 jne .param_skip
 cmp byte [r13+1], '='
 jne .param_skip
 lea rdi, [r13+2]
 mov rsi, rbp
 call .parse_q
 cmp eax, -1
 je .einval
 mov [rsp+QA_Q], eax
 mov r13, rdx
.param_skip:
 cmp r13, rbp
 jae .classify
 mov al, [r13]
 inc r13
 cmp al, ';'
 je .param_loop
 cmp al, ','
 jne .param_skip
 dec r13
 jmp .classify
.classify:
 ; Identify the coding token.
 mov rdi, [rsp+QA_TOKEN_START]
 mov rsi, [rsp+QA_TOKEN_END]
 sub rsi, rdi
 mov rdx, token_br
 mov ecx, token_br_len
 call .token_eq
 test eax, eax
 jz .try_gzip
 mov eax, [rsp+QA_Q]
 cmp eax, [rsp+QA_QBR]
 jle .next_token
 mov [rsp+QA_QBR], eax
 jmp .next_token
.try_gzip:
 mov rdi, [rsp+QA_TOKEN_START]
 mov rsi, [rsp+QA_TOKEN_END]
 sub rsi, rdi
 mov rdx, token_gzip
 mov ecx, token_gzip_len
 call .token_eq
 test eax, eax
 jnz .set_gzip
 mov rdi, [rsp+QA_TOKEN_START]
 mov rsi, [rsp+QA_TOKEN_END]
 sub rsi, rdi
 mov rdx, token_xgzip
 mov ecx, token_xgzip_len
 call .token_eq
 test eax, eax
 jz .try_identity
.set_gzip:
 mov eax, [rsp+QA_Q]
 cmp eax, [rsp+QA_QGZIP]
 jle .next_token
 mov [rsp+QA_QGZIP], eax
 jmp .next_token
.try_identity:
 mov rdi, [rsp+QA_TOKEN_START]
 mov rsi, [rsp+QA_TOKEN_END]
 sub rsi, rdi
 mov rdx, token_identity
 mov ecx, token_identity_len
 call .token_eq
 test eax, eax
 jz .try_wild
 mov eax, [rsp+QA_Q]
 cmp eax, [rsp+QA_QIDENTITY]
 jle .next_token
 mov [rsp+QA_QIDENTITY], eax
 jmp .next_token
.try_wild:
 mov rdi, [rsp+QA_TOKEN_START]
 mov rsi, [rsp+QA_TOKEN_END]
 sub rsi, rdi
 cmp rsi, 1
 jne .next_token
 cmp byte [rdi], '*'
 jne .next_token
 mov eax, [rsp+QA_Q]
 cmp eax, [rsp+QA_QWILD]
 jle .next_token
 mov [rsp+QA_QWILD], eax
.next_token:
 cmp r13, rbp
 jae .parse_done
 cmp byte [r13], ','
 jne .token_loop
 inc r13
 jmp .token_loop
.parse_done:

.apply_defaults:
 ; Unlisted gzip/Brotli inherit the wildcard; identity defaults to 1.
 mov eax, [rsp+QA_QWILD]
 test eax, eax
 js .no_wild_gzip
 cmp dword [rsp+QA_QGZIP], -1
 jne .gzip_seen
 mov [rsp+QA_QGZIP], eax
.gzip_seen:
 cmp dword [rsp+QA_QBR], -1
 jne .identity_default
 mov [rsp+QA_QBR], eax
 jmp .identity_default
.no_wild_gzip:
.identity_default:
 cmp dword [rsp+QA_QIDENTITY], -1
 jne .select
 cmp eax, -1
 je .identity_one
 mov [rsp+QA_QIDENTITY], eax
 jmp .select
.identity_one:
 mov dword [rsp+QA_QIDENTITY], 1000
.select:
 mov ebp, -1                   ; best q
 mov ebx, -1                   ; best coding
 ; Brotli first for tie preference.
 test r14d, HTTP_SUPPORT_BROTLI
 jz .sel_gzip
 mov eax, [rsp+QA_QBR]
 cmp eax, 0
 jle .sel_gzip
 cmp eax, ebp
 jle .sel_gzip
 mov ebp, eax
 mov ebx, HTTP_CODING_BROTLI
.sel_gzip:
 test r14d, HTTP_SUPPORT_GZIP
 jz .sel_identity
 mov eax, [rsp+QA_QGZIP]
 cmp eax, 0
 jle .sel_identity
 cmp eax, ebp
 jle .sel_identity
 mov ebp, eax
 mov ebx, HTTP_CODING_GZIP
.sel_identity:
 test r14d, HTTP_SUPPORT_IDENTITY
 jz .sel_done
 mov eax, [rsp+QA_QIDENTITY]
 cmp eax, 0
 jle .sel_done
 cmp eax, ebp
 jle .sel_done
 mov ebp, eax
 mov ebx, HTTP_CODING_IDENTITY
.sel_done:
 cmp ebx, -1
 je .ecoding_pop
 cmp ebp, 0
 jle .ecoding_pop
 mov [r15], ebp
 mov eax, ebx
 jmp .out
.ecoding_pop:
 mov eax, HTTP_ECODING
 jmp .out
.einval:
 mov eax, HTTP_EINVAL
.out:
 add rsp, QA_LOCAL
 pop r15
 pop r14
 pop r13
 pop r12
 pop rbp
 pop rbx
 ret
.ecoding:
 mov eax, HTTP_ECODING
 ret
.bad:
 mov eax, HTTP_EINVAL
 ret

; token_eq(rdi=ptr, rsi=len, rdx=str, rcx=len2) -> eax 1/0
.token_eq:
 cmp rsi, rcx
 jne .te_no
 xor r8d, r8d
.te_loop:
 cmp r8, rcx
 jae .te_yes
 movzx eax, byte [rdi+r8]
 movzx r9d, byte [rdx+r8]
 cmp al, 'A'
 jb .te_a
 cmp al, 'Z'
 ja .te_a
 add eax, 0x20
.te_a:
 cmp r9b, 'A'
 jb .te_b
 cmp r9b, 'Z'
 ja .te_b
 add r9d, 0x20
.te_b:
 cmp eax, r9d
 jne .te_no
 inc r8
 jmp .te_loop
.te_yes:
 mov eax, 1
 ret
.te_no:
 xor eax, eax
 ret

; parse_q(rdi=ptr, rsi=end) -> eax q or -1, rdx next pointer
.parse_q:
 cmp rdi, rsi
 jae .pq_bad
 movzx eax, byte [rdi]
 cmp al, '0'
 je .pq_zero
 cmp al, '1'
 jne .pq_bad
 mov r8d, 1000
 inc rdi
 jmp .pq_frac
.pq_zero:
 xor r8d, r8d
 inc rdi
.pq_frac:
 cmp rdi, rsi
 jae .pq_done
 cmp byte [rdi], '.'
 jne .pq_done
 inc rdi
 ; First fractional digit.
 cmp rdi, rsi
 jae .pq_done
 movzx eax, byte [rdi]
 sub eax, '0'
 cmp eax, 9
 ja .pq_done
 test r8d, r8d
 jz .pq_d1_zero
 test eax, eax
 jnz .pq_bad
 jmp .pq_d1_done
.pq_d1_zero:
 imul eax, eax, 100
 add r8d, eax
.pq_d1_done:
 inc rdi
 ; Second fractional digit.
 cmp rdi, rsi
 jae .pq_done
 movzx eax, byte [rdi]
 sub eax, '0'
 cmp eax, 9
 ja .pq_done
 test r8d, r8d
 jz .pq_d2_zero
 test eax, eax
 jnz .pq_bad
 jmp .pq_d2_done
.pq_d2_zero:
 imul eax, eax, 10
 add r8d, eax
.pq_d2_done:
 inc rdi
 ; Third fractional digit.
 cmp rdi, rsi
 jae .pq_done
 movzx eax, byte [rdi]
 sub eax, '0'
 cmp eax, 9
 ja .pq_done
 test r8d, r8d
 jz .pq_d3_zero
 test eax, eax
 jnz .pq_bad
 jmp .pq_d3_done
.pq_d3_zero:
 add r8d, eax
.pq_d3_done:
 inc rdi
 ; A fourth digit is malformed.
 cmp rdi, rsi
 jae .pq_done
 movzx eax, byte [rdi]
 sub eax, '0'
 cmp eax, 9
 jbe .pq_bad
.pq_done:
 cmp rdi, rsi
 jae .pq_store
 movzx eax, byte [rdi]
 cmp al, ';'
 je .pq_store
 cmp al, ','
 je .pq_store
 cmp al, ' '
 je .pq_store
 cmp al, 9
 jne .pq_bad
.pq_store:
 mov rdx, rdi
 mov eax, r8d
 ret
.pq_bad:
 mov eax, -1
 ret

section '.rodata'
token_br: db 'br'
token_br_len = $ - token_br
token_gzip: db 'gzip'
token_gzip_len = $ - token_gzip
token_xgzip: db 'x-gzip'
token_xgzip_len = $ - token_xgzip
token_identity: db 'identity'
token_identity_len = $ - token_identity

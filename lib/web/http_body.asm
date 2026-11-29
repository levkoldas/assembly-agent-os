; http_body.asm - HTTP response body de-framing and content decoding: the
; single owner of HTTP content decoding in the system.
;
; Pure library: all buffers and workspaces are caller-owned (contract in
; http.inc).  Data movement: an identity body is returned as a borrowed span
; of the input (no copy); chunked framing alone is de-framed into the
; destination; gzip and Brotli under chunked framing are decoded straight
; from the chunk data spans through a chunk iterator feeding
; gzip_decompress_spans or brotli_decode_spans, so the framed body is never
; de-chunked into a staging buffer.

format ELF64
use64

include 'http.inc'
include '../compression/deflate.inc'
include '../compression/gzip.inc'
include '../compression/brotli_decode.inc'
extrn http_header_find
extrn http_chunked_decode
extrn gzip_decompress
extrn gzip_decompress_spans
extrn brotli_decode
extrn brotli_decode_spans

public http_body_decode

; Chunk iterator: the DSPAN record followed by the framing cursor.
CI_POS          = DSPAN_SIZE        ; next framing byte
CI_LIMIT        = DSPAN_SIZE + 8    ; end of the framed body
CI_STARTED      = DSPAN_SIZE + 16   ; u8: a chunk's data precedes CI_POS
CI_BAD          = DSPAN_SIZE + 17   ; u8: framing was malformed
CI_DONE         = DSPAN_SIZE + 18   ; u8: last chunk and trailers consumed
CI_SIZE         = DSPAN_SIZE + 24

section '.text' executable

; http_body_decode: rdi record -> eax HTTP_* (contract in http.inc)
http_body_decode:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    test rdi, rdi
    jz .einval
    mov rbx, rdi
    mov r14, [rbx + HTTP_BODY_DST]
    mov r15, [rbx + HTTP_BODY_CAP]
    test r15, r15
    jz .args_ok
    test r14, r14
    jz .einval
.args_ok:
    xor r12d, r12d                   ; chunked
    xor r13d, r13d                   ; gzip
    mov dword [rsp + 8], 0           ; Brotli
    mov rcx, [rbx + HTTP_BODY_COUNT]
    test rcx, rcx
    jz .codings_done
    mov rdi, [rbx + HTTP_BODY_HEADERS]
    test rdi, rdi
    jz .einval
    ; Transfer-Encoding
    lea rdx, [name_te]
    mov ecx, name_te_len
    mov rsi, [rbx + HTTP_BODY_COUNT]
    call http_header_find
    cmp rax, -1
    je .no_te
    mov rbp, rax
    shl rbp, 5
    add rbp, [rbx + HTTP_BODY_HEADERS]
    mov rdi, [rbp + HTTP_HDR_VALUE]
    mov rsi, [rbp + HTTP_HDR_VALLEN]
    lea rdx, [token_chunked]
    mov ecx, token_chunked_len
    call .value_is
    test eax, eax
    jnz .have_chunked
    mov rdi, [rbp + HTTP_HDR_VALUE]
    mov rsi, [rbp + HTTP_HDR_VALLEN]
    lea rdx, [token_identity]
    mov ecx, token_identity_len
    call .value_is
    test eax, eax
    jz .ecoding
    jmp .no_te
.have_chunked:
    mov r12d, 1
.no_te:
    ; Content-Encoding
    lea rdx, [name_ce]
    mov ecx, name_ce_len
    mov rsi, [rbx + HTTP_BODY_COUNT]
    mov rdi, [rbx + HTTP_BODY_HEADERS]
    call http_header_find
    cmp rax, -1
    je .codings_done
    mov rbp, rax
    shl rbp, 5
    add rbp, [rbx + HTTP_BODY_HEADERS]
    mov rdi, [rbp + HTTP_HDR_VALUE]
    mov rsi, [rbp + HTTP_HDR_VALLEN]
    lea rdx, [token_gzip]
    mov ecx, token_gzip_len
    call .value_is
    test eax, eax
    jnz .have_gzip
    mov rdi, [rbp + HTTP_HDR_VALUE]
    mov rsi, [rbp + HTTP_HDR_VALLEN]
    lea rdx, [token_xgzip]
    mov ecx, token_xgzip_len
    call .value_is
    test eax, eax
    jnz .have_gzip
    mov rdi, [rbp + HTTP_HDR_VALUE]
    mov rsi, [rbp + HTTP_HDR_VALLEN]
    lea rdx, [token_br]
    mov ecx, token_br_len
    call .value_is
    test eax, eax
    jnz .have_brotli
    mov rdi, [rbp + HTTP_HDR_VALUE]
    mov rsi, [rbp + HTTP_HDR_VALLEN]
    lea rdx, [token_identity]
    mov ecx, token_identity_len
    call .value_is
    test eax, eax
    jz .ecoding
    jmp .codings_done
.have_gzip:
    mov r13d, 1
    jmp .codings_done
.have_brotli:
    mov dword [rsp + 8], 1
.codings_done:
    mov rbp, [rbx + HTTP_BODY_LEN]
    mov rax, [rbx + HTTP_BODY_DATA]
    mov [rbx + HTTP_BODY_OUT_PTR], rax
    mov qword [rbx + HTTP_BODY_OUT_LEN], 0
    test rbp, rbp
    jz .ok                          ; empty body
    test rax, rax
    jz .einval
    mov [rbx + HTTP_BODY_OUT_PTR], r14
    test r12d, r12d
    jz .maybe_coded
    ; chunked, possibly followed by gzip or Brotli
    test r13d, r13d
    jnz .chunk_coded
    cmp dword [rsp + 8], 0
    jne .chunk_coded
    ; chunked alone: de-frame into the destination.
    mov rdi, [rbx + HTTP_BODY_DATA]
    mov rsi, rbp
    mov rdx, r14
    mov rcx, r15
    lea r8, [rbx + HTTP_BODY_OUT_LEN]
    call http_chunked_decode
    test eax, eax
    jnz .chunk_error
    jmp .ok
.chunk_coded:
    ; gzip or Brotli decoded from the chunk data spans.
    mov ecx, BROTLI_DECODE_WORKSPACE
    test r13d, r13d
    jz .chunk_workspace
    mov ecx, DEFLATE_DECODE_WORKSPACE
.chunk_workspace:
    call .check_workspace
    test eax, eax
    jnz .ret
    sub rsp, CI_SIZE
    mov rax, [rbx + HTTP_BODY_DATA]
    mov [rsp + DSPAN_PTR], rax
    mov [rsp + DSPAN_END], rax
    lea rcx, [chunk_next]
    mov [rsp + DSPAN_NEXT], rcx
    mov [rsp + CI_POS], rax
    add rax, rbp
    mov [rsp + CI_LIMIT], rax
    mov dword [rsp + CI_STARTED], 0
    mov rdi, rsp
    mov rsi, r14
    mov rdx, r15
    lea rcx, [rbx + HTTP_BODY_OUT_LEN]
    mov r8, [rbx + HTTP_BODY_WORKSPACE]
    test r13d, r13d
    jz .chunk_brotli
    call gzip_decompress_spans
    jmp .chunk_done
.chunk_brotli:
    call brotli_decode_spans
.chunk_done:
    movzx ecx, byte [rsp + CI_BAD]
    movzx edx, byte [rsp + CI_DONE]
    add rsp, CI_SIZE
    test ecx, ecx
    jnz .format                     ; framing error, whatever the decoder said
    test eax, eax
    jz .chunk_end
    test r13d, r13d
    jnz .gzip_error
    jmp .brotli_error
.chunk_end:
    test edx, edx
    jz .format                      ; the stream ended before the last chunk
    jmp .ok
.maybe_coded:
    test r13d, r13d
    jnz .gzip_direct
    cmp dword [rsp + 8], 0
    jne .brotli_direct
    ; identity: the input span itself
    mov rax, [rbx + HTTP_BODY_DATA]
    mov [rbx + HTTP_BODY_OUT_PTR], rax
    mov [rbx + HTTP_BODY_OUT_LEN], rbp
    jmp .ok
.gzip_direct:
    mov ecx, DEFLATE_DECODE_WORKSPACE
    call .check_workspace
    test eax, eax
    jnz .ret
    mov rdi, [rbx + HTTP_BODY_DATA]
    mov rsi, rbp
    mov rdx, r14
    mov rcx, r15
    lea r8, [rbx + HTTP_BODY_OUT_LEN]
    mov r9, [rbx + HTTP_BODY_WORKSPACE]
    call gzip_decompress
    test eax, eax
    jnz .gzip_error
    jmp .ok
.brotli_direct:
    mov ecx, BROTLI_DECODE_WORKSPACE
    call .check_workspace
    test eax, eax
    jnz .ret
    mov rdi, [rbx + HTTP_BODY_DATA]
    mov rsi, rbp
    mov rdx, r14
    mov rcx, r15
    lea r8, [rbx + HTTP_BODY_OUT_LEN]
    mov r9, [rbx + HTTP_BODY_WORKSPACE]
    call brotli_decode
    test eax, eax
    jz .ret
.brotli_error:
    ; Output that does not fit (literal, copy, dictionary word or stored
    ; bytes) is HTTP_EOVERFLOW; a stream that is malformed or ends early
    ; (BROTLI_DEC_EFORMAT, BROTLI_DEC_ETRUNC: the body itself is complete)
    ; is HTTP_EMALFORMED.
    cmp eax, BROTLI_DEC_EOVERFLOW
    je .overflow
    cmp eax, BROTLI_DEC_EINVAL
    je .einval
    jmp .format
.ok:
    xor eax, eax
    jmp .ret
.chunk_error:
    cmp eax, HTTP_EOVERFLOW
    je .overflow
    cmp eax, HTTP_EINVAL
    je .einval
    jmp .format
.gzip_error:
    cmp eax, WEB_EOVERFLOW
    je .overflow
    jmp .format
.einval:
    mov eax, HTTP_EINVAL
    jmp .ret
.overflow:
    mov eax, HTTP_EOVERFLOW
    jmp .ret
.ecoding:
    mov eax, HTTP_ECODING
    jmp .ret
.format:
    mov eax, HTTP_EMALFORMED
.ret:
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; .check_workspace: rbx record, ecx = bytes the decoder needs -> eax 0 when
; the workspace is usable, else the HTTP_* status.
.check_workspace:
    mov rax, [rbx + HTTP_BODY_WORKSPACE]
    test rax, rax
    jz .ws_einval
    test rax, 15
    jnz .ws_einval
    cmp [rbx + HTTP_BODY_WORKSPACECAP], rcx
    jb .ws_overflow
    xor eax, eax
    ret
.ws_einval:
    mov eax, HTTP_EINVAL
    ret
.ws_overflow:
    mov eax, HTTP_EOVERFLOW
    ret

; .value_is: rdi value, rsi len, rdx token, rcx token_len -> eax 1/0
.value_is:
    cmp rsi, rcx
    jne .no
    xor r8d, r8d
.loop:
    cmp r8, rcx
    jae .yes
    movzx eax, byte [rdi + r8]
    movzx r9d, byte [rdx + r8]
    cmp al, 'A'
    jb .a_ready
    cmp al, 'Z'
    ja .a_ready
    add eax, 0x20
.a_ready:
    cmp r9b, 'A'
    jb .b_ready
    cmp r9b, 'Z'
    ja .b_ready
    add r9d, 0x20
.b_ready:
    cmp eax, r9d
    jne .no
    inc r8
    jmp .loop
.yes:
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret

; DSPAN NEXT for chunked framing (RFC 9112 section 7.1).  rdi = iterator,
; called when the current chunk's data is consumed -> eax 0 with
; DSPAN_PTR/END on the next chunk's data, 1 when no data follows: after the
; last chunk and the trailer section, ending exactly at the body end
; (CI_DONE), or on malformed framing (CI_BAD).  chunk-size is 1-15 hex
; digits; extensions and trailer fields are skipped to their CRLF; every
; line ends in CRLF.  O(framing bytes).
chunk_next:
    cmp byte [rdi + CI_DONE], 0
    jne .no_more                    ; asked again after the last chunk
    mov rsi, [rdi + CI_POS]
    mov rdx, [rdi + CI_LIMIT]
    cmp byte [rdi + CI_STARTED], 0
    je .size
    ; CRLF after the previous chunk's data.
    mov rsi, [rdi + DSPAN_END]
    call .crlf
    jc .bad
.size:
    mov byte [rdi + CI_STARTED], 1
    xor eax, eax                    ; chunk size
    xor ecx, ecx                    ; digits
.hex:
    cmp rsi, rdx
    jae .bad
    movzx r8d, byte [rsi]
    lea r9d, [r8d - '0']
    cmp r9d, 9
    jbe .digit
    or r8d, 0x20
    lea r9d, [r8d - 'a' + 10]
    cmp r8d, 'a'
    jb .size_end
    cmp r8d, 'f'
    ja .size_end
.digit:
    inc ecx
    cmp ecx, 15
    ja .bad
    shl rax, 4
    or rax, r9
    inc rsi
    jmp .hex
.size_end:
    test ecx, ecx
    jz .bad
    call .line_end                  ; chunk extensions, then CRLF
    jc .bad
    test rax, rax
    jz .trailers
    mov rcx, rdx
    sub rcx, rsi
    cmp rax, rcx
    ja .bad                         ; data runs past the body
    mov [rdi + DSPAN_PTR], rsi
    add rsi, rax
    mov [rdi + DSPAN_END], rsi
    mov [rdi + CI_POS], rsi
    xor eax, eax
    ret
.trailers:
    cmp rsi, rdx
    jae .bad
    cmp byte [rsi], 13
    je .final
    call .line_end
    jc .bad
    jmp .trailers
.final:
    call .crlf
    jc .bad
    cmp rsi, rdx
    jne .bad                        ; bytes after the chunked body
    mov [rdi + DSPAN_PTR], rsi
    mov [rdi + DSPAN_END], rsi
    mov byte [rdi + CI_DONE], 1
.no_more:
    mov eax, 1
    ret
.bad:
    mov byte [rdi + CI_BAD], 1
    mov eax, 1
    ret
; rsi = cursor -> rsi past CRLF, CF set when the next bytes are not CRLF.
.crlf:
    lea r8, [rsi + 2]
    cmp r8, rdx
    ja .crlf_bad
    cmp word [rsi], 0x0A0D
    jne .crlf_bad
    mov rsi, r8
    clc
    ret
.crlf_bad:
    stc
    ret
; rsi = cursor -> rsi past the next CRLF (no bare CR or LF before it), CF
; set when there is none.
.line_end:
    cmp rsi, rdx
    jae .crlf_bad
    cmp byte [rsi], 13
    je .crlf
    cmp byte [rsi], 10
    je .crlf_bad
    inc rsi
    jmp .line_end

section '.rodata'
name_te: db 'Transfer-Encoding'
name_te_len = $ - name_te
name_ce: db 'Content-Encoding'
name_ce_len = $ - name_ce
token_chunked: db 'chunked'
token_chunked_len = $ - token_chunked
token_identity: db 'identity'
token_identity_len = $ - token_identity
token_gzip: db 'gzip'
token_gzip_len = $ - token_gzip
token_xgzip: db 'x-gzip'
token_xgzip_len = $ - token_xgzip
token_br: db 'br'
token_br_len = $ - token_br

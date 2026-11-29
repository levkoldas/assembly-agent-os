; Independent gzip/zlib container round-trip and corruption tests.
format ELF64
use64
include '../lib/compression/gzip.inc'
extrn gzip_compress
extrn gzip_decompress
extrn zlib_compress
extrn zlib_decompress
extrn gzip_decompress_spans
extrn zlib_decompress_spans
extrn crc32_ieee

section '.text' executable
public _start
_start:
    cld
    ; gzip round trip
    lea rdi, [payload]
    mov esi, payload_len
    lea rdx, [comp]
    mov ecx, 1024
    lea r8, [clen]
    lea r9, [deflate_work]
    call gzip_compress
    test eax, eax
    jnz fail1
    cmp byte [comp], 0x1F
    jne fail1
    cmp byte [comp + 1], 0x8B
    jne fail1
    lea rdi, [comp]
    mov rsi, [clen]
    lea rdx, [outbuf]
    mov ecx, 1024
    lea r8, [outlen]
    lea r9, [inflate_work]
    call gzip_decompress
    test eax, eax
    jnz fail2
    cmp qword [outlen], payload_len
    jne fail2
    lea rsi, [outbuf]
    lea rdi, [payload]
    mov rcx, payload_len
    repe cmpsb
    jne fail2
    ; zlib round trip
    lea rdi, [payload]
    mov esi, payload_len
    lea rdx, [comp]
    mov ecx, 1024
    lea r8, [clen]
    lea r9, [deflate_work]
    call zlib_compress
    test eax, eax
    jnz fail3
    cmp byte [comp], 0x78
    jne fail3
    lea rdi, [comp]
    mov rsi, [clen]
    lea rdx, [outbuf]
    mov ecx, 1024
    lea r8, [outlen]
    lea r9, [inflate_work]
    call zlib_decompress
    test eax, eax
    jnz fail4
    cmp qword [outlen], payload_len
    jne fail4
    lea rsi, [outbuf]
    lea rdi, [payload]
    mov rcx, payload_len
    repe cmpsb
    jne fail4

    ; empty payloads
    lea rdi, [payload]
    xor esi, esi
    lea rdx, [comp]
    mov ecx, 128
    lea r8, [clen]
    lea r9, [deflate_work]
    call gzip_compress
    test eax, eax
    jnz fail5
    lea rdi, [comp]
    mov rsi, [clen]
    lea rdx, [outbuf]
    mov ecx, 128
    lea r8, [outlen]
    lea r9, [inflate_work]
    call gzip_decompress
    test eax, eax
    jnz fail5
    test qword [outlen], -1
    jnz fail5
    lea rdi, [payload]
    xor esi, esi
    lea rdx, [comp]
    mov ecx, 128
    lea r8, [clen]
    lea r9, [deflate_work]
    call zlib_compress
    test eax, eax
    jnz fail5
    lea rdi, [comp]
    mov rsi, [clen]
    lea rdx, [outbuf]
    mov ecx, 128
    lea r8, [outlen]
    lea r9, [inflate_work]
    call zlib_decompress
    test eax, eax
    jnz fail5
    test qword [outlen], -1
    jnz fail5

    ; gzip trailer corruption
    lea rdi, [payload]
    mov esi, payload_len
    lea rdx, [comp]
    mov ecx, 1024
    lea r8, [clen]
    lea r9, [deflate_work]
    call gzip_compress
    test eax, eax
    jnz fail1
    mov rax, [clen]
    xor byte [comp + rax - 1], 1
    lea rdi, [comp]
    mov rsi, [clen]
    lea rdx, [outbuf]
    mov ecx, 1024
    lea r8, [outlen]
    lea r9, [inflate_work]
    call gzip_decompress
    cmp eax, WEB_ECRC
    jne fail6
    ; gzip magic corruption
    lea rdi, [payload]
    mov esi, payload_len
    lea rdx, [comp]
    mov ecx, 1024
    lea r8, [clen]
    lea r9, [deflate_work]
    call gzip_compress
    test eax, eax
    jnz fail1
    mov byte [comp], 0
    lea rdi, [comp]
    mov rsi, [clen]
    lea rdx, [outbuf]
    mov ecx, 1024
    lea r8, [outlen]
    lea r9, [inflate_work]
    call gzip_decompress
    cmp eax, WEB_EFORMAT
    jne fail6
    ; zlib Adler corruption
    lea rdi, [payload]
    mov esi, payload_len
    lea rdx, [comp]
    mov ecx, 1024
    lea r8, [clen]
    lea r9, [deflate_work]
    call zlib_compress
    test eax, eax
    jnz fail3
    mov rax, [clen]
    xor byte [comp + rax - 1], 1
    lea rdi, [comp]
    mov rsi, [clen]
    lea rdx, [outbuf]
    mov ecx, 1024
    lea r8, [outlen]
    lea r9, [inflate_work]
    call zlib_decompress
    cmp eax, WEB_ECRC
    jne fail6

    ; capacity failures
    lea rdi, [payload]
    mov esi, payload_len
    lea rdx, [comp]
    mov ecx, 4
    lea r8, [clen]
    lea r9, [deflate_work]
    call gzip_compress
    cmp eax, WEB_EOVERFLOW
    jne fail7
    lea rdi, [payload]
    mov esi, payload_len
    lea rdx, [comp]
    mov ecx, 1024
    lea r8, [clen]
    lea r9, [deflate_work]
    call gzip_compress
    test eax, eax
    jnz fail1
    lea rdi, [comp]
    mov rsi, [clen]
    lea rdx, [outbuf]
    mov ecx, payload_len - 1
    lea r8, [outlen]
    lea r9, [inflate_work]
    call gzip_decompress
    cmp eax, WEB_EOVERFLOW
    jne fail7

    ; Segmented input: the same streams split into k-byte spans with an
    ; empty span after each, for k = 1, 3, 7 and 64.
    lea rdi, [payload]
    mov esi, payload_len
    lea rdx, [comp]
    mov ecx, 1024
    lea r8, [clen]
    lea r9, [deflate_work]
    call gzip_compress
    test eax, eax
    jnz fail1
    lea rbx, [split_sizes]
.gz_split:
    movzx ecx, byte [rbx]
    test ecx, ecx
    jz .gz_split_done
    lea rdi, [comp]
    mov rsi, [clen]
    call spans_init
    lea rdi, [spans]
    lea rsi, [outbuf]
    mov edx, 1024
    lea rcx, [outlen]
    lea r8, [inflate_work]
    call gzip_decompress_spans
    test eax, eax
    jnz fail8
    call check_payload
    jne fail8
    inc rbx
    jmp .gz_split
.gz_split_done:
    ; trailing input after the member is malformed
    mov rax, [clen]
    mov byte [comp + rax], 0
    lea rdi, [comp]
    lea rsi, [rax + 1]
    mov ecx, 3
    call spans_init
    lea rdi, [spans]
    lea rsi, [outbuf]
    mov edx, 1024
    lea rcx, [outlen]
    lea r8, [inflate_work]
    call gzip_decompress_spans
    cmp eax, WEB_EFORMAT
    jne fail9
    ; truncated input
    lea rdi, [comp]
    mov rsi, [clen]
    dec rsi
    mov ecx, 5
    call spans_init
    lea rdi, [spans]
    lea rsi, [outbuf]
    mov edx, 1024
    lea rcx, [outlen]
    lea r8, [inflate_work]
    call gzip_decompress_spans
    cmp eax, WEB_EFORMAT
    jne fail9

    ; FEXTRA + FNAME + FCOMMENT + FHCRC header read through 1-byte spans.
    lea rdi, [hdr]
    lea rsi, [gz_hdr_fixed]
    mov ecx, gz_hdr_fixed_len
    rep movsb
    lea rdi, [hdr]
    mov esi, gz_hdr_fixed_len
    call crc32_ieee
    mov [hdr + gz_hdr_fixed_len], ax
    lea rdi, [hdr + gz_hdr_fixed_len + 2]
    lea rsi, [comp + 10]
    mov rcx, [clen]
    sub rcx, 10
    rep movsb
    lea rdi, [hdr]
    mov rsi, [clen]
    add rsi, gz_hdr_fixed_len + 2 - 10
    mov ecx, 1
    call spans_init
    lea rdi, [spans]
    lea rsi, [outbuf]
    mov edx, 1024
    lea rcx, [outlen]
    lea r8, [inflate_work]
    call gzip_decompress_spans
    test eax, eax
    jnz fail10
    call check_payload
    jne fail10
    xor byte [hdr + gz_hdr_fixed_len], 1
    lea rdi, [hdr]
    mov rsi, [clen]
    add rsi, gz_hdr_fixed_len + 2 - 10
    mov ecx, 2
    call spans_init
    lea rdi, [spans]
    lea rsi, [outbuf]
    mov edx, 1024
    lea rcx, [outlen]
    lea r8, [inflate_work]
    call gzip_decompress_spans
    cmp eax, WEB_ECRC
    jne fail10

    ; zlib through spans
    lea rdi, [payload]
    mov esi, payload_len
    lea rdx, [comp]
    mov ecx, 1024
    lea r8, [clen]
    lea r9, [deflate_work]
    call zlib_compress
    test eax, eax
    jnz fail3
    lea rbx, [split_sizes]
.zl_split:
    movzx ecx, byte [rbx]
    test ecx, ecx
    jz .zl_split_done
    lea rdi, [comp]
    mov rsi, [clen]
    call spans_init
    lea rdi, [spans]
    lea rsi, [outbuf]
    mov edx, 1024
    lea rcx, [outlen]
    lea r8, [inflate_work]
    call zlib_decompress_spans
    test eax, eax
    jnz fail11
    call check_payload
    jne fail11
    inc rbx
    jmp .zl_split
.zl_split_done:
    xor eax, eax
    jmp report

; spans_init(rdi=data, rsi=len, ecx=k): the test iterator over data.
spans_init:
    mov [spans + SP_CUR], rdi
    add rsi, rdi
    mov [spans + SP_LIM], rsi
    mov [spans + SP_K], rcx
    mov [spans + DSPAN_PTR], rdi
    mov [spans + DSPAN_END], rdi
    mov qword [spans + SP_EMPTY], 0
    lea rax, [spans_next]
    mov [spans + DSPAN_NEXT], rax
    ret

; spans_next(rdi=iterator): alternates k-byte spans and empty spans.
spans_next:
    mov rax, [rdi + SP_CUR]
    mov [rdi + DSPAN_PTR], rax
    mov [rdi + DSPAN_END], rax
    xor byte [rdi + SP_EMPTY], 1
    jz .ok
    mov rcx, [rdi + SP_LIM]
    sub rcx, rax
    jz .end
    cmp rcx, [rdi + SP_K]
    cmova rcx, [rdi + SP_K]
    add rax, rcx
    mov [rdi + DSPAN_END], rax
    mov [rdi + SP_CUR], rax
.ok:
    xor eax, eax
    ret
.end:
    mov eax, 1
    ret

; check_payload -> ZF set when outbuf/outlen hold the payload.
check_payload:
    cmp qword [outlen], payload_len
    jne .ret
    lea rsi, [outbuf]
    lea rdi, [payload]
    mov ecx, payload_len
    repe cmpsb
.ret:
    ret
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
    jmp report
fail7: mov eax, 7
    jmp report
fail8: mov eax, 8
    jmp report
fail9: mov eax, 9
    jmp report
fail10: mov eax, 10
    jmp report
fail11: mov eax, 11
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

section '.rodata'
payload: db 'hello, gzip and zlib! '
      db 'This payload repeats to exercise the DEFLATE match finder. '
      db 'hello, gzip and zlib! This payload repeats to exercise the DEFLATE match finder.'
payload_len = $ - payload
split_sizes: db 1, 3, 7, 64, 0
; FLG = FHCRC | FEXTRA | FNAME | FCOMMENT; XLEN 3
gz_hdr_fixed: db 0x1F, 0x8B, 8, 0x1E, 0, 0, 0, 0, 0, 0xFF
      db 3, 0, 'xyz', 'name', 0, 'note', 0
gz_hdr_fixed_len = $ - gz_hdr_fixed

SP_CUR   = DSPAN_SIZE
SP_LIM   = DSPAN_SIZE + 8
SP_K     = DSPAN_SIZE + 16
SP_EMPTY = DSPAN_SIZE + 24
SP_SIZE  = DSPAN_SIZE + 32

section '.bss' writeable align 16
comp: rb 4096
hdr: rb 4096
spans: rb SP_SIZE
outbuf: rb 4096
clen: rq 1
outlen: rq 1
result: rd 1
deflate_work: rb DEFLATE_ENCODE_WORKSPACE
inflate_work: rb DEFLATE_DECODE_WORKSPACE

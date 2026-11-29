; gzip.asm - one-shot gzip and zlib containers over DEFLATE.
;
; The shared DEFLATE implementation lives in lib/compression/deflate.asm.
; These container routines call it directly.  Container logic has no writable
; state; compress calls take an exclusive workspace in R9 and can run
; independently.  Both compressors emit pigz-style chunked streams
; (deflate_chunk_at): gzip_compress encodes the chunks in order, and the
; gzip_compress_plan/part/merge operation (lib/base/parts.inc) encodes them
; in parallel into private slots with the same bytes, joining the chunk
; CRC-32s with crc32_combine.

format ELF64
use64

include 'gzip.inc'
extrn deflate_encode_part
extrn deflate_chunk_count
extrn deflate_chunk_at
extrn deflate_decode_spans
extrn deflate_span_end
extrn deflate_span_read
extrn deflate_span_at_end
extrn crc32_ieee
extrn crc32_ieee_update
extrn crc32_combine
extrn adler32

public gzip_compress
public gzip_compress_plan
public gzip_compress_part
public gzip_compress_merge
public gzip_decompress
public zlib_compress
public zlib_decompress
public gzip_decompress_spans
public zlib_decompress_spans

section '.text' executable

; deflate_chunked(rdi=src, rsi=len, rdx=dst, rcx=cap, r8=&out_len,
; r9=workspace) -> eax CODEC status: the chunked raw stream, chunk by chunk
; in place.
DC_SRC   = 0
DC_LEN   = 8
DC_DST   = 16
DC_END   = 24
DC_OUT   = 32
DC_WS    = 40
DC_CHUNK = 48
DC_N     = 56
DC_CLEN  = 64
DC_LOCAL = 72
deflate_chunked:
    push rbx
    push r12
    sub rsp, DC_LOCAL
    mov [rsp+DC_SRC], rdi
    mov [rsp+DC_LEN], rsi
    mov [rsp+DC_OUT], r8
    mov [rsp+DC_WS], r9
    mov rbx, rdx                    ; output cursor
    lea rax, [rdx+rcx]
    mov [rsp+DC_END], rax
    mov [rsp+DC_DST], rdx
    mov rdi, rsi
    xor esi, esi
    call deflate_chunk_count
    mov [rsp+DC_N], rax
    mov qword [rsp+DC_CHUNK], 0
.chunk:
    mov rax, [rsp+DC_CHUNK]
    cmp rax, [rsp+DC_N]
    jae .done
    mov rdi, [rsp+DC_LEN]
    xor esi, esi
    mov edx, eax
    call deflate_chunk_at
    mov rdi, [rsp+DC_SRC]
    add rdi, rax
    mov rsi, rdx
    mov rdx, rbx
    mov r12, rcx
    mov rcx, [rsp+DC_END]
    sub rcx, rbx
    lea r8, [rsp+DC_CLEN]
    mov r9, [rsp+DC_WS]
    sub rsp, 8
    push r12
    call deflate_encode_part
    add rsp, 16
    test eax, eax
    jnz .out
    add rbx, [rsp+DC_CLEN]
    inc qword [rsp+DC_CHUNK]
    jmp .chunk
.done:
    mov rax, rbx
    sub rax, [rsp+DC_DST]
    mov rcx, [rsp+DC_OUT]
    mov [rcx], rax
    xor eax, eax
.out:
    add rsp, DC_LOCAL
    pop r12
    pop rbx
    ret

; ------------------------------------------------------- parallel gzip write ---
; gzip_compress_plan(rdi=GZIP_PAR, esi=parts) -> eax 0 | WEB_EINVAL
; One phase: part p encodes chunks [p*n/P, (p+1)*n/P) of the chunked stream
; into their shared slots (GZP_META_SIZE bytes of metadata per chunk, then
; DEFLATE_CHUNK_BOUND bytes per chunk) and checks each chunk's CRC-32.
gzip_compress_plan:
    push rbx
    mov rbx, rdi
    mov rax, [rbx+GZP_SRC]
    test rax, rax
    jnz .src_ok
    cmp qword [rbx+GZP_LEN], 0
    jne .einval
.src_ok:
    cmp qword [rbx+GZP_DST], 0
    je .einval
    test esi, esi
    jz .einval
    push rsi
    mov rdi, [rbx+GZP_LEN]
    xor esi, esi
    call deflate_chunk_count
    pop rsi
    mov [rbx+GZP_NCHUNK], eax
    cmp esi, eax
    cmova esi, eax
    mov [rbx+PT_PARTS], esi
    mov dword [rbx+PT_PHASE], 0
    mov qword [rbx+PT_PART_WORK], DEFLATE_ENCODE_WORKSPACE
    imul rax, GZP_META_SIZE + DEFLATE_CHUNK_BOUND
    mov [rbx+PT_SHARED_WORK], rax
    xor eax, eax
    pop rbx
    ret
.einval:
    mov eax, WEB_EINVAL
    pop rbx
    ret

; gzip_compress_part(rdi=GZIP_PAR, esi=part, rdx=work) -> eax 0 | WEB_*
GP_CTX   = 0
GP_WORK  = 8
GP_C     = 16
GP_END   = 24
GP_LOCAL = 32
gzip_compress_part:
    push rbx
    push r12
    push r13
    sub rsp, GP_LOCAL
    mov rbx, rdi
    mov [rsp+GP_WORK], rdx
    mov ecx, [rbx+PT_PARTS]
    mov r8d, [rbx+GZP_NCHUNK]
    mov eax, esi
    mul r8d
    div ecx
    mov [rsp+GP_C], eax             ; first chunk
    lea eax, [esi+1]
    mul r8d
    div ecx
    mov [rsp+GP_END], eax
.chunk:
    mov eax, [rsp+GP_C]
    cmp eax, [rsp+GP_END]
    jae .ok
    mov rdi, [rbx+GZP_LEN]
    xor esi, esi
    mov edx, eax
    call deflate_chunk_at
    mov r12, [rbx+GZP_SRC]
    add r12, rax                    ; chunk data
    mov r13, rdx                    ; chunk bytes
    mov eax, [rsp+GP_C]
    imul rax, GZP_META_SIZE
    mov r8, [rbx+PT_SHARED]
    add r8, rax                     ; chunk metadata: encoded length first
    mov eax, [rbx+GZP_NCHUNK]
    imul rax, GZP_META_SIZE
    mov edx, [rsp+GP_C]
    imul rdx, DEFLATE_CHUNK_BOUND
    add rdx, rax
    add rdx, [rbx+PT_SHARED]        ; chunk slot
    mov rdi, r12
    mov rsi, r13
    mov r9, [rsp+GP_WORK]
    sub rsp, 8
    push rcx
    mov ecx, DEFLATE_CHUNK_BOUND
    call deflate_encode_part
    add rsp, 16
    test eax, eax
    jnz .overflow
    mov rdi, r12
    mov rsi, r13
    call crc32_ieee
    mov ecx, [rsp+GP_C]
    imul rcx, GZP_META_SIZE
    add rcx, [rbx+PT_SHARED]
    mov [rcx+GZP_META_CRC], eax
    inc dword [rsp+GP_C]
    jmp .chunk
.ok:
    xor eax, eax
    jmp .out
.overflow:
    mov eax, WEB_EOVERFLOW
.out:
    add rsp, GP_LOCAL
    pop r13
    pop r12
    pop rbx
    ret

; gzip_compress_merge(rdi=GZIP_PAR) -> eax 0 | WEB_EOVERFLOW: the member
; (the gzip_compress framing) around the concatenated chunks, CRC-32 by
; crc32_combine.
gzip_compress_merge:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov rbx, rdi
    mov r12, [rbx+PT_SHARED]        ; chunk metadata
    mov r13d, [rbx+GZP_NCHUNK]
    mov rax, r13
    imul rax, GZP_META_SIZE
    lea r14, [r12+rax]              ; first slot
    ; total size
    mov eax, 18
    xor ecx, ecx
.size:
    cmp ecx, r13d
    jae .sized
    mov rdx, rcx
    imul rdx, GZP_META_SIZE
    add rax, [r12+rdx+GZP_META_LEN]
    inc ecx
    jmp .size
.sized:
    cmp rax, [rbx+GZP_CAP]
    ja .overflow
    mov [rbx+GZP_OUTLEN], rax
    mov rdi, [rbx+GZP_DST]
    mov dword [rdi], 0x00088B1F     ; ID1 ID2 CM=8 FLG=0
    mov dword [rdi + 4], 0          ; MTIME
    mov word [rdi + 8], 0xFF00      ; XFL=0, OS=255
    add rdi, 10
    xor r15d, r15d                  ; chunk
    xor ebp, ebp                    ; running CRC-32 of the empty prefix
.copy:
    cmp r15d, r13d
    jae .trailer
    mov rax, r15
    imul rax, GZP_META_SIZE
    mov rcx, [r12+rax+GZP_META_LEN]
    mov rsi, r15
    imul rsi, DEFLATE_CHUNK_BOUND
    add rsi, r14
    rep movsb
    mov [rsp], rdi
    mov edi, r15d
    mov rdx, [rbx+GZP_LEN]
    call gzp_chunk_len
    mov rdx, rax
    mov rax, r15
    imul rax, GZP_META_SIZE
    mov esi, [r12+rax+GZP_META_CRC]
    mov edi, ebp
    call crc32_combine
    mov ebp, eax
    mov rdi, [rsp]
    inc r15d
    jmp .copy
.trailer:
    mov [rdi], ebp
    mov rax, [rbx+GZP_LEN]
    mov [rdi + 4], eax
    xor eax, eax
    jmp .out
.overflow:
    mov eax, WEB_EOVERFLOW
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; gzp_chunk_len(edi=chunk, rdx=stream bytes) -> rax chunk bytes
gzp_chunk_len:
    mov eax, edi
    mov rdi, rdx
    xor esi, esi
    mov edx, eax
    sub rsp, 8
    call deflate_chunk_at
    add rsp, 8
    mov rax, rdx
    ret

; -------------------------------------------------------------- gzip write ---
gzip_compress:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    test r8, r8
    jz .einval
    test r9, r9
    jz .einval
    mov [rsp + 8], r9
    test rsi, rsi
    jz .args_ok
    test rdi, rdi
    jz .einval
.args_ok:
    test rdx, rdx
    jz .einval
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov r15, r8
    cmp r14, 18
    jb .overflow
    lea rdx, [r13 + 10]
    mov rcx, r14
    sub rcx, 18
    lea r8, [rsp]
    mov r9, [rsp + 8]
    call deflate_chunked
    test eax, eax
    jnz .overflow
    mov rbp, [rsp]
    lea rax, [rbp + 18]
    cmp rax, r14
    ja .overflow
    mov byte [r13], 0x1F
    mov byte [r13 + 1], 0x8B
    mov byte [r13 + 2], 8
    mov byte [r13 + 3], 0
    mov dword [r13 + 4], 0
    mov byte [r13 + 8], 0
    mov byte [r13 + 9], 0xFF
    mov rdi, rbx
    mov rsi, r12
    call crc32_ieee
    mov [r13 + 10 + rbp], eax
    mov eax, r12d
    mov [r13 + 14 + rbp], eax
    lea rax, [rbp + 18]
    mov [r15], rax
    xor eax, eax
    jmp .ret
.einval:
    mov eax, WEB_EINVAL
    jmp .ret
.overflow:
    mov eax, WEB_EOVERFLOW
.ret:
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ------------------------------------------------------------- gzip read ---
; gzip_decompress(rdi=src, rsi=len, rdx=dst, rcx=cap, r8=&out_len,
; r9=workspace): one contiguous span over gzip_decompress_spans.
gzip_decompress:
    lea rax, [gzip_decompress_spans]
    jmp container_one_span

; container_one_span(rdi=src, rsi=len, rdx=dst, rcx=cap, r8=&out_len,
; r9=workspace, rax=span decoder): runs the decoder over a single-span
; iterator.
container_one_span:
    sub rsp, DSPAN_SIZE
    lea r10, [rdi+rsi]
    cmp r10, rdi
    jb .einval
    mov [rsp+DSPAN_PTR], rdi
    mov [rsp+DSPAN_END], r10
    lea r10, [deflate_span_end]
    mov [rsp+DSPAN_NEXT], r10
    mov rdi, rsp
    mov rsi, rdx
    mov rdx, rcx
    mov rcx, r8
    mov r8, r9
    call rax
    add rsp, DSPAN_SIZE
    ret
.einval:
    mov eax, WEB_EINVAL
    add rsp, DSPAN_SIZE
    ret

; gzip_decompress_spans(rdi=DEFLATE_SPANS*, rsi=dst, rdx=cap, rcx=&out_len,
; r8=workspace)
; RFC 1952 member read from the iterator; the whole input must be consumed.
GZ_OUT    = 0
GZ_CAP    = 8
GZ_OUTLEN = 16
GZ_FLAGS  = 24
GZ_CRC    = 28
GZ_LEN    = 32
GZ_BUF    = 40                       ; 64 bytes
GZ_WS     = 104
GZ_LOCAL  = 120

gzip_decompress_spans:
    push rbx
    push rbp
    push r12
    push r13
    sub rsp, GZ_LOCAL
    mov rbp, rsp
    test rcx, rcx
    jz .einval
    test r8, r8
    jz .einval
    mov [rsp+GZ_WS], r8
    mov rbx, rdi
    mov [rsp+GZ_OUT], rsi
    mov [rsp+GZ_CAP], rdx
    mov [rsp+GZ_OUTLEN], rcx
    mov dword [rsp+GZ_CRC], 0xFFFFFFFF
    mov edx, 10
    call .take
    jnz .format
    cmp byte [rsp+GZ_BUF], 0x1F
    jne .format
    cmp byte [rsp+GZ_BUF+1], 0x8B
    jne .format
    cmp byte [rsp+GZ_BUF+2], 8
    jne .format
    movzx eax, byte [rsp+GZ_BUF+3]
    test al, 0xE0
    jnz .format
    mov [rsp+GZ_FLAGS], eax
    test eax, 4                      ; FEXTRA
    jz .no_extra
    mov edx, 2
    call .take
    jnz .format
    movzx r12d, word [rsp+GZ_BUF]
.extra:
    test r12d, r12d
    jz .no_extra
    mov edx, 64
    cmp r12d, edx
    cmovb edx, r12d
    sub r12d, edx
    call .take
    jnz .format
    jmp .extra
.no_extra:
    test dword [rsp+GZ_FLAGS], 8     ; FNAME
    jz .no_name
    call .skip_z
    jnz .format
.no_name:
    test dword [rsp+GZ_FLAGS], 16    ; FCOMMENT
    jz .no_comment
    call .skip_z
    jnz .format
.no_comment:
    test dword [rsp+GZ_FLAGS], 2     ; FHCRC: low 16 bits of the header CRC-32
    jz .no_hcrc
    mov r12d, [rsp+GZ_CRC]
    not r12d
    mov edx, 2
    call .take
    jnz .format
    cmp r12w, [rsp+GZ_BUF]
    jne .ecrc
.no_hcrc:
    mov rdi, rbx
    mov rsi, [rsp+GZ_OUT]
    mov rdx, [rsp+GZ_CAP]
    lea rcx, [rsp+GZ_LEN]
    mov r8, [rsp+GZ_WS]
    call deflate_decode_spans
    test eax, eax
    jnz .deflate_error
    mov rdi, rbx
    lea rsi, [rsp+GZ_BUF]
    mov edx, 8
    call deflate_span_read
    test eax, eax
    jnz .format
    mov rdi, rbx
    call deflate_span_at_end
    test eax, eax
    jnz .format
    mov rdi, [rsp+GZ_OUT]
    mov rsi, [rsp+GZ_LEN]
    call crc32_ieee
    cmp eax, [rsp+GZ_BUF]
    jne .ecrc
    mov eax, [rsp+GZ_LEN]
    cmp eax, [rsp+GZ_BUF+4]
    jne .ecrc
    mov rax, [rsp+GZ_OUTLEN]
    mov rcx, [rsp+GZ_LEN]
    mov [rax], rcx
    xor eax, eax
    jmp .ret
; .take(edx=n <= 64): next n header bytes into GZ_BUF, folded into GZ_CRC.
; ZF clear on truncation.  Called with rsp = frame - 8 (from the body) or
; frame - 24 (from .skip_z): the sub keeps calls 16-byte aligned.
.take:
    sub rsp, 8
    mov r13d, edx
    mov rdi, rbx
    lea rsi, [rbp+GZ_BUF]
    call deflate_span_read
    test eax, eax
    jnz .take_ret
    mov edi, [rbp+GZ_CRC]
    lea rsi, [rbp+GZ_BUF]
    mov edx, r13d
    call crc32_ieee_update
    mov [rbp+GZ_CRC], eax
    xor eax, eax
.take_ret:
    lea rsp, [rsp+8]
    ret
; .skip_z: header bytes through the terminating zero; ZF clear on truncation.
.skip_z:
    sub rsp, 8
.skip_byte:
    mov edx, 1
    call .take
    jnz .skip_ret
    cmp byte [rbp+GZ_BUF], 0
    jne .skip_byte
    xor eax, eax
.skip_ret:
    lea rsp, [rsp+8]
    ret
.deflate_error:
    cmp eax, CODEC_EOVERFLOW
    je .overflow
    jmp .format
.einval:
    mov eax, WEB_EINVAL
    jmp .ret
.overflow:
    mov eax, WEB_EOVERFLOW
    jmp .ret
.format:
    mov eax, WEB_EFORMAT
    jmp .ret
.ecrc:
    mov eax, WEB_ECRC
.ret:
    add rsp, GZ_LOCAL
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; -------------------------------------------------------------- zlib write ---
zlib_compress:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    test r8, r8
    jz .einval
    test r9, r9
    jz .einval
    mov [rsp + 8], r9
    test rsi, rsi
    jz .args_ok
    test rdi, rdi
    jz .einval
.args_ok:
    test rdx, rdx
    jz .einval
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov r15, r8
    cmp r14, 6
    jb .overflow
    lea rdx, [r13 + 2]
    mov rcx, r14
    sub rcx, 6
    lea r8, [rsp]
    mov r9, [rsp + 8]
    call deflate_chunked
    test eax, eax
    jnz .overflow
    mov rbp, [rsp]
    lea rax, [rbp + 6]
    cmp rax, r14
    ja .overflow
    mov byte [r13], 0x78
    mov byte [r13 + 1], 0x9C
    mov rdi, rbx
    mov rsi, r12
    call adler32
    bswap eax
    mov [r13 + 2 + rbp], eax
    lea rax, [rbp + 6]
    mov [r15], rax
    xor eax, eax
    jmp .ret
.einval:
    mov eax, WEB_EINVAL
    jmp .ret
.overflow:
    mov eax, WEB_EOVERFLOW
.ret:
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ------------------------------------------------------------- zlib read ---
; zlib_decompress(rdi=src, rsi=len, rdx=dst, rcx=cap, r8=&out_len,
; r9=workspace): one contiguous span over zlib_decompress_spans.
zlib_decompress:
    lea rax, [zlib_decompress_spans]
    jmp container_one_span

; zlib_decompress_spans(rdi=DEFLATE_SPANS*, rsi=dst, rdx=cap, rcx=&out_len,
; r8=workspace)
; RFC 1950 stream read from the iterator; the whole input must be consumed.
ZL_OUT    = 0
ZL_CAP    = 8
ZL_OUTLEN = 16
ZL_LEN    = 24
ZL_BUF    = 32
ZL_WS     = 48
ZL_LOCAL  = 64

zlib_decompress_spans:
    push rbx
    sub rsp, ZL_LOCAL
    test rcx, rcx
    jz .einval
    test r8, r8
    jz .einval
    mov [rsp+ZL_WS], r8
    mov rbx, rdi
    mov [rsp+ZL_OUT], rsi
    mov [rsp+ZL_CAP], rdx
    mov [rsp+ZL_OUTLEN], rcx
    lea rsi, [rsp+ZL_BUF]
    mov edx, 2
    call deflate_span_read
    test eax, eax
    jnz .format
    movzx eax, byte [rsp+ZL_BUF]
    movzx edx, byte [rsp+ZL_BUF+1]
    shl eax, 8
    or eax, edx
    xor edx, edx
    mov ecx, 31
    div ecx
    test edx, edx
    jnz .format
    movzx eax, byte [rsp+ZL_BUF]
    mov ecx, eax
    and ecx, 0x0F
    cmp ecx, 8
    jne .format
    shr eax, 4
    cmp eax, 7
    ja .format
    test byte [rsp+ZL_BUF+1], 0x20  ; FDICT
    jnz .format
    mov rdi, rbx
    mov rsi, [rsp+ZL_OUT]
    mov rdx, [rsp+ZL_CAP]
    lea rcx, [rsp+ZL_LEN]
    mov r8, [rsp+ZL_WS]
    call deflate_decode_spans
    test eax, eax
    jnz .deflate_error
    mov rdi, rbx
    lea rsi, [rsp+ZL_BUF]
    mov edx, 4
    call deflate_span_read
    test eax, eax
    jnz .format
    mov rdi, rbx
    call deflate_span_at_end
    test eax, eax
    jnz .format
    mov rdi, [rsp+ZL_OUT]
    mov rsi, [rsp+ZL_LEN]
    call adler32
    mov edx, [rsp+ZL_BUF]
    bswap edx
    cmp eax, edx
    jne .ecrc
    mov rax, [rsp+ZL_OUTLEN]
    mov rcx, [rsp+ZL_LEN]
    mov [rax], rcx
    xor eax, eax
    jmp .ret
.deflate_error:
    cmp eax, CODEC_EOVERFLOW
    je .overflow
    jmp .format
.einval:
    mov eax, WEB_EINVAL
    jmp .ret
.overflow:
    mov eax, WEB_EOVERFLOW
    jmp .ret
.format:
    mov eax, WEB_EFORMAT
    jmp .ret
.ecrc:
    mov eax, WEB_ECRC
.ret:
    add rsp, ZL_LOCAL
    pop rbx
    ret

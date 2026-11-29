; Independent tests for the Zstandard framing stage: XXH64 vectors,
; raw/RLE frames, content checksum verification, malformed frames,
; trailing data, dictionary rejection and capacity boundaries.
format ELF64
use64
include '../lib/compression/zstd_encode.inc'
extrn zstd_decompress
extrn zstd_compress
extrn zstd_xxh64

section '.text' executable
public _start
_start:
    cld
    ; --- XXH64 known vectors ---
    lea rdi, [empty]
    xor esi, esi
    call zstd_xxh64
    mov rax, rax
    mov rdx, 0xEF46DB3751D8E999
    cmp rax, rdx
    jne fail1
    lea rdi, [str_a]
    mov esi, 1
    call zstd_xxh64
    mov rdx, 0xD24EC4F1A98C6E5B
    cmp rax, rdx
    jne fail2
    lea rdi, [str_abc]
    mov esi, 3
    call zstd_xxh64
    mov rdx, 0x44BC2CF5AD770999
    cmp rax, rdx
    jne fail3

    ; --- raw/RLE hand-built frame: "AAAAA" via RLE, no checksum ---
    lea rdi, [rle_frame]
    mov byte [rdi], 0x28
    mov byte [rdi + 1], 0xB5
    mov byte [rdi + 2], 0x2F
    mov byte [rdi + 3], 0xFD
    mov byte [rdi + 4], 0x20
    mov byte [rdi + 5], 5
    mov byte [rdi + 6], 0x2B
    mov byte [rdi + 7], 0
    mov byte [rdi + 8], 0
    mov byte [rdi + 9], 'A'
    lea rdi, [rle_frame]
    mov esi, 10
    lea rdx, [dstbuf]
    mov ecx, 64
    lea r8, [out_len]
    xor r9d, r9d
    call zstd_decompress
    test eax, eax
    jnz fail4
    cmp qword [out_len], 5
    jne fail4
    cmp dword [dstbuf], 'AAAA'
    jne fail4
    cmp byte [dstbuf + 4], 'A'
    jne fail4

    ; --- frame with content checksum ---
    ; magic 28 B5 2F FD, descriptor 0x24 (single segment + checksum),
    ; FCS=3, raw last block size 3, "abc", XXH64 low 32 bits.
    lea rdi, [sum_frame]
    mov byte [rdi], 0x28
    mov byte [rdi + 1], 0xB5
    mov byte [rdi + 2], 0x2F
    mov byte [rdi + 3], 0xFD
    mov byte [rdi + 4], 0x24
    mov byte [rdi + 5], 3
    mov eax, (3 shl 3) or 1
    mov byte [rdi + 6], al
    mov byte [rdi + 7], 0
    mov byte [rdi + 8], 0
    mov byte [rdi + 9], 'a'
    mov byte [rdi + 10], 'b'
    mov byte [rdi + 11], 'c'
    lea rdi, [str_abc]
    mov esi, 3
    call zstd_xxh64
    lea rdi, [sum_frame]
    mov [rdi + 12], eax
    mov esi, 16
    lea rdx, [dstbuf]
    mov ecx, 64
    lea r8, [out_len]
    xor r9d, r9d
    call zstd_decompress
    test eax, eax
    jnz fail5
    cmp qword [out_len], 3
    jne fail5
    ; corrupt checksum
    lea rdi, [sum_frame]
    xor byte [rdi + 12], 0xFF
    mov esi, 16
    lea rdx, [dstbuf]
    mov ecx, 64
    lea r8, [out_len]
    xor r9d, r9d
    call zstd_decompress
    cmp eax, ZSTD_ERR_CHECK
    jne fail6

    ; --- output capacity ---
    lea rdi, [rle_frame]
    mov esi, 10
    lea rdx, [dstbuf]
    mov ecx, 4
    lea r8, [out_len]
    xor r9d, r9d
    call zstd_decompress
    cmp eax, ZSTD_ERR_CAP
    jne fail7

    ; --- trailing byte ---
    lea rdi, [rle_frame]
    mov esi, 11
    lea rdx, [dstbuf]
    mov ecx, 64
    lea r8, [out_len]
    xor r9d, r9d
    call zstd_decompress
    cmp eax, ZSTD_ERR_FMT
    jne fail8

    ; --- nonzero dictionary id ---
    lea rdi, [dict_frame]
    mov byte [rdi], 0x28
    mov byte [rdi + 1], 0xB5
    mov byte [rdi + 2], 0x2F
    mov byte [rdi + 3], 0xFD
    mov byte [rdi + 4], 0x21   ; single segment + one-byte dict id
    mov byte [rdi + 5], 7
    mov byte [rdi + 6], 5
    mov byte [rdi + 7], 0x2B
    mov byte [rdi + 8], 0
    mov byte [rdi + 9], 0
    mov byte [rdi + 10], 'A'
    lea rdi, [dict_frame]
    mov esi, 11
    lea rdx, [dstbuf]
    mov ecx, 64
    lea r8, [out_len]
    xor r9d, r9d
    call zstd_decompress
    cmp eax, ZSTD_ERR_FMT
    jne fail9

    ; --- compressed block type unsupported at this stage ---
    lea rdi, [comp_frame]
    mov byte [rdi], 0x28
    mov byte [rdi + 1], 0xB5
    mov byte [rdi + 2], 0x2F
    mov byte [rdi + 3], 0xFD
    mov byte [rdi + 4], 0x20
    mov byte [rdi + 5], 5
    mov eax, (5 shl 3) or (2 shl 1) or 1
    mov byte [rdi + 6], al
    mov byte [rdi + 7], 0
    mov byte [rdi + 8], 0
    lea rdi, [comp_frame]
    mov esi, 9
    lea rdx, [dstbuf]
    mov ecx, 64
    lea r8, [out_len]
    xor r9d, r9d
    call zstd_decompress
    cmp eax, ZSTD_ERR_ARG
    jne fail10

    ; --- encoder round trips up to the input bound, refusal beyond it ---
    mov dword [sizes], 0
.size_loop:
    mov ebx, [size_idx]
    cmp ebx, SIZE_COUNT
    jae .sizes_done
    mov eax, [size_table + rbx*4]
    mov [cur_len], eax
    ; fill pattern
    lea rdi, [src]
    xor ecx, ecx
.fill:
    cmp ecx, eax
    jae .filled
    mov edx, ecx
    imul edx, edx, 31
    add edx, 7
    mov [rdi + rcx], dl
    inc ecx
    jmp .fill
.filled:
    lea rdi, [src]
    mov esi, eax
    lea rdx, [comp]
    mov ecx, COMP_CAP
    lea r8, [out_len]
    lea r9, [work]
    mov qword [out_len], -1
    call zstd_compress
    cmp dword [cur_len], ZSTD_COMPRESS_SRC_MAX
    jbe .admitted
    ; inputs above the one-block bound are refused before anything is written
    cmp eax, ZSTD_ERR_ARG
    jne fail11
    cmp qword [out_len], -1
    jne fail11
    inc dword [size_idx]
    jmp .size_loop
.admitted:
    test eax, eax
    jnz fail11
    mov eax, [cur_len]
    mov [cur_len], eax
    lea rdi, [comp]
    mov esi, [out_len]
    lea rdx, [dstbuf]
    mov ecx, BIG
    lea r8, [out_len]
    lea r9, [ctx]
    call zstd_decompress
    test eax, eax
    jnz fail12
    mov eax, [cur_len]
    cmp qword [out_len], rax
    jne fail12
    lea rsi, [src]
    lea rdi, [dstbuf]
    mov ecx, eax
    repe cmpsb
    jne fail12
    inc dword [size_idx]
    jmp .size_loop
.sizes_done:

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
    jmp report
fail12: mov eax, 12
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
empty:     db 0
str_a:     db 'a'
str_abc:   db 'abc'
align 16
size_table: dd 0, 1, 2, 3, 7, 8, 15, 16, 31, 32, 33, 255, 256, 1000, 65535, 65536, 131072, 131073, 200000
SIZE_COUNT = ($ - size_table) / 4

section '.bss' writeable align 16
BIG = 200000
COMP_CAP = BIG + ZSTD_CFRAME_OVERHEAD
result:   rd 1
out_len:  rq 1
cur_len:  rd 1
size_idx: rd 1
sizes:    rd 4
align 16
ctx:      rb ZSTD_CTX_SIZE
align 16
work:     rb ZSTD_CWORK_SIZE
dstbuf:   rb BIG
src:      rb BIG
comp:     rb COMP_CAP
rle_frame:  rb 32
sum_frame:  rb 32
dict_frame: rb 32
comp_frame: rb 32

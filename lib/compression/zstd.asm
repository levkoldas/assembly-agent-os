; zstd.asm - Zstandard frame decoder (RFC 8878), prepared dictionaries,
; shared FSE/Huffman table construction and XXH64.
;
; Decodes one frame: raw, RLE and compressed blocks (Huffman literals and
; FSE-coded sequences) with the content checksum.  zstd_decompress and
; zstd_decompress_dict share one frame decoder; the history source (empty
; or a prepared dictionary's content, repeat offsets and entropy tables) is
; a parameter of the frame, not a second decoder.  zstd_dict_load validates
; RFC 8878 section 5 dictionaries and builds both the decoder tables and the
; encoder tables (zs_fse_ctable, zs_huf_ctable, also used by
; lib/compression/zstd_encode.asm) inside the caller's record.
;
; The predefined distributions and sequence code tables are emitted once
; here (zs_ll_norm, zs_of_norm, zs_ml_norm, zs_ll_base, zs_ll_extra,
; zs_ml_base, zs_ml_extra) and shared with the encoder.
;
; Every length is checked before pointer arithmetic; no allocation, no
; global mutable state.

format ELF64
use64

include 'zstd.inc'

public zstd_decompress
public zstd_decompress_dict
public zstd_xxh64
public zstd_dict_load
; Shared with lib/compression/zstd_encode.asm (one owner per table/builder).
public zs_fse_ctable
public zs_huf_ctable
public zs_ll_norm
public zs_of_norm
public zs_ml_norm
public zs_ll_base
public zs_ll_extra
public zs_ml_base
public zs_ml_extra

section '.text' executable

; ---------------------------------------------------------------- XXH64 ----
XXP1 = 11400714785074694791
XXP2 = 14029467366897019727
XXP3 = 1609587929392839161
XXP4 = 9650029242287828579
XXP5 = 2870177450012600261

; zstd_xxh64(rdi=data, rsi=len) -> RAX = XXH64(data, len, 0)
zstd_xxh64:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi             ; data
    mov r13, rsi             ; length
    cmp r13, 32
    jb .small
    mov rbx, [xxp1]
    add rbx, [xxp2]            ; v1
    mov rbp, [xxp2]            ; v2
    xor r9, r9               ; v3
    mov r10, [xxp1]
    neg r10                  ; v4 = -P1
    mov r11, r13
    shr r11, 5               ; lane count
    mov r8, r12              ; pointer
.lanes:
    mov rax, [r8]
    imul rax, [xxp2]
    add rbx, rax
    rol rbx, 31
    imul rbx, [xxp1]
    mov rax, [r8 + 8]
    imul rax, [xxp2]
    add rbp, rax
    rol rbp, 31
    imul rbp, [xxp1]
    mov rax, [r8 + 16]
    imul rax, [xxp2]
    add r9, rax
    rol r9, 31
    imul r9, [xxp1]
    mov rax, [r8 + 24]
    imul rax, [xxp2]
    add r10, rax
    rol r10, 31
    imul r10, [xxp1]
    add r8, 32
    dec r11
    jnz .lanes
    push r10
    push r9
    push rbp
    push rbx
    rol rbx, 1
    rol rbp, 7
    rol r9, 12
    rol r10, 18
    mov r14, rbx
    add r14, rbp
    add r14, r9
    add r14, r10
    ; mergeRound consumes the original lane values
    pop rax
    imul rax, [xxp2]
    rol rax, 31
    imul rax, [xxp1]
    xor r14, rax
    imul r14, [xxp1]
    add r14, [xxp4]
    pop rax
    imul rax, [xxp2]
    rol rax, 31
    imul rax, [xxp1]
    xor r14, rax
    imul r14, [xxp1]
    add r14, [xxp4]
    pop rax
    imul rax, [xxp2]
    rol rax, 31
    imul rax, [xxp1]
    xor r14, rax
    imul r14, [xxp1]
    add r14, [xxp4]
    pop rax
    imul rax, [xxp2]
    rol rax, 31
    imul rax, [xxp1]
    xor r14, rax
    imul r14, [xxp1]
    add r14, [xxp4]
    mov r12, r8
    add r14, r13             ; accumulator includes full length
    and r13, 31
    jmp .after_init
.small:
    mov r14, [xxp5]
    add r14, r13             ; seed 0 + len
.after_init:
    ; 8-byte chunks
    cmp r13, 8
    jb .tail4
.loop8:
    mov rax, [r12]
    imul rax, [xxp2]
    rol rax, 31
    imul rax, [xxp1]
    xor r14, rax
    rol r14, 27
    imul r14, [xxp1]
    add r14, [xxp4]
    add r12, 8
    sub r13, 8
    cmp r13, 8
    jae .loop8
.tail4:
    cmp r13, 4
    jb .tail1
    mov eax, [r12]
    imul rax, [xxp1]
    xor r14, rax
    rol r14, 23
    imul r14, [xxp2]
    add r14, [xxp3]
    add r12, 4
    sub r13, 4
.tail1:
    test r13, r13
    jz .final
.tailb:
    movzx eax, byte [r12]
    imul rax, [xxp5]
    xor r14, rax
    rol r14, 11
    imul r14, [xxp1]
    inc r12
    dec r13
    jnz .tailb
.final:
    mov rax, r14
    mov rdx, rax
    shr rdx, 33
    xor rax, rdx
    imul rax, [xxp2]
    mov rdx, rax
    shr rdx, 29
    xor rax, rdx
    imul rax, [xxp3]
    mov rdx, rax
    shr rdx, 32
    xor rax, rdx
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; -------------------------------------------------------------- decoder ----
; Frame-level locals below the six saved registers.
FR_FCS  = 0      ; declared content size (valid when the descriptor has one)
FR_DICT = 8      ; prepared dictionary record or 0
FR_CTX  = 16     ; decoder context or 0
FR_SIZE = 24

zstd_decompress:
    xor eax, eax
    jmp zs_frame

zstd_decompress_dict:
    mov rax, [rsp + 8]
    test r9, r9
    jz .arg
    test rax, rax
    jz .arg
    cmp dword [rax + ZSTD_DICT_ID], 0
    je .arg
    jmp zs_frame
.arg:
    mov eax, ZSTD_ERR_ARG
    ret

; zs_frame(rdi..r9 as zstd_decompress, rax=dictionary record or 0)
; r12 src, r13 src_end, r14 dst base, r15 dst_end, rbx out,
; rbp out_len pointer, r8 descriptor.
zs_frame:
    test rdi, rdi
    jz .arg0
    test rdx, rdx
    jz .arg0
    test r8, r8
    jz .arg0
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, FR_SIZE
    mov [rsp + FR_DICT], rax
    mov [rsp + FR_CTX], r9
    mov qword [rsp + FR_FCS], 0
    mov r12, rdi
    lea r13, [rdi + rsi]
    mov r14, rdx
    lea r15, [rdx + rcx]
    mov rbx, rdx
    mov rbp, r8
    mov qword [rbp], 0

    ; per-frame history: the dictionary's tables or the RFC initial state
    mov r10, r9
    test r10, r10
    jz .ctx_ready
    mov [r10 + ZSTD_CTX_WINDOW_BASE], r14
    test rax, rax
    jnz .ctx_dict
    mov dword [r10 + ZSTD_CTX_REP], 1
    mov dword [r10 + ZSTD_CTX_REP + 4], 4
    mov dword [r10 + ZSTD_CTX_REP + 8], 8
    mov dword [r10 + ZSTD_CTX_HUFF_VALID], 0
    mov dword [r10 + ZSTD_CTX_SEQ_LOGS], 0
    mov dword [r10 + ZSTD_CTX_SEQ_VALID], 0
    mov qword [r10 + ZSTD_CTX_DICT_END], 0
    mov qword [r10 + ZSTD_CTX_DICT_LEN], 0
    lea rcx, [r10 + ZSTD_CTX_ENT]
    jmp .ctx_sources
.ctx_dict:
    ; Borrow the dictionary's Huffman/FSE tables (sources below); copy only
    ; the small mutable state: validity, table logs, repeat offsets.
    mov ecx, [rax + ZSTD_DICT_ENT + ZSTD_ENT_HUFF_VALID]
    mov [r10 + ZSTD_CTX_HUFF_VALID], ecx
    mov ecx, [rax + ZSTD_DICT_ENT + ZSTD_ENT_SEQ_LOGS]
    mov [r10 + ZSTD_CTX_SEQ_LOGS], ecx
    mov ecx, [rax + ZSTD_DICT_ENT + ZSTD_ENT_SEQ_VALID]
    mov [r10 + ZSTD_CTX_SEQ_VALID], ecx
    mov rcx, [rax + ZSTD_DICT_ENT + ZSTD_ENT_REP]
    mov [r10 + ZSTD_CTX_REP], rcx
    mov ecx, [rax + ZSTD_DICT_ENT + ZSTD_ENT_REP + 8]
    mov [r10 + ZSTD_CTX_REP + 8], ecx
    mov rcx, [rax + ZSTD_DICT_CONTENT_LEN]
    mov [r10 + ZSTD_CTX_DICT_LEN], rcx
    add rcx, [rax + ZSTD_DICT_CONTENT]
    mov [r10 + ZSTD_CTX_DICT_END], rcx
    lea rcx, [rax + ZSTD_DICT_ENT]
.ctx_sources:
    mov [r10 + ZSTD_CTX_HUFF_SRC], rcx
    mov [r10 + ZSTD_CTX_SEQ_SRC], rcx
    mov [r10 + ZSTD_CTX_SEQ_SRC + 8], rcx
    mov [r10 + ZSTD_CTX_SEQ_SRC + 16], rcx
.ctx_ready:

    ; magic and frame header descriptor
    mov r10, r13
    sub r10, r12
    cmp r10, 5
    jb .fmt
    cmp dword [r12], ZSTD_MAGIC
    jne .fmt
    add r12, 4
    movzx r8d, byte [r12]
    inc r12
    test r8b, 0x18           ; reserved and unused bits
    jnz .fmt
    ; Window_Descriptor, present only without Single_Segment
    test r8b, 0x20
    jnz .window_done
    cmp r12, r13
    jae .fmt
    movzx eax, byte [r12]
    inc r12
    mov ecx, eax
    shr ecx, 3
    add ecx, 10              ; Window_Log
    cmp ecx, 23
    ja .fmt
    jb .window_done
    test eax, 7              ; 2^23 plus any mantissa exceeds the bound
    jnz .fmt
.window_done:
    ; Dictionary_ID (0, 1, 2 or 4 bytes, little-endian)
    mov ecx, r8d
    and ecx, 3
    jz .no_did
    mov edx, ecx
    cmp ecx, 3
    jne .did_size
    mov edx, 4
.did_size:
    mov r10, r13
    sub r10, r12
    cmp r10, rdx
    jb .fmt
    cmp edx, 1
    jne .did2
    movzx eax, byte [r12]
    jmp .did_have
.did2:
    cmp edx, 2
    jne .did4
    movzx eax, word [r12]
    jmp .did_have
.did4:
    mov eax, [r12]
.did_have:
    add r12, rdx
    jmp .did_check
.no_did:
    xor eax, eax
.did_check:
    mov rcx, [rsp + FR_DICT]
    test rcx, rcx
    jnz .did_dict
    test eax, eax            ; without a dictionary the ID must be 0/absent
    jnz .fmt
    jmp .did_done
.did_dict:
    test eax, eax            ; a dictionary frame must name its dictionary
    jz .fmt
    cmp eax, [rcx + ZSTD_DICT_ID]
    jne .fmt
.did_done:
    ; Frame_Content_Size (little-endian; the 2-byte form is offset by 256)
    mov ecx, r8d
    shr ecx, 6
    xor edx, edx
    test ecx, ecx
    jnz .fcs_flag
    test r8b, 0x20
    jz .fcs_done
    mov edx, 1
    jmp .fcs_read
.fcs_flag:
    mov edx, 2
    cmp ecx, 1
    je .fcs_read
    mov edx, 4
    cmp ecx, 2
    je .fcs_read
    mov edx, 8
.fcs_read:
    mov r10, r13
    sub r10, r12
    cmp r10, rdx
    jb .fmt
    cmp edx, 1
    jne .fcs_r2
    movzx eax, byte [r12]
    jmp .fcs_have
.fcs_r2:
    cmp edx, 2
    jne .fcs_r4
    movzx eax, word [r12]
    add eax, 256
    jmp .fcs_have
.fcs_r4:
    cmp edx, 4
    jne .fcs_r8
    mov eax, [r12]
    jmp .fcs_have
.fcs_r8:
    mov rax, [r12]
.fcs_have:
    add r12, rdx
    mov [rsp + FR_FCS], rax
    ; the declared size is checked before any output is produced
    mov rcx, r15
    sub rcx, r14
    cmp rax, rcx
    ja .cap
.fcs_done:
.block_loop:
    mov r10, r13
    sub r10, r12
    cmp r10, 3
    jb .fmt
    movzx eax, byte [r12]
    movzx ecx, byte [r12 + 1]
    movzx edx, byte [r12 + 2]
    add r12, 3
    mov r9d, eax
    and r9d, 1              ; last
    mov r10d, eax
    shr r10d, 1
    and r10d, 3             ; type
    shr eax, 3
    shl ecx, 5
    or eax, ecx
    shl edx, 13
    or eax, edx
    mov r11d, eax           ; block size
    cmp r11d, ZSTD_BLOCK_MAX
    ja .fmt
    cmp r10d, 3
    je .fmt
    test r10d, r10d
    je .raw
    cmp r10d, 1
    je .rle
    ; compressed block
    mov rax, [rsp + FR_CTX]
    test rax, rax
    jz .need_ctx
    mov rax, r13
    sub rax, r12
    cmp rax, r11
    jb .fmt
    sub rsp, 32
    mov [rsp], r11
    mov [rsp + 8], r9        ; last-block flag
    mov [rsp + 16], r8       ; frame descriptor
    mov rdi, [rsp + 32 + FR_CTX]
    mov rsi, r12
    mov rdx, r11
    mov rcx, rbx
    mov r8, r15
    call zstd_block_decode
    mov r11, [rsp]
    mov r9, [rsp + 8]
    mov r8, [rsp + 16]
    add rsp, 32
    test eax, eax
    jnz .out
    add rbx, rdx
    add r12, r11
    jmp .block_done
.raw:
    mov rax, r13
    sub rax, r12
    cmp rax, r11
    jb .fmt
    mov rax, r15
    sub rax, rbx
    cmp rax, r11
    jb .cap
    mov rcx, r11
    mov rsi, r12
    mov rdi, rbx
    rep movsb
    mov r12, rsi
    mov rbx, rdi
    jmp .block_done
.rle:
    mov rax, r13
    sub rax, r12
    cmp rax, 1
    jb .fmt
    mov rax, r15
    sub rax, rbx
    cmp rax, r11
    jb .cap
    mov al, [r12]
    inc r12
    mov rcx, r11
    mov rdi, rbx
    rep stosb
    mov rbx, rdi
.block_done:
    test r9d, r9d
    jnz .blocks_end
    jmp .block_loop
.blocks_end:
    test r8b, 0x04
    jz .no_checksum
    mov r10, r13
    sub r10, r12
    cmp r10, 4
    jb .fmt
    mov r11d, [r12]
    add r12, 4
    mov rdi, r14
    mov rsi, rbx
    sub rsi, r14
    sub rsp, 16
    mov [rsp], r11d
    mov [rsp + 8], r8
    call zstd_xxh64
    mov r11d, [rsp]
    mov r8, [rsp + 8]
    add rsp, 16
    cmp eax, r11d
    jne .check
.no_checksum:
    cmp r12, r13
    jne .fmt
    mov rax, rbx
    sub rax, r14
    test r8b, 0xE0           ; Single_Segment or FCS flag: size declared
    jz .size_ok
    cmp rax, [rsp + FR_FCS]
    jne .fmt
.size_ok:
    mov [rbp], rax
    xor eax, eax
    jmp .out
.arg0:
    mov eax, ZSTD_ERR_ARG
    ret
.fmt:
    mov eax, ZSTD_ERR_FMT
    jmp .out
.need_ctx:
    mov eax, ZSTD_ERR_ARG
    jmp .out
.cap:
    mov eax, ZSTD_ERR_CAP
    jmp .out
.check:
    mov eax, ZSTD_ERR_CHECK
.out:
    add rsp, FR_SIZE
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ------------------------------------------------ compressed block stage ---

; zs_peek(rdi=src, rsi=bitpos, edx=n) -> EAX = top n bits.
; Requires n <= bitpos and n <= 32.  clobbers RAX, RCX, R8-R11.
zs_peek:
    xor eax, eax
    xor r11d, r11d
.lp:
    cmp r11d, edx
    jae .done
    mov r8, rsi
    sub r8, r11
    dec r8
    mov r9, r8
    shr r9, 3
    movzx r9d, byte [rdi + r9]
    mov ecx, r8d
    and ecx, 7
    shr r9d, cl
    and r9d, 1
    mov ecx, edx
    sub ecx, r11d
    dec ecx
    shl r9d, cl
    or eax, r9d
    inc r11d
    jmp .lp
.done:
    ret

; huf_decode_stream(rdi=ctx, rsi=src, rdx=len, rcx=out, r8=count)
; -> EAX = 0 success, ZSTD_ERR_FMT on corruption.
huf_decode_stream:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    mov r12, [rdi + ZSTD_CTX_HUFF_SRC]   ; entropy block holding the table
    mov r13, rsi             ; src
    mov r14, rdx             ; len
    mov r15, rcx             ; out
    mov rbp, r8              ; count
    test r14, r14
    jz .bad
    movzx eax, byte [r13 + r14 - 1]
    test eax, eax
    jz .bad
    bsr eax, eax
    mov r11, r14
    dec r11
    shl r11, 3
    add r11, rax             ; bitpos
    mov ebx, [r12 + ZSTD_ENT_HUFF_MAXBITS]
    xor r14d, r14d           ; output index (len no longer needed)
.loop:
    cmp r14, rbp
    jae .finish
    test r11, r11
    jz .bad
    mov edx, ebx
    cmp r11, rdx
    jae .have_n
    mov rdx, r11
.have_n:
    mov [rsp], r11
    mov rdi, r13
    mov rsi, r11
    call zs_peek
    mov r11, [rsp]
    mov ecx, ebx
    sub ecx, edx
    shl eax, cl
    movzx eax, word [r12 + ZSTD_ENT_HUFF + rax*2]
    test eax, 0xff00
    jz .bad
    mov ecx, eax
    shr ecx, 8               ; nbBits
    movzx eax, al            ; symbol
    cmp rcx, r11
    ja .bad
    sub r11, rcx
    mov [r15 + r14], al
    inc r14
    jmp .loop
.finish:
    test r11, r11
    jnz .bad
    xor eax, eax
    jmp .out
.bad:
    mov eax, ZSTD_ERR_FMT
.out:
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; w_read_bits(ebx=n; rbp signed bitpos, r12=src, r13=len) -> RAX
; Backward bit read; bits below the start fill in as zero.
w_read_bits:
    mov r8, rbp
    sub r8, rbx
    mov rbp, r8
    xor eax, eax
    xor r10d, r10d
    test r8, r8
    jns .pos
    mov r10, r8
    neg r10                  ; overflow bit count
    xor r8, r8
    mov r11, rbx
    sub r11, r10             ; actual bits available
    jmp .read
.pos:
    mov r11, rbx
.read:
    xor ecx, ecx
.lp:
    cmp rcx, r11
    jae .shift
    mov rdx, r8
    add rdx, rcx
    mov r9, rdx
    shr r9, 3
    cmp r9, r13
    jae .skip
    and edx, 7
    movzx r9d, byte [r12 + r9]
    bt r9d, edx
    jnc .skip
    bts eax, ecx
.skip:
    inc rcx
    jmp .lp
.shift:
    test r10, r10
    jz .done
    mov ecx, r10d
    shl rax, cl
.done:
    ret

; huf_fse_weights(rdi=src, rsi=len, rdx=out) -> EAX status, ECX count
; Decodes the FSE-compressed Huffman weight list used when the tree header
; byte is below 128.
huf_fse_weights:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 736
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    test r13, r13
    jz .bad
    ; normalized distribution: up to 256 symbols, accuracy at most 6
    mov rdi, r12
    mov rsi, r13
    mov rdx, rsp
    mov ecx, 12              ; weights 0..11 (RFC 8878 Max_Number_of_Bits 11)
    mov r8d, 6
    call fse_read_ncount
    test eax, eax
    jnz .bad
    mov [rsp + 716], ecx
    mov [rsp + 720], rdx
    lea rdi, [rsp + 512]
    mov rsi, rsp
    mov edx, r8d
    mov ecx, [rsp + 716]
    call fse_build
    test eax, eax
    jnz .bad
    mov rax, [rsp + 720]
    mov rcx, r13
    sub rcx, rax
    jbe .bad
    add r12, rax
    mov r13, rcx
    movzx eax, byte [r12 + r13 - 1]
    test eax, eax
    jz .bad
    bsr eax, eax
    dec rcx
    shl rcx, 3
    add rcx, rax
    mov rbp, rcx
    ; two interleaved states
    mov ebx, [rsp + 716]
    call w_read_bits
    mov [rsp + 708], ax
    mov ebx, [rsp + 716]
    call w_read_bits
    mov [rsp + 710], ax
    xor r15d, r15d
.loop1:
    movzx r8d, word [rsp + 708]
    lea rdx, [r8 + r8*2]
    mov eax, [rsp + rdx + 512]
    movzx ecx, al
    and ecx, 0x3F
    cmp r15d, 255
    jae .bad
    mov [r14 + r15], cl
    inc r15d
    movzx r8d, word [rsp + 708]
    lea rdx, [r8 + r8*2]
    mov eax, [rsp + rdx + 512]
    mov r9d, eax
    shr r9d, 10
    and r9d, 0x3FFF          ; base: the dword read spans the next entry
    shr eax, 6
    and eax, 0x0F
    mov ebx, eax
    mov [rsp + 724], r9d
    call w_read_bits
    add eax, [rsp + 724]
    mov [rsp + 708], ax
    test rbp, rbp
    js .finish2
    movzx r8d, word [rsp + 710]
    lea rdx, [r8 + r8*2]
    mov eax, [rsp + rdx + 512]
    movzx ecx, al
    and ecx, 0x3F
    cmp r15d, 255
    jae .bad
    mov [r14 + r15], cl
    inc r15d
    movzx r8d, word [rsp + 710]
    lea rdx, [r8 + r8*2]
    mov eax, [rsp + rdx + 512]
    mov r9d, eax
    shr r9d, 10
    and r9d, 0x3FFF          ; base: the dword read spans the next entry
    shr eax, 6
    and eax, 0x0F
    mov ebx, eax
    mov [rsp + 724], r9d
    call w_read_bits
    add eax, [rsp + 724]
    mov [rsp + 710], ax
    test rbp, rbp
    js .finish1
    jmp .loop1
.finish2:
    movzx r8d, word [rsp + 710]
    lea rdx, [r8 + r8*2]
    mov eax, [rsp + rdx + 512]
    movzx ecx, al
    and ecx, 0x3F
    cmp r15d, 255
    jae .bad
    mov [r14 + r15], cl
    inc r15d
    jmp .ok
.finish1:
    movzx r8d, word [rsp + 708]
    lea rdx, [r8 + r8*2]
    mov eax, [rsp + rdx + 512]
    movzx ecx, al
    and ecx, 0x3F
    cmp r15d, 255
    jae .bad
    mov [r14 + r15], cl
    inc r15d
.ok:
    mov ecx, r15d
    xor eax, eax
    jmp .out
.bad:
    mov eax, ZSTD_ERR_FMT
.out:
    add rsp, 736
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; huf_build(rdi=ent, rsi=src, rdx=avail, rcx=weights[256])
; -> EAX status, RDX = bytes consumed, ECX = symbols including the implicit
; last one.  Decodes the tree description into weights[] (caller scratch)
; and builds the decoding table in the entropy block at rdi.
; Stack locals: counts[12] at +0, rank[12] at +48, +96 index, +104 ent.
huf_build:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 112
    mov [rsp + 104], rdi     ; entropy block
    mov r12, rcx             ; weights
    mov r13, rsi             ; src
    mov r14, rdx             ; avail
    test r14, r14
    jz .bad
    movzx eax, byte [r13]
    cmp eax, 128
    jae .nibble_weights
    ; FSE-compressed weight list: header byte is its compressed size
    test eax, eax
    jz .bad
    mov r15d, eax            ; FSE payload bytes
    lea rax, [r15 + 1]
    cmp r14, rax
    jb .bad
    lea rdi, [r13 + 1]
    mov esi, r15d
    mov rdx, r12
    call huf_fse_weights
    test eax, eax
    jnz .bad
    mov ebp, ecx             ; numSymbols (explicit weights)
    test ebp, ebp
    jz .bad
    cmp ebp, 255
    ja .bad
    jmp .sum_weights
.nibble_weights:
    sub eax, 127
    mov ebp, eax             ; numSymbols (weights for 0..num-1)
    test ebp, ebp
    jz .bad
    lea eax, [rbp + 1]
    shr eax, 1
    mov r15d, eax            ; weight bytes
    lea rax, [r15 + 1]
    cmp r14, rax
    jb .bad
    ; decode nibble weights
    xor r11d, r11d
.wloop:
    cmp r11d, ebp
    jae .sum_weights
    mov eax, r11d
    shr eax, 1
    movzx edx, byte [r13 + 1 + rax]
    test r11d, 1
    jz .high
    and edx, 0x0F
    jmp .storew
.high:
    shr edx, 4
.storew:
    mov [r12 + r11], dl
    inc r11d
    jmp .wloop
.sum_weights:
    xor r10d, r10d           ; sum of 2^(w-1)
    xor r11d, r11d
.sloop:
    cmp r11d, ebp
    jae .wdone
    movzx edx, byte [r12 + r11]
    test edx, edx
    jz .snext
    mov eax, 1
    mov ecx, edx
    dec ecx
    shl eax, cl
    add r10, rax
.snext:
    inc r11d
    jmp .sloop
.wdone:
    test r10, r10
    jz .bad
    bsr eax, r10d
    inc eax
    mov ebx, eax             ; maxBits
    cmp ebx, 11
    ja .bad
    mov r9, 1
    mov ecx, ebx
    shl r9, cl               ; 1<<maxBits
    mov rax, r9
    sub rax, r10             ; rest
    jz .bad
    mov rdx, rax
    dec rdx
    test rdx, rax
    jnz .bad                 ; rest must be a power of two
    bsr edx, eax
    inc edx                  ; last weight
    cmp edx, ebx
    ja .bad
    mov [r12 + rbp], dl
    ; counts[0..11] = 0
    lea rdi, [rsp]
    xor eax, eax
    mov ecx, 12
    rep stosd
    ; count weights
    xor r11d, r11d
    lea r9d, [rbp + 1]       ; total symbols
.cloop:
    cmp r11d, r9d
    jae .cdone
    movzx edx, byte [r12 + r11]
    test edx, edx
    jz .cnext
    cmp edx, ebx
    ja .bad
    inc dword [rsp + rdx*4]
.cnext:
    inc r11d
    jmp .cloop
.cdone:
    mov r13, [rsp + 104]     ; source no longer needed: entropy block
    ; rank[w] prefix and total state count
    xor r9d, r9d             ; running total
    mov r11d, 1
.ploop:
    cmp r11d, ebx
    ja .pdone
    mov [rsp + 48 + r11*4], r9d
    mov eax, [rsp + r11*4]
    mov ecx, r11d
    dec ecx
    shl eax, cl
    add r9d, eax
    inc r11d
    jmp .ploop
.pdone:
    mov eax, 1
    mov ecx, ebx
    shl eax, cl
    cmp r9d, eax
    jne .bad
    ; fill the decoding table
    lea r10d, [rbp + 1]
    xor r11d, r11d
.fill_loop:
    cmp r11d, r10d
    jae .fdone
    movzx edx, byte [r12 + r11]
    test edx, edx
    jz .fnext
    mov ecx, ebx
    sub ecx, edx
    inc ecx
    mov r8d, ecx             ; nbBits
    shl r8d, 8
    mov eax, r11d
    and eax, 0xFF
    or eax, r8d              ; table entry
    mov ecx, edx
    dec ecx
    mov r9d, 1
    shl r9d, cl              ; count = 1<<(w-1)
    mov ecx, [rsp + 48 + rdx*4]
    mov [rsp + 96], ecx      ; start index
.fl2:
    test r9d, r9d
    jz .f2done
    mov ecx, [rsp + 96]
    mov [r13 + ZSTD_ENT_HUFF + rcx*2], ax
    inc dword [rsp + 96]
    dec r9d
    jmp .fl2
.f2done:
    ; rank[w] += count: recompute count and add
    mov ecx, edx
    dec ecx
    mov eax, 1
    shl eax, cl
    add [rsp + 48 + rdx*4], eax
.fnext:
    inc r11d
    jmp .fill_loop
.fdone:
    mov [r13 + ZSTD_ENT_HUFF_MAXBITS], ebx
    mov dword [r13 + ZSTD_ENT_HUFF_VALID], 1
    lea rdx, [r15 + 1]
    lea ecx, [rbp + 1]
    xor eax, eax
    jmp .out
.bad:
    mov eax, ZSTD_ERR_FMT
.out:
    add rsp, 112
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; zs_literals(rdi=ctx, rsi=src, rdx=size)
; -> EAX status, RDX=consumed, RCX=regenerated size, R8=literals: Raw
; literals are borrowed in place from src (valid while the block's input
; is), RLE and Huffman literals are regenerated into ctx LITERALS.
; Stack slots: +0 type, +4 sf, +8 hdr len, +16 compsize,
; +24 stream count, +32/+40/+48/+56 stream sizes, +64 chunk.
zs_literals:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 72
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    test r14, r14
    jz .bad
    movzx eax, byte [r13]
    mov ebx, eax
    and ebx, 3
    mov [rsp], ebx
    mov eax, eax
    shr eax, 2
    and eax, 3
    mov [rsp + 4], eax
    cmp ebx, 1
    jbe .raw_or_rle

    ; --- compressed or treeless literals ---
    mov ecx, [rsp + 4]       ; size format
    cmp ecx, 0
    je .sf_c0
    cmp ecx, 1
    je .sf_c1
    cmp ecx, 2
    je .sf_c2
    ; sf 3: 5-byte header, 18-bit fields, 4 streams
    mov dword [rsp + 8], 5
    mov dword [rsp + 24], 4
    mov ecx, 18
    jmp .read_chdr
.sf_c0:
    mov dword [rsp + 8], 3
    mov dword [rsp + 24], 1
    mov ecx, 10
    jmp .read_chdr
.sf_c1:
    mov dword [rsp + 8], 3
    mov dword [rsp + 24], 4
    mov ecx, 10
    jmp .read_chdr
.sf_c2:
    mov dword [rsp + 8], 4
    mov dword [rsp + 24], 4
    mov ecx, 14
.read_chdr:
    mov [rsp + 64], ecx      ; width (temporary)
    mov ebp, [rsp + 8]       ; header bytes
    cmp r14, rbp
    jb .bad
    ; little-endian header value in r10
    xor r10, r10
    xor r11d, r11d
.hdr_loop:
    cmp r11d, ebp
    jae .hdr_done
    movzx eax, byte [r13 + r11]
    mov ecx, r11d
    shl ecx, 3
    shl rax, cl
    or r10, rax
    inc r11d
    jmp .hdr_loop
.hdr_done:
    mov ecx, [rsp + 64]
    mov r9, 1
    shl r9, cl
    dec r9                   ; mask
    mov rax, r10
    shr rax, 4
    and rax, r9
    mov r15, rax             ; regenerated
    cmp r15, ZSTD_CTX_LITSIZE
    ja .bad
    mov ecx, [rsp + 64]
    add ecx, 4
    shr r10, cl
    and r10, r9
    mov [rsp + 16], r10      ; compsize

    ; Huffman tree description
    xor ebx, ebx
    cmp dword [rsp], 2
    jne .treeless
    lea rdi, [r12 + ZSTD_CTX_ENT]
    lea rcx, [r12 + ZSTD_CTX_LITERALS]   ; weight scratch before decoding
    lea rsi, [r13 + rbp]
    mov rdx, r14
    sub rdx, rbp
    call huf_build
    test eax, eax
    jnz .out
    lea rax, [r12 + ZSTD_CTX_ENT]
    mov [r12 + ZSTD_CTX_HUFF_SRC], rax
    mov rbx, rdx             ; tree bytes
    jmp .tree_done
.treeless:
    cmp dword [r12 + ZSTD_CTX_HUFF_VALID], 0
    je .bad
.tree_done:
    mov r10, [rsp + 16]
    cmp r10, rbx
    jb .bad
    mov rax, rbp
    add rax, r10
    cmp r14, rax
    jb .bad
    mov r11, r10
    sub r11, rbx             ; streams total
    lea r9, [r13 + rbp]
    add r9, rbx              ; stream data
    mov rbx, r9              ; preserve across calls
    cmp dword [rsp + 24], 1
    jne .four

    mov rdi, r12
    mov rsi, rbx
    mov rdx, r11
    lea rcx, [r12 + ZSTD_CTX_LITERALS]
    mov r8, r15
    call huf_decode_stream
    test eax, eax
    jnz .out
    jmp .cdone

.four:
    cmp r15, 6               ; the four-way split needs six symbols
    jb .bad
    cmp r11, 6
    jb .bad
    movzx eax, word [rbx]
    mov [rsp + 32], rax
    movzx eax, word [rbx + 2]
    mov [rsp + 40], rax
    movzx eax, word [rbx + 4]
    mov [rsp + 48], rax
    mov rax, r11
    sub rax, 6
    sub rax, [rsp + 32]
    sub rax, [rsp + 40]
    sub rax, [rsp + 48]
    js .bad
    mov [rsp + 56], rax      ; stream 4 size
    mov rax, r15
    add rax, 3
    shr rax, 2
    mov [rsp + 64], rax      ; chunk
    ; counts: first three = chunk, last = regen - 3*chunk
    mov r8, [rsp + 64]
    mov rdi, r12
    lea rsi, [rbx + 6]
    mov rdx, [rsp + 32]
    lea rcx, [r12 + ZSTD_CTX_LITERALS]
    call huf_decode_stream
    test eax, eax
    jnz .out
    mov rdi, r12
    lea rsi, [rbx + 6]
    add rsi, [rsp + 32]
    mov rdx, [rsp + 40]
    lea rcx, [r12 + ZSTD_CTX_LITERALS]
    add rcx, [rsp + 64]
    mov r8, [rsp + 64]
    call huf_decode_stream
    test eax, eax
    jnz .out
    mov rdi, r12
    lea rsi, [rbx + 6]
    add rsi, [rsp + 32]
    add rsi, [rsp + 40]
    mov rdx, [rsp + 48]
    lea rcx, [r12 + ZSTD_CTX_LITERALS]
    mov rax, [rsp + 64]
    add rax, rax
    add rcx, rax
    mov r8, [rsp + 64]
    call huf_decode_stream
    test eax, eax
    jnz .out
    mov rdi, r12
    lea rsi, [rbx + 6]
    add rsi, [rsp + 32]
    add rsi, [rsp + 40]
    add rsi, [rsp + 48]
    mov rdx, [rsp + 56]
    lea rcx, [r12 + ZSTD_CTX_LITERALS]
    mov rax, [rsp + 64]
    lea rax, [rax + rax*2]
    add rcx, rax
    mov r8, r15
    sub r8, rax
    call huf_decode_stream
    test eax, eax
    jnz .out
.cdone:
    mov edx, [rsp + 8]
    add rdx, [rsp + 16]
    mov rcx, r15
    lea r8, [r12 + ZSTD_CTX_LITERALS]
    xor eax, eax
    jmp .out

; --- raw and RLE literals ---
.raw_or_rle:
    mov ecx, [rsp + 4]
    cmp ecx, 1
    je .two_byte
    cmp ecx, 3
    je .three_byte
    ; sf 0 or 2: 1 byte, 5-bit regenerated size
    movzx eax, byte [r13]
    mov r15d, eax
    shr r15d, 3
    mov dword [rsp + 8], 1
    jmp .rdone
.two_byte:
    cmp r14, 2
    jb .bad
    movzx eax, word [r13]
    mov r15d, eax
    shr r15d, 4
    and r15d, 0xFFF
    mov dword [rsp + 8], 2
    jmp .rdone
.three_byte:
    cmp r14, 3
    jb .bad
    movzx eax, word [r13]
    movzx edx, byte [r13 + 2]
    shl edx, 16
    or eax, edx
    mov r15d, eax
    shr r15d, 4
    and r15d, 0xFFFFF
    mov dword [rsp + 8], 3
.rdone:
    cmp r15d, ZSTD_CTX_LITSIZE
    ja .bad
    mov ebp, [rsp + 8]
    cmp dword [rsp], 0
    jne .rle
    lea rax, [rbp + r15]
    cmp r14, rax
    jb .bad
    lea r8, [r13 + rbp]             ; borrowed: no copy of Raw literals
    mov rdx, rbp
    add rdx, r15
    mov rcx, r15
    xor eax, eax
    jmp .out
.rle:
    lea rax, [rbp + 1]
    cmp r14, rax
    jb .bad
    mov al, [r13 + rbp]
    lea rdi, [r12 + ZSTD_CTX_LITERALS]
    mov rcx, r15
    rep stosb
    mov rdx, rbp
    inc rdx
    lea r8, [r12 + ZSTD_CTX_LITERALS]
    mov rcx, r15
    xor eax, eax
    jmp .out
.bad:
    mov eax, ZSTD_ERR_FMT
.out:
    add rsp, 72
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; zstd_block_decode(rdi=ctx, rsi=src, rdx=size, rcx=out, r8=out_end)
; -> EAX status, RDX=produced bytes
zstd_block_decode:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov rbx, rcx
    mov r15, r8
    lea rdi, [r12]
    mov rsi, r13
    mov rdx, r14
    call zs_literals
    test eax, eax
    jnz .out
    mov rbp, rdx             ; consumed
    mov r10, rcx             ; regenerated literals
    mov [rsp], r8            ; literals (borrowed or ctx)
    cmp rbp, r14
    jae .bad
    cmp byte [r13 + rbp], 0
    jne .seqs
    ; no sequences: the section stops at the zero count byte
    inc rbp
    cmp rbp, r14
    jb .bad
    mov rax, r15
    sub rax, rbx
    cmp rax, r10
    jb .cap
    mov rsi, [rsp]
    mov rdi, rbx
    mov rcx, r10
    rep movsb
    mov rdx, r10
    xor eax, eax
    jmp .out
.seqs:
    mov rdi, r12
    lea rsi, [r13 + rbp]
    mov rdx, r14
    sub rdx, rbp
    mov rcx, rbx
    mov r8, r15
    mov r9, r10
    call zs_sequences        ; [rsp] = literals (stack argument)
    test eax, eax
    jnz .out
    xor eax, eax
    jmp .out
.bad:
    mov eax, ZSTD_ERR_FMT
    jmp .out
.cap:
    mov eax, ZSTD_ERR_CAP
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ------------------------------------------------ FSE / sequences stage ---

; fse_spread(rdi=cells u8[1 << log], rsi=norm i16[], edx=numSymbols,
;            ecx=tableLog) -> EAX = 0, or ZSTD_ERR_FMT when the counts do
; not fill the table exactly.  RFC 8878 4.1.1 symbol spreading: -1
; (low-probability) symbols take the last cells, the rest are placed with
; step (size >> 1) + (size >> 3) + 3.  Shared by the decoder and encoder
; tables so both sides agree cell for cell.  Clobbers RCX, RDX, R8-R11.
fse_spread:
    push rbx
    push rbp
    mov r8d, 1
    shl r8d, cl              ; table size
    mov ebp, r8d             ; high threshold
    mov r10d, edx            ; symbols
    xor r9d, r9d
    xor edx, edx             ; positive cell total
.low:
    cmp r9d, r10d
    jae .low_done
    movsx eax, word [rsi + r9*2]
    cmp eax, -1
    jne .low_pos
    test ebp, ebp
    jz .bad
    dec ebp
    mov [rdi + rbp], r9b
    jmp .low_next
.low_pos:
    test eax, eax
    jl .bad
    add edx, eax
.low_next:
    inc r9d
    jmp .low
.low_done:
    cmp edx, ebp             ; positive counts must fill the other cells
    jne .bad
    mov r11d, r8d
    shr r11d, 1
    mov eax, r8d
    shr eax, 3
    add r11d, eax
    add r11d, 3              ; step
    lea ebx, [r8 - 1]        ; mask
    xor edx, edx             ; position
    xor r9d, r9d
.spread:
    cmp r9d, r10d
    jae .spread_done
    movsx ecx, word [rsi + r9*2]
    test ecx, ecx
    jle .spread_next
.cells:
    mov [rdi + rdx], r9b
.adv:
    add edx, r11d
    and edx, ebx
    cmp edx, ebp
    jae .adv
    dec ecx
    jnz .cells
.spread_next:
    inc r9d
    jmp .spread
.spread_done:
    xor eax, eax
    test edx, edx
    jz .out
.bad:
    mov eax, ZSTD_ERR_FMT
.out:
    pop rbp
    pop rbx
    ret

; fse_build(rdi=table, rsi=norm i16[], edx=numSymbols (<= 64), ecx=tableLog)
; -> EAX = 0 success, ZSTD_ERR_FMT on a malformed distribution.
; Entries are packed three bytes each: symbol | nbBits << 6 | base << 10.
fse_build:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 648             ; cells[512], symbolNext u16[64]
    mov r12, rdi
    mov r13, rsi
    mov r14d, edx
    mov r15d, ecx
    cmp r14d, 64
    ja .bad
    mov rdi, rsp
    call fse_spread
    test eax, eax
    jnz .bad
    mov ebx, 1
    mov ecx, r15d
    shl ebx, cl              ; table size
    xor r8d, r8d
.next_init:
    cmp r8d, r14d
    jae .next_done
    movsx eax, word [r13 + r8*2]
    cmp eax, -1
    jne .next_set
    mov eax, 1
.next_set:
    mov [rsp + 512 + r8*2], ax
    inc r8d
    jmp .next_init
.next_done:
    xor r8d, r8d
.entries:
    cmp r8d, ebx
    jae .ok
    movzx eax, byte [rsp + r8]
    movzx edx, word [rsp + 512 + rax*2]
    inc word [rsp + 512 + rax*2]
    bsr ecx, edx
    mov r9d, r15d
    sub r9d, ecx             ; nbBits
    mov ecx, r9d
    shl edx, cl
    sub edx, ebx             ; base
    mov ecx, r9d
    shl ecx, 6
    or eax, ecx
    shl edx, 10
    or eax, edx
    lea r10, [r8 + r8*2]
    mov [r12 + r10], al
    mov ecx, eax
    shr ecx, 8
    mov [r12 + r10 + 1], cl
    shr ecx, 8
    mov [r12 + r10 + 2], cl
    inc r8d
    jmp .entries
.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, ZSTD_ERR_FMT
.out:
    add rsp, 648
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; zs_fse_ctable(rdi=fct, rsi=norm i16[], edx=numSymbols (<= 64),
;               ecx=tableLog (5..9)) -> EAX = 0 or ZSTD_ERR_FMT
; Builds a ZSTD_FCT_* encoding table (zstd FSE_buildCTable): the next-state
; table lists, per symbol in cumulative order, size + cell for each cell the
; spread assigned to it; symbol transforms follow from the counts.
; O(2^tableLog + numSymbols).
zs_fse_ctable:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 648             ; cells[512], cumul u16[65]
    mov r12, rdi
    mov r13, rsi
    mov r14d, edx
    mov r15d, ecx
    cmp r14d, 64
    ja .bad
    cmp r15d, 9
    ja .bad
    mov [r12 + ZSTD_FCT_LOG], r15d
    mov [r12 + ZSTD_FCT_NSYM], r14d
    xor ecx, ecx
.norm_copy:
    xor eax, eax
    cmp ecx, r14d
    jae .norm_store
    movzx eax, word [r13 + rcx*2]
.norm_store:
    mov [r12 + ZSTD_FCT_NORM + rcx*2], ax
    inc ecx
    cmp ecx, 64
    jb .norm_copy
    mov rdi, rsp
    lea rsi, [r12 + ZSTD_FCT_NORM]
    mov edx, r14d
    mov ecx, r15d
    call fse_spread
    test eax, eax
    jnz .bad
    mov ebx, 1
    mov ecx, r15d
    shl ebx, cl              ; table size
    ; cumulative starts
    xor eax, eax
    xor ecx, ecx
.cumul:
    mov [rsp + 512 + rcx*2], ax
    cmp ecx, r14d
    jae .cumul_done
    movsx edx, word [r12 + ZSTD_FCT_NORM + rcx*2]
    cmp edx, -1
    jne .cumul_add
    mov edx, 1
.cumul_add:
    add eax, edx
    inc ecx
    jmp .cumul
.cumul_done:
    ; next states in cell order
    xor ecx, ecx
.states:
    cmp ecx, ebx
    jae .states_done
    movzx eax, byte [rsp + rcx]
    movzx edx, word [rsp + 512 + rax*2]
    inc word [rsp + 512 + rax*2]
    lea r8d, [rbx + rcx]
    mov [r12 + ZSTD_FCT_STATE + rdx*2], r8w
    inc ecx
    jmp .states
.states_done:
    ; symbol transforms
    xor ebp, ebp             ; running total
    xor ecx, ecx
.tt:
    cmp ecx, 64
    jae .ok
    movsx eax, word [r12 + ZSTD_FCT_NORM + rcx*2]
    test eax, eax
    jnz .tt_present
    lea edx, [r15 + 1]
    shl edx, 16
    sub edx, ebx
    xor r8d, r8d
    jmp .tt_store
.tt_present:
    cmp eax, 1
    jg .tt_many
    mov edx, r15d            ; -1 or 1: one cell, always tableLog bits
    shl edx, 16
    sub edx, ebx
    lea r8d, [rbp - 1]
    inc ebp
    jmp .tt_store
.tt_many:
    mov r9d, ecx
    lea r10d, [rax - 1]
    bsr r10d, r10d
    mov r11d, r15d
    sub r11d, r10d           ; maxBitsOut
    mov edx, eax
    mov ecx, r11d
    shl edx, cl              ; minStatePlus
    shl r11d, 16
    sub r11d, edx
    mov edx, r11d            ; deltaNbBits
    mov r8d, ebp
    sub r8d, eax             ; deltaFindState
    add ebp, eax
    mov ecx, r9d
.tt_store:
    mov [r12 + ZSTD_FCT_TT + rcx*8], r8d
    mov [r12 + ZSTD_FCT_TT + rcx*8 + 4], edx
    inc ecx
    jmp .tt
.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, ZSTD_ERR_FMT
.out:
    add rsp, 648
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; zs_huf_ctable(rdi=hct, rsi=weights u8[], edx=numSymbols (<= 256),
;               ecx=maxBits (1..11))
; Canonical Huffman codes in the decoder's table order (huf_build): weights
; ascending, symbols ascending within a weight; code = first table index >>
; (weight - 1), length = maxBits + 1 - weight.  Symbols of weight 0 and
; symbols >= numSymbols get length 0.  Clobbers RAX, RCX, RDX, R8-R11.
zs_huf_ctable:
    push rbx
    sub rsp, 96              ; count[12] at +0, rank[12] at +48
    mov r8, rdi
    mov r9, rsi
    mov r10d, edx
    mov r11d, ecx
    xor eax, eax
    mov rdi, r8
    mov ecx, (ZSTD_HCT_BITS + 256) / 8
    rep stosq
    mov rdi, rsp
    mov ecx, 12
    rep stosq                ; zero counts and ranks
    xor ecx, ecx
.count:
    cmp ecx, r10d
    jae .count_done
    movzx eax, byte [r9 + rcx]
    inc dword [rsp + rax*4]
    inc ecx
    jmp .count
.count_done:
    xor edx, edx             ; running index
    mov ecx, 1
.rank:
    cmp ecx, r11d
    ja .rank_done
    mov [rsp + 48 + rcx*4], edx
    mov eax, [rsp + rcx*4]
    lea ebx, [rcx - 1]
    xchg ecx, ebx
    shl eax, cl
    xchg ecx, ebx
    add edx, eax
    inc ecx
    jmp .rank
.rank_done:
    xor edx, edx
.code:
    cmp edx, r10d
    jae .done
    movzx eax, byte [r9 + rdx]
    test eax, eax
    jz .code_next
    mov ebx, [rsp + 48 + rax*4]
    lea ecx, [rax - 1]
    mov edi, 1
    shl edi, cl
    add [rsp + 48 + rax*4], edi
    shr ebx, cl
    mov [r8 + ZSTD_HCT_CODE + rdx*2], bx
    lea ecx, [r11 + 1]
    sub ecx, eax
    mov [r8 + ZSTD_HCT_BITS + rdx], cl
.code_next:
    inc edx
    jmp .code
.done:
    mov [r8 + ZSTD_HCT_MAXBITS], r11d
    add rsp, 96
    pop rbx
    ret

; fse_build_rle(rdi=table, esi=symbol) -> single zero-bit state
fse_build_rle:
    mov dword [rdi], esi
    ret

; fse_peek_bits(ecx=n) -> EAX = n forward LSB-first bits at rbp, r12=src,
; r13=avail bytes.  Bits past the end read as zero.
fse_peek_bits:
    xor eax, eax
    xor r8d, r8d
.lp:
    cmp r8d, ecx
    jae .done
    mov r9, rbp
    add r9, r8
    mov r10, r9
    shr r10, 3
    cmp r10, r13
    jae .skip
    and r9d, 7
    movzx r11d, byte [r12 + r10]
    bt r11d, r9d
    jnc .skip
    bts eax, r8d
.skip:
    inc r8d
    jmp .lp
.done:
    ret

; fse_read_bits(ecx=n) -> EAX, advances rbp
fse_read_bits:
    push rcx
    call fse_peek_bits
    pop rcx
    add rbp, rcx
    ret

; fse_read_ncount(rdi=src, rsi=avail, rdx=norm out, ecx=maxSymbols,
;                 r8d=maxLog) -> EAX status, RDX=bytes, ECX=log, R8D=symbols
fse_read_ncount:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 40
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15d, ecx
    mov ebx, r8d
    xor ebp, ebp
    mov ecx, 4
    call fse_read_bits
    add eax, 5
    cmp eax, ebx
    ja .bad
    mov [rsp + 16], eax
    mov ecx, eax
    mov eax, 1
    shl eax, cl
    mov [rsp + 0], eax        ; remaining
    mov dword [rsp + 4], 0    ; symbol index
.loop:
    cmp dword [rsp + 0], 0
    jle .done
    mov eax, [rsp + 4]
    cmp eax, r15d
    jae .done
    mov eax, [rsp + 0]
    inc eax
    bsr ecx, eax
    inc ecx
    mov [rsp + 8], ecx
    call fse_read_bits
    mov [rsp + 24], eax
    ; lower_mask = (1 << (bits-1)) - 1
    mov ecx, [rsp + 8]
    dec ecx
    mov edx, 1
    shl edx, cl
    dec edx
    mov [rsp + 12], edx
    ; threshold = (1 << bits) - 1 - (remaining + 1)
    mov ecx, [rsp + 8]
    mov r8d, 1
    shl r8d, cl
    dec r8d
    mov ecx, [rsp + 0]
    inc ecx
    sub r8d, ecx
    mov [rsp + 20], r8d
    mov eax, [rsp + 24]
    mov edx, eax
    and edx, [rsp + 12]
    cmp edx, [rsp + 20]
    jb .small
    cmp eax, [rsp + 12]
    jbe .adjusted
    sub eax, [rsp + 20]
    jmp .adjusted
.small:
    dec rbp
    mov eax, [rsp + 24]
    and eax, [rsp + 12]
.adjusted:
    dec eax                   ; probability
    mov edx, eax
    test edx, edx
    jns .abs_ok
    neg edx
.abs_ok:
    sub [rsp + 0], edx
    mov ecx, [rsp + 4]
    mov [r14 + rcx*2], ax
    inc dword [rsp + 4]
    test eax, eax
    jnz .loop
.repeat_more:
    mov ecx, 2
    call fse_read_bits
.rep_again:
    mov r8d, eax
.rep_add:
    test r8d, r8d
    jz .rep_check
    mov ecx, [rsp + 4]
    cmp ecx, r15d
    jae .rep_check
    mov word [r14 + rcx*2], 0
    inc dword [rsp + 4]
    dec r8d
    jmp .rep_add
.rep_check:
    cmp eax, 3
    jne .loop
    jmp .repeat_more
.done:
    cmp dword [rsp + 0], 0
    jne .bad
    mov eax, [rsp + 4]
    test eax, eax
    jz .bad
    mov r8d, eax
    mov ecx, [rsp + 16]
    mov rdx, rbp
    add rdx, 7
    shr rdx, 3
    xor eax, eax
    jmp .out
.bad:
    mov eax, ZSTD_ERR_FMT
.out:
    add rsp, 40
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; seq_table(rdi=ctx, esi=mode, edx=part(0 LL,1 OF,2 ML), rcx=src,
;           r8=len, r9=&pos) -> EAX status, EDX = table log
seq_table:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 160
    mov r12, rdi
    mov r13d, esi
    mov r14d, edx
    mov r15, rcx
    mov rbp, r8
    mov rbx, r9
    lea rdi, [r12 + ZSTD_CTX_LL_TABLE]
    cmp r14d, 0
    je .table_ready
    lea rdi, [r12 + ZSTD_CTX_ML_TABLE]
    cmp r14d, 2
    je .table_ready
    lea rdi, [r12 + ZSTD_CTX_OF_TABLE]
.table_ready:
    mov [rsp + 0], rdi
    cmp r13d, 0
    je .predef
    cmp r13d, 1
    je .rle
    cmp r13d, 2
    je .fse
    ; repeat mode
    movzx eax, byte [r12 + r14 + ZSTD_CTX_SEQ_VALID]
    test eax, eax
    jz .bad
    movzx edx, byte [r12 + r14 + ZSTD_CTX_SEQ_LOGS]
    xor eax, eax
    jmp .out
.predef:
    cmp r14d, 0
    je .p_ll
    cmp r14d, 1
    je .p_of
    lea rsi, [zs_ml_norm]
    mov edx, 53
    mov ecx, 6
    jmp .p_build
.p_ll:
    lea rsi, [zs_ll_norm]
    mov edx, 36
    mov ecx, 6
    jmp .p_build
.p_of:
    lea rsi, [zs_of_norm]
    mov edx, 29
    mov ecx, 5
.p_build:
    mov [rsp + 8], ecx
    mov rdi, [rsp + 0]
    call fse_build
    test eax, eax
    jnz .bad
    jmp .store
.rle:
    mov rax, [rbx]
    cmp rax, rbp
    jae .bad
    movzx esi, byte [r15 + rax]
    inc rax
    mov [rbx], rax
    mov rdi, [rsp + 0]
    call fse_build_rle
    mov dword [rsp + 8], 0
    jmp .store
.fse:
    mov rax, [rbx]
    cmp rax, rbp
    jae .bad
    lea rdi, [r15 + rax]
    mov rsi, rbp
    sub rsi, rax
    lea rdx, [rsp + 32]
    cmp r14d, 0
    je .f_ll
    cmp r14d, 1
    je .f_of
    mov ecx, 53
    mov r8d, 9
    jmp .f_parse
.f_ll:
    mov ecx, 36
    mov r8d, 9
    jmp .f_parse
.f_of:
    mov ecx, 32
    mov r8d, 8
.f_parse:
    call fse_read_ncount
    test eax, eax
    jnz .bad
    mov rax, [rbx]
    add rax, rdx
    cmp rax, rbp
    ja .bad
    mov [rbx], rax
    mov [rsp + 8], ecx
    mov rdi, [rsp + 0]
    lea rsi, [rsp + 32]
    mov edx, r8d
    call fse_build
    test eax, eax
    jnz .bad
.store:
    lea rax, [r12 + ZSTD_CTX_ENT]
    mov [r12 + r14*8 + ZSTD_CTX_SEQ_SRC], rax
    mov eax, [rsp + 8]
    mov [r12 + r14 + ZSTD_CTX_SEQ_LOGS], al
    mov byte [r12 + r14 + ZSTD_CTX_SEQ_VALID], 1
    mov edx, eax
    xor eax, eax
    jmp .out
.bad:
    mov eax, ZSTD_ERR_FMT
.out:
    add rsp, 160
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; Sequence-stage locals (r14 points at the base).
S_LLSTATE = 0
S_MLSTATE = 2
S_OFSTATE = 4
S_FPOS    = 8
S_COUNT   = 16
S_REMAIN  = 20
S_LITREM  = 32
S_LITOFF  = 40
S_OUT0    = 48
S_LLCODE  = 56
S_MLCODE  = 60
S_OFCODE  = 64
S_OFFVAL  = 72
S_LLEN    = 80
S_MLEN    = 84
S_MLBASE  = 88
S_DIST    = 96
S_MODES   = 104
S_BITPOS  = 112
S_LITPTR  = 120
S_SEQLEN  = 128
S_TMP     = 136
SEQ_FRAME = 160

; seq_read(ebx=n; r13=bitstream, r14=locals) -> EAX value, CF=1 underflow
seq_read:
    mov rsi, [r14 + S_BITPOS]
    mov edx, ebx
    cmp rsi, rdx
    jb .err
    mov rdi, r13
    call zs_peek
    sub rsi, rdx
    mov [r14 + S_BITPOS], rsi
    clc
    ret
.err:
    stc
    ret

; zs_sequences(rdi=ctx, rsi=seqsrc, rdx=seqlen, rcx=out, r8=out_end,
;              r9=literal count, [rsp+8]=literals) -> EAX status,
;              RDX=produced bytes
zs_sequences:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, SEQ_FRAME
    mov r14, rsp
    mov r12, rdi
    mov r13, rsi
    mov [r14 + S_SEQLEN], rdx
    mov r15, rcx
    mov rbp, r8
    mov [r14 + S_LITREM], r9
    mov rax, [r14 + SEQ_FRAME + 7 * 8]  ; stack argument: literals
    mov [r14 + S_LITPTR], rax
    mov [r14 + S_OUT0], rcx
    mov qword [r14 + S_FPOS], 0
    mov qword [r14 + S_LITOFF], 0
    mov qword [r14 + S_BITPOS], 0

    ; Number_of_Sequences
    mov rax, [r14 + S_FPOS]
    cmp rax, [r14 + S_SEQLEN]
    jae .bad
    movzx ecx, byte [r13 + rax]
    inc rax
    cmp ecx, 128
    jb .cnt_done
    cmp ecx, 255
    je .cnt3
    cmp rax, [r14 + S_SEQLEN]
    jae .bad
    sub ecx, 128
    shl ecx, 8
    movzx edx, byte [r13 + rax]
    inc rax
    add ecx, edx
    jmp .cnt_done
.cnt3:
    lea rdx, [rax + 2]
    cmp rdx, [r14 + S_SEQLEN]
    ja .bad
    movzx ecx, byte [r13 + rax]
    movzx edx, byte [r13 + rax + 1]
    shl edx, 8
    add ecx, edx
    add ecx, 0x7F00
    add rax, 2
.cnt_done:
    mov [r14 + S_FPOS], rax
    mov [r14 + S_COUNT], ecx
    test ecx, ecx
    jz .bad

    ; Symbol_Compression_Modes
    mov rax, [r14 + S_FPOS]
    cmp rax, [r14 + S_SEQLEN]
    jae .bad
    movzx edx, byte [r13 + rax]
    inc rax
    mov [r14 + S_FPOS], rax
    test dl, 3
    jnz .bad
    mov [r14 + S_MODES], edx
    ; literals lengths table
    mov rdi, r12
    mov esi, edx
    shr esi, 6
    and esi, 3
    xor edx, edx
    mov rcx, r13
    mov r8, [r14 + S_SEQLEN]
    lea r9, [r14 + S_FPOS]
    call seq_table
    test eax, eax
    jnz .out
    ; offsets table
    mov rdi, r12
    mov esi, [r14 + S_MODES]
    shr esi, 4
    and esi, 3
    mov edx, 1
    mov rcx, r13
    mov r8, [r14 + S_SEQLEN]
    lea r9, [r14 + S_FPOS]
    call seq_table
    test eax, eax
    jnz .out
    ; match lengths table
    mov rdi, r12
    mov esi, [r14 + S_MODES]
    shr esi, 2
    and esi, 3
    mov edx, 2
    mov rcx, r13
    mov r8, [r14 + S_SEQLEN]
    lea r9, [r14 + S_FPOS]
    call seq_table
    test eax, eax
    jnz .out

    ; backward bitstream over the remaining sequence bytes
    mov rax, [r14 + S_FPOS]
    mov rcx, [r14 + S_SEQLEN]
    sub rcx, rax
    jz .bad
    add r13, rax
    mov [r14 + S_SEQLEN], rcx
    movzx eax, byte [r13 + rcx - 1]
    test eax, eax
    jz .bad
    bsr eax, eax
    dec rcx
    shl rcx, 3
    add rcx, rax
    mov [r14 + S_BITPOS], rcx

    ; initial FSE states: LL, OF, ML
    movzx ebx, byte [r12 + ZSTD_CTX_SEQ_LOGS]
    call seq_read
    jc .bad
    mov [r14 + S_LLSTATE], ax
    movzx ebx, byte [r12 + ZSTD_CTX_SEQ_LOGS + 1]
    call seq_read
    jc .bad
    mov [r14 + S_OFSTATE], ax
    movzx ebx, byte [r12 + ZSTD_CTX_SEQ_LOGS + 2]
    call seq_read
    jc .bad
    mov [r14 + S_MLSTATE], ax
    mov eax, [r14 + S_COUNT]
    mov [r14 + S_REMAIN], eax

.loop:
    cmp dword [r14 + S_REMAIN], 0
    je .after
    ; peek the three symbols
    movzx ecx, word [r14 + S_LLSTATE]
    mov rdx, [r12 + ZSTD_CTX_SEQ_SRC + 0]
    lea rax, [rcx + rcx*2]
    mov eax, [rdx + rax + ZSTD_ENT_LL_TABLE]
    movzx r8d, al
    and r8d, 0x3F
    mov [r14 + S_LLCODE], r8d
    movzx ecx, word [r14 + S_OFSTATE]
    mov rdx, [r12 + ZSTD_CTX_SEQ_SRC + 8]
    lea rax, [rcx + rcx*2]
    mov eax, [rdx + rax + ZSTD_ENT_OF_TABLE]
    movzx r8d, al
    and r8d, 0x3F
    mov [r14 + S_OFCODE], r8d
    movzx ecx, word [r14 + S_MLSTATE]
    mov rdx, [r12 + ZSTD_CTX_SEQ_SRC + 16]
    lea rax, [rcx + rcx*2]
    mov eax, [rdx + rax + ZSTD_ENT_ML_TABLE]
    movzx r8d, al
    and r8d, 0x3F
    mov [r14 + S_MLCODE], r8d
    cmp dword [r14 + S_LLCODE], 35
    ja .bad
    cmp dword [r14 + S_OFCODE], 31
    ja .bad
    cmp dword [r14 + S_MLCODE], 52
    ja .bad

    ; offset value = (1 << of_code) + extra bits
    mov ebx, [r14 + S_OFCODE]
    call seq_read
    jc .bad
    mov ecx, ebx
    mov rdx, 1
    shl rdx, cl
    add rax, rdx
    mov [r14 + S_OFFVAL], rax
    ; match length
    mov ecx, [r14 + S_MLCODE]
    lea rdx, [zs_ml_base]
    mov eax, [rdx + rcx*4]
    mov [r14 + S_MLBASE], eax
    lea rdx, [zs_ml_extra]
    movzx ebx, byte [rdx + rcx]
    call seq_read
    jc .bad
    add eax, [r14 + S_MLBASE]
    mov [r14 + S_MLEN], eax
    ; literal length
    mov ecx, [r14 + S_LLCODE]
    lea rdx, [zs_ll_base]
    mov eax, [rdx + rcx*4]
    mov [r14 + S_LLEN], eax
    lea rdx, [zs_ll_extra]
    movzx ebx, byte [rdx + rcx]
    call seq_read
    jc .bad
    add eax, [r14 + S_LLEN]
    mov [r14 + S_LLEN], eax

    ; repeated-offset resolution
    mov r8, [r14 + S_OFFVAL]
    cmp r8, 3
    ja .off_new
    dec r8
    cmp dword [r14 + S_LLEN], 0
    jne .have_idx
    inc r8
.have_idx:
    test r8, r8
    jz .rep0
    cmp r8, 3
    jae .rep3
    mov eax, [r12 + ZSTD_CTX_REP + r8*4]
    jmp .rep_shift
.rep3:
    mov eax, [r12 + ZSTD_CTX_REP]
    dec eax
.rep_shift:
    cmp r8, 1
    jbe .no_rep2
    mov ecx, [r12 + ZSTD_CTX_REP + 4]
    mov [r12 + ZSTD_CTX_REP + 8], ecx
.no_rep2:
    mov ecx, [r12 + ZSTD_CTX_REP]
    mov [r12 + ZSTD_CTX_REP + 4], ecx
    mov [r12 + ZSTD_CTX_REP], eax
    jmp .dist_done
.rep0:
    mov eax, [r12 + ZSTD_CTX_REP]
    jmp .dist_done
.off_new:
    sub r8, 3
    mov eax, r8d
    mov ecx, [r12 + ZSTD_CTX_REP + 4]
    mov [r12 + ZSTD_CTX_REP + 8], ecx
    mov ecx, [r12 + ZSTD_CTX_REP]
    mov [r12 + ZSTD_CTX_REP + 4], ecx
    mov [r12 + ZSTD_CTX_REP], eax
.dist_done:
    test eax, eax
    jz .bad
    mov [r14 + S_DIST], rax

    ; literal copy
    mov r8d, [r14 + S_LLEN]
    mov rax, [r14 + S_LITREM]
    cmp r8, rax
    ja .bad
    lea rdx, [r15 + r8]
    cmp rdx, rbp
    ja .cap
    mov rdi, r15
    mov rsi, [r14 + S_LITPTR]
    add rsi, [r14 + S_LITOFF]
    mov rcx, r8
    rep movsb
    mov r15, rdi
    add [r14 + S_LITOFF], r8
    sub [r14 + S_LITREM], r8

    ; update states unless this was the last sequence
    cmp dword [r14 + S_REMAIN], 1
    jbe .skip_update
    movzx ecx, word [r14 + S_LLSTATE]
    mov rdx, [r12 + ZSTD_CTX_SEQ_SRC + 0]
    lea rcx, [rcx + rcx*2]
    mov eax, [rdx + rcx + ZSTD_ENT_LL_TABLE]
    mov r9d, eax
    shr r9d, 10
    and r9d, 0x3FFF          ; base: the dword read spans the next entry
    shr eax, 6
    and eax, 0x0F
    mov ebx, eax
    mov [r14 + S_TMP], r9d
    call seq_read
    jc .bad
    add eax, [r14 + S_TMP]
    mov [r14 + S_LLSTATE], ax
    movzx ecx, word [r14 + S_MLSTATE]
    mov rdx, [r12 + ZSTD_CTX_SEQ_SRC + 16]
    lea rcx, [rcx + rcx*2]
    mov eax, [rdx + rcx + ZSTD_ENT_ML_TABLE]
    mov r9d, eax
    shr r9d, 10
    and r9d, 0x3FFF          ; base: the dword read spans the next entry
    shr eax, 6
    and eax, 0x0F
    mov ebx, eax
    mov [r14 + S_TMP], r9d
    call seq_read
    jc .bad
    add eax, [r14 + S_TMP]
    mov [r14 + S_MLSTATE], ax
    movzx ecx, word [r14 + S_OFSTATE]
    mov rdx, [r12 + ZSTD_CTX_SEQ_SRC + 8]
    lea rcx, [rcx + rcx*2]
    mov eax, [rdx + rcx + ZSTD_ENT_OF_TABLE]
    mov r9d, eax
    shr r9d, 10
    and r9d, 0x3FFF          ; base: the dword read spans the next entry
    shr eax, 6
    and eax, 0x0F
    mov ebx, eax
    mov [r14 + S_TMP], r9d
    call seq_read
    jc .bad
    add eax, [r14 + S_TMP]
    mov [r14 + S_OFSTATE], ax
.skip_update:
    ; The distance may reference literals just emitted and, for a
    ; dictionary frame, the dictionary content that precedes dst.
    mov rdx, [r14 + S_DIST]
    mov rcx, r15
    sub rcx, [r12 + ZSTD_CTX_WINDOW_BASE]   ; history inside dst
    mov r8d, [r14 + S_MLEN]
    cmp rdx, rcx
    jbe .window_copy
    mov rax, rdx
    sub rax, rcx             ; bytes needed before dst
    cmp rax, [r12 + ZSTD_CTX_DICT_LEN]
    ja .bad
    lea rdx, [r15 + r8]
    cmp rdx, rbp
    ja .cap
    mov rsi, [r12 + ZSTD_CTX_DICT_END]
    sub rsi, rax
    mov rcx, rax
    cmp rcx, r8
    jbe .dict_part
    mov rcx, r8
.dict_part:
    sub r8, rcx
    mov rdi, r15
    rep movsb
    mov r15, rdi
    ; the remainder continues at the start of dst
    mov rsi, [r12 + ZSTD_CTX_WINDOW_BASE]
    mov rcx, r8
    rep movsb
    mov r15, rdi
    dec dword [r14 + S_REMAIN]
    jmp .loop

.window_copy:
    ; match copy (forward copy handles overlap)
    lea rdx, [r15 + r8]
    cmp rdx, rbp
    ja .cap
    mov rdi, r15
    mov rsi, r15
    sub rsi, [r14 + S_DIST]
    mov rcx, r8
    rep movsb
    mov r15, rdi
    dec dword [r14 + S_REMAIN]
    jmp .loop

.after:
    cmp qword [r14 + S_BITPOS], 0
    jne .bad
    mov r8, [r14 + S_LITREM]
    lea rdx, [r15 + r8]
    cmp rdx, rbp
    ja .cap
    mov rdi, r15
    mov rsi, [r14 + S_LITPTR]
    add rsi, [r14 + S_LITOFF]
    mov rcx, r8
    rep movsb
    mov r15, rdi
    mov rdx, r15
    sub rdx, [r14 + S_OUT0]
    xor eax, eax
    jmp .out
.bad:
    mov eax, ZSTD_ERR_FMT
    jmp .out
.cap:
    mov eax, ZSTD_ERR_CAP
.out:
    add rsp, SEQ_FRAME
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ------------------------------------------------------ prepared dictionary
; zstd_dict_load(rdi=dict_record, rsi=dict_bytes, rdx=dict_len) -> EAX
; RFC 8878 section 5: magic, Dictionary_ID, Huffman literal description,
; OF, ML and LL FSE descriptions, three repeat offsets, content.  Every
; table goes through the frame decoder's validating parsers; the encoder
; tables are derived from the same validated weights and counts.
; O(dict header + 2^11 + 3 * 2^9); the content is referenced, not copied.
DL_W    = 0          ; weights[256]
DL_NORM = 256        ; i16[64]
DL_LOG  = 384
DL_NSYM = 388
DL_SIZE = 392

zstd_dict_load:
    test rdi, rdi
    jz .arg
    test rsi, rsi
    jz .arg
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, DL_SIZE
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov dword [r12 + ZSTD_DICT_ID], 0
    cmp r14, 8
    jb .fmt
    cmp dword [r13], ZSTD_DICT_MAGIC
    jne .fmt
    mov ebp, [r13 + 4]
    test ebp, ebp
    jz .fmt
    mov ebx, 8               ; parse position
    ; Huffman literal table
    lea rdi, [r12 + ZSTD_DICT_ENT]
    lea rsi, [r13 + rbx]
    mov rdx, r14
    sub rdx, rbx
    lea rcx, [rsp + DL_W]
    call huf_build
    test eax, eax
    jnz .fmt
    add rbx, rdx
    mov edx, ecx
    lea rdi, [r12 + ZSTD_DICT_HCT]
    lea rsi, [rsp + DL_W]
    mov ecx, [r12 + ZSTD_DICT_ENT + ZSTD_ENT_HUFF_MAXBITS]
    call zs_huf_ctable
    ; OF, ML and LL descriptions, in that order
    xor r15d, r15d
.part:
    cmp r15d, 3
    jae .parts_done
    imul eax, r15d, 20
    lea r8, [dl_parts]
    add r8, rax
    lea rdi, [r13 + rbx]
    mov rsi, r14
    sub rsi, rbx
    lea rdx, [rsp + DL_NORM]
    mov ecx, [r8 + 4]
    mov r8d, [r8 + 8]
    call fse_read_ncount
    test eax, eax
    jnz .fmt
    mov rax, r14
    sub rax, rbx
    cmp rdx, rax
    ja .fmt
    add rbx, rdx
    mov [rsp + DL_LOG], ecx
    mov [rsp + DL_NSYM], r8d
    imul eax, r15d, 20
    lea r8, [dl_parts]
    mov eax, [r8 + rax + 12]
    lea rdi, [r12 + ZSTD_DICT_ENT + rax]
    lea rsi, [rsp + DL_NORM]
    mov edx, [rsp + DL_NSYM]
    mov ecx, [rsp + DL_LOG]
    call fse_build
    test eax, eax
    jnz .fmt
    imul eax, r15d, 20
    lea r8, [dl_parts]
    mov eax, [r8 + rax + 16]
    lea rdi, [r12 + rax]
    lea rsi, [rsp + DL_NORM]
    mov edx, [rsp + DL_NSYM]
    mov ecx, [rsp + DL_LOG]
    call zs_fse_ctable
    test eax, eax
    jnz .fmt
    imul eax, r15d, 20
    lea r8, [dl_parts]
    mov eax, [r8 + rax]
    mov ecx, [rsp + DL_LOG]
    mov [r12 + ZSTD_DICT_ENT + ZSTD_ENT_SEQ_LOGS + rax], cl
    mov byte [r12 + ZSTD_DICT_ENT + ZSTD_ENT_SEQ_VALID + rax], 1
    inc r15d
    jmp .part
.parts_done:
    ; repeat offsets: each in 1..content_len
    lea rax, [rbx + 12]
    cmp rax, r14
    ja .fmt
    mov rcx, r14
    sub rcx, rax             ; content bytes
    lea r9, [r13 + rbx]
    xor edx, edx
.rep:
    mov eax, [r9 + rdx*4]
    test eax, eax
    jz .fmt
    cmp rax, rcx
    ja .fmt
    mov [r12 + ZSTD_DICT_ENT + ZSTD_ENT_REP + rdx*4], eax
    inc edx
    cmp edx, 3
    jb .rep
    lea rax, [r13 + rbx + 12]
    mov [r12 + ZSTD_DICT_CONTENT], rax
    mov [r12 + ZSTD_DICT_CONTENT_LEN], rcx
    mov [r12 + ZSTD_DICT_ID], ebp    ; published last: the record is usable
    xor eax, eax
    jmp .out
.arg:
    mov eax, ZSTD_ERR_ARG
    ret
.fmt:
    mov eax, ZSTD_ERR_FMT
.out:
    add rsp, DL_SIZE
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

section '.rodata' align 16
xxp1: dq XXP1
xxp2: dq XXP2
xxp3: dq XXP3
xxp4: dq XXP4
xxp5: dq XXP5

; Dictionary table descriptions in file order: part index (LL 0, OF 1,
; ML 2), maximum symbols, maximum accuracy log, decoder table offset in the
; entropy block, encoder table offset in the record.
align 4
dl_parts:
    dd 1, 32, 8, ZSTD_ENT_OF_TABLE, ZSTD_DICT_OF_FCT
    dd 2, 53, 9, ZSTD_ENT_ML_TABLE, ZSTD_DICT_ML_FCT
    dd 0, 36, 9, ZSTD_ENT_LL_TABLE, ZSTD_DICT_LL_FCT

; Predefined FSE distributions and sequence code tables (RFC 8878).
align 16
zs_ll_norm:
    dw 4,3,2,2,2,2,2,2,2,2,2,2,2,1,1,1,2,2,2,2,2,2,2,2,2,3,2,1,1,1,1,1,-1,-1,-1,-1
zs_of_norm:
    dw 1,1,1,1,1,1,2,2,2,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,-1,-1,-1,-1,-1
zs_ml_norm:
    dw 1,4,3,2,2,2,2,2,2,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,-1,-1,-1,-1,-1,-1,-1
align 16
zs_ll_base:
    dd 0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,18,20,22,24,28,32,40,48,64,128,256,512,1024,2048,4096,8192,16384,32768,65536
zs_ll_extra:
    db 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,1,1,1,1,2,2,3,3,4,6,7,8,9,10,11,12,13,14,15,16
align 16
zs_ml_base:
    dd 3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31,32,33,34,35,37,39,41,43,47,51,59,67,83,99,131,259,515,1027,2051,4099,8195,16387,32771,65539
zs_ml_extra:
    db 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,1,1,1,1,2,2,3,3,4,4,5,7,8,9,10,11,12,13,14,15,16

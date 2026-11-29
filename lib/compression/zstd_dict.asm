; zstd_dict.asm - FastCover dictionary trainer for Zstandard (RFC 8878 s.5).
;
; Algorithm: zstd's ZDICT_trainFromBuffer_fastCover with fixed (d, k, f)
; and accel 1 (lib/dictBuilder/fastcover.c, [S106]); FastCover is the
; hashed-frequency variant of COVER (Liao, Petri, Moffat and Wirth,
; "Effective Construction of Relative Lempel-Ziv Dictionaries", WWW 2016).
;  1. Frequencies: every d-mer (read as 8 bytes, hashed to f bits:
;     multiplicative hash, zstd ZSTD_hash6Ptr/ZSTD_hash8Ptr) inside each
;     sample is counted in a u32[2^f] table.  Counts never exceed the 8 MiB
;     sample cap, so u32 cannot overflow.
;  2. Epochs: COVER_computeEpochs(content cap, nbDmers, k, 4 passes) splits
;     the concatenated samples into epochs.  In epoch order (cyclically) the
;     best k-byte segment of the epoch is the window maximizing the sum of
;     frequencies of its distinct d-mer hashes (sliding window with a
;     u16[2^f] in-window count; windows never exceed k positions, so u16
;     cannot overflow); its d-mers' frequencies are then zeroed so later
;     segments cover new content.  Segments fill the content from the end
;     backwards (most valuable content nearest the data).  The loop ends when
;     the content is full, a segment is shorter than d, or
;     max(10, min(100, epochs/8)) consecutive epochs score zero; every
;     scoring iteration consumes >= d bytes, so the pass count is finite.
;  3. Finalize (zstd ZDICT_analyzeEntropy): each used sample (first 128 KiB)
;     is parsed by the native encoder against the selected content with the
;     initial repeat offsets 1, 4, 8; literal bytes and LL/ML/OF codes are
;     counted on top of a count of 1 for every symbol (so every symbol stays
;     codable).  Literal lengths come from optimal 11-bit package-merge
;     Huffman, the tables from FSE normalization with accuracy logs OF 8,
;     ML 9, LL 9; the repeat offsets are 1, 4, 8.
;
; Complexity for N sample bytes (<= 8 MiB), content cap C, segment size k:
;   frequencies O(N + 2^f); segment selection O(sum of scanned epoch bytes)
;   = O(N * ceil(C / (k * passes)) / epochs + ...) bounded by
;   O((C/d + zero-run limit) * epoch size) and in the default case one pass
;   over N; statistics O(N_stats * DEPTH) through the encoder; table
;   construction O(256 * 11 + 3 * 2^9).
; Space: ZDT_WORK_BYTES caller work (frequency 512 KiB, in-window counts
; 256 KiB, content 64 KiB, encoder work, statistics); no allocation.

format ELF64
use64

include 'zstd_dict.inc'

public zstd_dict_train

extrn zs_enc_parse
extrn zs_fse_normalize
extrn zs_write_ncount
extrn zs_huf_lengths
extrn zs_huf_desc

; Frame (rbp-based).
TF_D      = 0
TF_K      = 4
TF_F      = 8
TF_CAP    = 12
TF_PRIME  = 16     ; u64 hash multiplier
TF_PRE    = 24     ; u32 left shift before the multiply (16 for d = 6)
TF_SHIFT  = 28     ; u32 64 - f
TF_TOTAL  = 32     ; u64 sample bytes used
TF_USED   = 40     ; u32 samples used
TF_NBD    = 48     ; u64 d-mer positions
TF_ENUM   = 56     ; u64 epochs
TF_ESIZE  = 64     ; u64 epoch size
TF_TAIL   = 72     ; u64 free content bytes (content grows downwards)
TF_ZRUN   = 80     ; u32 consecutive zero-score epochs
TF_MAXZ   = 84     ; u32 zero-score limit
TF_EPOCH  = 88     ; u64 current epoch
TF_BEST_B = 96
TF_BEST_E = 104
TF_BEST_S = 112
TF_ACT_B  = 120
TF_ACT_E  = 128
TF_ACT_S  = 136
TF_CLEN   = 144    ; u64 content bytes
TF_OFMAX  = 152    ; u32 highest offset code
TF_MAXBITS = 156   ; u32 Huffman maxBits
TF_POS    = 160    ; u64 sample cursor
TF_I      = 168    ; u32 sample index
TF_HDR    = 176    ; u64 staged header bytes
TF_SEG_END = 184   ; u64 epoch end during selection
TF_SIZE   = 192

PRIME8 = 0xCF1BBCDCB7A56463
PRIME6 = 227718039650203

section '.text' executable

; zd_hash(rdi=pointer) -> RAX d-mer hash (f bits).  Clobbers RCX.
zd_hash:
    mov rax, [rdi]
    mov ecx, [rbp + TF_PRE]
    shl rax, cl
    imul rax, [rbp + TF_PRIME]
    mov ecx, [rbp + TF_SHIFT]
    shr rax, cl
    ret

zstd_dict_train:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, TF_SIZE
    mov rbp, rsp
    mov r12, rdi
    test r12, r12
    jz .arg
    mov r13, [r12 + ZDT_SAMPLES]
    mov r14, [r12 + ZDT_SIZES]
    mov r15, [r12 + ZDT_WORK]
    test r13, r13
    jz .arg
    test r14, r14
    jz .arg
    test r15, r15
    jz .arg
    cmp qword [r12 + ZDT_OUT], 0
    je .arg
    cmp dword [r12 + ZDT_COUNT], 0
    je .arg
    cmp dword [r12 + ZDT_DICT_ID], 0
    je .arg
    cmp qword [r12 + ZDT_WORK_CAP], ZDT_WORK_BYTES
    jb .arg
    mov qword [r12 + ZDT_OUT_LEN], 0
    mov dword [r12 + ZDT_SAMPLES_USED], 0
    mov dword [r12 + ZDT_CONTENT_LEN], 0
    ; parameters
    mov eax, [r12 + ZDT_D]
    mov [rbp + TF_D], eax
    mov dword [rbp + TF_PRE], 0
    mov rcx, PRIME8
    cmp eax, 8
    je .d_ok
    cmp eax, 6
    jne .arg
    mov dword [rbp + TF_PRE], 16
    mov rcx, PRIME6
.d_ok:
    mov [rbp + TF_PRIME], rcx
    mov ecx, [r12 + ZDT_F]
    cmp ecx, ZDT_F_MIN
    jb .arg
    cmp ecx, ZDT_F_MAX
    ja .arg
    mov [rbp + TF_F], ecx
    mov edx, 64
    sub edx, ecx
    mov [rbp + TF_SHIFT], edx
    mov ecx, [r12 + ZDT_CONTENT_CAP]
    cmp ecx, 8
    jb .arg
    cmp ecx, ZDT_CONTENT_MAX
    ja .arg
    mov [rbp + TF_CAP], ecx
    mov edx, [r12 + ZDT_K]
    cmp edx, eax
    jb .arg
    cmp edx, 65535
    ja .arg
    cmp edx, ecx
    ja .arg
    mov [rbp + TF_K], edx

    ; leading whole samples within the byte cap
    xor eax, eax             ; bytes
    xor ecx, ecx             ; samples
.cap_scan:
    cmp ecx, [r12 + ZDT_COUNT]
    jae .cap_done
    mov edx, [r14 + rcx*4]
    add rdx, rax
    cmp rdx, ZDT_SAMPLE_BYTES_MAX
    ja .cap_done
    mov rax, rdx
    inc ecx
    jmp .cap_scan
.cap_done:
    mov [rbp + TF_TOTAL], rax
    mov [rbp + TF_USED], ecx
    mov [r12 + ZDT_SAMPLES_USED], ecx
    cmp rax, 8
    jb .arg
    sub rax, 7               ; positions with 8 readable bytes
    mov [rbp + TF_NBD], rax

    ; --- 1. hashed d-mer frequencies ---
    mov ecx, [rbp + TF_F]
    mov eax, 1
    shl eax, cl
    mov ecx, eax
    lea rdi, [r15 + ZDT_W_FREQ]
    xor eax, eax
    rep stosd
    mov ecx, [rbp + TF_F]
    mov eax, 1
    shl eax, cl
    mov ecx, eax
    lea rdi, [r15 + ZDT_W_SEGF]
    xor eax, eax
    rep stosw
    xor ebx, ebx             ; sample start
    xor r8d, r8d             ; sample index
.freq_sample:
    cmp r8d, [rbp + TF_USED]
    jae .freq_done
    mov edx, [r14 + r8*4]
    lea r9, [rbx + rdx]      ; sample end
    mov r10, rbx
.freq_pos:
    lea rax, [r10 + 8]
    cmp rax, r9
    ja .freq_next
    lea rdi, [r13 + r10]
    call zd_hash
    inc dword [r15 + ZDT_W_FREQ + rax*4]
    inc r10
    jmp .freq_pos
.freq_next:
    mov rbx, r9
    inc r8d
    jmp .freq_sample
.freq_done:

    ; --- 2. epochs (COVER_computeEpochs, 4 passes) ---
    mov eax, [rbp + TF_CAP]
    xor edx, edx
    mov ecx, [rbp + TF_K]
    div ecx
    shr eax, 2
    cmp eax, 1
    jae .enum_ok
    mov eax, 1
.enum_ok:
    mov ecx, eax
    mov [rbp + TF_ENUM], rcx
    mov rax, [rbp + TF_NBD]
    xor edx, edx
    div rcx
    mov [rbp + TF_ESIZE], rax
    mov ecx, [rbp + TF_K]
    imul rcx, rcx, 10        ; minimum epoch size
    cmp rax, rcx
    jae .epochs_done
    mov rax, [rbp + TF_NBD]
    cmp rcx, rax
    jbe .esize_min
    mov rcx, rax
.esize_min:
    mov [rbp + TF_ESIZE], rcx
    mov rax, [rbp + TF_NBD]
    xor edx, edx
    div rcx
    mov [rbp + TF_ENUM], rax
.epochs_done:
    mov rax, [rbp + TF_ENUM]
    shr rax, 3
    cmp rax, 100
    jbe .maxz_hi
    mov eax, 100
.maxz_hi:
    cmp eax, 10
    jae .maxz_lo
    mov eax, 10
.maxz_lo:
    mov [rbp + TF_MAXZ], eax
    mov dword [rbp + TF_ZRUN], 0
    mov eax, [rbp + TF_CAP]
    mov [rbp + TF_TAIL], rax
    mov qword [rbp + TF_EPOCH], 0

.epoch:
    cmp qword [rbp + TF_TAIL], 0
    je .content_done
    mov rax, [rbp + TF_EPOCH]
    imul rax, [rbp + TF_ESIZE]
    mov rdi, rax
    add rax, [rbp + TF_ESIZE]
    mov rsi, rax
    call zd_select
    cmp qword [rbp + TF_BEST_S], 0
    jne .scored
    inc dword [rbp + TF_ZRUN]
    mov eax, [rbp + TF_ZRUN]
    cmp eax, [rbp + TF_MAXZ]
    jae .content_done
    jmp .epoch_next
.scored:
    mov dword [rbp + TF_ZRUN], 0
    mov rcx, [rbp + TF_BEST_E]
    sub rcx, [rbp + TF_BEST_B]
    mov eax, [rbp + TF_D]
    lea rcx, [rcx + rax - 1]
    cmp rcx, [rbp + TF_TAIL]
    jbe .seg_fit
    mov rcx, [rbp + TF_TAIL]
.seg_fit:
    cmp rcx, rax
    jb .content_done
    sub [rbp + TF_TAIL], rcx
    mov rsi, [rbp + TF_BEST_B]
    add rsi, r13
    mov rdi, [rbp + TF_TAIL]
    lea rdi, [r15 + ZDT_W_CONTENT + rdi]
    rep movsb
.epoch_next:
    mov rax, [rbp + TF_EPOCH]
    inc rax
    xor edx, edx
    div qword [rbp + TF_ENUM]
    mov [rbp + TF_EPOCH], rdx
    jmp .epoch
.content_done:
    mov eax, [rbp + TF_CAP]
    sub rax, [rbp + TF_TAIL]
    mov [rbp + TF_CLEN], rax
    cmp rax, 8               ; repeat offsets 1, 4, 8 must lie inside
    jb .arg
    mov [r12 + ZDT_CONTENT_LEN], eax

    ; --- 3. statistics through the native encoder ---
    lea rdi, [r15 + ZDT_W_LITCNT]
    mov eax, 1
    mov ecx, 256
    rep stosd
    lea rdi, [r15 + ZDT_W_SEQCNT]
    xor eax, eax
    mov ecx, 3 * 64
    rep stosd
    mov rax, [rbp + TF_CLEN]
    add rax, ZSTD_COMPRESS_SRC_MAX
    bsr rax, rax
    mov [rbp + TF_OFMAX], eax
    xor ecx, ecx
.seed:
    cmp ecx, 36
    jae .seed_of
    mov dword [r15 + ZDT_W_SEQCNT + rcx*4], 1
.seed_of:
    cmp ecx, [rbp + TF_OFMAX]
    ja .seed_ml
    mov dword [r15 + ZDT_W_SEQCNT + 256 + rcx*4], 1
.seed_ml:
    cmp ecx, 53
    jae .seed_next
    mov dword [r15 + ZDT_W_SEQCNT + 512 + rcx*4], 1
.seed_next:
    inc ecx
    cmp ecx, 53
    jb .seed
    mov qword [rbp + TF_POS], 0
    mov dword [rbp + TF_I], 0
.stat_sample:
    mov ecx, [rbp + TF_I]
    cmp ecx, [rbp + TF_USED]
    jae .stats_done
    mov edx, [r14 + rcx*4]
    mov rsi, [rbp + TF_POS]
    add [rbp + TF_POS], rdx
    inc dword [rbp + TF_I]
    test edx, edx
    jz .stat_sample
    cmp edx, ZDT_STATS_SAMPLE_MAX
    jbe .stat_len
    mov edx, ZDT_STATS_SAMPLE_MAX
.stat_len:
    lea rdi, [r15 + ZDT_W_ENC]
    add rsi, r13
    mov r8, [rbp + TF_CLEN]
    mov rcx, [rbp + TF_TAIL]
    lea rcx, [r15 + ZDT_W_CONTENT + rcx]
    add rcx, r8              ; content end
    lea r9, [zd_rep_init]
    call zs_enc_parse
    lea rbx, [r15 + ZDT_W_ENC]
    mov ecx, [rbx + ZSTD_CW_NLIT]
    xor edx, edx
.stat_lit:
    cmp edx, ecx
    jae .stat_lit_done
    movzx eax, byte [rbx + ZSTD_CW_LIT + rdx]
    inc dword [r15 + ZDT_W_LITCNT + rax*4]
    inc edx
    jmp .stat_lit
.stat_lit_done:
    mov ecx, [rbx + ZSTD_CW_NSEQ]
    xor edx, edx
.stat_seq:
    cmp edx, ecx
    jae .stat_sample
    movzx eax, byte [rbx + ZSTD_CW_LLC + rdx]
    inc dword [r15 + ZDT_W_SEQCNT + rax*4]
    movzx eax, byte [rbx + ZSTD_CW_OFC + rdx]
    inc dword [r15 + ZDT_W_SEQCNT + 256 + rax*4]
    movzx eax, byte [rbx + ZSTD_CW_MLC + rdx]
    inc dword [r15 + ZDT_W_SEQCNT + 512 + rax*4]
    inc edx
    jmp .stat_seq
.stats_done:

    ; --- literal Huffman table ---
    lea rdi, [r15 + ZDT_W_HLEN]
    lea rsi, [r15 + ZDT_W_LITCNT]
    mov edx, 11
    lea rcx, [r15 + ZDT_W_PM]
    call zs_huf_lengths
    mov [rbp + TF_MAXBITS], eax
    ; 256 equal lengths make every explicit weight equal, which neither
    ; description form can carry; trade one length-8 code of the most
    ; frequent symbol for length 7 and two of the least frequent for 9.
    cmp eax, 8
    jne .weights
    xor ecx, ecx
.uni:
    cmp byte [r15 + ZDT_W_HLEN + rcx], 8
    jne .weights
    inc ecx
    cmp ecx, 256
    jb .uni
    lea r8, [r15 + ZDT_W_PM + ZSTD_PM_SYM]   ; symbols by ascending count
    movzx eax, word [r8 + 255*2]
    mov byte [r15 + ZDT_W_HLEN + rax], 7
    movzx eax, word [r8]
    mov byte [r15 + ZDT_W_HLEN + rax], 9
    movzx eax, word [r8 + 2]
    mov byte [r15 + ZDT_W_HLEN + rax], 9
    mov dword [rbp + TF_MAXBITS], 9
.weights:
    xor ecx, ecx
.wloop:
    movzx eax, byte [r15 + ZDT_W_HLEN + rcx]
    mov edx, [rbp + TF_MAXBITS]
    inc edx
    sub edx, eax
    mov [r15 + ZDT_W_HWEIGHT + rcx], dl
    inc ecx
    cmp ecx, 256
    jb .wloop
    ; header staging: magic, ID, Huffman description
    lea rbx, [r15 + ZDT_W_HDR]
    mov dword [rbx], ZSTD_DICT_MAGIC
    mov eax, [r12 + ZDT_DICT_ID]
    mov [rbx + 4], eax
    lea rdi, [rbx + 8]
    lea rsi, [r15 + ZDT_W_HWEIGHT]
    mov edx, 255
    lea rcx, [r15 + ZDT_W_HDS]
    call zs_huf_desc
    test eax, eax
    jz .arg
    add eax, 8
    mov [rbp + TF_HDR], rax
    ; OF (log 8), ML (log 9), LL (log 9) distributions
    xor r14d, r14d           ; table index in file order
.table:
    cmp r14d, 3
    jae .tables_done
    lea r8, [zd_tables]
    imul eax, r14d, 12
    add r8, rax
    mov eax, [r8]            ; counts offset in SEQCNT
    lea rbx, [r15 + ZDT_W_SEQCNT + rax]
    mov edx, [r8 + 4]        ; symbols
    cmp r14d, 0
    jne .table_n
    mov edx, [rbp + TF_OFMAX]
    inc edx
.table_n:
    push rdx                 ; symbols at [rsp + 8]
    mov eax, [r8 + 8]
    push rax                 ; accuracy log at [rsp]
    xor r8d, r8d
    xor ecx, ecx
.table_sum:
    mov eax, [rbx + rcx*4]
    add r8, rax
    inc ecx
    cmp ecx, edx
    jb .table_sum
    lea rdi, [r15 + ZDT_W_NORM]
    mov rsi, rbx
    mov ecx, [rsp]
    call zs_fse_normalize
    test eax, eax
    jnz .table_bad
    mov rdi, [rbp + TF_HDR]
    lea rdi, [r15 + ZDT_W_HDR + rdi]
    lea rsi, [r15 + ZDT_W_NORM]
    mov edx, [rsp + 8]
    mov ecx, [rsp]
    call zs_write_ncount
    add [rbp + TF_HDR], rax
    add rsp, 16
    inc r14d
    jmp .table
.table_bad:
    add rsp, 16
    jmp .arg
.tables_done:
    mov rax, [rbp + TF_HDR]
    lea rdi, [r15 + ZDT_W_HDR + rax]
    mov dword [rdi], 1
    mov dword [rdi + 4], 4
    mov dword [rdi + 8], 8
    add rax, 12
    mov [rbp + TF_HDR], rax
    ; publish: header + content
    add rax, [rbp + TF_CLEN]
    cmp rax, [r12 + ZDT_OUT_CAP]
    ja .cap
    mov rdi, [r12 + ZDT_OUT]
    lea rsi, [r15 + ZDT_W_HDR]
    mov rcx, [rbp + TF_HDR]
    rep movsb
    mov rsi, [rbp + TF_TAIL]
    lea rsi, [r15 + ZDT_W_CONTENT + rsi]
    mov rcx, [rbp + TF_CLEN]
    rep movsb
    mov [r12 + ZDT_OUT_LEN], rax
    xor eax, eax
    jmp .out
.arg:
    mov eax, ZSTD_ERR_ARG
    jmp .out
.cap:
    mov eax, ZSTD_ERR_CAP
.out:
    add rsp, TF_SIZE
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; zd_select(rdi=epoch begin, rsi=epoch end) -> TF_BEST_B/E/S
; FASTCOVER_selectSegment: slide a window of at most k - d + 1 d-mers,
; scoring each distinct hash once by its remaining frequency; zero the
; frequencies of the chosen segment's d-mers.  r13 = samples, r15 = work.
zd_select:
    push rbx
    push r12
    push r14
    mov [rbp + TF_SEG_END], rsi
    mov [rbp + TF_ACT_B], rdi
    mov [rbp + TF_ACT_E], rdi
    mov qword [rbp + TF_ACT_S], 0
    mov qword [rbp + TF_BEST_B], 0
    mov qword [rbp + TF_BEST_E], 0
    mov qword [rbp + TF_BEST_S], 0
    mov r12d, [rbp + TF_K]
    sub r12d, [rbp + TF_D]
    add r12d, 2              ; dmersInK + 1
.slide:
    mov rbx, [rbp + TF_ACT_E]
    cmp rbx, [rbp + TF_SEG_END]
    jae .slid
    lea rdi, [r13 + rbx]
    call zd_hash
    cmp word [r15 + ZDT_W_SEGF + rax*2], 0
    jne .seen
    mov ecx, [r15 + ZDT_W_FREQ + rax*4]
    add [rbp + TF_ACT_S], rcx
.seen:
    inc word [r15 + ZDT_W_SEGF + rax*2]
    inc rbx
    mov [rbp + TF_ACT_E], rbx
    sub rbx, [rbp + TF_ACT_B]
    cmp rbx, r12
    jne .score
    mov r14, [rbp + TF_ACT_B]
    lea rdi, [r13 + r14]
    call zd_hash
    dec word [r15 + ZDT_W_SEGF + rax*2]
    jnz .dropped
    mov ecx, [r15 + ZDT_W_FREQ + rax*4]
    sub [rbp + TF_ACT_S], rcx
.dropped:
    inc qword [rbp + TF_ACT_B]
.score:
    mov rax, [rbp + TF_ACT_S]
    cmp rax, [rbp + TF_BEST_S]
    jbe .slide
    mov [rbp + TF_BEST_S], rax
    mov rax, [rbp + TF_ACT_B]
    mov [rbp + TF_BEST_B], rax
    mov rax, [rbp + TF_ACT_E]
    mov [rbp + TF_BEST_E], rax
    jmp .slide
.slid:
    ; release the window's in-window counts
    mov r14, [rbp + TF_ACT_B]
.release:
    cmp r14, [rbp + TF_SEG_END]
    jae .released
    lea rdi, [r13 + r14]
    call zd_hash
    dec word [r15 + ZDT_W_SEGF + rax*2]
    inc r14
    jmp .release
.released:
    ; covered d-mers no longer score
    mov r14, [rbp + TF_BEST_B]
.zero:
    cmp r14, [rbp + TF_BEST_E]
    jae .done
    lea rdi, [r13 + r14]
    call zd_hash
    mov dword [r15 + ZDT_W_FREQ + rax*4], 0
    inc r14
    jmp .zero
.done:
    pop r14
    pop r12
    pop rbx
    ret

section '.rodata' align 16
zd_rep_init:
    dd 1, 4, 8
; Dictionary table order (OF, ML, LL): counts offset, symbols, accuracy
; log.  The OF symbol count is the highest reachable code + 1.
align 4
zd_tables:
    dd 256, 32, 8
    dd 512, 53, 9
    dd 0, 36, 9

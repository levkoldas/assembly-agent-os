; zstd_encode.asm - Zstandard encoder (RFC 8878): hash-chain LZ77 parse,
; Huffman literals and FSE sequences with exact-cost mode selection.
;
; One encoder serves zstd_compress (empty history) and zstd_compress_dict
; (prepared dictionary).  Every frame is single-segment with an exact
; Frame_Content_Size and holds one block (input <= 128 KiB).
;
; Match finding.  Hash chains over a virtual window = the visible dictionary
; tail followed by the input (zlib/zstd "lazy" family [S53]; Ziv-Lempel
; 1977 parsing).  A 4-byte multiplicative hash (Knuth, TAOCP vol. 3, 6.4,
; constant 2654435761) indexes u32 heads; chain[v] links every earlier
; position with the same hash.  At each search position the three repeat
; offsets are tried first, then at most ZSTD_CCHAIN_DEPTH chain candidates;
; candidates are ranked by zstd's gain 4*length - log2(Offset_Value), and
; one-step lazy evaluation (zstd ZSTD_lazy: move on when the next position
; gains more than 4) refines the choice.  Positions without a match advance
; by 1 + (literal run >> 8) (zstd kSearchStrength).  Cost: every position is
; inserted once; searches happen only at sequence starts and skipped
; literals, each costing at most DEPTH+3 prefix comparisons whose total
; length is bounded by the selected match lengths, so the parse is
; O((n + reach) + DEPTH * n) time and O(2^hashLog + window) space.  The
; dictionary boundary is explicit: candidates in the dictionary compare
; dictionary bytes up to its end and continue at input byte 0, exactly as the
; decoder's two-segment history copy does.
;
; Literals.  Optimal length-limited (11-bit) Huffman code lengths by
; package-merge (Larmore and Hirschberg, "A fast algorithm for optimal
; length-limited Huffman codes", JACM 37(3), 1990): O(n*L) for n <= 256
; symbols, L = 11.  The tree description is the smaller of direct 4-bit
; weights and FSE-compressed weights (two interleaved states, zstd
; FSE_compress_usingCTable).  Raw, RLE, new-tree (1 or 4 streams) and
; treeless (dictionary table) sections are compared by exact byte size.
;
; Sequences.  Each of LL/OF/ML independently takes the cheapest of
; Predefined, RLE, Repeat (dictionary table, when it codes every symbol)
; and FSE_Compressed with accuracy log 5..max; cost = 8 * description bytes
; + the exact number of state bits, found by running the FSE encoder state
; machine (zstd FSE_encodeSymbol) over the codes.  The per-table minimum is
; the global minimum because extra bits do not depend on the modes.
; Normalized counts come from a divisor-method apportionment: floor of the
; proportional share (at least 1 per present symbol), then single-cell
; corrections by largest 2c/(2n+1) gain or smallest 2c/(2n-1) loss
; (Sainte-Lague divisors approximate the marginal entropy change
; c*log2((n+1)/n); exact bit costs are what select the table).
;
; A compressed block is used only when strictly smaller than the raw block.
; The exact plan determines the frame size before any byte is written.

format ELF64
use64

include 'zstd_encode.inc'

public zstd_compress
public zstd_compress_dict
public zs_enc_parse
public zs_fse_normalize
public zs_write_ncount
public zs_huf_lengths
public zs_huf_desc

extrn zs_fse_ctable
extrn zs_huf_ctable
extrn zs_ll_norm
extrn zs_of_norm
extrn zs_ml_norm
extrn zs_ll_base
extrn zs_ll_extra
extrn zs_ml_base
extrn zs_ml_extra

; Bit writer (forward, LSB first; read backward by the decoder).
BW_PTR = 0
BW_ACC = 8
BW_N   = 16

; Scalars at ZSTD_CW_S.
S_LP_MODE    = 0      ; 0 raw, 1 RLE, 2 compressed, 3 treeless
S_LP_STREAMS = 4
S_LP_HDR     = 8      ; literal section header bytes
S_LP_COMP    = 12     ; Compressed_Size field
S_LP_DESC    = 16     ; tree description bytes
S_LP_SIZE    = 20     ; section bytes
S_LP_HCT     = 24     ; u64 code table
S_SP_MODE    = 32     ; 3 x u32
S_SP_DESC    = 44     ; 3 x u32
S_SP_SIZE    = 56
S_SP_HDR     = 60
S_SP_FCT     = 64     ; 3 x u64
S_SP_BITS    = 88     ; 3 x u64
S_DICT       = 112    ; u64 dictionary record or 0
S_TRY_DESC   = 120
S_BW         = 128    ; 24-byte bit writer
S_BEST       = 160    ; u64 best cost during a table choice

section '.text' executable

; ------------------------------------------------------------ bit writer
; bw_init(rdi=bw, rsi=ptr)
bw_init:
    mov [rdi + BW_PTR], rsi
    mov qword [rdi + BW_ACC], 0
    mov dword [rdi + BW_N], 0
    ret

; bw_put(rdi=bw, rax=value, ecx=bits 0..32): low bits of value only.
; Clobbers RAX, RCX, RDX, R8.
bw_put:
    mov edx, 1
    shl rdx, cl
    dec rdx
    and rax, rdx
    mov edx, ecx
    mov ecx, [rdi + BW_N]
    shl rax, cl
    or rax, [rdi + BW_ACC]
    add edx, ecx
    mov r8, [rdi + BW_PTR]
.flush:
    cmp edx, 8
    jb .done
    mov [r8], al
    inc r8
    shr rax, 8
    sub edx, 8
    jmp .flush
.done:
    mov [rdi + BW_ACC], rax
    mov [rdi + BW_N], edx
    mov [rdi + BW_PTR], r8
    ret

; bw_finish(rdi=bw) -> RAX end pointer (partial byte zero-padded).
bw_finish:
    mov rax, [rdi + BW_PTR]
    cmp dword [rdi + BW_N], 0
    je .done
    mov dl, [rdi + BW_ACC]
    mov [rax], dl
    inc rax
    mov [rdi + BW_PTR], rax
    mov dword [rdi + BW_N], 0
.done:
    ret

; bw_close(rdi=bw) -> RAX end pointer after the end-mark bit.
bw_close:
    mov eax, 1
    mov ecx, 1
    call bw_put
    jmp bw_finish

; -------------------------------------------------------- FSE state machine
; fse_init(rsi=fct, ecx=symbol) -> EAX state (zstd FSE_initCState2).
; Clobbers RCX, RDX, R10.
fse_init:
    mov edx, [rsi + ZSTD_FCT_TT + rcx*8 + 4]
    movsxd r10, dword [rsi + ZSTD_FCT_TT + rcx*8]
    lea eax, [rdx + 0x8000]
    shr eax, 16
    mov ecx, eax
    shl eax, 16
    sub eax, edx
    shr eax, cl
    add rax, r10
    movzx eax, word [rsi + ZSTD_FCT_STATE + rax*2]
    ret

; fse_enc(rdi=bw, rsi=fct, edx=state, ecx=symbol) -> EAX next state, after
; emitting the state's low bits.  Clobbers RCX, RDX, R8-R10.
fse_enc:
    mov r9d, [rsi + ZSTD_FCT_TT + rcx*8 + 4]
    movsxd r10, dword [rsi + ZSTD_FCT_TT + rcx*8]
    lea eax, [rdx + r9]
    shr eax, 16
    mov ecx, eax
    mov r9d, edx
    shr r9d, cl
    add r9, r10
    movzx r9d, word [rsi + ZSTD_FCT_STATE + r9*2]
    mov eax, edx
    push r9
    call bw_put
    pop rax
    ret

; fse_sim(rdi=fct, rsi=codes u8[], edx=count >= 1) -> RAX exact state bits
; (all transitions plus the final flush).  Clobbers RCX, RDX, R8-R11.
fse_sim:
    mov r11d, edx
    movzx ecx, byte [rsi + r11 - 1]
    push rsi
    mov rsi, rdi
    call fse_init
    pop rsi
    xor r8d, r8d
    dec r11d
.loop:
    test r11d, r11d
    jz .done
    dec r11d
    movzx ecx, byte [rsi + r11]
    mov r9d, [rdi + ZSTD_FCT_TT + rcx*8 + 4]
    movsxd r10, dword [rdi + ZSTD_FCT_TT + rcx*8]
    lea edx, [rax + r9]
    shr edx, 16
    add r8, rdx
    mov ecx, edx
    shr eax, cl
    add rax, r10
    movzx eax, word [rdi + ZSTD_FCT_STATE + rax*2]
    jmp .loop
.done:
    mov eax, [rdi + ZSTD_FCT_LOG]
    add rax, r8
    ret

; fse_rle(rdi=fct, esi=symbol): zero-bit single-state table (RLE mode).
fse_rle:
    push rdi
    mov dword [rdi + ZSTD_FCT_LOG], 0
    lea eax, [rsi + 1]
    mov [rdi + ZSTD_FCT_NSYM], eax
    lea rdi, [rdi + ZSTD_FCT_NORM]
    xor eax, eax
    mov ecx, 64 * 2 / 8
    rep stosq
    pop rdi
    mov word [rdi + ZSTD_FCT_NORM + rsi*2], 1
    mov qword [rdi + ZSTD_FCT_TT + rsi*8], 0
    mov word [rdi + ZSTD_FCT_STATE], 0
    ret

; ------------------------------------------------------ FSE normalization
; zs_fse_normalize(rdi=norm i16[], rsi=counts u32[], edx=nsym (<= 64),
;                  ecx=log, r8=total) -> EAX 0, ZSTD_ERR_ARG when total is 0
; or the present symbols exceed 2^log.  Never produces -1 counts.
; O(nsym^2): at most nsym corrective steps of an O(nsym) scan.
zs_fse_normalize:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13, rsi
    mov r14d, edx
    mov r15d, ecx
    mov rbx, r8
    mov ebp, 1
    shl ebp, cl              ; table size
    test rbx, rbx
    jz .bad
    xor r11d, r11d           ; assigned cells
    xor r9d, r9d             ; present symbols
    xor ecx, ecx
.init:
    cmp ecx, r14d
    jae .init_done
    mov eax, [r13 + rcx*4]
    test eax, eax
    jz .store
    inc r9d
    imul rax, rbp
    xor edx, edx
    div rbx
    test eax, eax
    jnz .store
    mov eax, 1
.store:
    mov [r12 + rcx*2], ax
    add r11d, eax
    inc ecx
    jmp .init
.init_done:
    test r9d, r9d
    jz .bad
    cmp r9d, ebp
    ja .bad
.grow:
    cmp r11d, ebp
    jae .shrink
    ; add a cell where 2c/(2n+1) is largest
    mov r8d, -1
    xor ecx, ecx
.g_scan:
    cmp ecx, r14d
    jae .g_pick
    mov eax, [r13 + rcx*4]
    test eax, eax
    jz .g_next
    cmp r8d, -1
    je .g_take
    ; c * (2*nb + 1) > cb * (2*n + 1) ?
    movzx edx, word [r12 + r8*2]
    lea rdx, [rdx*2 + 1]
    imul rax, rdx
    mov r10, rax
    mov eax, [r13 + r8*4]
    movzx edx, word [r12 + rcx*2]
    lea rdx, [rdx*2 + 1]
    imul rax, rdx
    cmp r10, rax
    jbe .g_next
.g_take:
    mov r8d, ecx
.g_next:
    inc ecx
    jmp .g_scan
.g_pick:
    inc word [r12 + r8*2]
    inc r11d
    jmp .grow
.shrink:
    cmp r11d, ebp
    jbe .ok
    ; remove a cell (n >= 2) where 2c/(2n-1) is smallest
    mov r8d, -1
    xor ecx, ecx
.s_scan:
    cmp ecx, r14d
    jae .s_pick
    movzx edx, word [r12 + rcx*2]
    cmp edx, 2
    jb .s_next
    cmp r8d, -1
    je .s_take
    ; c * (2*nb - 1) < cb * (2*n - 1) ?
    mov eax, [r13 + rcx*4]
    movzx r10d, word [r12 + r8*2]
    lea r10, [r10*2 - 1]
    imul rax, r10
    mov r10, rax
    mov eax, [r13 + r8*4]
    lea rdx, [rdx*2 - 1]
    imul rax, rdx
    cmp r10, rax
    jae .s_next
.s_take:
    mov r8d, ecx
.s_next:
    inc ecx
    jmp .s_scan
.s_pick:
    dec word [r12 + r8*2]
    dec r11d
    jmp .shrink
.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, ZSTD_ERR_ARG
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; zs_write_ncount(rdi=out, rsi=norm i16[], edx=nsym, ecx=log) -> RAX bytes
; RFC 8878 4.1.1 FSE table description (zstd FSE_writeNCount); the norms
; must be a valid distribution (sum 2^log).  At most 4 + nsym*(log+1) + 2*
; zero-run bits.
zs_write_ncount:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 40
    mov [rsp + 24], rdi      ; start
    mov r12, rsi
    mov r13d, edx
    mov r14d, ecx
    mov rsi, rdi
    mov rdi, rsp
    call bw_init
    mov ebp, 1
    mov ecx, r14d
    shl ebp, cl              ; threshold = table size
    lea ebx, [rbp + 1]       ; remaining + 1
    lea r15d, [r14 + 1]      ; nbBits
    lea eax, [r14 - 5]
    mov ecx, 4
    mov rdi, rsp
    call bw_put
    xor r9d, r9d             ; symbol
    xor r10d, r10d           ; previous count was zero
.loop:
    cmp r9d, r13d
    jae .end
    cmp ebx, 1
    jbe .end
    test r10d, r10d
    jz .count
    mov r11d, r9d            ; zero run start
.zskip:
    cmp r9d, r13d
    jae .end
    cmp word [r12 + r9*2], 0
    jne .z24
    inc r9d
    jmp .zskip
.z24:
    lea eax, [r11 + 24]
    cmp r9d, eax
    jb .z3
    add r11d, 24
    mov eax, 0xFFFF
    mov ecx, 16
    mov rdi, rsp
    call bw_put
    jmp .z24
.z3:
    lea eax, [r11 + 3]
    cmp r9d, eax
    jb .zrem
    add r11d, 3
    mov eax, 3
    mov ecx, 2
    mov rdi, rsp
    call bw_put
    jmp .z3
.zrem:
    mov eax, r9d
    sub eax, r11d
    mov ecx, 2
    mov rdi, rsp
    call bw_put
.count:
    movsx eax, word [r12 + r9*2]
    inc r9d
    lea r11d, [rbp*2 - 1]
    sub r11d, ebx            ; max
    mov ecx, eax
    test ecx, ecx
    jns .abs
    neg ecx
.abs:
    sub ebx, ecx
    inc eax                  ; count + 1
    cmp eax, ebp
    jl .small
    add eax, r11d
.small:
    xor r10d, r10d
    cmp eax, 1
    jne .prev_set
    mov r10d, 1
.prev_set:
    mov ecx, r15d
    cmp eax, r11d
    jge .bits
    dec ecx
.bits:
    mov rdi, rsp
    call bw_put
.narrow:
    cmp ebx, ebp
    jge .loop
    dec r15d
    shr ebp, 1
    jmp .narrow
.end:
    mov rdi, rsp
    call bw_finish
    sub rax, [rsp + 24]
    add rsp, 40
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; --------------------------------------------------- Huffman construction
; zs_huf_lengths(rdi=lengths u8[256], rsi=counts u32[256], edx=maxBits
;                (<= 11), rcx=scratch ZSTD_HPM_SCRATCH) -> EAX longest code,
; 0 when fewer than two symbols are present.  Package-merge: list L holds the
; leaves; list j merges the leaves with the pairwise packages of list j+1
; (leaf first on equal weight); the first 2n-2 items of list 1 are selected
; and a leaf's code length is the number of lists in which it is selected.
zs_huf_lengths:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    mov r12, rdi
    mov r13, rsi
    mov r14d, edx
    mov r15, rcx
    xor eax, eax
    mov ecx, 256 / 8
    rep stosq                ; lengths = 0
    ; present symbols
    xor ecx, ecx
    xor edx, edx             ; n
.collect:
    cmp dword [r13 + rcx*4], 0
    je .collect_next
    mov [r15 + ZSTD_PM_SYM + rdx*2], cx
    inc edx
.collect_next:
    inc ecx
    cmp ecx, 256
    jb .collect
    mov [rsp], edx
    xor eax, eax
    cmp edx, 2
    jb .out
    ; stable insertion sort by count
    mov ecx, 1
.sort:
    cmp ecx, [rsp]
    jae .sorted
    movzx r8d, word [r15 + ZSTD_PM_SYM + rcx*2]
    mov r9d, [r13 + r8*4]
    mov r10d, ecx
.sort_shift:
    test r10d, r10d
    jz .sort_place
    movzx r11d, word [r15 + ZSTD_PM_SYM + r10*2 - 2]
    cmp [r13 + r11*4], r9d
    jbe .sort_place
    mov [r15 + ZSTD_PM_SYM + r10*2], r11w
    dec r10d
    jmp .sort_shift
.sort_place:
    mov [r15 + ZSTD_PM_SYM + r10*2], r8w
    inc ecx
    jmp .sort
.sorted:
    ; leaf weights; list L = leaves
    mov ebx, r14d
    dec ebx
    imul ebx, ebx, 512
    xor ecx, ecx
.leaves:
    movzx eax, word [r15 + ZSTD_PM_SYM + rcx*2]
    mov eax, [r13 + rax*4]
    mov [r15 + ZSTD_PM_LW + rcx*4], eax
    mov [r15 + ZSTD_PM_WA + rcx*4], eax
    lea r8, [r15 + rbx]
    mov byte [r8 + ZSTD_PM_FLAGS + rcx], 1
    inc ecx
    cmp ecx, [rsp]
    jb .leaves
    lea rbx, [r15 + ZSTD_PM_WA]    ; current list weights
    lea rbp, [r15 + ZSTD_PM_WB]    ; next list weights
    mov r11d, [rsp]                ; current list length
    mov eax, r14d
    dec eax
    mov [rsp + 4], eax             ; j (list index, 1-based) to build
.level:
    cmp dword [rsp + 4], 1
    jb .select
    mov r10d, r11d
    shr r10d, 1                    ; packages
    mov eax, [rsp + 4]
    dec eax
    imul eax, eax, 512
    lea rdi, [r15 + ZSTD_PM_FLAGS + rax]
    xor r8d, r8d                   ; leaf index
    xor r9d, r9d                   ; package index
    xor ecx, ecx                   ; output index
.merge:
    cmp r8d, [rsp]
    jb .merge_go
    cmp r9d, r10d
    jae .merge_done
.merge_go:
    cmp r9d, r10d
    jae .take_leaf
    mov eax, [rbx + r9*8]
    add eax, [rbx + r9*8 + 4]      ; package weight
    cmp r8d, [rsp]
    jae .take_pkg
    cmp [r15 + ZSTD_PM_LW + r8*4], eax
    jbe .take_leaf
.take_pkg:
    mov [rbp + rcx*4], eax
    mov byte [rdi + rcx], 0
    inc r9d
    jmp .merged
.take_leaf:
    mov eax, [r15 + ZSTD_PM_LW + r8*4]
    mov [rbp + rcx*4], eax
    mov byte [rdi + rcx], 1
    inc r8d
.merged:
    inc ecx
    jmp .merge
.merge_done:
    xchg rbx, rbp
    mov r11d, ecx
    dec dword [rsp + 4]
    jmp .level
.select:
    mov eax, [rsp]
    lea r9d, [rax*2 - 2]           ; selected items in the current list
    xor r10d, r10d                 ; list index - 1
.sel_level:
    cmp r10d, r14d
    jae .sel_done
    test r9d, r9d
    jz .sel_done
    imul eax, r10d, 512
    lea rdi, [r15 + ZSTD_PM_FLAGS + rax]
    xor ecx, ecx
    xor edx, edx                   ; leaves among the selected items
.sel_count:
    cmp ecx, r9d
    jae .sel_counted
    movzx eax, byte [rdi + rcx]
    add edx, eax
    inc ecx
    jmp .sel_count
.sel_counted:
    xor ecx, ecx
.sel_inc:
    cmp ecx, edx
    jae .sel_next
    movzx eax, word [r15 + ZSTD_PM_SYM + rcx*2]
    inc byte [r12 + rax]
    inc ecx
    jmp .sel_inc
.sel_next:
    sub r9d, edx
    add r9d, r9d
    inc r10d
    jmp .sel_level
.sel_done:
    xor eax, eax
    xor ecx, ecx
.longest:
    movzx edx, byte [r12 + rcx]
    cmp edx, eax
    cmova eax, edx
    inc ecx
    cmp ecx, 256
    jb .longest
.out:
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; zs_huf_desc(rdi=out, rsi=weights u8[], edx=explicit weights (1..255),
;             rcx=scratch ZSTD_HDESC_SCRATCH) -> RAX bytes, 0 if neither
; form applies.  Direct form: header 127 + n, two weights per byte (n <=
; 128).  FSE form: header = compressed size (< 128), accuracy log 5 or 6,
; two interleaved states (zstd HUF_compressWeights).  The smaller wins.
HD_IP = 0
HD_S1 = 4
HD_S2 = 8
HD_L  = 12
HD_TOT = 16
zs_huf_desc:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    mov r12, rdi
    mov r13, rsi
    mov r14d, edx
    mov r15, rcx
    xor ebx, ebx             ; best size, 0 = none yet
    cmp r14d, 128
    ja .fse
    lea eax, [r14 + 127]
    mov [r12], al
    xor ecx, ecx
.nib:
    cmp ecx, r14d
    jae .nib_done
    movzx eax, byte [r13 + rcx]
    shl eax, 4
    lea edx, [rcx + 1]
    cmp edx, r14d
    jae .nib_store
    movzx edx, byte [r13 + rcx + 1]
    or eax, edx
.nib_store:
    mov edx, ecx
    shr edx, 1
    mov [r12 + rdx + 1], al
    add ecx, 2
    jmp .nib
.nib_done:
    lea ebx, [r14 + 1]
    shr ebx, 1
    inc ebx
.fse:
    cmp r14d, 2
    jb .done
    lea rdi, [r15 + ZSTD_HDS_CNT]
    xor eax, eax
    mov ecx, 8
    rep stosq
    xor ecx, ecx
.wcnt:
    movzx eax, byte [r13 + rcx]
    inc dword [r15 + ZSTD_HDS_CNT + rax*4]
    inc ecx
    cmp ecx, r14d
    jb .wcnt
    xor ebp, ebp             ; highest weight present
    xor edx, edx             ; distinct
    xor ecx, ecx
.wscan:
    cmp dword [r15 + ZSTD_HDS_CNT + rcx*4], 0
    je .wscan_next
    inc edx
    mov ebp, ecx
.wscan_next:
    inc ecx
    cmp ecx, 12
    jb .wscan
    cmp edx, 2
    jb .done
    mov dword [rsp + HD_L], 5
.try:
    cmp dword [rsp + HD_L], 6
    ja .done
    lea rdi, [r15 + ZSTD_HDS_NORM]
    lea rsi, [r15 + ZSTD_HDS_CNT]
    lea edx, [rbp + 1]
    mov ecx, [rsp + HD_L]
    mov r8d, r14d
    call zs_fse_normalize
    test eax, eax
    jnz .next_log
    lea rdi, [r15 + ZSTD_HDS_NC]
    lea rsi, [r15 + ZSTD_HDS_NORM]
    lea edx, [rbp + 1]
    mov ecx, [rsp + HD_L]
    call zs_write_ncount
    mov [rsp + HD_TOT], eax
    lea rdi, [r15 + ZSTD_HDS_FCT]
    lea rsi, [r15 + ZSTD_HDS_NORM]
    lea edx, [rbp + 1]
    mov ecx, [rsp + HD_L]
    call zs_fse_ctable
    test eax, eax
    jnz .next_log
    ; two-state stream, symbols consumed from the end
    lea rdi, [r15 + ZSTD_HDS_BW]
    lea rsi, [r15 + ZSTD_HDS_STREAM]
    call bw_init
    lea rsi, [r15 + ZSTD_HDS_FCT]
    mov [rsp + HD_IP], r14d
    test r14d, 1
    jz .even
    call .pop_sym
    call fse_init
    mov [rsp + HD_S1], eax
    call .pop_sym
    call fse_init
    mov [rsp + HD_S2], eax
    call .pop_sym
    mov edx, [rsp + HD_S1]
    lea rdi, [r15 + ZSTD_HDS_BW]
    call fse_enc
    mov [rsp + HD_S1], eax
    jmp .pairs
.even:
    call .pop_sym
    call fse_init
    mov [rsp + HD_S2], eax
    call .pop_sym
    call fse_init
    mov [rsp + HD_S1], eax
.pairs:
    cmp dword [rsp + HD_IP], 0
    je .flush
    call .pop_sym
    mov edx, [rsp + HD_S2]
    lea rdi, [r15 + ZSTD_HDS_BW]
    call fse_enc
    mov [rsp + HD_S2], eax
    call .pop_sym
    mov edx, [rsp + HD_S1]
    lea rdi, [r15 + ZSTD_HDS_BW]
    call fse_enc
    mov [rsp + HD_S1], eax
    jmp .pairs
.flush:
    lea rdi, [r15 + ZSTD_HDS_BW]
    mov eax, [rsp + HD_S2]
    mov ecx, [rsp + HD_L]
    call bw_put
    mov eax, [rsp + HD_S1]
    mov ecx, [rsp + HD_L]
    call bw_put
    call bw_close
    lea rcx, [r15 + ZSTD_HDS_STREAM]
    sub rax, rcx             ; stream bytes
    mov ecx, [rsp + HD_TOT]
    add eax, ecx             ; description payload
    cmp eax, 128
    jae .next_log
    lea edx, [rax + 1]
    test ebx, ebx
    jz .take
    cmp edx, ebx
    jae .next_log
.take:
    mov ebx, edx
    mov [r12], al
    lea rdi, [r12 + 1]
    lea rsi, [r15 + ZSTD_HDS_NC]
    mov ecx, [rsp + HD_TOT]
    mov r8d, ecx
    rep movsb
    lea rsi, [r15 + ZSTD_HDS_STREAM]
    mov ecx, eax
    sub ecx, r8d
    rep movsb
.next_log:
    inc dword [rsp + HD_L]
    jmp .try
.done:
    mov eax, ebx
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
; .pop_sym -> ECX = weights[--ip] (frame offsets shifted by the call)
.pop_sym:
    mov ecx, [rsp + 8 + HD_IP]
    dec ecx
    mov [rsp + 8 + HD_IP], ecx
    movzx ecx, byte [r13 + rcx]
    ret

; ------------------------------------------------------------- LZ77 parse
; Parse locals (rbp-based).
PA_REACH  = 0      ; visible dictionary bytes
PA_W      = 8      ; reach + src_len
PA_DBASE  = 16     ; byte v < reach is [DBASE + v]
PA_SBASE  = 24     ; byte v >= reach is [SBASE + v]
PA_SHIFT  = 32     ; 32 - hash log
PA_NEXT   = 40     ; next position to insert
PA_REP    = 48     ; 3 x u32 repeat offsets
PA_NSEQ   = 60
PA_NLIT   = 64
PA_BEST_ML = 72
PA_BEST_D  = 80
PA_BEST_G  = 88    ; signed gain
PA_ML1    = 96
PA_D1     = 104
PA_G1     = 112
PA_SIZE   = 120

; zs_enc_parse(rdi=work, rsi=src, rdx=src_len, rcx=hist_end, r8=hist_len,
;              r9=reps u32[3])
zs_enc_parse:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, PA_SIZE
    mov rbp, rsp
    mov r15, rdi
    mov rax, ZSTD_CWINDOW
    sub rax, rdx
    cmp r8, rax
    jbe .reach_ok
    mov r8, rax
.reach_ok:
    mov [rbp + PA_REACH], r8
    lea rax, [r8 + rdx]
    mov [rbp + PA_W], rax
    mov rax, rcx
    sub rax, r8
    mov [rbp + PA_DBASE], rax
    mov rax, rsi
    sub rax, r8
    mov [rbp + PA_SBASE], rax
    mov eax, [r9]
    mov [rbp + PA_REP], eax
    mov eax, [r9 + 4]
    mov [rbp + PA_REP + 4], eax
    mov eax, [r9 + 8]
    mov [rbp + PA_REP + 8], eax
    ; hash log scaled to the window: 10..ZSTD_CHASH_LOG
    mov ecx, 10
.hl:
    cmp ecx, ZSTD_CHASH_LOG
    jae .hl_done
    mov eax, 1
    shl eax, cl
    cmp rax, [rbp + PA_W]
    jae .hl_done
    inc ecx
    jmp .hl
.hl_done:
    mov eax, 32
    sub eax, ecx
    mov [rbp + PA_SHIFT], eax
    mov eax, 1
    shl eax, cl
    mov ecx, eax
    lea rdi, [r15 + ZSTD_CW_HASH]
    xor eax, eax
    rep stosd
    mov qword [rbp + PA_NEXT], 0
    mov dword [rbp + PA_NSEQ], 0
    mov dword [rbp + PA_NLIT], 0
    mov rax, [rbp + PA_REACH]
    call pa_insert_to
    mov r12, [rbp + PA_REACH]      ; ip
    mov r13, r12                   ; anchor
.loop:
    lea rax, [r12 + ZSTD_CMINMATCH]
    cmp rax, [rbp + PA_W]
    ja .last
    mov rax, r12
    call pa_insert_to
    mov rdi, r12
    mov rsi, r12
    sub rsi, r13
    call pa_search
    cmp qword [rbp + PA_BEST_ML], 0
    jne .found
    mov rax, r12
    sub rax, r13
    shr rax, 8
    lea r12, [r12 + rax + 1]
    jmp .loop
.found:
    mov rax, [rbp + PA_BEST_ML]
    mov [rbp + PA_ML1], rax
    mov rax, [rbp + PA_BEST_D]
    mov [rbp + PA_D1], rax
    mov rax, [rbp + PA_BEST_G]
    mov [rbp + PA_G1], rax
.lazy:
    lea rax, [r12 + 1 + ZSTD_CMINMATCH]
    cmp rax, [rbp + PA_W]
    ja .emit
    lea rax, [r12 + 1]
    call pa_insert_to
    lea rdi, [r12 + 1]
    mov rsi, rdi
    sub rsi, r13
    call pa_search
    cmp qword [rbp + PA_BEST_ML], 0
    je .emit
    mov rax, [rbp + PA_G1]
    add rax, 4
    cmp [rbp + PA_BEST_G], rax
    jle .emit
    inc r12
    jmp .found
.emit:
    call pa_emit
    add r12, [rbp + PA_ML1]
    mov r13, r12
    jmp .loop
.last:
    ; trailing literals [anchor, W)
    mov rcx, [rbp + PA_W]
    sub rcx, r13
    mov rsi, [rbp + PA_SBASE]
    add rsi, r13
    mov eax, [rbp + PA_NLIT]
    lea rdi, [r15 + ZSTD_CW_LIT + rax]
    add [rbp + PA_NLIT], ecx
    rep movsb
    mov eax, [rbp + PA_NSEQ]
    mov [r15 + ZSTD_CW_NSEQ], eax
    mov eax, [rbp + PA_NLIT]
    mov [r15 + ZSTD_CW_NLIT], eax
    ; sequence codes
    xor ecx, ecx
.codes:
    cmp ecx, [rbp + PA_NSEQ]
    jae .codes_done
    mov eax, [r15 + ZSTD_CW_SEQ_LL + rcx*4]
    cmp eax, 64
    jae .ll_big
    lea rdx, [zs_ll_code]
    movzx eax, byte [rdx + rax]
    jmp .ll_have
.ll_big:
    bsr eax, eax
    add eax, 19
.ll_have:
    mov [r15 + ZSTD_CW_LLC + rcx], al
    mov eax, [r15 + ZSTD_CW_SEQ_ML + rcx*4]
    sub eax, 3
    cmp eax, 128
    jae .ml_big
    lea rdx, [zs_ml_code]
    movzx eax, byte [rdx + rax]
    jmp .ml_have
.ml_big:
    bsr eax, eax
    add eax, 36
.ml_have:
    mov [r15 + ZSTD_CW_MLC + rcx], al
    bsr eax, dword [r15 + ZSTD_CW_SEQ_OF + rcx*4]
    mov [r15 + ZSTD_CW_OFC + rcx], al
    inc ecx
    jmp .codes
.codes_done:
    add rsp, PA_SIZE
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; pa_insert_to(rax=end): chain every insertable position in [NEXT, end).
; A position is insertable when its 4 bytes lie inside one history segment.
; Clobbers RCX, RDX, R8-R10.
pa_insert_to:
    mov r8, [rbp + PA_NEXT]
.loop:
    cmp r8, rax
    jae .done
    mov rdx, [rbp + PA_REACH]
    lea r9, [r8 + 4]
    cmp r8, rdx
    jae .in_src
    cmp r9, rdx
    ja .skip
    mov r10, [rbp + PA_DBASE]
    mov r10d, [r10 + r8]
    jmp .hash
.in_src:
    cmp r9, [rbp + PA_W]
    ja .skip
    mov r10, [rbp + PA_SBASE]
    mov r10d, [r10 + r8]
.hash:
    imul r10d, r10d, 0x9E3779B1
    mov ecx, [rbp + PA_SHIFT]
    shr r10d, cl
    mov r9d, [r15 + ZSTD_CW_HASH + r10*4]
    mov [r15 + ZSTD_CW_CHAIN + r8*4], r9d
    lea r9d, [r8 + 1]
    mov [r15 + ZSTD_CW_HASH + r10*4], r9d
.skip:
    inc r8
    jmp .loop
.done:
    mov [rbp + PA_NEXT], r8
    ret

; pa_prefix(rsi=p, rdi=q, rdx=max) -> RAX common prefix length.  Clobbers RCX.
pa_prefix:
    xor eax, eax
.q8:
    lea rcx, [rax + 8]
    cmp rcx, rdx
    ja .bytes
    mov rcx, [rsi + rax]
    xor rcx, [rdi + rax]
    jnz .diff
    add rax, 8
    jmp .q8
.bytes:
    cmp rax, rdx
    jae .done
    mov cl, [rsi + rax]
    cmp cl, [rdi + rax]
    jne .done
    inc rax
    jmp .bytes
.diff:
    bsf rcx, rcx
    shr ecx, 3
    add rax, rcx
.done:
    ret

; pa_count(rdi=v (input position), rsi=c < v) -> RAX match length, bounded
; by the window end.  A dictionary candidate continues at input byte 0 when
; it reaches the dictionary end.  Clobbers RCX, RDX, RSI, RDI, R8-R11.
pa_count:
    mov r11, [rbp + PA_W]
    sub r11, rdi             ; limit
    mov r9, [rbp + PA_SBASE]
    add rdi, r9              ; q
    mov r10, [rbp + PA_REACH]
    cmp rsi, r10
    jae .src
    mov r8, r10
    sub r8, rsi              ; dictionary bytes from c
    add rsi, [rbp + PA_DBASE]
    mov rdx, r11
    cmp r8, r11
    jae pa_prefix
    mov rdx, r8
    call pa_prefix
    cmp rax, r8
    jb .ret
    add rdi, r8
    lea rsi, [r9 + r10]      ; input start
    mov rdx, r11
    sub rdx, r8
    call pa_prefix
    add rax, r8
.ret:
    ret
.src:
    add rsi, r9
    mov rdx, r11
    jmp pa_prefix

; pa_search(rdi=v, rsi=literal run) -> PA_BEST_ML/D/G (ML 0 = no match).
pa_search:
    push rbx
    push r12
    push r13
    push r14
    mov r12, rdi
    mov r13, rsi
    mov qword [rbp + PA_BEST_ML], 0
    mov qword [rbp + PA_BEST_G], 0
    mov rax, [rbp + PA_W]
    sub rax, r12
    cmp rax, ZSTD_CMINMATCH
    jb .done
    xor ebx, ebx
.rep:
    cmp ebx, 3
    jae .chain
    test r13, r13
    jnz .rep_lit
    cmp ebx, 2
    je .rep_m1
    mov eax, [rbp + PA_REP + 4 + rbx*4]
    jmp .rep_have
.rep_m1:
    mov eax, [rbp + PA_REP]
    dec eax
    jmp .rep_have
.rep_lit:
    mov eax, [rbp + PA_REP + rbx*4]
.rep_have:
    test eax, eax
    jz .rep_next
    cmp rax, r12
    ja .rep_next
    mov r14, rax
    mov rdi, r12
    mov rsi, r12
    sub rsi, r14
    call pa_count
    cmp rax, ZSTD_CMINMATCH
    jb .rep_next
    lea rcx, [rax*4]
    lea edx, [rbx + 1]
    bsr edx, edx
    sub rcx, rdx
    cmp rcx, [rbp + PA_BEST_G]
    jle .rep_next
    mov [rbp + PA_BEST_G], rcx
    mov [rbp + PA_BEST_ML], rax
    mov [rbp + PA_BEST_D], r14
.rep_next:
    inc ebx
    jmp .rep
.chain:
    mov rax, [rbp + PA_SBASE]
    mov eax, [rax + r12]
    imul eax, eax, 0x9E3779B1
    mov ecx, [rbp + PA_SHIFT]
    shr eax, cl
    mov ebx, [r15 + ZSTD_CW_HASH + rax*4]
    mov r13d, ZSTD_CCHAIN_DEPTH
.cand:
    test ebx, ebx
    jz .done
    dec r13d
    js .done
    lea r14, [rbx - 1]
    mov rdi, r12
    mov rsi, r14
    call pa_count
    cmp rax, ZSTD_CMINMATCH
    jb .cand_next
    mov rcx, r12
    sub rcx, r14             ; distance
    lea rdx, [rcx + 3]
    bsr rdx, rdx
    lea r8, [rax*4]
    sub r8, rdx
    cmp r8, [rbp + PA_BEST_G]
    jle .cand_next
    mov [rbp + PA_BEST_G], r8
    mov [rbp + PA_BEST_ML], rax
    mov [rbp + PA_BEST_D], rcx
.cand_next:
    mov ebx, [r15 + ZSTD_CW_CHAIN + r14*4]
    jmp .cand
.done:
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; pa_emit: sequence (literals [r13, r12), PA_ML1, distance PA_D1); converts
; the distance to an Offset_Value with the decoder's repeat-offset rules.
pa_emit:
    mov rcx, r12
    sub rcx, r13             ; literal length
    mov r10, rcx
    mov rsi, [rbp + PA_SBASE]
    add rsi, r13
    mov eax, [rbp + PA_NLIT]
    lea rdi, [r15 + ZSTD_CW_LIT + rax]
    add [rbp + PA_NLIT], ecx
    rep movsb
    mov eax, [rbp + PA_D1]
    mov r8d, [rbp + PA_REP]
    mov r9d, [rbp + PA_REP + 4]
    mov r11d, [rbp + PA_REP + 8]
    test r10, r10
    jz .ll0
    cmp eax, r8d
    jne .l_r1
    mov edx, 1
    jmp .store
.l_r1:
    cmp eax, r9d
    jne .l_r2
    mov edx, 2
    jmp .swap01
.l_r2:
    cmp eax, r11d
    jne .new
    mov edx, 3
    jmp .rotate
.ll0:
    cmp eax, r9d
    jne .z_r2
    mov edx, 1
    jmp .swap01
.z_r2:
    cmp eax, r11d
    jne .z_m1
    mov edx, 2
    jmp .rotate
.z_m1:
    lea ecx, [r8 - 1]
    cmp eax, ecx
    jne .new
    mov edx, 3
    jmp .rotate
.new:
    lea edx, [rax + 3]
.rotate:
    mov [rbp + PA_REP + 8], r9d
    mov [rbp + PA_REP + 4], r8d
    mov [rbp + PA_REP], eax
    jmp .store
.swap01:
    mov [rbp + PA_REP + 4], r8d
    mov [rbp + PA_REP], eax
.store:
    mov ecx, [rbp + PA_NSEQ]
    mov [r15 + ZSTD_CW_SEQ_LL + rcx*4], r10d
    mov eax, [rbp + PA_ML1]
    mov [r15 + ZSTD_CW_SEQ_ML + rcx*4], eax
    mov [r15 + ZSTD_CW_SEQ_OF + rcx*4], edx
    inc dword [rbp + PA_NSEQ]
    ret

; ---------------------------------------------------------- literal plan
; lit_hdr_raw(eax=n) -> EAX raw/RLE literal header bytes
lit_hdr_raw:
    cmp eax, 32
    jb .one
    cmp eax, 4096
    jb .two
    mov eax, 3
    ret
.one:
    mov eax, 1
    ret
.two:
    mov eax, 2
    ret

; lit_stream_bytes(rdi=hct, esi=start, edx=count) -> EAX stream bytes
; (code bits + end mark, rounded up).  Clobbers RCX, R8, R9.
lit_stream_bytes:
    xor eax, eax
    lea r8, [r15 + ZSTD_CW_LIT + rsi]
    xor ecx, ecx
.loop:
    cmp ecx, edx
    jae .done
    movzx r9d, byte [r8 + rcx]
    movzx r9d, byte [rdi + ZSTD_HCT_BITS + r9]
    add eax, r9d
    inc ecx
    jmp .loop
.done:
    add eax, 8
    shr eax, 3
    ret

; lit_try(rdi=hct, esi=description bytes, edx=mode 2/3): exact section size
; for one- and four-stream layouts; records the candidate when it beats the
; current plan.
LT_TOTAL = 0
LT_STREAMS = 4
LT_HDR = 8
LT_COMP = 12
LT_CHUNK = 16
lit_try:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    sub rsp, 24
    mov rbx, rdi
    mov r12d, esi
    mov r13d, edx
    mov r14d, [r15 + ZSTD_CW_NLIT]
    mov dword [rsp + LT_TOTAL], -1
    cmp r14d, 1023
    ja .four
    mov rdi, rbx
    xor esi, esi
    mov edx, r14d
    call lit_stream_bytes
    add eax, r12d
    cmp eax, 1023
    ja .four
    mov [rsp + LT_COMP], eax
    add eax, 3
    mov [rsp + LT_TOTAL], eax
    mov dword [rsp + LT_STREAMS], 1
    mov dword [rsp + LT_HDR], 3
.four:
    cmp r14d, 6
    jb .pick
    lea eax, [r14 + 3]
    shr eax, 2
    mov [rsp + LT_CHUNK], eax
    lea ebp, [r12 + 6]       ; description + jump table
    mov rdi, rbx
    xor esi, esi
    mov edx, [rsp + LT_CHUNK]
    call lit_stream_bytes
    add ebp, eax
    mov rdi, rbx
    mov esi, [rsp + LT_CHUNK]
    mov edx, esi
    call lit_stream_bytes
    add ebp, eax
    mov rdi, rbx
    mov esi, [rsp + LT_CHUNK]
    add esi, esi
    mov edx, [rsp + LT_CHUNK]
    call lit_stream_bytes
    add ebp, eax
    mov rdi, rbx
    mov esi, [rsp + LT_CHUNK]
    lea esi, [rsi + rsi*2]
    mov edx, r14d
    sub edx, esi
    call lit_stream_bytes
    add ebp, eax             ; Compressed_Size
    mov eax, r14d
    cmp eax, ebp
    cmovb eax, ebp
    mov ecx, 3
    cmp eax, 1023
    jbe .four_hdr
    mov ecx, 4
    cmp eax, 16383
    jbe .four_hdr
    mov ecx, 5
    cmp eax, 262143
    ja .pick
.four_hdr:
    lea eax, [rbp + rcx]
    cmp eax, [rsp + LT_TOTAL]
    jae .pick
    mov [rsp + LT_TOTAL], eax
    mov [rsp + LT_COMP], ebp
    mov [rsp + LT_HDR], ecx
    mov dword [rsp + LT_STREAMS], 4
.pick:
    mov eax, [rsp + LT_TOTAL]
    cmp eax, [r15 + ZSTD_CW_S + S_LP_SIZE]
    jae .out
    mov [r15 + ZSTD_CW_S + S_LP_SIZE], eax
    mov [r15 + ZSTD_CW_S + S_LP_MODE], r13d
    mov eax, [rsp + LT_STREAMS]
    mov [r15 + ZSTD_CW_S + S_LP_STREAMS], eax
    mov eax, [rsp + LT_HDR]
    mov [r15 + ZSTD_CW_S + S_LP_HDR], eax
    mov eax, [rsp + LT_COMP]
    mov [r15 + ZSTD_CW_S + S_LP_COMP], eax
    mov [r15 + ZSTD_CW_S + S_LP_DESC], r12d
    mov [r15 + ZSTD_CW_S + S_LP_HCT], rbx
.out:
    add rsp, 24
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; lit_plan (r15=work): choose the literal section representation.
lit_plan:
    push rbx
    push r12
    push r13
    push r14
    mov r12d, [r15 + ZSTD_CW_NLIT]
    lea r13, [r15 + ZSTD_CW_S]
    mov dword [r13 + S_LP_MODE], 0
    mov eax, r12d
    call lit_hdr_raw
    mov [r13 + S_LP_HDR], eax
    add eax, r12d
    mov [r13 + S_LP_SIZE], eax
    test r12d, r12d
    jz .done
    lea rdi, [r15 + ZSTD_CW_LITCNT]
    xor eax, eax
    mov ecx, 128
    rep stosq
    xor ecx, ecx
.hist:
    movzx eax, byte [r15 + ZSTD_CW_LIT + rcx]
    inc dword [r15 + ZSTD_CW_LITCNT + rax*4]
    inc ecx
    cmp ecx, r12d
    jb .hist
    xor ebx, ebx             ; distinct
    xor r14d, r14d           ; highest symbol
    xor ecx, ecx
.scan:
    cmp dword [r15 + ZSTD_CW_LITCNT + rcx*4], 0
    je .scan_next
    inc ebx
    mov r14d, ecx
.scan_next:
    inc ecx
    cmp ecx, 256
    jb .scan
    cmp ebx, 1
    jne .huf
    mov eax, r12d
    call lit_hdr_raw
    lea ecx, [rax + 1]
    cmp ecx, [r13 + S_LP_SIZE]
    jae .done
    mov [r13 + S_LP_SIZE], ecx
    mov [r13 + S_LP_HDR], eax
    mov dword [r13 + S_LP_MODE], 1
    jmp .done
.huf:
    lea rdi, [r15 + ZSTD_CW_HLEN]
    lea rsi, [r15 + ZSTD_CW_LITCNT]
    mov edx, 11
    lea rcx, [r15 + ZSTD_CW_PM]
    call zs_huf_lengths
    mov ebx, eax             ; maxBits
    xor ecx, ecx
.weights:
    movzx eax, byte [r15 + ZSTD_CW_HLEN + rcx]
    test eax, eax
    jz .w_store
    lea edx, [rbx + 1]
    sub edx, eax
    mov eax, edx
.w_store:
    mov [r15 + ZSTD_CW_HWEIGHT + rcx], al
    inc ecx
    cmp ecx, 256
    jb .weights
    lea rdi, [r15 + ZSTD_CW_HDESC]
    lea rsi, [r15 + ZSTD_CW_HWEIGHT]
    mov edx, r14d
    lea rcx, [r15 + ZSTD_CW_HDS]
    call zs_huf_desc
    test eax, eax
    jz .treeless
    mov [r13 + S_TRY_DESC], eax
    lea rdi, [r15 + ZSTD_CW_HCT_NEW]
    lea rsi, [r15 + ZSTD_CW_HWEIGHT]
    lea edx, [r14 + 1]
    mov ecx, ebx
    call zs_huf_ctable
    lea rdi, [r15 + ZSTD_CW_HCT_NEW]
    mov esi, [r13 + S_TRY_DESC]
    mov edx, 2
    call lit_try
.treeless:
    mov rax, [r13 + S_DICT]
    test rax, rax
    jz .done
    lea rdi, [rax + ZSTD_DICT_HCT]
    xor ecx, ecx
.cover:
    cmp dword [r15 + ZSTD_CW_LITCNT + rcx*4], 0
    je .cover_next
    cmp byte [rdi + ZSTD_HCT_BITS + rcx], 0
    je .done
.cover_next:
    inc ecx
    cmp ecx, 256
    jb .cover
    xor esi, esi
    mov edx, 3
    call lit_try
.done:
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; --------------------------------------------------------- sequence plan
; Per table: codes offset, predefined symbol count, maximum accuracy log,
; maximum code.
align 4
sp_parts:
    dd ZSTD_CW_LLC, 36, 9, 35
    dd ZSTD_CW_OFC, 29, 8, 31
    dd ZSTD_CW_MLC, 53, 9, 52

; seq_plan (r15=work): choose LL/OF/ML table modes by exact cost.
SQ_PART  = 0
SQ_CODES = 8
SQ_DIST  = 16
SQ_MAXC  = 20
SQ_LOG   = 24
SQ_PARAM = 32
SQ_EXTRA = 40
SQ_SIZE  = 48
seq_plan:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    sub rsp, SQ_SIZE
    lea rbx, [r15 + ZSTD_CW_S]
    mov r13d, [r15 + ZSTD_CW_NSEQ]
    test r13d, r13d
    jnz .have
    mov dword [rbx + S_SP_SIZE], 1
    jmp .out
.have:
    mov eax, 1
    cmp r13d, 128
    jb .hdr
    mov eax, 2
    cmp r13d, 0x7F00
    jb .hdr
    mov eax, 3
.hdr:
    mov [rbx + S_SP_HDR], eax
    mov qword [rsp + SQ_PART], 0
.part:
    mov r12, [rsp + SQ_PART]
    cmp r12, 3
    jae .parts_done
    mov rax, r12
    shl rax, 4
    lea rbp, [sp_parts]
    add rbp, rax
    mov [rsp + SQ_PARAM], rbp
    mov eax, [rbp]
    lea rax, [r15 + rax]
    mov [rsp + SQ_CODES], rax
    ; histogram
    imul eax, r12d, 256
    lea r14, [r15 + ZSTD_CW_SEQCNT + rax]
    mov rdi, r14
    xor eax, eax
    mov ecx, 32
    rep stosq
    mov rsi, [rsp + SQ_CODES]
    xor ecx, ecx
.hist:
    movzx eax, byte [rsi + rcx]
    inc dword [r14 + rax*4]
    inc ecx
    cmp ecx, r13d
    jb .hist
    xor edx, edx
    xor r8d, r8d
    xor ecx, ecx
.scan:
    cmp dword [r14 + rcx*4], 0
    je .scan_next
    inc edx
    mov r8d, ecx
.scan_next:
    inc ecx
    cmp ecx, 64
    jb .scan
    mov [rsp + SQ_DIST], edx
    mov [rsp + SQ_MAXC], r8d
    mov qword [rbx + S_BEST], -1
    ; Predefined
    mov rbp, [rsp + SQ_PARAM]
    cmp r8d, [rbp + 4]
    jae .rle
    imul eax, r12d, ZSTD_FCT_SIZE
    lea rdi, [r15 + ZSTD_CW_FCT_PRE + rax]
    mov rsi, [rsp + SQ_CODES]
    mov edx, r13d
    call fse_sim
    mov [rbx + S_BEST], rax
    mov [rbx + S_SP_BITS + r12*8], rax
    mov dword [rbx + S_SP_MODE + r12*4], 0
    mov dword [rbx + S_SP_DESC + r12*4], 0
    imul eax, r12d, ZSTD_FCT_SIZE
    lea rdi, [r15 + ZSTD_CW_FCT_PRE + rax]
    mov [rbx + S_SP_FCT + r12*8], rdi
.rle:
    cmp dword [rsp + SQ_DIST], 1
    jne .repeat
    cmp qword [rbx + S_BEST], 8
    jbe .repeat
    mov qword [rbx + S_BEST], 8
    mov qword [rbx + S_SP_BITS + r12*8], 0
    mov dword [rbx + S_SP_MODE + r12*4], 1
    mov dword [rbx + S_SP_DESC + r12*4], 1
    mov eax, [rsp + SQ_MAXC]
    imul ecx, r12d, 128
    mov [r15 + ZSTD_CW_SDESC + rcx], al
    imul eax, r12d, ZSTD_FCT_SIZE
    lea rdi, [r15 + ZSTD_CW_FCT_NEW + rax]
    mov [rbx + S_SP_FCT + r12*8], rdi
    mov esi, [rsp + SQ_MAXC]
    call fse_rle
.repeat:
    mov rax, [rbx + S_DICT]
    test rax, rax
    jz .compressed
    imul ecx, r12d, ZSTD_FCT_SIZE
    lea rdi, [rax + ZSTD_DICT_LL_FCT + rcx]
    mov eax, [rsp + SQ_MAXC]
    cmp eax, [rdi + ZSTD_FCT_NSYM]
    jae .compressed
    xor ecx, ecx
.rep_cover:
    cmp ecx, eax
    ja .rep_ok
    cmp dword [r14 + rcx*4], 0
    je .rep_cover_next
    cmp word [rdi + ZSTD_FCT_NORM + rcx*2], 0
    je .compressed
.rep_cover_next:
    inc ecx
    jmp .rep_cover
.rep_ok:
    mov rbp, rdi
    mov rsi, [rsp + SQ_CODES]
    mov edx, r13d
    call fse_sim
    cmp rax, [rbx + S_BEST]
    jae .compressed
    mov [rbx + S_BEST], rax
    mov [rbx + S_SP_BITS + r12*8], rax
    mov dword [rbx + S_SP_MODE + r12*4], 3
    mov dword [rbx + S_SP_DESC + r12*4], 0
    mov [rbx + S_SP_FCT + r12*8], rbp
.compressed:
    mov dword [rsp + SQ_LOG], 5
.log:
    mov rbp, [rsp + SQ_PARAM]
    mov ecx, [rsp + SQ_LOG]
    cmp ecx, [rbp + 8]
    ja .part_done
    mov eax, 1
    shl eax, cl
    cmp eax, [rsp + SQ_DIST]
    jb .log_next
    lea rdi, [r15 + ZSTD_CW_NORM]
    mov rsi, r14
    mov edx, [rsp + SQ_MAXC]
    inc edx
    mov r8d, r13d
    call zs_fse_normalize
    test eax, eax
    jnz .log_next
    lea rdi, [r15 + ZSTD_CW_TDESC]
    lea rsi, [r15 + ZSTD_CW_NORM]
    mov edx, [rsp + SQ_MAXC]
    inc edx
    mov ecx, [rsp + SQ_LOG]
    call zs_write_ncount
    mov [rbx + S_TRY_DESC], eax
    lea rdi, [r15 + ZSTD_CW_FCT_TRY]
    lea rsi, [r15 + ZSTD_CW_NORM]
    mov edx, [rsp + SQ_MAXC]
    inc edx
    mov ecx, [rsp + SQ_LOG]
    call zs_fse_ctable
    test eax, eax
    jnz .log_next
    lea rdi, [r15 + ZSTD_CW_FCT_TRY]
    mov rsi, [rsp + SQ_CODES]
    mov edx, r13d
    call fse_sim
    mov ecx, [rbx + S_TRY_DESC]
    lea rdx, [rax + rcx*8]
    cmp rdx, [rbx + S_BEST]
    jae .log_next
    mov [rbx + S_BEST], rdx
    mov [rbx + S_SP_BITS + r12*8], rax
    mov dword [rbx + S_SP_MODE + r12*4], 2
    mov [rbx + S_SP_DESC + r12*4], ecx
    imul eax, r12d, 128
    lea rdi, [r15 + ZSTD_CW_SDESC + rax]
    lea rsi, [r15 + ZSTD_CW_TDESC]
    rep movsb
    imul eax, r12d, ZSTD_FCT_SIZE
    lea rdi, [r15 + ZSTD_CW_FCT_NEW + rax]
    mov [rbx + S_SP_FCT + r12*8], rdi
    lea rsi, [r15 + ZSTD_CW_FCT_TRY]
    mov ecx, ZSTD_FCT_SIZE / 8
    rep movsq
.log_next:
    inc dword [rsp + SQ_LOG]
    jmp .log
.part_done:
    inc qword [rsp + SQ_PART]
    jmp .part
.parts_done:
    ; extra bits are independent of the modes
    xor r8d, r8d
    xor ecx, ecx
    lea r9, [zs_ll_extra]
    lea r10, [zs_ml_extra]
.extra:
    movzx eax, byte [r15 + ZSTD_CW_LLC + rcx]
    movzx eax, byte [r9 + rax]
    add r8, rax
    movzx eax, byte [r15 + ZSTD_CW_MLC + rcx]
    movzx eax, byte [r10 + rax]
    add r8, rax
    movzx eax, byte [r15 + ZSTD_CW_OFC + rcx]
    add r8, rax
    inc ecx
    cmp ecx, r13d
    jb .extra
    add r8, [rbx + S_SP_BITS]
    add r8, [rbx + S_SP_BITS + 8]
    add r8, [rbx + S_SP_BITS + 16]
    add r8, 8                ; end mark + rounding
    shr r8, 3
    mov eax, [rbx + S_SP_HDR]
    inc eax                  ; modes byte
    add eax, [rbx + S_SP_DESC]
    add eax, [rbx + S_SP_DESC + 4]
    add eax, [rbx + S_SP_DESC + 8]
    add eax, r8d
    mov [rbx + S_SP_SIZE], eax
.out:
    add rsp, SQ_SIZE
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ------------------------------------------------------------- emission
; lit_stream_emit(rdi=dst, rsi=hct, edx=start, ecx=count) -> RAX end.
; Literals are written last-first so the backward reader yields them in
; order.
lit_stream_emit:
    push rbx
    push r12
    push r13
    push r14
    mov r12, rsi
    mov r13d, edx
    lea r14d, [rdx + rcx]
    mov rsi, rdi
    lea rdi, [r15 + ZSTD_CW_S + S_BW]
    call bw_init
.loop:
    cmp r14d, r13d
    jbe .close
    dec r14d
    movzx ebx, byte [r15 + ZSTD_CW_LIT + r14]
    movzx eax, word [r12 + ZSTD_HCT_CODE + rbx*2]
    movzx ecx, byte [r12 + ZSTD_HCT_BITS + rbx]
    call bw_put
    jmp .loop
.close:
    call bw_close
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; lit_emit(rdi=dst) -> RAX end of the literal section.
lit_emit:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    mov r12, rdi
    lea rbx, [r15 + ZSTD_CW_S]
    mov r13d, [r15 + ZSTD_CW_NLIT]
    mov eax, [rbx + S_LP_MODE]
    cmp eax, 2
    jae .coded
    ; raw / RLE header
    mov ecx, [rbx + S_LP_HDR]
    cmp ecx, 1
    jne .h2
    mov edx, r13d
    shl edx, 3
    or edx, eax
    mov [r12], dl
    jmp .h_done
.h2:
    mov edx, r13d
    shl edx, 4
    or edx, eax
    cmp ecx, 2
    jne .h3
    or edx, 1 shl 2
    mov [r12], dx
    jmp .h_done
.h3:
    or edx, 3 shl 2
    mov [r12], dx
    shr edx, 16
    mov [r12 + 2], dl
.h_done:
    add r12, rcx
    test eax, eax
    jnz .rle
    lea rsi, [r15 + ZSTD_CW_LIT]
    mov rdi, r12
    mov ecx, r13d
    rep movsb
    mov rax, rdi
    jmp .out
.rle:
    mov al, [r15 + ZSTD_CW_LIT]
    mov [r12], al
    lea rax, [r12 + 1]
    jmp .out
.coded:
    ; Size_Format and field width
    xor ecx, ecx             ; sf
    mov r8d, 10
    cmp dword [rbx + S_LP_STREAMS], 1
    je .sf_have
    mov ecx, [rbx + S_LP_HDR]
    sub ecx, 2               ; 3 -> 1, 4 -> 2, 5 -> 3
    cmp ecx, 2
    jb .sf_have
    mov r8d, 14
    je .sf_have
    mov r8d, 18
.sf_have:
    mov edx, r13d
    shl rdx, 4
    or rdx, rax              ; type
    shl ecx, 2
    or rdx, rcx
    mov eax, [rbx + S_LP_COMP]
    lea ecx, [r8 + 4]
    shl rax, cl
    or rdx, rax
    mov ecx, [rbx + S_LP_HDR]
.hdr_bytes:
    mov [r12], dl
    inc r12
    shr rdx, 8
    dec ecx
    jnz .hdr_bytes
    ; tree description
    mov ecx, [rbx + S_LP_DESC]
    lea rsi, [r15 + ZSTD_CW_HDESC]
    mov rdi, r12
    rep movsb
    mov r12, rdi
    mov rbp, [rbx + S_LP_HCT]
    cmp dword [rbx + S_LP_STREAMS], 1
    jne .four
    mov rdi, r12
    mov rsi, rbp
    xor edx, edx
    mov ecx, r13d
    call lit_stream_emit
    jmp .out
.four:
    lea r14d, [r13 + 3]
    shr r14d, 2              ; chunk
    mov rbx, r12             ; jump table
    lea rdi, [r12 + 6]
    mov rsi, rbp
    xor edx, edx
    mov ecx, r14d
    call lit_stream_emit
    mov r12, rax
    lea rcx, [rbx + 6]
    sub rax, rcx
    mov [rbx], ax
    mov rdi, r12
    mov rsi, rbp
    mov edx, r14d
    mov ecx, r14d
    call lit_stream_emit
    mov rcx, rax
    sub rcx, r12
    mov [rbx + 2], cx
    mov r12, rax
    mov rdi, r12
    mov rsi, rbp
    lea edx, [r14 + r14]
    mov ecx, r14d
    call lit_stream_emit
    mov rcx, rax
    sub rcx, r12
    mov [rbx + 4], cx
    mov rdi, rax
    mov rsi, rbp
    lea edx, [r14 + r14*2]
    mov ecx, r13d
    sub ecx, edx
    call lit_stream_emit
.out:
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; seq_extras(rdi=bw, ecx=sequence index): LL, ML then OF extra bits.
; Clobbers RAX, RCX, RDX, R8-R11.
seq_extras:
    mov r11d, ecx
    movzx r9d, byte [r15 + ZSTD_CW_LLC + r11]
    mov eax, [r15 + ZSTD_CW_SEQ_LL + r11*4]
    lea r10, [zs_ll_base]
    sub eax, [r10 + r9*4]
    lea r10, [zs_ll_extra]
    movzx ecx, byte [r10 + r9]
    call bw_put
    movzx r9d, byte [r15 + ZSTD_CW_MLC + r11]
    mov eax, [r15 + ZSTD_CW_SEQ_ML + r11*4]
    lea r10, [zs_ml_base]
    sub eax, [r10 + r9*4]
    lea r10, [zs_ml_extra]
    movzx ecx, byte [r10 + r9]
    call bw_put
    mov eax, [r15 + ZSTD_CW_SEQ_OF + r11*4]
    movzx ecx, byte [r15 + ZSTD_CW_OFC + r11]
    jmp bw_put

; seq_emit(rdi=dst) -> RAX end of the sequences section.
SE_LL = 0
SE_OF = 4
SE_ML = 8
SE_I  = 12
seq_emit:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    sub rsp, 16
    mov r12, rdi
    lea rbx, [r15 + ZSTD_CW_S]
    mov r13d, [r15 + ZSTD_CW_NSEQ]
    test r13d, r13d
    jnz .count
    mov byte [r12], 0
    lea rax, [r12 + 1]
    jmp .out
.count:
    cmp r13d, 128
    jae .c2
    mov [r12], r13b
    inc r12
    jmp .modes
.c2:
    cmp r13d, 0x7F00
    jae .c3
    mov eax, r13d
    shr eax, 8
    add eax, 128
    mov [r12], al
    mov [r12 + 1], r13b
    add r12, 2
    jmp .modes
.c3:
    mov byte [r12], 255
    lea eax, [r13 - 0x7F00]
    mov [r12 + 1], ax
    add r12, 3
.modes:
    mov eax, [rbx + S_SP_MODE]
    shl eax, 6
    mov ecx, [rbx + S_SP_MODE + 4]
    shl ecx, 4
    or eax, ecx
    mov ecx, [rbx + S_SP_MODE + 8]
    shl ecx, 2
    or eax, ecx
    mov [r12], al
    inc r12
    xor r14d, r14d
.descs:
    mov ecx, [rbx + S_SP_DESC + r14*4]
    imul eax, r14d, 128
    lea rsi, [r15 + ZSTD_CW_SDESC + rax]
    mov rdi, r12
    rep movsb
    mov r12, rdi
    inc r14d
    cmp r14d, 3
    jb .descs
    lea rdi, [rbx + S_BW]
    mov rsi, r12
    call bw_init
    ; last sequence: initial states, then its extra bits
    lea ebp, [r13 - 1]
    mov rsi, [rbx + S_SP_FCT + 16]
    movzx ecx, byte [r15 + ZSTD_CW_MLC + rbp]
    call fse_init
    mov [rsp + SE_ML], eax
    mov rsi, [rbx + S_SP_FCT + 8]
    movzx ecx, byte [r15 + ZSTD_CW_OFC + rbp]
    call fse_init
    mov [rsp + SE_OF], eax
    mov rsi, [rbx + S_SP_FCT]
    movzx ecx, byte [r15 + ZSTD_CW_LLC + rbp]
    call fse_init
    mov [rsp + SE_LL], eax
    lea rdi, [rbx + S_BW]
    mov ecx, ebp
    call seq_extras
.seq:
    test ebp, ebp
    jz .flush
    dec ebp
    lea rdi, [rbx + S_BW]
    mov rsi, [rbx + S_SP_FCT + 8]
    mov edx, [rsp + SE_OF]
    movzx ecx, byte [r15 + ZSTD_CW_OFC + rbp]
    call fse_enc
    mov [rsp + SE_OF], eax
    mov rsi, [rbx + S_SP_FCT + 16]
    mov edx, [rsp + SE_ML]
    movzx ecx, byte [r15 + ZSTD_CW_MLC + rbp]
    call fse_enc
    mov [rsp + SE_ML], eax
    mov rsi, [rbx + S_SP_FCT]
    mov edx, [rsp + SE_LL]
    movzx ecx, byte [r15 + ZSTD_CW_LLC + rbp]
    call fse_enc
    mov [rsp + SE_LL], eax
    mov ecx, ebp
    call seq_extras
    jmp .seq
.flush:
    lea rdi, [rbx + S_BW]
    mov rsi, [rbx + S_SP_FCT + 16]
    mov eax, [rsp + SE_ML]
    mov ecx, [rsi + ZSTD_FCT_LOG]
    call bw_put
    mov rsi, [rbx + S_SP_FCT + 8]
    mov eax, [rsp + SE_OF]
    mov ecx, [rsi + ZSTD_FCT_LOG]
    call bw_put
    mov rsi, [rbx + S_SP_FCT]
    mov eax, [rsp + SE_LL]
    mov ecx, [rsi + ZSTD_FCT_LOG]
    call bw_put
    call bw_close
.out:
    add rsp, 16
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ------------------------------------------------------------ frame entry
zstd_compress:
    xor eax, eax
    jmp zs_compress

zstd_compress_dict:
    mov rax, [rsp + 8]
    test rax, rax
    jz .arg
    cmp dword [rax + ZSTD_DICT_ID], 0
    je .arg
    jmp zs_compress
.arg:
    mov eax, ZSTD_ERR_ARG
    ret

; Frame locals (rbp-based).
CF_SRC    = 0
CF_LEN    = 8
CF_DST    = 16
CF_CAP    = 24
CF_OUTLEN = 32
CF_HDR    = 40
CF_TOTAL  = 48
CF_KIND   = 56     ; block type: 0 raw, 1 RLE, 2 compressed
CF_CSIZE  = 64
CF_SIZE   = 72

; zs_compress(rdi..r9 as zstd_compress, rax=dictionary record or 0)
zs_compress:
    test rdx, rdx
    jz .arg0
    test r8, r8
    jz .arg0
    test r9, r9
    jz .arg0
    test rdi, rdi
    jnz .src_ok
    test rsi, rsi
    jnz .arg0
.src_ok:
    cmp rsi, ZSTD_COMPRESS_SRC_MAX
    ja .arg0
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, CF_SIZE
    mov rbp, rsp
    mov r15, r9
    mov [rbp + CF_SRC], rdi
    mov [rbp + CF_LEN], rsi
    mov [rbp + CF_DST], rdx
    mov [rbp + CF_CAP], rcx
    mov [rbp + CF_OUTLEN], r8
    mov qword [r8], 0
    mov [r15 + ZSTD_CW_S + S_DICT], rax
    ; header: magic, descriptor, [Dictionary_ID], Frame_Content_Size
    mov ebx, 6
    cmp rsi, 256
    jb .hdr_fcs
    mov ebx, 7
    cmp rsi, 65536 + 256
    jb .hdr_fcs
    mov ebx, 9
.hdr_fcs:
    test rax, rax
    jz .hdr_done
    add ebx, 4
.hdr_done:
    mov [rbp + CF_HDR], rbx
    test rsi, rsi
    jnz .nonempty
    mov qword [rbp + CF_KIND], 0
    mov qword [rbp + CF_CSIZE], 0
    jmp .sized
.nonempty:
    cmp rsi, 2
    jb .parse
    mov al, [rdi]
    mov ecx, 1
.uniform:
    cmp rcx, rsi
    jae .rle
    cmp [rdi + rcx], al
    jne .parse
    inc rcx
    jmp .uniform
.rle:
    mov qword [rbp + CF_KIND], 1
    mov qword [rbp + CF_CSIZE], 1
    jmp .sized
.parse:
    call build_predef
    mov rdi, r15
    mov rsi, [rbp + CF_SRC]
    mov rdx, [rbp + CF_LEN]
    mov rax, [r15 + ZSTD_CW_S + S_DICT]
    test rax, rax
    jz .no_dict
    mov rcx, [rax + ZSTD_DICT_CONTENT]
    mov r8, [rax + ZSTD_DICT_CONTENT_LEN]
    add rcx, r8
    lea r9, [rax + ZSTD_DICT_ENT + ZSTD_ENT_REP]
    jmp .run_parse
.no_dict:
    xor ecx, ecx
    xor r8d, r8d
    lea r9, [zs_rep_init]
.run_parse:
    call zs_enc_parse
    call lit_plan
    call seq_plan
    mov eax, [r15 + ZSTD_CW_S + S_LP_SIZE]
    add eax, [r15 + ZSTD_CW_S + S_SP_SIZE]
    cmp rax, [rbp + CF_LEN]
    jae .raw
    mov qword [rbp + CF_KIND], 2
    mov [rbp + CF_CSIZE], rax
    jmp .sized
.raw:
    mov qword [rbp + CF_KIND], 0
    mov rax, [rbp + CF_LEN]
    mov [rbp + CF_CSIZE], rax
.sized:
    mov rax, [rbp + CF_HDR]
    add rax, 3
    add rax, [rbp + CF_CSIZE]
    mov [rbp + CF_TOTAL], rax
    cmp rax, [rbp + CF_CAP]
    ja .cap
    ; frame header
    mov rdi, [rbp + CF_DST]
    mov dword [rdi], ZSTD_MAGIC
    mov rsi, [rbp + CF_LEN]
    mov eax, 0x20
    mov ecx, 1
    cmp rsi, 256
    jb .fhd
    mov eax, 0x60
    mov ecx, 2
    cmp rsi, 65536 + 256
    jb .fhd
    mov eax, 0xA0
    mov ecx, 4
.fhd:
    mov rdx, [r15 + ZSTD_CW_S + S_DICT]
    test rdx, rdx
    jz .fhd_store
    or eax, 3
.fhd_store:
    mov [rdi + 4], al
    add rdi, 5
    test rdx, rdx
    jz .fcs
    mov eax, [rdx + ZSTD_DICT_ID]
    mov [rdi], eax
    add rdi, 4
.fcs:
    cmp ecx, 1
    jne .fcs2
    mov [rdi], sil
    inc rdi
    jmp .block
.fcs2:
    cmp ecx, 2
    jne .fcs4
    lea eax, [rsi - 256]
    mov [rdi], ax
    add rdi, 2
    jmp .block
.fcs4:
    mov [rdi], esi
    add rdi, 4
.block:
    ; last-block header: size << 3 | type << 1 | 1
    mov rax, [rbp + CF_KIND]
    mov rdx, [rbp + CF_CSIZE]
    cmp eax, 1
    jne .bh_size
    mov rdx, [rbp + CF_LEN]  ; RLE: regenerated size
.bh_size:
    shl rdx, 3
    lea rdx, [rdx + rax*2 + 1]
    mov [rdi], dx
    shr edx, 16
    mov [rdi + 2], dl
    add rdi, 3
    cmp eax, 1
    je .w_rle
    cmp eax, 2
    je .w_coded
    mov rsi, [rbp + CF_SRC]
    mov rcx, [rbp + CF_LEN]
    rep movsb
    jmp .written
.w_rle:
    mov rsi, [rbp + CF_SRC]
    mov al, [rsi]
    mov [rdi], al
    inc rdi
    jmp .written
.w_coded:
    call lit_emit
    mov rdi, rax
    call seq_emit
    mov rdi, rax
.written:
    ; the plan fixed the size exactly; anything else is an encoder defect
    mov rax, rdi
    sub rax, [rbp + CF_DST]
    cmp rax, [rbp + CF_TOTAL]
    jne .defect
    mov rcx, [rbp + CF_OUTLEN]
    mov [rcx], rax
    xor eax, eax
    jmp .out
.defect:
    ud2
.cap:
    mov eax, ZSTD_ERR_CAP
.out:
    add rsp, CF_SIZE
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.arg0:
    mov eax, ZSTD_ERR_ARG
    ret

; build_predef (r15=work): encoding tables of the predefined distributions.
build_predef:
    lea rdi, [r15 + ZSTD_CW_FCT_PRE]
    lea rsi, [zs_ll_norm]
    mov edx, 36
    mov ecx, 6
    call zs_fse_ctable
    lea rdi, [r15 + ZSTD_CW_FCT_PRE + ZSTD_FCT_SIZE]
    lea rsi, [zs_of_norm]
    mov edx, 29
    mov ecx, 5
    call zs_fse_ctable
    lea rdi, [r15 + ZSTD_CW_FCT_PRE + 2 * ZSTD_FCT_SIZE]
    lea rsi, [zs_ml_norm]
    mov edx, 53
    mov ecx, 6
    jmp zs_fse_ctable

section '.rodata' align 16
; RFC 8878 initial repeat offsets.
zs_rep_init:
    dd 1, 4, 8
; Literal length code for values 0..63 (larger: highbit + 19).
zs_ll_code:
    db 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15
    db 16, 16, 17, 17, 18, 18, 19, 19
    db 20, 20, 20, 20, 21, 21, 21, 21
    db 8 dup (22), 8 dup (23)
    db 16 dup (24)
; Match length code for Match_Length - 3 in 0..127 (larger: highbit + 36).
zs_ml_code:
    db 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15
    db 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31
    db 32, 32, 33, 33, 34, 34, 35, 35
    db 36, 36, 36, 36, 37, 37, 37, 37
    db 8 dup (38), 8 dup (39)
    db 16 dup (40), 16 dup (41)
    db 32 dup (42)

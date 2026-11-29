; deflate.asm - RFC 1951 DEFLATE decoder and encoder.
;
; The decoder supports stored, fixed and dynamic Huffman blocks with bounded
; output checks.  It decodes through multi-bit Huffman lookup tables in a
; caller-owned workspace.  The encoder chooses the smallest valid stored,
; fixed or dynamic representation; its LZ77 hash/chain and dynamic-tree
; scratch are supplied by the caller.  No routine allocates or retains caller
; pointers.
;
; deflate_decode(src, src_len, dst, dst_cap, &out_len, workspace) -> EAX status
; deflate_decode_spans(spans, dst, dst_cap, &out_len, workspace) -> EAX status
; deflate_span_read(spans, dst, n) / deflate_span_at_end(spans): container
;   byte access over the same iterator (DEFLATE_SPANS in deflate.inc)
; deflate_decode_segment(spans, dst, dst_cap, &out_len, workspace): one
;   independently decodable, non-final piece of a stream (see below)
; deflate_encode(src, src_len, dst, dst_cap, &out_len, workspace) -> EAX status
; deflate_encode_part(...same..., [stack] mode) -> EAX status: one chunk of a
;   chunked stream (mode = dictionary bytes | DEFLATE_LAST)
; deflate_encode_dynamic(...same... workspace) -> EAX status
; deflate_encode_fixed(...same... workspace) -> EAX status
; deflate_chunk_count / deflate_chunk_at: the chunk geometry of a chunked
;   stream (deflate.inc)
;
; Status values are CODEC_* in deflate.inc.

format ELF64
use64

include 'deflate.inc'

public deflate_decode
public deflate_decode_spans
public deflate_decode_segment
public deflate_span_end
public deflate_span_read
public deflate_span_at_end
public deflate_encode
public deflate_encode_part
public deflate_encode_dynamic
public deflate_encode_fixed
public deflate_chunk_count
public deflate_chunk_at

extrn huffman_lengths_from_freq_u64
extrn huffman_codes_from_lengths

; --------------------------------------------------------------------------
; Decode table entries (u32), after libdeflate's decode tables (Eric Biggers,
; libdeflate lib/deflate_decompress.c and lib/decompress_template.h): one
; lookup of the next DEFLATE_*_TABLEBITS stream bits yields the symbol's
; value, its codeword length and its extra-bit count together.
;   bits 0-7    bits consumed: codeword length + extra bits; for a subtable
;               pointer, the main table bits
;   bits 8-11   codeword length (inside a subtable: the bits after the main
;               table bits); for a subtable pointer, the subtable bits
;   bit 12      DE_EOB: end-of-block (with DE_EXC)
;   bit 13      DE_SUB: subtable pointer (with DE_EXC)
;   bit 14      DE_EXC: not a literal, length or offset; without DE_EOB or
;               DE_SUB the codeword is invalid (an unused codeword of an
;               incomplete code, or litlen 286/287 and offset 30/31)
;   bit 15      DE_LIT: literal
;   bits 16-31  literal byte, length or offset base, precode symbol, or the
;               subtable's first index
; Codewords longer than the main table bits continue in a subtable whose
; first index and width the main entry holds.
; --------------------------------------------------------------------------
DE_EOB = 1 shl 12
DE_SUB = 1 shl 13
DE_EXC = 1 shl 14
DE_LIT = 1 shl 15

DE_CW_ONE = 0x101                  ; adds one codeword bit to bits 0-7 and 8-11

DT_LITLEN  = 0                     ; build_table alphabets
DT_OFFSET  = 1
DT_PRECODE = 2

; The fast loop needs 8 readable input bytes for its branchless refill and
; room for a 258-byte match written in 16-byte stores (up to 15 bytes past
; the match end).
FAST_IN_MARGIN  = 8
FAST_OUT_MARGIN = 288

macro decode_results [base, extra] {
    dd ((base) shl 16) + (extra)
}

section '.rodata' align 16
; Per-symbol decode results before the codeword length is added.
litlen_results:
repeat 256
    dd DE_LIT + ((% - 1) shl 16)
end repeat
    dd DE_EXC + DE_EOB
    decode_results 3,0, 4,0, 5,0, 6,0, 7,0, 8,0, 9,0, 10,0, \
                   11,1, 13,1, 15,1, 17,1, 19,2, 23,2, 27,2, 31,2, \
                   35,3, 43,3, 51,3, 59,3, 67,4, 83,4, 99,4, 115,4, \
                   131,5, 163,5, 195,5, 227,5, 258,0
    dd DE_EXC, DE_EXC              ; 286, 287: fixed-code only, invalid
offset_results:
    decode_results 1,0, 2,0, 3,0, 4,0, 5,1, 7,1, 9,2, 13,2, \
                   17,3, 25,3, 33,4, 49,4, 65,5, 97,5, 129,6, 193,6, \
                   257,7, 385,7, 513,8, 769,8, 1025,9, 1537,9, \
                   2049,10, 3073,10, 4097,11, 6145,11, \
                   8193,12, 12289,12, 16385,13, 24577,13
    dd DE_EXC, DE_EXC              ; 30, 31: fixed-code only, invalid
precode_results:
repeat 19
    dd (% - 1) shl 16
end repeat
; low-bit masks for 0..13 extra bits
extra_masks:
repeat 14
    dd (1 shl (% - 1)) - 1
end repeat

fixed_lit_lengths:
    db 144 dup (8)
    db 112 dup (9)
    db 24 dup (7)
    db 8 dup (8)
fixed_dist_lengths:
    db 32 dup (5)

cl_order:
    db 16,17,18,0,8,7,9,6,10,5,11,4,12,3,13,2,14,1,15

len_base:
    dw 3,4,5,6,7,8,9,10,11,13,15,17,19,23,27,31,35,43,51,59,67,83,99,115
    dw 131,163,195,227,258
len_ebits:
    db 0,0,0,0,0,0,0,0,1,1,1,1,2,2,2,2,3,3,3,3,4,4,4,4,5,5,5,5,0
dist_base:
    dw 1,2,3,4,5,7,9,13,17,25,33,49,65,97,129,193
    dw 257,385,513,769,1025,1537,2049,3073,4097,6145,8193,12289,16385,24577
dist_ebits:
    db 0,0,0,0,1,1,2,2,3,3,4,4,5,5,6,6,7,7,8,8,9,9,10,10,11,11,12,12,13,13
section '.text' executable

; --------------------------------------------------------------------------
; LSB-first bit reader over a DEFLATE_SPANS iterator.
;   r12 = cursor in the current span, r13 = DEFLATE_SPANS*,
;   r14 = bit buffer, r15d = valid bits; bits above r15d are zero.
; The byte-wise readers (br_get_bits, sl_decode) take a byte only while fewer
; bits are buffered than the request needs, so r15d < 8 after every call:
; aligning to a byte boundary leaves no buffered byte, and the span cursor is
; exactly the next unread input byte.  The fast loop buffers whole words and
; returns its unconsumed whole bytes to the span before it exits.
;   br_get_bits: cl = count (0..16) -> eax value, CF set on truncation
; --------------------------------------------------------------------------
br_get_bits:
    mov r8d, ecx
    cmp r15d, r8d
    jae .have
.refill:
    cmp r12, [r13+DSPAN_END]
    jae .next_span
    movzx eax, byte [r12]
    inc r12
    mov ecx, r15d
    shl rax, cl
    or r14, rax
    add r15d, 8
    cmp r15d, r8d
    jb .refill
.have:
    mov rax, r14
    mov ecx, r8d
    mov rdx, 1
    shl rdx, cl
    dec rdx
    and rax, rdx
    shr r14, cl
    sub r15d, r8d
    clc
    ret
.next_span:
    call br_next_span
    jnc .refill
.trunc:
    stc
    ret

; br_next_span: the current span is exhausted; ask the iterator for the next
; one.  Preserves every register the decoder keeps live (the SysV
; caller-saved set included), reloads r12.  CF set when input has ended.
br_next_span:
    push rbx
    push rcx
    push rdx
    push rsi
    push rdi
    push r8
    push r9
    push r10
    push r11
    mov rbx, rsp
    and rsp, -16
    mov [r13+DSPAN_PTR], r12
    mov rdi, r13
    call qword [r13+DSPAN_NEXT]
    mov rsp, rbx
    mov r12, [r13+DSPAN_PTR]
    pop r11
    pop r10
    pop r9
    pop r8
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rbx
    cmp eax, 1                     ; CF = (eax == 0): borrow on 0 - 1
    cmc
    ret

; Discard bits up to the next byte boundary.
br_align:
    mov ecx, r15d
    and ecx, 7
    jz .ret
    shr r14, cl
    sub r15d, ecx
.ret:
    ret

; --------------------------------------------------------------------------
; sl_decode: one table decode near a span or output end.
;   rdi = decode table, esi = its main table bits; bit-reader registers live.
; Returns eax = entry with its codeword consumed (extra bits still unread),
; CF=0; or eax = CODEC_ETRUNC, CF=1.  A missing byte is taken only when the
; entry found with the buffered bits (zero-extended) is longer than they
; are: a prefix code maps a short complete codeword to the same entry for
; every continuation (zlib inflate.c, "PULLBYTE until here.bits <= bits").
; Preserves rdi, rsi and r9-r11.
; --------------------------------------------------------------------------
sl_decode:
.retry:
    mov ecx, esi
    mov edx, 1
    shl edx, cl
    dec edx
    and edx, r14d
    mov eax, [rdi+rdx*4]
    test eax, DE_SUB
    jnz .sub
    movzx ecx, ah
    and ecx, 15
    cmp ecx, r15d
    ja .pull
    shr r14, cl
    sub r15d, ecx
    clc
    ret
.sub:
    cmp r15d, esi
    jb .pull
    mov ecx, esi
    mov rdx, r14
    shr rdx, cl
    movzx ecx, ah
    and ecx, 15
    mov r8d, 1
    shl r8d, cl
    dec r8d
    and edx, r8d
    shr eax, 16
    add eax, edx
    mov eax, [rdi+rax*4]
    movzx ecx, ah
    and ecx, 15
    add ecx, esi
    cmp ecx, r15d
    ja .pull
    shr r14, cl
    sub r15d, ecx
    clc
    ret
.pull:
    cmp r12, [r13+DSPAN_END]
    jae .next_span
    movzx eax, byte [r12]
    inc r12
    mov ecx, r15d
    shl rax, cl
    or r14, rax
    add r15d, 8
    jmp .retry
.next_span:
    call br_next_span
    jnc .pull
    mov eax, CODEC_ETRUNC
    stc
    ret

; --------------------------------------------------------------------------
; build_table: canonical Huffman decode table (RFC 1951 section 3.2.2) in the
; entry format above, after libdeflate's build_decode_table.
;   rdi = code lengths (bytes), esi = symbol count, rdx = workspace,
;   ecx = DT_LITLEN, DT_OFFSET or DT_PRECODE
; Returns eax = 0 or CODEC_EHUFF.  Over-subscribed codes are always rejected.
; Incomplete litlen and offset codes are accepted only for a single codeword
; of length 1 (assigned '0', as zlib does); an empty offset code is accepted.
; Incomplete precodes and a litlen code without symbol 256 are rejected.
; Unused codewords of an accepted incomplete code decode as invalid entries.
; --------------------------------------------------------------------------
BT_LENS    = 0
BT_N       = 8
BT_KIND    = 12
BT_TABLE   = 16
BT_RESULTS = 24
BT_BITS    = 32
BT_ENOUGH  = 36
BT_SUBPFX  = 40                    ; current subtable prefix, -1 for none
BT_SUBSTART = 44
BT_SUBBITS = 48
BT_NEXTSUB = 52
BT_CODE    = 56
BT_COUNTS  = 64                    ; 16 u16
BT_OFFS    = 96                    ; 16 u16
BT_SORTED  = 128                   ; 288 u16
BT_LOCAL   = 704

build_table:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, BT_LOCAL

    mov [rsp+BT_LENS], rdi
    mov [rsp+BT_N], esi
    mov [rsp+BT_KIND], ecx
    ; per alphabet: results, workspace offset, main table bits and the
    ; subtable bound (libdeflate's `enough` values, see deflate.inc)
    cmp ecx, DT_OFFSET
    je .kind_offset
    ja .kind_precode
    lea rax, [litlen_results]
    lea rdx, [rdx+DDW_LITLEN]
    mov r8d, DEFLATE_LITLEN_TABLEBITS
    mov r9d, DEFLATE_LITLEN_ENOUGH
    jmp .kind_ready
.kind_offset:
    lea rax, [offset_results]
    lea rdx, [rdx+DDW_OFFSET]
    mov r8d, DEFLATE_OFFSET_TABLEBITS
    mov r9d, DEFLATE_OFFSET_ENOUGH
    jmp .kind_ready
.kind_precode:
    lea rax, [precode_results]
    lea rdx, [rdx+DDW_PRECODE]
    mov r8d, DEFLATE_PRECODE_TABLEBITS
    mov r9d, DEFLATE_PRECODE_ENOUGH
.kind_ready:
    mov [rsp+BT_RESULTS], rax
    mov [rsp+BT_TABLE], rdx
    mov [rsp+BT_BITS], r8d
    mov [rsp+BT_ENOUGH], r9d

    xor eax, eax
    mov [rsp+BT_COUNTS], rax
    mov [rsp+BT_COUNTS+8], rax
    mov [rsp+BT_COUNTS+16], rax
    mov [rsp+BT_COUNTS+24], rax
    xor ebx, ebx
.count:
    cmp ebx, esi
    jae .count_done
    movzx eax, byte [rdi+rbx]
    cmp eax, DEFLATE_MAX_BITS
    ja .err
    inc word [rsp+BT_COUNTS+rax*2]
    inc ebx
    jmp .count
.count_done:
    ; Kraft sum: left = 1; for len=1..15: left = left*2 - counts[len]
    mov r9d, 1
    xor r10d, r10d                 ; longest length present
    mov ecx, 1
.kraft:
    shl r9d, 1
    movzx eax, word [rsp+BT_COUNTS+rcx*2]
    sub r9d, eax
    js .err                         ; over-subscribed
    test eax, eax
    jz .kraft_next
    mov r10d, ecx
.kraft_next:
    inc ecx
    cmp ecx, DEFLATE_MAX_BITS
    jbe .kraft
    mov r15d, r10d                  ; longest length
    mov r14d, r9d                   ; unused codespace
    test r9d, r9d
    jz .complete
    mov eax, [rsp+BT_KIND]
    cmp eax, DT_PRECODE
    je .err                         ; incomplete precode
    cmp eax, DT_OFFSET
    je .offset_incomplete
    cmp r10d, 1
    jne .err                        ; incomplete litlen code
    jmp .complete
.offset_incomplete:
    cmp r10d, 1
    ja .err                         ; incomplete offset code
.complete:
    cmp dword [rsp+BT_KIND], DT_LITLEN
    jne .sort
    cmp byte [rdi+256], 0
    je .err                         ; no end-of-block code
.sort:
    ; offs[len] = first sorted slot of each length; count[0] is not a code
    xor eax, eax
    mov ecx, 1
.offs:
    mov [rsp+BT_OFFS+rcx*2], ax
    movzx edx, word [rsp+BT_COUNTS+rcx*2]
    add eax, edx
    inc ecx
    cmp ecx, 16
    jb .offs
    xor ebx, ebx
.order:
    cmp ebx, esi
    jae .ordered
    movzx eax, byte [rdi+rbx]
    test eax, eax
    jz .order_next
    movzx edx, word [rsp+BT_OFFS+rax*2]
    mov [rsp+BT_SORTED+rdx*2], bx
    inc word [rsp+BT_OFFS+rax*2]
.order_next:
    inc ebx
    jmp .order
.ordered:
    mov r12, [rsp+BT_TABLE]
    mov ecx, [rsp+BT_BITS]
    mov r13d, 1
    shl r13d, cl                    ; main table entries
    test r14d, r14d
    jz .fill
    ; incomplete: every codeword the code leaves unused is invalid
    xor ecx, ecx
.invalid:
    mov dword [r12+rcx*4], DE_EXC
    inc ecx
    cmp ecx, r13d
    jb .invalid
.fill:
    mov [rsp+BT_NEXTSUB], r13d
    mov dword [rsp+BT_SUBPFX], -1
    mov dword [rsp+BT_CODE], 0
    xor ebp, ebp                    ; sorted index
    mov ebx, 1                      ; codeword length
.len_loop:
    cmp ebx, r15d
    ja .ok
    movzx r14d, word [rsp+BT_COUNTS+rbx*2]  ; codewords of this length left
.sym_loop:
    test r14d, r14d
    jz .len_next
    movzx eax, word [rsp+BT_SORTED+rbp*2]
    inc ebp
    mov rdx, [rsp+BT_RESULTS]
    mov r8d, [rdx+rax*4]            ; symbol result without the length
    mov eax, [rsp+BT_CODE]
    mov ecx, ebx
    call rev_bits                   ; stream order: first bit in bit 0
    mov r9d, eax
    cmp ebx, [rsp+BT_BITS]
    ja .long_code
    ; short codeword: replicate over every main index it prefixes
    mov eax, ebx
    imul eax, DE_CW_ONE
    add r8d, eax
    mov ecx, ebx
    mov edx, 1
    shl edx, cl                     ; stride
.short_fill:
    mov [r12+r9*4], r8d
    add r9d, edx
    cmp r9d, r13d
    jb .short_fill
    jmp .sym_next
.long_code:
    mov eax, r9d
    lea edx, [r13-1]
    and eax, edx                    ; main table prefix
    cmp eax, [rsp+BT_SUBPFX]
    je .sub_fill
    ; New subtable: wide enough for the remaining codewords of this length
    ; and the longer ones sharing the prefix (libdeflate's subtable sizing).
    mov [rsp+BT_SUBPFX], eax
    mov r10d, eax
    mov ecx, ebx
    sub ecx, [rsp+BT_BITS]          ; subtable bits
    mov r11d, r14d                  ; codespace used at that width
.sub_width:
    mov edx, 1
    shl edx, cl
    cmp r11d, edx
    jae .sub_width_ok
    inc ecx
    shl r11d, 1
    mov edx, [rsp+BT_BITS]
    add edx, ecx
    cmp edx, DEFLATE_MAX_BITS
    ja .err
    movzx edx, word [rsp+BT_COUNTS+rdx*2]
    add r11d, edx
    jmp .sub_width
.sub_width_ok:
    mov [rsp+BT_SUBBITS], ecx
    mov eax, [rsp+BT_NEXTSUB]
    mov [rsp+BT_SUBSTART], eax
    mov edx, 1
    shl edx, cl
    add edx, eax
    cmp edx, [rsp+BT_ENOUGH]
    ja .err
    mov [rsp+BT_NEXTSUB], edx
    shl eax, 16
    shl ecx, 8
    or eax, ecx
    or eax, [rsp+BT_BITS]
    or eax, DE_EXC + DE_SUB
    mov [r12+r10*4], eax
.sub_fill:
    mov ecx, [rsp+BT_BITS]
    shr r9d, cl                     ; index inside the subtable
    mov eax, ebx
    sub eax, ecx                    ; codeword bits after the main table
    mov ecx, eax
    imul eax, DE_CW_ONE
    add r8d, eax
    mov edx, 1
    shl edx, cl                     ; stride
    mov ecx, [rsp+BT_SUBBITS]
    mov r10d, 1
    shl r10d, cl                    ; subtable entries
    mov eax, [rsp+BT_SUBSTART]
    lea r11, [r12+rax*4]
.sub_store:
    mov [r11+r9*4], r8d
    add r9d, edx
    cmp r9d, r10d
    jb .sub_store
.sym_next:
    inc dword [rsp+BT_CODE]
    dec r14d
    jmp .sym_loop
.len_next:
    shl dword [rsp+BT_CODE], 1
    inc ebx
    jmp .len_loop
.ok:
    xor eax, eax
    jmp .exit
.err:
    mov eax, CODEC_EHUFF
.exit:
    add rsp, BT_LOCAL
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; --------------------------------------------------------------------------
; deflate_decode(rdi=src, rsi=src_len, rdx=dst, rcx=dst_cap, r8=&out_len,
; r9=workspace).  One contiguous span: the iterator record lives on this
; frame and its NEXT reports end of input.
; --------------------------------------------------------------------------
deflate_decode:
    sub rsp, DSPAN_SIZE
    lea rax, [rdi+rsi]
    cmp rax, rdi
    jb .arg_bad
    mov [rsp+DSPAN_PTR], rdi
    mov [rsp+DSPAN_END], rax
    lea rax, [deflate_span_end]
    mov [rsp+DSPAN_NEXT], rax
    mov rdi, rsp
    mov rsi, rdx
    mov rdx, rcx
    mov rcx, r8
    mov r8, r9
    call deflate_decode_spans
    add rsp, DSPAN_SIZE
    ret
.arg_bad:
    mov eax, CODEC_EINVAL
    add rsp, DSPAN_SIZE
    ret

; deflate_span_end(rdi=DEFLATE_SPANS*) -> eax 1: the NEXT of a single-span
; iterator.
deflate_span_end:
    mov eax, 1
    ret

; deflate_span_read(rdi=DEFLATE_SPANS*, rsi=dst, rdx=n) -> eax 0, or
; CODEC_ETRUNC when the input ends first.  Copies the next n bytes, crossing
; spans as needed.
deflate_span_read:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
.loop:
    test r13, r13
    jz .ok
    mov rsi, [rbx+DSPAN_PTR]
    mov rcx, [rbx+DSPAN_END]
    sub rcx, rsi
    jz .next
    cmp rcx, r13
    cmova rcx, r13
    sub r13, rcx
    mov rdi, r12
    rep movsb
    mov r12, rdi
    mov [rbx+DSPAN_PTR], rsi
    jmp .loop
.next:
    mov rdi, rbx
    call qword [rbx+DSPAN_NEXT]
    test eax, eax
    jz .loop
    mov eax, CODEC_ETRUNC
    jmp .ret
.ok:
    xor eax, eax
.ret:
    pop r13
    pop r12
    pop rbx
    ret

; deflate_span_at_end(rdi=DEFLATE_SPANS*) -> eax 0 when no input byte
; remains (empty spans are skipped), CODEC_EFORMAT otherwise.
deflate_span_at_end:
    push rbx
    mov rbx, rdi
.loop:
    mov rax, [rbx+DSPAN_PTR]
    cmp rax, [rbx+DSPAN_END]
    jne .left
    mov rdi, rbx
    call qword [rbx+DSPAN_NEXT]
    test eax, eax
    jz .loop
    xor eax, eax
    pop rbx
    ret
.left:
    mov eax, CODEC_EFORMAT
    pop rbx
    ret

; --------------------------------------------------------------------------
; deflate_decode_spans(rdi=DEFLATE_SPANS*, rsi=dst, rdx=dst_cap, rcx=&out_len,
; r8=workspace of DEFLATE_DECODE_WORKSPACE bytes)
; Inflates one RFC 1951 stream whose bytes arrive as the iterator's spans.
; Bytes of dst past out_len (within dst_cap) may be overwritten.  On return
; (any status) DSPAN_PTR is the first input byte after the bytes consumed; on
; success that is the byte following the final block.
;
; Huffman-coded block bodies run in libdeflate's fast loop
; (decompress_template.h) while the current span has FAST_IN_MARGIN bytes
; and the output FAST_OUT_MARGIN bytes left: one branchless 8-byte refill
; tops the bit buffer up to 56..63 bits, enough for a litlen codeword with
; its extra bits (at most 15 + 5) and an offset codeword with its extra bits
; (at most 15 + 13) without another refill, and matches are copied in 16- or
; 8-byte words.  Elsewhere each token is decoded byte-wise with exact
; bounds (sl_decode, br_get_bits).
;
; deflate_decode_segment(...same arguments...) inflates a piece that starts
; a block on a byte boundary with an empty history and is followed by the
; rest of its stream (a segment of a chunked stream, deflate_encode_part):
; it succeeds when the input ends exactly at the end of a non-final block,
; byte-aligned with no buffered bits, which a sync flush guarantees.  A
; final block is CODEC_EFORMAT; input ending inside a block is
; CODEC_ETRUNC.  A serial inflate of the whole stream continues at the same
; bit and needs no history from before the piece, so it produces the same
; bytes.
; --------------------------------------------------------------------------
DD_OUTLEN   = 0
DD_DSTSTART = 8
DD_WS       = 16
DD_BFINAL   = 24
DD_FIXED    = 28                    ; 1 while the workspace holds the fixed tables
DD_TMP      = 32
DD_HLIT     = 36
DD_HDIST    = 40
DD_IDX      = 44
DD_TOTAL    = 48
DD_PRELENS  = 52                    ; 19 bytes
DD_SEGMENT  = 72                    ; 1: deflate_decode_segment
DD_LOCAL    = 88

deflate_decode_segment:
    mov eax, 1
    jmp inflate_entry
deflate_decode_spans:
    xor eax, eax
inflate_entry:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, DD_LOCAL

    mov [rsp+DD_SEGMENT], eax
    mov r13, rdi
    mov r12, [rdi+DSPAN_PTR]
    test rcx, rcx
    jz .arg_bad
    test r8, r8
    jz .arg_bad
    mov [rsp+DD_OUTLEN], rcx
    mov [rsp+DD_DSTSTART], rsi
    mov [rsp+DD_WS], r8
    mov dword [rsp+DD_FIXED], 0
    lea rbp, [rsi+rdx]
    cmp rbp, rsi
    jb .arg_bad
    mov rbx, rsi
    xor r14d, r14d
    xor r15d, r15d

.block_loop:
    mov ecx, 1
    call br_get_bits
    jc .err_trunc
    mov [rsp+DD_BFINAL], eax
    mov ecx, 2
    call br_get_bits
    jc .err_trunc
    cmp eax, 0
    je .stored
    cmp eax, 1
    je .fixed
    cmp eax, 2
    je .dynamic
    jmp .err_format

.fixed:
    cmp dword [rsp+DD_FIXED], 0
    jne .body
    lea rdi, [fixed_lit_lengths]
    mov esi, 288
    mov rdx, [rsp+DD_WS]
    mov ecx, DT_LITLEN
    call build_table
    test eax, eax
    jnz .err_huff
    lea rdi, [fixed_dist_lengths]
    mov esi, 32
    mov rdx, [rsp+DD_WS]
    mov ecx, DT_OFFSET
    call build_table
    test eax, eax
    jnz .err_huff
    mov dword [rsp+DD_FIXED], 1
    jmp .body

.dynamic:
    mov dword [rsp+DD_FIXED], 0
    mov ecx, 5
    call br_get_bits
    jc .err_trunc
    add eax, 257
    cmp eax, 286
    ja .err_format
    mov [rsp+DD_HLIT], eax
    mov ecx, 5
    call br_get_bits
    jc .err_trunc
    inc eax
    cmp eax, 30
    ja .err_format
    mov [rsp+DD_HDIST], eax
    mov ecx, 4
    call br_get_bits
    jc .err_trunc
    add eax, 4
    mov [rsp+DD_TOTAL], eax         ; precode lengths present

    xor eax, eax
    mov [rsp+DD_PRELENS], rax
    mov [rsp+DD_PRELENS+8], rax
    mov dword [rsp+DD_PRELENS+16], eax
    xor r10d, r10d
.read_cl:
    cmp r10d, [rsp+DD_TOTAL]
    jae .cl_done
    mov ecx, 3
    call br_get_bits
    jc .err_trunc
    lea rdx, [cl_order]
    movzx ecx, byte [rdx+r10]
    mov [rsp+DD_PRELENS+rcx], al
    inc r10d
    jmp .read_cl
.cl_done:
    lea rdi, [rsp+DD_PRELENS]
    mov esi, 19
    mov rdx, [rsp+DD_WS]
    mov ecx, DT_PRECODE
    call build_table
    test eax, eax
    jnz .err_huff

    mov eax, [rsp+DD_HLIT]
    add eax, [rsp+DD_HDIST]
    mov [rsp+DD_TOTAL], eax
    mov dword [rsp+DD_IDX], 0
.decode_lens:
    mov eax, [rsp+DD_IDX]
    cmp eax, [rsp+DD_TOTAL]
    jae .lens_done
    mov rdi, [rsp+DD_WS]
    add rdi, DDW_PRECODE
    mov esi, DEFLATE_PRECODE_TABLEBITS
    call sl_decode
    jc .fail_eax
    shr eax, 16                     ; precode symbol 0..18
    mov r11, [rsp+DD_WS]
    add r11, DDW_LENS
    cmp eax, 15
    jbe .len_literal
    cmp eax, 16
    je .rep16
    cmp eax, 17
    je .rep17
    jmp .rep18
.len_literal:
    mov ecx, [rsp+DD_IDX]
    mov [r11+rcx], al
    inc ecx
    mov [rsp+DD_IDX], ecx
    jmp .decode_lens
.rep16:
    cmp dword [rsp+DD_IDX], 0
    je .err_huff
    mov ecx, 2
    call br_get_bits
    jc .err_trunc
    add eax, 3
    mov r10d, eax                   ; repeat count
    mov eax, [rsp+DD_IDX]
    movzx r9d, byte [r11+rax-1]     ; previous length
    jmp .fill_rep
.rep17:
    mov ecx, 3
    call br_get_bits
    jc .err_trunc
    add eax, 3
    mov r10d, eax
    xor r9d, r9d
    jmp .fill_rep
.rep18:
    mov ecx, 7
    call br_get_bits
    jc .err_trunc
    add eax, 11
    mov r10d, eax
    xor r9d, r9d
.fill_rep:
    mov eax, [rsp+DD_IDX]
    mov ecx, eax
    add eax, r10d
    cmp eax, [rsp+DD_TOTAL]
    ja .err_huff
.fill_rep_loop:
    mov [r11+rcx], r9b
    inc ecx
    dec r10d
    jnz .fill_rep_loop
    mov [rsp+DD_IDX], ecx
    jmp .decode_lens
.lens_done:
    mov rdi, [rsp+DD_WS]
    add rdi, DDW_LENS
    mov esi, [rsp+DD_HLIT]
    mov rdx, [rsp+DD_WS]
    mov ecx, DT_LITLEN
    call build_table
    test eax, eax
    jnz .err_huff
    mov rdi, [rsp+DD_WS]
    add rdi, DDW_LENS
    mov eax, [rsp+DD_HLIT]
    add rdi, rax
    mov esi, [rsp+DD_HDIST]
    mov rdx, [rsp+DD_WS]
    mov ecx, DT_OFFSET
    call build_table
    test eax, eax
    jnz .err_huff

; ---- Huffman block body ----
.body:
    ; fast loop when the span and the output both have their margins
    mov rax, [r13+DSPAN_END]
    sub rax, r12
    cmp rax, FAST_IN_MARGIN
    jb .slow_token
    mov rax, rbp
    sub rax, rbx
    cmp rax, FAST_OUT_MARGIN
    jae .fast

.slow_token:
    mov rdi, [rsp+DD_WS]
    mov esi, DEFLATE_LITLEN_TABLEBITS
    call sl_decode
    jc .fail_eax
    test eax, DE_LIT
    jnz .slow_literal
    test eax, DE_EXC
    jnz .slow_exc
    mov r9d, eax                    ; length entry
    movzx ecx, al
    movzx edx, ah
    sub ecx, edx                    ; extra bits
    call br_get_bits
    jc .err_trunc
    shr r9d, 16
    add r9d, eax                    ; match length
    mov rdi, [rsp+DD_WS]
    add rdi, DDW_OFFSET
    mov esi, DEFLATE_OFFSET_TABLEBITS
    call sl_decode
    jc .fail_eax
    test eax, DE_EXC
    jnz .err_format
    mov r10d, eax                   ; offset entry
    movzx ecx, al
    movzx edx, ah
    sub ecx, edx
    call br_get_bits
    jc .err_trunc
    shr r10d, 16
    add r10d, eax                   ; match offset
    ; the offset must not reach before the start of the output
    mov rax, rbx
    sub rax, [rsp+DD_DSTSTART]
    cmp r10, rax
    ja .err_format
    mov rax, rbp
    sub rax, rbx
    cmp r9, rax
    ja .err_overflow
    mov rdx, rbx
    sub rdx, r10
.slow_copy:
    mov al, [rdx]
    mov [rbx], al
    inc rdx
    inc rbx
    dec r9d
    jnz .slow_copy
    jmp .body
.slow_literal:
    cmp rbx, rbp
    jae .err_overflow
    shr eax, 16
    mov [rbx], al
    inc rbx
    jmp .body
.slow_exc:
    test eax, DE_EOB
    jz .err_format
    jmp .block_end

.fast:
    ; r9 = litlen table, r10 = offset table, r11 = last input cursor with
    ; 8 readable bytes, rsi = last output cursor with FAST_OUT_MARGIN room,
    ; rdi = extra_masks
    lea rdi, [extra_masks]
    mov r9, [rsp+DD_WS]
    lea r10, [r9+DDW_OFFSET]
    mov r11, [r13+DSPAN_END]
    sub r11, FAST_IN_MARGIN
    lea rsi, [rbp-FAST_OUT_MARGIN]
.fl_loop:
    cmp r12, r11
    ja .fl_exit
    cmp rbx, rsi
    ja .fl_exit
    ; branchless refill (libdeflate REFILL_BITS_BRANCHLESS): or in the next
    ; 8 bytes, keep the whole ones; bitsleft becomes 56 + (bitsleft & 7)
    mov rax, [r12]
    mov ecx, r15d
    shl rax, cl
    or r14, rax
    mov eax, 63
    sub eax, r15d
    shr eax, 3
    add r12, rax
    or r15d, 56
    mov eax, r14d
    and eax, (1 shl DEFLATE_LITLEN_TABLEBITS) - 1
    mov eax, [r9+rax*4]
    test eax, DE_LIT
    jz .fl_nonlit
    movzx ecx, al
    shr r14, cl
    sub r15d, ecx
    shr eax, 16
    mov [rbx], al
    inc rbx
    ; a main-table literal used at most 11 of the >= 56 bits: a second
    ; main-table literal decodes without a refill
    mov eax, r14d
    and eax, (1 shl DEFLATE_LITLEN_TABLEBITS) - 1
    mov eax, [r9+rax*4]
    test eax, DE_LIT
    jz .fl_loop
    movzx ecx, al
    shr r14, cl
    sub r15d, ecx
    shr eax, 16
    mov [rbx], al
    inc rbx
    jmp .fl_loop
.fl_nonlit:
    test eax, DE_EXC
    jnz .fl_exc
.fl_length:
    ; eax = length entry: base, codeword length (ah) and total bits (al)
    mov rdx, r14
    movzx ecx, ah
    shr rdx, cl                     ; extra bits at bit 0
    movzx ecx, al
    shr r14, cl
    sub r15d, ecx
    sub cl, ah                      ; extra bit count
    and edx, [rdi+rcx*4]
    shr eax, 16
    add edx, eax                    ; edx = match length
    mov eax, r14d
    and eax, (1 shl DEFLATE_OFFSET_TABLEBITS) - 1
    mov eax, [r10+rax*4]
    test eax, DE_EXC
    jnz .fl_off_exc
.fl_offset:
    mov r8, r14
    movzx ecx, ah
    shr r8, cl
    movzx ecx, al
    shr r14, cl
    sub r15d, ecx
    sub cl, ah
    and r8d, [rdi+rcx*4]
    shr eax, 16
    add eax, r8d                    ; eax = match offset
    mov rcx, rbx
    sub rcx, [rsp+DD_DSTSTART]
    cmp rax, rcx
    ja .fl_bad
    mov rcx, rbx
    sub rcx, rax                    ; match source
    lea r8, [rbx+rdx]               ; match end
    cmp eax, 16
    jb .fl_copy_short
.fl_copy16:
    movdqu xmm0, [rcx]
    movdqu [rbx], xmm0
    add rcx, 16
    add rbx, 16
    cmp rbx, r8
    jb .fl_copy16
    mov rbx, r8
    jmp .fl_loop
.fl_copy_short:
    cmp eax, 8
    jb .fl_copy_tiny
.fl_copy8:
    mov rax, [rcx]
    mov [rbx], rax
    add rcx, 8
    add rbx, 8
    cmp rbx, r8
    jb .fl_copy8
    mov rbx, r8
    jmp .fl_loop
.fl_copy_tiny:
    cmp eax, 1
    jne .fl_copy_bytes
    ; offset 1: a run of the previous byte
    movzx eax, byte [rcx]
    mov rdx, 0x0101010101010101
    imul rax, rdx
.fl_fill:
    mov [rbx], rax
    add rbx, 8
    cmp rbx, r8
    jb .fl_fill
    mov rbx, r8
    jmp .fl_loop
.fl_copy_bytes:
    mov al, [rcx]
    mov [rbx], al
    inc rcx
    inc rbx
    cmp rbx, r8
    jb .fl_copy_bytes
    jmp .fl_loop
.fl_exc:
    test eax, DE_SUB
    jz .fl_eob
    ; litlen subtable: consume the main bits, index with the next ones
    movzx ecx, al
    shr r14, cl
    sub r15d, ecx
    movzx ecx, ah
    and ecx, 15
    mov edx, 1
    shl edx, cl
    dec edx
    and edx, r14d
    shr eax, 16
    add eax, edx
    mov eax, [r9+rax*4]
    test eax, DE_LIT
    jnz .fl_sub_literal
    test eax, DE_EXC
    jz .fl_length
.fl_eob:
    test eax, DE_EOB
    jz .fl_bad
    movzx ecx, al
    shr r14, cl
    sub r15d, ecx
    call fl_unload
    jmp .block_end
.fl_sub_literal:
    movzx ecx, al
    shr r14, cl
    sub r15d, ecx
    shr eax, 16
    mov [rbx], al
    inc rbx
    jmp .fl_loop
.fl_off_exc:
    test eax, DE_SUB
    jz .fl_bad
    movzx ecx, al
    shr r14, cl
    sub r15d, ecx
    movzx ecx, ah
    and ecx, 15
    mov r8d, 1
    shl r8d, cl
    dec r8d
    and r8d, r14d
    shr eax, 16
    add eax, r8d
    mov eax, [r10+rax*4]
    test eax, DE_EXC
    jz .fl_offset
.fl_bad:
    call fl_unload
    jmp .err_format
.fl_exit:
    call fl_unload
    jmp .slow_token

.stored:
    call br_align
    mov ecx, 16
    call br_get_bits
    jc .err_trunc
    mov [rsp+DD_TMP], eax
    mov ecx, 16
    call br_get_bits
    jc .err_trunc
    mov edx, [rsp+DD_TMP]
    xor edx, eax
    cmp edx, 0xFFFF
    jne .err_format
    mov ecx, [rsp+DD_TMP]
    mov rax, rbp
    sub rax, rbx
    cmp rcx, rax
    ja .err_overflow
    ; r15d is 0 here (aligned, then two whole 16-bit reads): copy the LEN
    ; bytes straight from the spans.
.copy_stored:
    mov ecx, [rsp+DD_TMP]
    test ecx, ecx
    jz .block_end
    mov rax, [r13+DSPAN_END]
    sub rax, r12
    jz .stored_next
    cmp rcx, rax
    cmova rcx, rax
    sub [rsp+DD_TMP], ecx
    mov rsi, r12
    mov rdi, rbx
    rep movsb
    mov r12, rsi
    mov rbx, rdi
    jmp .copy_stored
.stored_next:
    call br_next_span
    jc .err_trunc
    jmp .copy_stored

.block_end:
    cmp dword [rsp+DD_BFINAL], 0
    jne .final_block
    cmp dword [rsp+DD_SEGMENT], 0
    je .block_loop
    test r15d, r15d
    jnz .block_loop
.segment_end:
    ; a segment ends where its input does, on this byte boundary
    cmp r12, [r13+DSPAN_END]
    jb .block_loop
    call br_next_span
    jc .done
    jmp .segment_end
.final_block:
    cmp dword [rsp+DD_SEGMENT], 0
    jne .err_format

.done:
    mov rax, [rsp+DD_OUTLEN]
    mov rcx, rbx
    sub rcx, [rsp+DD_DSTSTART]
    mov [rax], rcx
    xor eax, eax
    jmp .exit
.arg_bad:
    mov eax, CODEC_EINVAL
    jmp .exit
.err_trunc:
    mov eax, CODEC_ETRUNC
    jmp .exit
.err_format:
    mov eax, CODEC_EFORMAT
    jmp .exit
.err_huff:
    mov eax, CODEC_EHUFF
    jmp .exit
.err_overflow:
    mov eax, CODEC_EOVERFLOW
    jmp .exit
.fail_eax:
    ; sl_decode placed CODEC_ETRUNC in eax
.exit:
    mov [r13+DSPAN_PTR], r12
    add rsp, DD_LOCAL
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; fl_unload: return the fast loop's unconsumed whole bytes to the span and
; clear the bits above r15d, restoring the byte-wise reader's invariants.
; The fast loop is entered with fewer than 8 buffered bits and refills only
; from the current span, so every whole buffered byte came from that span.
fl_unload:
    mov ecx, r15d
    shr ecx, 3
    sub r12, rcx
    and r15d, 7
    mov ecx, r15d
    mov edx, 1
    shl edx, cl
    dec edx
    and r14, rdx
    ret

; --------------------------------------------------------------------------
; DEFLATE encoder: stored blocks and one fixed-Huffman LZ77 block.
; --------------------------------------------------------------------------
; Bit writer state: r12=out cursor, r13=out end, r14=bit buffer, r15d=bits.
; eax = value, ecx = count -> CF set if the output budget is exhausted.
bw_put_bits:
    mov r8d, ecx
    mov ecx, r15d
    shl rax, cl
    or r14, rax
    add r15d, r8d
.flush:
    cmp r15d, 8
    jb .done
    cmp r12, r13
    jae .overflow
    mov [r12], r14b
    inc r12
    shr r14, 8
    sub r15d, 8
    jmp .flush
.done:
    clc
    ret
.overflow:
    stc
    ret

; Flush a partial byte (zero padded) and reset the bit buffer.
bw_finish:
    test r15d, r15d
    jz .ok
    cmp r12, r13
    jae .overflow
    mov [r12], r14b
    inc r12
    xor r14d, r14d
    xor r15d, r15d
.ok:
    clc
    ret
.overflow:
    stc
    ret

; eax = value, ecx = bit count -> eax = bit-reversed value.
rev_bits:
    xor edx, edx
.loop:
    shr eax, 1
    rcl edx, 1
    dec ecx
    jnz .loop
    mov eax, edx
    ret

; eax = symbol -> emit its fixed literal/length code.
enc_emit_lit:
    cmp eax, 143
    jbe .c8lo
    cmp eax, 255
    jbe .c9
    cmp eax, 279
    jbe .c7
    sub eax, 280
    add eax, 0xC0
    mov ecx, 8
    jmp .go
.c8lo:
    add eax, 0x30
    mov ecx, 8
    jmp .go
.c9:
    sub eax, 144
    add eax, 0x190
    mov ecx, 9
    jmp .go
.c7:
    sub eax, 256
    mov ecx, 7
.go:
    mov r8d, ecx
    call rev_bits
    mov ecx, r8d
    jmp bw_put_bits

; eax = distance symbol (0..29) -> emit its fixed 5-bit code.
enc_emit_dist:
    mov ecx, 5
    mov r8d, ecx
    call rev_bits
    mov ecx, r8d
    jmp bw_put_bits

; rdi = position -> eax = 12-bit hash of the next three bytes.
enc_hash_at:
    movzx eax, word [rdi]
    movzx edx, byte [rdi+2]
    shl edx, 16
    or eax, edx
    imul eax, eax, 0x9E3779B1
    shr eax, 20
    and eax, DEFLATE_HASH_MASK
    ret

; rdi = position, esi = hash, rdx = workspace -> insert into the hash chain.
enc_insert:
    mov rcx, [rdx+rsi*8]
    xor r8d, r8d
    cmp rcx, -1
    je .store
    mov r8, rdi
    sub r8, rcx
    cmp r8, DEFLATE_WINDOW
    jbe .store
    xor r8d, r8d
.store:
    mov [rdx+rsi*8], rdi
    mov eax, edi
    and eax, DEFLATE_WINDOW_MASK
    add rdx, DEFLATE_HASH_BYTES
    mov [rdx+rax*2], r8w
    ret

; enc_prime(rdi=workspace hash/chain tables, rsi=src, rdx=dictionary bytes,
; rcx=src end): inserts every dictionary position before src (each followed
; by at least DEFLATE_MIN_MATCH bytes) so matches may reach back into the
; preceding data, as zlib's deflateSetDictionary and pigz's chunk priming
; do.  Clobbers the caller-saved registers.
enc_prime:
    push rbx
    push rbp
    push r12
    push r13
    sub rsp, 8
    mov rbp, rdi
    mov rbx, rsi
    sub rbx, rdx                    ; first dictionary position
    mov r12, rsi
    mov r13, rcx
.loop:
    cmp rbx, r12
    jae .done
    mov rax, r13
    sub rax, rbx
    cmp rax, DEFLATE_MIN_MATCH
    jb .done
    mov rdi, rbx
    call enc_hash_at
    mov esi, eax
    mov rdi, rbx
    mov rdx, rbp
    call enc_insert
    inc rbx
    jmp .loop
.done:
    add rsp, 8
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; enc_sync_flush: bit writer state live -> an empty non-final stored block
; (RFC 1951 3.2.4; zlib Z_SYNC_FLUSH): 3 header bits, padding to the byte,
; then LEN 0 and NLEN 0xFFFF.  The output ends byte-aligned at a block
; boundary.  CF set if the output budget is exhausted.
enc_sync_flush:
    xor eax, eax
    mov ecx, 3
    call bw_put_bits
    jc .overflow
    call bw_finish
    jc .overflow
    mov rax, r13
    sub rax, r12
    cmp rax, 4
    jb .overflow
    mov dword [r12], 0xFFFF0000
    add r12, 4
    clc
    ret
.overflow:
    stc
    ret

; enc_end: after the last block's end -> pad the final block to a byte, or
; append the sync flush after a non-final one.  r10 = mode.  CF on overflow.
enc_end:
    bt r10, DEFLATE_LAST_BIT
    jnc enc_sync_flush
    jmp bw_finish

; eax = match length (3..258), edx = distance (1..32768) -> emit codes.
; Preserves r9, r10, r11.
enc_emit_match:
    mov r9d, eax
    mov r10d, edx
    xor ecx, ecx
.find_len:
    lea rdx, [len_base]
    movzx eax, word [rdx+rcx*2]
    cmp r9d, eax
    jb .bad
    cmp ecx, 28
    jae .len_found
    movzx eax, word [rdx+rcx*2+2]
    cmp r9d, eax
    jb .len_found
    inc ecx
    jmp .find_len
.len_found:
    mov r11d, ecx
    mov eax, 257
    add eax, ecx
    call enc_emit_lit
    jc .bad
    lea rdx, [len_base]
    movzx eax, word [rdx+r11*2]
    mov ecx, r9d
    sub ecx, eax                    ; extra value
    lea rdx, [len_ebits]
    movzx eax, byte [rdx+r11]
    test eax, eax
    jz .len_noextra
    mov edx, ecx
    mov ecx, eax
    mov eax, edx
    call bw_put_bits
    jc .bad
.len_noextra:
    mov eax, r10d
    xor ecx, ecx
.find_dist:
    lea rdx, [dist_base]
    movzx esi, word [rdx+rcx*2]
    cmp eax, esi
    jb .bad
    cmp ecx, 29
    jae .dist_found
    movzx esi, word [rdx+rcx*2+2]
    cmp eax, esi
    jb .dist_found
    inc ecx
    jmp .find_dist
.dist_found:
    mov r11d, ecx
    mov eax, ecx
    call enc_emit_dist
    jc .bad
    lea rdx, [dist_base]
    movzx esi, word [rdx+r11*2]
    mov ecx, r10d
    sub ecx, esi
    lea rdx, [dist_ebits]
    movzx eax, byte [rdx+r11]
    test eax, eax
    jz .dist_noextra
    mov edx, ecx
    mov ecx, eax
    mov eax, edx
    call bw_put_bits
    jc .bad
.dist_noextra:
    clc
    ret
.bad:
    stc
    ret

EE_SRCSTART  = 0
EE_SRCEND    = 8
EE_DSTSTART  = 16
EE_OUTLEN    = 24
EE_SRCLEN    = 32
EE_BESTLEN   = 40
EE_BESTDIST  = 44
EE_HASH      = 48
EE_LIMIT     = 52
EE_CHAIN     = 56
EE_CAND      = 64
EE_DIST      = 72
EE_WS        = 88
EE_MODE      = 96
EE_LOCAL     = 112

; deflate_encode_fixed(src, src_len, dst, dst_cap, &out_len, workspace)
; Fixed-Huffman/stored encoder. Public for callers that must select this block
; form explicitly; deflate_encode uses it as the size fallback.
; enc_fixed: the same with r10 = mode (dictionary bytes | DEFLATE_LAST).
deflate_encode_fixed:
    mov r10, DEFLATE_LAST
enc_fixed:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, EE_LOCAL

    test r9, r9
    jz .arg_bad
    mov [rsp+EE_WS], r9
    mov [rsp+EE_MODE], r10
    mov [rsp+EE_SRCSTART], rdi
    mov [rsp+EE_SRCLEN], rsi
    lea rbp, [rdi+rsi]
    cmp rbp, rdi
    jb .arg_bad
    mov [rsp+EE_SRCEND], rbp
    mov [rsp+EE_DSTSTART], rdx
    lea r13, [rdx+rcx]
    cmp r13, rdx
    jb .arg_bad
    test r8, r8
    jz .arg_bad
    mov [rsp+EE_OUTLEN], r8

    ; ---- fixed-Huffman attempt ----
    mov r12, [rsp+EE_DSTSTART]
    xor r14d, r14d
    xor r15d, r15d
    mov rdi, [rsp+EE_WS]
    mov rax, -1
    mov ecx, DEFLATE_HASH_SIZE
.clear_hash:
    mov [rdi], rax
    add rdi, 8
    dec ecx
    jnz .clear_hash
    mov rdi, [rsp+EE_WS]
    mov rsi, [rsp+EE_SRCSTART]
    mov edx, [rsp+EE_MODE]          ; dictionary bytes
    mov rcx, [rsp+EE_SRCEND]
    call enc_prime

    mov rax, [rsp+EE_MODE]
    shr rax, DEFLATE_LAST_BIT       ; BFINAL
    mov ecx, 1
    call bw_put_bits
    jc .try_stored
    mov eax, 1
    mov ecx, 2
    call bw_put_bits
    jc .try_stored

    mov rbx, [rsp+EE_SRCSTART]
.lz_loop:
    cmp rbx, [rsp+EE_SRCEND]
    jae .lz_done
    mov rax, [rsp+EE_SRCEND]
    sub rax, rbx
    mov edx, DEFLATE_MAX_MATCH
    cmp rax, rdx
    cmovb rdx, rax
    mov [rsp+EE_LIMIT], edx
    cmp rax, DEFLATE_MIN_MATCH
    jb .emit_literal

    mov rdi, rbx
    call enc_hash_at
    mov [rsp+EE_HASH], eax
    mov dword [rsp+EE_BESTLEN], 0
    mov dword [rsp+EE_BESTDIST], 0

    mov rdi, [rsp+EE_WS]
    mov ecx, eax
    mov r11, [rdi+rcx*8]
    cmp r11, -1
    je .insert_current
    mov rax, rbx
    sub rax, r11
    test rax, rax
    jz .insert_current
    cmp rax, DEFLATE_WINDOW
    ja .insert_current
    mov [rsp+EE_DIST], rax
    mov [rsp+EE_CAND], r11
    mov dword [rsp+EE_CHAIN], DEFLATE_MAX_CHAIN
.chain_loop:
    mov rdi, [rsp+EE_CAND]
    mov rsi, rbx
    mov ecx, [rsp+EE_LIMIT]
    xor eax, eax
.cmp_loop:
    cmp eax, ecx
    jae .cmp_done
    mov dl, [rdi+rax]
    cmp dl, [rsi+rax]
    jne .cmp_done
    inc eax
    jmp .cmp_loop
.cmp_done:
    cmp eax, [rsp+EE_BESTLEN]
    jbe .no_better
    mov [rsp+EE_BESTLEN], eax
    mov rdx, [rsp+EE_DIST]
    mov [rsp+EE_BESTDIST], edx
    cmp eax, [rsp+EE_LIMIT]
    jae .chain_done
.no_better:
    mov rax, [rsp+EE_CAND]
    and eax, DEFLATE_WINDOW_MASK
    mov rdx, [rsp+EE_WS]
    add rdx, DEFLATE_HASH_BYTES
    movzx eax, word [rdx+rax*2]
    test eax, eax
    jz .chain_done
    add [rsp+EE_DIST], rax
    mov rdx, [rsp+EE_DIST]
    cmp rdx, DEFLATE_WINDOW
    ja .chain_done
    mov rax, rbx
    sub rax, rdx
    mov [rsp+EE_CAND], rax
    dec dword [rsp+EE_CHAIN]
    jnz .chain_loop
.chain_done:
    cmp dword [rsp+EE_BESTLEN], DEFLATE_MIN_MATCH
    jb .insert_current

    ; current position is always inserted before the match is emitted
    mov rdi, rbx
    mov esi, [rsp+EE_HASH]
    mov rdx, [rsp+EE_WS]
    call enc_insert
    mov eax, [rsp+EE_BESTLEN]
    mov edx, [rsp+EE_BESTDIST]
    call enc_emit_match
    jc .try_stored

    ; insert every skipped position so later matches can find them
    mov r9, rbx
    mov r10d, [rsp+EE_BESTLEN]
    dec r10d
.insert_more:
    test r10d, r10d
    jz .advance_match
    inc r9
    mov rax, [rsp+EE_SRCEND]
    sub rax, r9
    cmp rax, DEFLATE_MIN_MATCH
    jb .insert_next
    mov rdi, r9
    call enc_hash_at
    mov esi, eax
    mov rdi, r9
    mov rdx, [rsp+EE_WS]
    call enc_insert
.insert_next:
    dec r10d
    jmp .insert_more
.advance_match:
    mov eax, [rsp+EE_BESTLEN]
    add rbx, rax
    jmp .lz_loop

.insert_current:
    mov rdi, rbx
    mov esi, [rsp+EE_HASH]
    mov rdx, [rsp+EE_WS]
    call enc_insert
.emit_literal:
    movzx eax, byte [rbx]
    call enc_emit_lit
    jc .try_stored
    inc rbx
    jmp .lz_loop

.lz_done:
    mov eax, 256
    call enc_emit_lit
    jc .try_stored
    mov r10, [rsp+EE_MODE]
    call enc_end
    jc .try_stored

    ; choose fixed only when it is no larger than the stored representation
    mov rax, r12
    sub rax, [rsp+EE_DSTSTART]
    mov [rsp+EE_DIST], rax          ; reuse as fixed size
    mov rcx, [rsp+EE_SRCLEN]
    test rcx, rcx
    jnz .stored_size_calc
    mov rax, 5                      ; one empty stored block
    jmp .stored_size_ready
.stored_size_calc:
    mov rax, rcx
    add rax, DEFLATE_STORED_MAX-1
    jc .try_stored
    xor edx, edx
    mov r11d, DEFLATE_STORED_MAX
    div r11
    imul rax, 5
    jc .try_stored
    add rax, rcx
    jc .try_stored
.stored_size_ready:
    cmp [rsp+EE_DIST], rax
    jbe .fixed_success
    ; stored would be smaller, but keep the fixed output when the caller's
    ; buffer is too small for the stored representation.
    mov rcx, r13
    sub rcx, [rsp+EE_DSTSTART]
    cmp rax, rcx
    ja .fixed_success
    jmp .try_stored
.fixed_success:
    mov rax, [rsp+EE_OUTLEN]
    mov rcx, [rsp+EE_DIST]
    mov [rax], rcx
    xor eax, eax
    jmp .exit

    ; ---- stored-block fallback ----
.try_stored:
    mov r12, [rsp+EE_DSTSTART]
    xor r14d, r14d
    xor r15d, r15d
    mov rbx, [rsp+EE_SRCSTART]
    mov r9, [rsp+EE_SRCLEN]
    test r9, r9
    jnz .st_loop
    ; empty input: one empty stored block, the sync flush itself when the
    ; chunk is not the last
    mov rax, [rsp+EE_MODE]
    shr rax, DEFLATE_LAST_BIT
    mov ecx, 1
    call bw_put_bits
    jc .overflow
    xor eax, eax
    mov ecx, 2
    call bw_put_bits
    jc .overflow
    call bw_finish
    jc .overflow
    mov rax, r13
    sub rax, r12
    cmp rax, 4
    jb .overflow
    mov word [r12], 0
    mov word [r12+2], 0xFFFF
    add r12, 4
    jmp .st_done
.st_loop:
    mov r10, r9
    cmp r10, DEFLATE_STORED_MAX
    jbe .st_chunk
    mov r10d, DEFLATE_STORED_MAX
.st_chunk:
    xor eax, eax
    cmp r10, r9
    jne .st_not_final
    mov rax, [rsp+EE_MODE]
    shr rax, DEFLATE_LAST_BIT       ; BFINAL on the last piece of the last chunk
.st_not_final:
    mov ecx, 1
    call bw_put_bits
    jc .overflow
    xor eax, eax
    mov ecx, 2
    call bw_put_bits
    jc .overflow
    call bw_finish
    jc .overflow
    mov rax, r13
    sub rax, r12
    mov rdx, r10
    add rdx, 4
    jc .overflow
    cmp rax, rdx
    jb .overflow
    mov eax, r10d
    mov [r12], ax
    not eax
    mov [r12+2], ax
    add r12, 4
    mov rcx, r10
.st_copy:
    mov al, [rbx]
    mov [r12], al
    inc rbx
    inc r12
    dec rcx
    jnz .st_copy
    sub r9, r10
    jnz .st_loop
    bt qword [rsp+EE_MODE], DEFLATE_LAST_BIT
    jc .st_done
    call enc_sync_flush
    jc .overflow
.st_done:
    mov rax, [rsp+EE_OUTLEN]
    mov rcx, r12
    sub rcx, [rsp+EE_DSTSTART]
    mov [rax], rcx
    xor eax, eax
    jmp .exit
.arg_bad:
    mov eax, CODEC_EINVAL
    jmp .exit
.overflow:
    mov eax, CODEC_EOVERFLOW
.exit:
    add rsp, EE_LOCAL
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; --------------------------------------------------------------------------
; Dynamic-Huffman DEFLATE encoder (one final block, raw code lengths).
;
; deflate_encode_dynamic(src, src_len, dst, dst_cap, &out_len, workspace)
; r9 must hold DEFLATE_DYNAMIC_WORKSPACE bytes. The function runs the same
; greedy LZ77 search twice: once for literal/length and distance frequencies,
; then once to emit the chosen trees. It falls back to deflate_encode when a
; code length exceeds DEFLATE_MAX_BITS or the code-length alphabet exceeds
; seven bits.
; --------------------------------------------------------------------------
DYN_SRCSTART=0
DYN_SRCEND=8
DYN_DSTSTART=16
DYN_OUTLEN=24
DYN_SRCLEN=32
DYN_BESTLEN=40
DYN_BESTDIST=44
DYN_HASH=48
DYN_LIMIT=52
DYN_CHAIN=56
DYN_CAND=64
DYN_DIST=72
DYN_WS=80
DYN_LITFREQ=88
DYN_DISTFREQ=96
DYN_LITLEN=104
DYN_DISTLEN=112
DYN_CLFREQ=120
DYN_CLLEN=128
DYN_WEIGHTS=136
DYN_PARENTS=144
DYN_LITCODES=152
DYN_DISTCODES=160
DYN_CLCODES=168
DYN_IDX=176
DYN_DSTCAP=184
DYN_SYM=192
DYN_EXTRA=200
DYN_FIXEDBITS=208
DYN_MODE=216
DYN_LOCAL=232

; enc_dynamic: the same with r10 = mode (dictionary bytes | DEFLATE_LAST).
deflate_encode_dynamic:
    mov r10, DEFLATE_LAST
enc_dynamic:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, DYN_LOCAL
    test r9, r9
    jz .arg_bad
    mov [rsp+DYN_WS], r9
    mov [rsp+DYN_MODE], r10
    mov [rsp+DYN_SRCSTART], rdi
    mov [rsp+DYN_SRCLEN], rsi
    lea rbp, [rdi+rsi]
    cmp rbp, rdi
    jb .arg_bad
    mov [rsp+DYN_SRCEND], rbp
    mov [rsp+DYN_DSTSTART], rdx
    mov [rsp+DYN_DSTCAP], rcx
    lea r13, [rdx+rcx]
    cmp r13, rdx
    jb .arg_bad
    test r8, r8
    jz .arg_bad
    mov [rsp+DYN_OUTLEN], r8
    ; Workspace subarray pointers.
    mov rax, [rsp+DYN_WS]
    lea rcx, [rax+DEFLATE_DYN_LITFREQ]
    mov [rsp+DYN_LITFREQ], rcx
    lea rcx, [rax+DEFLATE_DYN_DISTFREQ]
    mov [rsp+DYN_DISTFREQ], rcx
    lea rcx, [rax+DEFLATE_DYN_LITLEN]
    mov [rsp+DYN_LITLEN], rcx
    lea rcx, [rax+DEFLATE_DYN_DISTLEN]
    mov [rsp+DYN_DISTLEN], rcx
    lea rcx, [rax+DEFLATE_DYN_CLFREQ]
    mov [rsp+DYN_CLFREQ], rcx
    lea rcx, [rax+DEFLATE_DYN_CLLEN]
    mov [rsp+DYN_CLLEN], rcx
    lea rcx, [rax+DEFLATE_DYN_WEIGHTS]
    mov [rsp+DYN_WEIGHTS], rcx
    lea rcx, [rax+DEFLATE_DYN_PARENTS]
    mov [rsp+DYN_PARENTS], rcx
    lea rcx, [rax+DEFLATE_DYN_LITCODES]
    mov [rsp+DYN_LITCODES], rcx
    lea rcx, [rax+DEFLATE_DYN_DISTCODES]
    mov [rsp+DYN_DISTCODES], rcx
    lea rcx, [rax+DEFLATE_DYN_CLCODES]
    mov [rsp+DYN_CLCODES], rcx

    ; ---- frequency pass ----
    mov rdi, [rsp+DYN_LITFREQ]
    xor eax, eax
    mov ecx, 286
    rep stosq
    mov rdi, [rsp+DYN_DISTFREQ]
    xor eax, eax
    mov ecx, 30
    rep stosq
    mov qword [rsp+DYN_FIXEDBITS], 0
    mov rdi, [rsp+DYN_WS]
    mov rax, -1
    mov ecx, DEFLATE_HASH_SIZE
.dyn_clear1:
    mov [rdi], rax
    add rdi, 8
    dec ecx
    jnz .dyn_clear1
    mov rdi, [rsp+DYN_WS]
    mov rsi, [rsp+DYN_SRCSTART]
    mov edx, [rsp+DYN_MODE]         ; dictionary bytes
    mov rcx, [rsp+DYN_SRCEND]
    call enc_prime
    mov rbx, [rsp+DYN_SRCSTART]
.dyn_lz1:
    cmp rbx, [rsp+DYN_SRCEND]
    jae .dyn_freq_done
    mov rax, [rsp+DYN_SRCEND]
    sub rax, rbx
    mov edx, DEFLATE_MAX_MATCH
    cmp rax, rdx
    cmovb rdx, rax
    mov [rsp+DYN_LIMIT], edx
    cmp rax, DEFLATE_MIN_MATCH
    jb .dyn_lit1

    mov rdi, rbx
    call enc_hash_at
    mov [rsp+DYN_HASH], eax
    mov dword [rsp+DYN_BESTLEN], 0
    mov dword [rsp+DYN_BESTDIST], 0
    mov rdi, [rsp+DYN_WS]
    mov ecx, eax
    mov r11, [rdi+rcx*8]
    cmp r11, -1
    je .dyn_insert_lit
    mov rax, rbx
    sub rax, r11
    test rax, rax
    jz .dyn_insert_lit
    cmp rax, DEFLATE_WINDOW
    ja .dyn_insert_lit
    mov [rsp+DYN_DIST], rax
    mov [rsp+DYN_CAND], r11
    mov dword [rsp+DYN_CHAIN], DEFLATE_MAX_CHAIN
.dyn_chain1:
    mov rdi, [rsp+DYN_CAND]
    mov rsi, rbx
    mov ecx, [rsp+DYN_LIMIT]
    xor eax, eax
.dyn_cmp1:
    cmp eax, ecx
    jae .dyn_cmp1_done
    mov dl, [rdi+rax]
    cmp dl, [rsi+rax]
    jne .dyn_cmp1_done
    inc eax
    jmp .dyn_cmp1
.dyn_cmp1_done:
    cmp eax, [rsp+DYN_BESTLEN]
    jbe .dyn_no_better1
    mov [rsp+DYN_BESTLEN], eax
    mov rdx, [rsp+DYN_DIST]
    mov [rsp+DYN_BESTDIST], edx
    cmp eax, [rsp+DYN_LIMIT]
    jae .dyn_chain1_done
.dyn_no_better1:
    mov rax, [rsp+DYN_CAND]
    and eax, DEFLATE_WINDOW_MASK
    mov rdx, [rsp+DYN_WS]
    add rdx, DEFLATE_HASH_BYTES
    movzx eax, word [rdx+rax*2]
    test eax, eax
    jz .dyn_chain1_done
    add [rsp+DYN_DIST], rax
    mov rdx, [rsp+DYN_DIST]
    cmp rdx, DEFLATE_WINDOW
    ja .dyn_chain1_done
    mov rax, rbx
    sub rax, rdx
    mov [rsp+DYN_CAND], rax
    dec dword [rsp+DYN_CHAIN]
    jnz .dyn_chain1
.dyn_chain1_done:
    cmp dword [rsp+DYN_BESTLEN], DEFLATE_MIN_MATCH
    jb .dyn_insert_lit

    ; Insert current, count the match, then insert the skipped positions.
    mov rdi, rbx
    mov esi, [rsp+DYN_HASH]
    mov rdx, [rsp+DYN_WS]
    call enc_insert
    mov r9d, [rsp+DYN_BESTLEN]
    xor ecx, ecx
.dyn_len_sym1:
    lea rdx, [len_base]
    movzx eax, word [rdx+rcx*2]
    cmp r9d, eax
    jb .overflow
    cmp ecx, 28
    jae .dyn_len_sym1_done
    movzx eax, word [rdx+rcx*2+2]
    cmp r9d, eax
    jb .dyn_len_sym1_done
    inc ecx
    jmp .dyn_len_sym1
.dyn_len_sym1_done:
    lea rdx, [len_ebits]
    movzx eax, byte [rdx+rcx]
    add [rsp+DYN_FIXEDBITS], rax
    mov eax, ecx
    add eax, 257
    cmp eax, 279
    ja .dyn_len1_high
    add qword [rsp+DYN_FIXEDBITS], 7
    jmp .dyn_len1_cost_done
.dyn_len1_high:
    add qword [rsp+DYN_FIXEDBITS], 8
.dyn_len1_cost_done:
    add ecx, 257
    mov rdx, [rsp+DYN_LITFREQ]
    inc qword [rdx+rcx*8]
    mov eax, [rsp+DYN_BESTDIST]
    xor ecx, ecx
.dyn_dist_sym1:
    lea rdx, [dist_base]
    movzx esi, word [rdx+rcx*2]
    cmp eax, esi
    jb .overflow
    cmp ecx, 29
    jae .dyn_dist_sym1_done
    movzx esi, word [rdx+rcx*2+2]
    cmp eax, esi
    jb .dyn_dist_sym1_done
    inc ecx
    jmp .dyn_dist_sym1
.dyn_dist_sym1_done:
    add qword [rsp+DYN_FIXEDBITS], 5
    lea rdx, [dist_ebits]
    movzx eax, byte [rdx+rcx]
    add [rsp+DYN_FIXEDBITS], rax
    mov rdx, [rsp+DYN_DISTFREQ]
    inc qword [rdx+rcx*8]
.dyn_skip1:
    mov r9, rbx
    mov r10d, [rsp+DYN_BESTLEN]
    dec r10d
.dyn_skip1_loop:
    test r10d, r10d
    jz .dyn_advance1
    inc r9
    mov rax, [rsp+DYN_SRCEND]
    sub rax, r9
    cmp rax, DEFLATE_MIN_MATCH
    jb .dyn_skip1_next
    mov rdi, r9
    call enc_hash_at
    mov esi, eax
    mov rdi, r9
    mov rdx, [rsp+DYN_WS]
    call enc_insert
.dyn_skip1_next:
    dec r10d
    jmp .dyn_skip1_loop
.dyn_advance1:
    mov eax, [rsp+DYN_BESTLEN]
    add rbx, rax
    jmp .dyn_lz1

.dyn_insert_lit:
    mov rdi, rbx
    mov esi, [rsp+DYN_HASH]
    mov rdx, [rsp+DYN_WS]
    call enc_insert
.dyn_lit1:
    movzx eax, byte [rbx]
    mov rdx, [rsp+DYN_LITFREQ]
    inc qword [rdx+rax*8]
    cmp eax, 143
    ja .dyn_lit1_high
    add qword [rsp+DYN_FIXEDBITS], 8
    jmp .dyn_lit1_done
.dyn_lit1_high:
    add qword [rsp+DYN_FIXEDBITS], 9
.dyn_lit1_done:
    inc rbx
    jmp .dyn_lz1
.dyn_freq_done:
    mov rdx, [rsp+DYN_LITFREQ]
    inc qword [rdx+256*8]
    add qword [rsp+DYN_FIXEDBITS], 10   ; 3 header bits + 7-bit end code
    mov rax, [rsp+DYN_WS]
    mov rdx, [rsp+DYN_FIXEDBITS]
    mov [rax+DEFLATE_DYN_FIXEDBITS], rdx

    ; ---- build literal/length tree ----
    mov rdi, [rsp+DYN_LITFREQ]
    mov esi, 286
    mov rdx, [rsp+DYN_LITLEN]
    mov ecx, DEFLATE_MAX_BITS
    mov r8, [rsp+DYN_WEIGHTS]
    mov r9, [rsp+DYN_PARENTS]
    call huffman_lengths_from_freq_u64
    test eax, eax
    jnz .fallback
    mov rdi, [rsp+DYN_LITLEN]
    mov esi, 286
    mov rdx, [rsp+DYN_LITCODES]
    mov ecx, DEFLATE_MAX_BITS
    call huffman_codes_from_lengths
    test eax, eax
    jnz .fallback
    ; ---- build distance tree, or an all-zero tree when no match occurs ----
    mov rdi, [rsp+DYN_DISTFREQ]
    xor eax, eax
    mov ecx, 30
.dyn_dist_sum:
    add rax, [rdi]
    add rdi, 8
    dec ecx
    jnz .dyn_dist_sum
    test rax, rax
    jz .dyn_dist_zero
    mov rdi, [rsp+DYN_DISTFREQ]
    mov esi, 30
    mov rdx, [rsp+DYN_DISTLEN]
    mov ecx, DEFLATE_MAX_BITS
    mov r8, [rsp+DYN_WEIGHTS]
    mov r9, [rsp+DYN_PARENTS]
    call huffman_lengths_from_freq_u64
    test eax, eax
    jnz .fallback
    mov rdi, [rsp+DYN_DISTLEN]
    mov esi, 30
    mov rdx, [rsp+DYN_DISTCODES]
    mov ecx, DEFLATE_MAX_BITS
    call huffman_codes_from_lengths
    test eax, eax
    jnz .fallback
    jmp .dyn_cl_freq
.dyn_dist_zero:
    mov rdi, [rsp+DYN_DISTLEN]
    xor eax, eax
    mov ecx, 30
    rep stosb
    mov rdi, [rsp+DYN_DISTCODES]
    xor eax, eax
    mov ecx, 30
    rep stosd
.dyn_cl_freq:
    mov rdi, [rsp+DYN_CLFREQ]
    xor eax, eax
    mov ecx, 19
    rep stosq
    xor r8d, r8d
    mov rsi, [rsp+DYN_LITLEN]
.dyn_cl_lit:
    cmp r8, 286
    jae .dyn_cl_dist_begin
    movzx eax, byte [rsi+r8]
    mov rdi, [rsp+DYN_CLFREQ]
    inc qword [rdi+rax*8]
    inc r8
    jmp .dyn_cl_lit
.dyn_cl_dist_begin:
    xor r8d, r8d
    mov rsi, [rsp+DYN_DISTLEN]
.dyn_cl_dist:
    cmp r8, 30
    jae .dyn_cl_build
    movzx eax, byte [rsi+r8]
    mov rdi, [rsp+DYN_CLFREQ]
    inc qword [rdi+rax*8]
    inc r8
    jmp .dyn_cl_dist
.dyn_cl_build:
    mov rdi, [rsp+DYN_CLFREQ]
    mov esi, 19
    mov rdx, [rsp+DYN_CLLEN]
    mov ecx, 7
    mov r8, [rsp+DYN_WEIGHTS]
    mov r9, [rsp+DYN_PARENTS]
    call huffman_lengths_from_freq_u64
    test eax, eax
    jnz .fallback
    mov rdi, [rsp+DYN_CLLEN]
    mov esi, 19
    mov rdx, [rsp+DYN_CLCODES]
    mov ecx, 7
    call huffman_codes_from_lengths
    test eax, eax
    jnz .fallback

    ; ---- dynamic block header ----
    mov r12, [rsp+DYN_DSTSTART]
    xor r14d, r14d
    xor r15d, r15d
    mov rax, [rsp+DYN_MODE]
    shr rax, DEFLATE_LAST_BIT       ; BFINAL
    mov ecx, 1
    call bw_put_bits
    jc .overflow
    mov eax, 2
    mov ecx, 2
    call bw_put_bits
    jc .overflow
    mov eax, 29                    ; HLIT - 257
    mov ecx, 5
    call bw_put_bits
    jc .overflow
    mov eax, 29                    ; HDIST - 1
    mov ecx, 5
    call bw_put_bits
    jc .overflow
    mov eax, 15                    ; HCLEN - 4
    mov ecx, 4
    call bw_put_bits
    jc .overflow
    mov qword [rsp+DYN_IDX], 0
.dyn_cl_order:
    mov r8, [rsp+DYN_IDX]
    cmp r8, 19
    jae .dyn_code_lengths
    lea rdx, [cl_order]
    movzx eax, byte [rdx+r8]
    mov rdx, [rsp+DYN_CLLEN]
    movzx eax, byte [rdx+rax]
    mov ecx, 3
    call bw_put_bits
    jc .overflow
    inc qword [rsp+DYN_IDX]
    jmp .dyn_cl_order
.dyn_code_lengths:
    mov qword [rsp+DYN_IDX], 0
.dyn_cl_emit:
    mov rax, [rsp+DYN_IDX]
    cmp rax, 316
    jae .dyn_emit_tokens
    cmp rax, 286
    jae .dyn_cl_from_dist
    mov rdx, [rsp+DYN_LITLEN]
    movzx eax, byte [rdx+rax]
    jmp .dyn_cl_emit_value
.dyn_cl_from_dist:
    sub rax, 286
    mov rdx, [rsp+DYN_DISTLEN]
    movzx eax, byte [rdx+rax]
.dyn_cl_emit_value:
    mov rdx, [rsp+DYN_CLLEN]
    movzx ecx, byte [rdx+rax]
    test ecx, ecx
    jz .fallback
    mov rdx, [rsp+DYN_CLCODES]
    mov eax, [rdx+rax*4]
    mov r8d, ecx
    call rev_bits
    mov ecx, r8d
    call bw_put_bits
    jc .overflow
    inc qword [rsp+DYN_IDX]
    jmp .dyn_cl_emit

    ; ---- token emission pass ----
.dyn_emit_tokens:
    mov rdi, [rsp+DYN_WS]
    mov rax, -1
    mov ecx, DEFLATE_HASH_SIZE
.dyn_clear2:
    mov [rdi], rax
    add rdi, 8
    dec ecx
    jnz .dyn_clear2
    mov rdi, [rsp+DYN_WS]
    mov rsi, [rsp+DYN_SRCSTART]
    mov edx, [rsp+DYN_MODE]
    mov rcx, [rsp+DYN_SRCEND]
    call enc_prime
    mov rbx, [rsp+DYN_SRCSTART]
.dyn_lz2:
    cmp rbx, [rsp+DYN_SRCEND]
    jae .dyn_end_token
    mov rax, [rsp+DYN_SRCEND]
    sub rax, rbx
    mov edx, DEFLATE_MAX_MATCH
    cmp rax, rdx
    cmovb rdx, rax
    mov [rsp+DYN_LIMIT], edx
    cmp rax, DEFLATE_MIN_MATCH
    jb .dyn_lit2

    mov rdi, rbx
    call enc_hash_at
    mov [rsp+DYN_HASH], eax
    mov dword [rsp+DYN_BESTLEN], 0
    mov dword [rsp+DYN_BESTDIST], 0
    mov rdi, [rsp+DYN_WS]
    mov ecx, eax
    mov r11, [rdi+rcx*8]
    cmp r11, -1
    je .dyn_insert_lit2
    mov rax, rbx
    sub rax, r11
    test rax, rax
    jz .dyn_insert_lit2
    cmp rax, DEFLATE_WINDOW
    ja .dyn_insert_lit2
    mov [rsp+DYN_DIST], rax
    mov [rsp+DYN_CAND], r11
    mov dword [rsp+DYN_CHAIN], DEFLATE_MAX_CHAIN
.dyn_chain2:
    mov rdi, [rsp+DYN_CAND]
    mov rsi, rbx
    mov ecx, [rsp+DYN_LIMIT]
    xor eax, eax
.dyn_cmp2:
    cmp eax, ecx
    jae .dyn_cmp2_done
    mov dl, [rdi+rax]
    cmp dl, [rsi+rax]
    jne .dyn_cmp2_done
    inc eax
    jmp .dyn_cmp2
.dyn_cmp2_done:
    cmp eax, [rsp+DYN_BESTLEN]
    jbe .dyn_no_better2
    mov [rsp+DYN_BESTLEN], eax
    mov rdx, [rsp+DYN_DIST]
    mov [rsp+DYN_BESTDIST], edx
    cmp eax, [rsp+DYN_LIMIT]
    jae .dyn_chain2_done
.dyn_no_better2:
    mov rax, [rsp+DYN_CAND]
    and eax, DEFLATE_WINDOW_MASK
    mov rdx, [rsp+DYN_WS]
    add rdx, DEFLATE_HASH_BYTES
    movzx eax, word [rdx+rax*2]
    test eax, eax
    jz .dyn_chain2_done
    add [rsp+DYN_DIST], rax
    mov rdx, [rsp+DYN_DIST]
    cmp rdx, DEFLATE_WINDOW
    ja .dyn_chain2_done
    mov rax, rbx
    sub rax, rdx
    mov [rsp+DYN_CAND], rax
    dec dword [rsp+DYN_CHAIN]
    jnz .dyn_chain2
.dyn_chain2_done:
    cmp dword [rsp+DYN_BESTLEN], DEFLATE_MIN_MATCH
    jb .dyn_insert_lit2

    mov rdi, rbx
    mov esi, [rsp+DYN_HASH]
    mov rdx, [rsp+DYN_WS]
    call enc_insert
    ; Emit the length symbol.
    mov r9d, [rsp+DYN_BESTLEN]
    xor ecx, ecx
.dyn_len_sym2:
    lea rdx, [len_base]
    movzx eax, word [rdx+rcx*2]
    cmp r9d, eax
    jb .overflow
    cmp ecx, 28
    jae .dyn_len_sym2_done
    movzx eax, word [rdx+rcx*2+2]
    cmp r9d, eax
    jb .dyn_len_sym2_done
    inc ecx
    jmp .dyn_len_sym2
.dyn_len_sym2_done:
    mov [rsp+DYN_SYM], rcx
    lea rdx, [len_base]
    movzx eax, word [rdx+rcx*2]
    mov r10d, r9d
    sub r10d, eax
    mov [rsp+DYN_EXTRA], r10
    mov eax, ecx
    add eax, 257
    mov rdx, [rsp+DYN_LITLEN]
    movzx ecx, byte [rdx+rax]
    test ecx, ecx
    jz .fallback
    mov rdx, [rsp+DYN_LITCODES]
    mov eax, [rdx+rax*4]
    mov r8d, ecx
    call rev_bits
    mov ecx, r8d
    call bw_put_bits
    jc .overflow
    lea rdx, [len_ebits]
    mov rcx, [rsp+DYN_SYM]
    movzx ecx, byte [rdx+rcx]
    test ecx, ecx
    jz .dyn_dist_emit
    mov eax, [rsp+DYN_EXTRA]
    call bw_put_bits
    jc .overflow
.dyn_dist_emit:
    mov eax, [rsp+DYN_BESTDIST]
    xor ecx, ecx
.dyn_dist_sym2:
    lea rdx, [dist_base]
    movzx esi, word [rdx+rcx*2]
    cmp eax, esi
    jb .overflow
    cmp ecx, 29
    jae .dyn_dist_sym2_done
    movzx esi, word [rdx+rcx*2+2]
    cmp eax, esi
    jb .dyn_dist_sym2_done
    inc ecx
    jmp .dyn_dist_sym2
.dyn_dist_sym2_done:
    mov [rsp+DYN_SYM], rcx
    mov rdx, [rsp+DYN_DISTLEN]
    movzx ecx, byte [rdx+rcx]
    test ecx, ecx
    jz .fallback
    mov rdx, [rsp+DYN_DISTCODES]
    mov rax, [rsp+DYN_SYM]
    mov eax, [rdx+rax*4]
    mov r8d, ecx
    call rev_bits
    mov ecx, r8d
    call bw_put_bits
    jc .overflow
    lea rdx, [dist_base]
    mov rcx, [rsp+DYN_SYM]
    movzx eax, word [rdx+rcx*2]
    mov r10d, [rsp+DYN_BESTDIST]
    sub r10d, eax
    mov [rsp+DYN_EXTRA], r10
    lea rdx, [dist_ebits]
    movzx ecx, byte [rdx+rcx]
    test ecx, ecx
    jz .dyn_skip2
    mov eax, [rsp+DYN_EXTRA]
    call bw_put_bits
    jc .overflow
.dyn_skip2:
    mov r9, rbx
    mov r10d, [rsp+DYN_BESTLEN]
    dec r10d
.dyn_skip2_loop:
    test r10d, r10d
    jz .dyn_advance2
    inc r9
    mov rax, [rsp+DYN_SRCEND]
    sub rax, r9
    cmp rax, DEFLATE_MIN_MATCH
    jb .dyn_skip2_next
    mov rdi, r9
    call enc_hash_at
    mov esi, eax
    mov rdi, r9
    mov rdx, [rsp+DYN_WS]
    call enc_insert
.dyn_skip2_next:
    dec r10d
    jmp .dyn_skip2_loop
.dyn_advance2:
    mov eax, [rsp+DYN_BESTLEN]
    add rbx, rax
    jmp .dyn_lz2

.dyn_insert_lit2:
    mov rdi, rbx
    mov esi, [rsp+DYN_HASH]
    mov rdx, [rsp+DYN_WS]
    call enc_insert
.dyn_lit2:
    movzx eax, byte [rbx]
    mov rdx, [rsp+DYN_LITLEN]
    movzx ecx, byte [rdx+rax]
    test ecx, ecx
    jz .fallback
    mov rdx, [rsp+DYN_LITCODES]
    mov eax, [rdx+rax*4]
    mov r8d, ecx
    call rev_bits
    mov ecx, r8d
    call bw_put_bits
    jc .overflow
    inc rbx
    jmp .dyn_lz2
.dyn_end_token:
    mov eax, 256
    mov rdx, [rsp+DYN_LITLEN]
    movzx ecx, byte [rdx+rax]
    test ecx, ecx
    jz .fallback
    mov rdx, [rsp+DYN_LITCODES]
    mov eax, [rdx+rax*4]
    mov r8d, ecx
    call rev_bits
    mov ecx, r8d
    call bw_put_bits
    jc .overflow
    mov r10, [rsp+DYN_MODE]
    call enc_end
    jc .overflow
    mov rax, [rsp+DYN_OUTLEN]
    mov rcx, r12
    sub rcx, [rsp+DYN_DSTSTART]
    mov [rax], rcx
    xor eax, eax
    jmp .dyn_exit

.fallback:
    mov rdi, [rsp+DYN_SRCSTART]
    mov rsi, [rsp+DYN_SRCLEN]
    mov rdx, [rsp+DYN_DSTSTART]
    mov rcx, [rsp+DYN_DSTCAP]
    mov r8, [rsp+DYN_OUTLEN]
    mov r9, [rsp+DYN_WS]
    mov r10, [rsp+DYN_MODE]
    add rsp, DYN_LOCAL
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    jmp enc_fixed
.overflow_pop:
    mov eax, CODEC_EOVERFLOW
    jmp .dyn_exit
.overflow:
    mov eax, CODEC_EOVERFLOW
    jmp .dyn_exit
.arg_bad:
    mov eax, CODEC_EINVAL
.dyn_exit:
    add rsp, DYN_LOCAL
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; deflate_encode(src, src_len, dst, dst_cap, &out_len, workspace)
; Chooses the smallest representation it can establish: the dynamic encoder
; first, then the fixed/stored encoder when the dynamic block cost estimated
; during the frequency pass is no larger, or when the dynamic block does not
; fit dst_cap. Workspace is DEFLATE_ENCODE_WORKSPACE bytes and is
; caller-owned.  The output is one final stream.
;
; deflate_encode_part(...same..., [rsp+8] mode) encodes one chunk of a
; chunked stream (pigz: Adler, "pigz" parallel gzip; zlib deflateSetDictionary
; and Z_SYNC_FLUSH): mode = dictionary bytes (0..DEFLATE_DICT, the bytes
; just before src that matches may reach) | DEFLATE_LAST for the stream's
; last chunk.  A non-last chunk ends with a sync flush; concatenating the
; chunks of deflate_chunk_at in order gives one valid stream.  When dst_cap
; holds the chosen representation the bytes do not depend on dst_cap, so a
; chunk encodes alike into a private slot or in place.
deflate_encode_part:
    mov r10, [rsp+8]
    jmp enc_choose
deflate_encode:
    mov r10, DEFLATE_LAST
enc_choose:
    test r9, r9
    jz .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 72
    mov [rsp], rdi
    mov [rsp+8], rsi
    mov [rsp+16], rdx
    mov [rsp+24], rcx
    mov [rsp+32], r8
    mov [rsp+40], r9
    mov [rsp+56], r10
    call enc_dynamic
    cmp eax, CODEC_EOVERFLOW
    je .fallback
    test eax, eax
    jnz .exit
    mov rax, [rsp+32]
    mov rax, [rax]
    mov [rsp+48], rax             ; dynamic output bytes
    mov rcx, [rsp+40]
    mov rax, [rcx+DEFLATE_DYN_FIXEDBITS]
    add rax, 7
    jc .fallback
    shr rax, 3                    ; fixed block bytes
    mov rdx, [rsp+48]
    cmp rdx, rax
    ja .fallback
    ; Stored block bytes, with checked division and overflow.
    mov rcx, [rsp+8]
    test rcx, rcx
    jnz .stored_units
    mov eax, 5
    jmp .stored_ready
.stored_units:
    mov rax, rcx
    add rax, DEFLATE_STORED_MAX-1
    jc .fallback
    xor edx, edx
    mov rdi, DEFLATE_STORED_MAX
    div rdi
    imul rax, 5
    jc .fallback
    add rax, rcx
    jc .fallback
.stored_ready:
    cmp qword [rsp+48], rax
    ja .fallback
    xor eax, eax
    jmp .exit
.fallback:
    mov rdi, [rsp]
    mov rsi, [rsp+8]
    mov rdx, [rsp+16]
    mov rcx, [rsp+24]
    mov r8, [rsp+32]
    mov r9, [rsp+40]
    mov r10, [rsp+56]
    call enc_fixed
.exit:
    add rsp, 72
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad:
    mov eax, CODEC_EINVAL
    ret

; --------------------------------------------------------------------------
; Chunk geometry of a chunked stream (deflate.inc).  The data is cut into
; segments of seg_bytes (0: one segment), each into DEFLATE_CHUNK pieces;
; a chunk is primed with the DEFLATE_DICT bytes before it unless it starts
; a segment, so every segment decodes on its own (deflate_decode_segment).
; Empty data is one empty last chunk.
;   deflate_chunk_count(rdi=len, rsi=seg_bytes) -> rax chunks
;   deflate_chunk_at(rdi=len, rsi=seg_bytes, edx=chunk) -> rax offset,
;       rdx chunk bytes, rcx mode for deflate_encode_part
; --------------------------------------------------------------------------
deflate_chunk_count:
    test rsi, rsi
    jnz .segmented
    mov rsi, rdi
.segmented:
    test rdi, rdi
    jz .one
    mov rax, rdi
    xor edx, edx
    div rsi                         ; rax full segments, rdx tail bytes
    mov r8, rdx
    mov rcx, rax
    lea rax, [rsi+DEFLATE_CHUNK-1]
    shr rax, DEFLATE_CHUNK_SHIFT    ; chunks per full segment
    imul rax, rcx
    lea rdx, [r8+DEFLATE_CHUNK-1]
    shr rdx, DEFLATE_CHUNK_SHIFT
    add rax, rdx
    ret
.one:
    mov eax, 1
    ret

deflate_chunk_at:
    test rsi, rsi
    jnz .segmented
    mov rsi, rdi
    test rsi, rsi
    jnz .segmented
    xor eax, eax                    ; empty data: one empty last chunk
    xor edx, edx
    mov rcx, DEFLATE_LAST
    ret
.segmented:
    mov r8, rdi                     ; len
    mov r9, rsi                     ; seg_bytes
    mov r10d, edx                   ; chunk
    lea rcx, [r9+DEFLATE_CHUNK-1]
    shr rcx, DEFLATE_CHUNK_SHIFT    ; chunks per segment
    mov eax, r10d
    xor edx, edx
    div rcx                         ; rax segment, rdx chunk inside it
    mov r11, rdx
    imul rax, r9                    ; segment offset
    mov rcx, r8
    sub rcx, rax
    cmp rcx, r9
    cmova rcx, r9                   ; segment bytes
    shl r11, DEFLATE_CHUNK_SHIFT
    add rax, r11                    ; chunk offset
    sub rcx, r11
    mov edx, DEFLATE_CHUNK
    cmp rcx, rdx
    cmovb rdx, rcx                  ; chunk bytes
    xor ecx, ecx
    test r11, r11
    jz .no_dict
    mov ecx, DEFLATE_DICT
.no_dict:
    lea r9, [rax+rdx]
    cmp r9, r8
    jne .not_last
    mov r9, DEFLATE_LAST
    or rcx, r9
.not_last:
    ret

; brotli_decode.asm - one-shot Brotli decompression (RFC 7932).
;
; Pure library; caller owns input, output and workspace.  The compressed
; bytes are read through one bit reader over a span iterator
; (bitstream_u8.inc): brotli_decode_spans takes the caller's iterator, and
; brotli_decode is its single-span case.

format ELF64
use64

include 'brotli_decode.inc'
include 'brotli_prefix.inc'
include 'brotli_block.inc'
include 'brotli_command.inc'
include 'brotli_distance.inc'
include 'brotli_context.inc'
include 'brotli_context_map.inc'
include 'brotli_dictionary.inc'
include 'brotli_transform.inc'
include '../base/bitstream_u8.inc'

extrn bitreader_init
extrn bitreader_init_spans
extrn bitreader_read
extrn bitreader_read_bytes
extrn bitreader_at_end
extrn bitreader_position
extrn brotli_prefix_read
extrn brotli_prefix_decode
extrn brotli_nbltypes
extrn brotli_block_count
extrn brotli_block_type
extrn brotli_command_length
extrn brotli_distance_init
extrn brotli_distance_decode
extrn brotli_literal_context
extrn brotli_context_modes_read
extrn brotli_context_map_read
extrn brotli_dictionary_lookup
extrn brotli_dictionary_data

public brotli_decode
public brotli_decode_spans

; Workspace layout.
BD_WS_L_TABLES = 0
BD_WS_L_SYMS = 22528
BD_WS_I_TABLES = 284672
BD_WS_I_SYMS = 307200
BD_WS_D_TABLES = 1028096
BD_WS_D_SYMS = 1050624
BD_WS_BTYPE_TABLES = 1583104
BD_WS_BTYPE_SYMS = 1583376
BD_WS_BLEN_TABLES = 1586480
BD_WS_BLEN_SYMS = 1586752
BD_WS_CMAP_L = 1587072
BD_WS_CMAP_D = 1603456
BD_WS_CMODE = 1604480
BD_WS_CM_WORK = 1604736
BD_WS_LENGTHS = 1606704

BD_BR = 0
BD_DST = 48
BD_CAP = 56
BD_OUTLEN = 64
BD_WS = 72
BD_OUTPOS = 80
BD_WINDOW = 88
BD_MLEN = 96
BD_PRODUCED = 104
BD_ISLAST = 112
BD_NBL_L = 120
BD_NBL_I = 128
BD_NBL_D = 136
BD_NPOSTFIX = 144
BD_NDIRECT = 148
BD_NTREESL = 152
BD_NTREESD = 156
BD_P1 = 160
BD_P2 = 164
BD_TEMP = 168
BD_BLK_L = 176
BD_BLK_I = 188
BD_BLK_D = 200
BD_DISTSTATE = 212
BD_CMDLEN = 228
BD_TEMP2 = 240
BD_DISTPARAM = 248
BD_LOCAL = 312

if BD_BR + BR_CTX_SIZE > BD_DST
    display 'brotli_decode: bit reader context overlaps BD_DST', 10
    err
end if

BC_BR = 0
BC_NBLOUT = 8
BC_REC = 16
BC_TTAB = 24
BC_TSYM = 32
BC_CTAB = 40
BC_CSYM = 48
BC_LEN = 56
BC_SIZE = 64

section '.text' executable

; brotli_decode_spans(rdi=iterator, rsi=dst, rdx=cap, rcx=&out_len,
;                     r8=workspace) -> eax status
; On return the iterator's DSPAN_PTR is at the first byte not wholly read.
brotli_decode_spans:
 test rdi, rdi
 jz brotli_decode.bad
 test rcx, rcx
 jz brotli_decode.bad
 test r8, r8
 jz brotli_decode.bad
 test rdx, rdx
 jz .dst_ok
 test rsi, rsi
 jz brotli_decode.bad
.dst_ok:
 push rbx
 push rbp
 push r12
 push r13
 push r14
 push r15
 sub rsp, BD_LOCAL
 mov rbx, r8
 mov [rsp+BD_DST], rsi
 mov [rsp+BD_CAP], rdx
 mov [rsp+BD_OUTLEN], rcx
 mov rsi, rdi
 mov rdi, rsp
 call bitreader_init_spans
 jmp brotli_decode.start

brotli_decode:
 test rdi, rdi
 jz .bad
 test rsi, rsi
 jz .bad
 test r8, r8
 jz .bad
 test r9, r9
 jz .bad
 test rcx, rcx
 jz .dst_ok
 test rdx, rdx
 jz .bad
.dst_ok:
 push rbx
 push rbp
 push r12
 push r13
 push r14
 push r15
 sub rsp, BD_LOCAL
 mov rbx, r9
 mov [rsp+BD_DST], rdx
 mov [rsp+BD_CAP], rcx
 mov [rsp+BD_OUTLEN], r8
 mov rdx, rsi
 mov rsi, rdi
 mov rdi, rsp
 call bitreader_init
.start:
 test eax, eax
 jnz .bad_pop
 mov [rsp+BD_WS], rbx
 mov qword [rsp+BD_OUTPOS], 0
 mov qword [rsp+BD_PRODUCED], 0
 mov dword [rsp+BD_P1], 0
 mov dword [rsp+BD_P2], 0

 ; ---- stream window bits ----
 mov rdi, rsp
 mov esi, 1
 lea rdx, [rsp+BD_TEMP]
 call bitreader_read
 test eax, eax
 jnz .trunc
 cmp qword [rsp+BD_TEMP], 0
 jne .wbits_long
 mov qword [rsp+BD_WINDOW], 65520
 jmp .wbits_ready
.wbits_long:
 mov rdi, rsp
 mov esi, 3
 lea rdx, [rsp+BD_TEMP]
 call bitreader_read
 test eax, eax
 jnz .trunc
 mov rax, [rsp+BD_TEMP]
 test rax, rax
 jz .wbits_zero
 add rax, 17
 jmp .wbits_store
.wbits_zero:
 mov rdi, rsp
 mov esi, 3
 lea rdx, [rsp+BD_TEMP]
 call bitreader_read
 test eax, eax
 jnz .trunc
 mov rax, [rsp+BD_TEMP]
 cmp rax, 1
 je .format
 test rax, rax
 jz .wbits_17
 add rax, 8
 jmp .wbits_store
.wbits_17:
 mov eax, 17
.wbits_store:
 cmp rax, 10
 jb .format
 cmp rax, 24
 ja .format
 mov ecx, eax
 mov rax, 1
 shl rax, cl
 sub rax, 16
 mov [rsp+BD_WINDOW], rax
.wbits_ready:
 lea rdi, [rsp+BD_DISTSTATE]
 call brotli_distance_init

 ; ---- meta-block loop ----
.meta_loop:
 mov rdi, rsp
 mov esi, 1
 lea rdx, [rsp+BD_TEMP]
 call bitreader_read
 test eax, eax
 jnz .trunc
 mov rax, [rsp+BD_TEMP]
 mov [rsp+BD_ISLAST], rax
 test rax, rax
 jz .read_mnibbles
 mov rdi, rsp
 mov esi, 1
 lea rdx, [rsp+BD_TEMP]
 call bitreader_read
 test eax, eax
 jnz .trunc
 cmp qword [rsp+BD_TEMP], 0
 jne .finish
.read_mnibbles:
 mov rdi, rsp
 mov esi, 2
 lea rdx, [rsp+BD_TEMP]
 call bitreader_read
 test eax, eax
 jnz .trunc
 mov rax, [rsp+BD_TEMP]
 cmp rax, 3
 jne .normal_meta
 ; ---- metadata block ----
 mov rdi, rsp
 mov esi, 1
 lea rdx, [rsp+BD_TEMP]
 call bitreader_read
 test eax, eax
 jnz .trunc
 cmp qword [rsp+BD_TEMP], 0
 jne .format
 mov rdi, rsp
 mov esi, 2
 lea rdx, [rsp+BD_TEMP]
 call bitreader_read
 test eax, eax
 jnz .trunc
 mov r12, [rsp+BD_TEMP]         ; MSKIPBYTES
 test r12, r12
 jz .metadata_zero
 mov r13, r12
 shl r13, 3
 mov rdi, rsp
 mov rsi, r13
 lea rdx, [rsp+BD_TEMP2]
 call bitreader_read
 test eax, eax
 jnz .trunc
 mov r13, [rsp+BD_TEMP2]
 inc r13
 cmp r12, 1
 jbe .metadata_ready
 mov rcx, r12
 dec rcx
 shl rcx, 3
 mov rax, [rsp+BD_TEMP2]
 shr rax, cl
 test al, al
 jz .format
 jmp .metadata_ready
.metadata_zero:
 xor r13d, r13d
.metadata_ready:
 call .align_zero
 test eax, eax
 jnz .fail
 mov rdi, rsp
 xor esi, esi
 mov rdx, r13
 call bitreader_read_bytes
 test eax, eax
 jnz .trunc
 cmp qword [rsp+BD_ISLAST], 0
 jne .finish
 jmp .meta_loop

.normal_meta:
 add rax, 4
 mov r12, rax                   ; MNIBBLES
 mov rcx, rax
 shl rcx, 2
 mov rdi, rsp
 mov rsi, rcx
 lea rdx, [rsp+BD_TEMP]
 call bitreader_read
 test eax, eax
 jnz .trunc
 cmp r12, 4
 jbe .mlen_ready
 mov rcx, r12
 dec rcx
 shl rcx, 2
 mov rax, [rsp+BD_TEMP]
 shr rax, cl
 test al, 0x0f
 jz .format
.mlen_ready:
 mov rax, [rsp+BD_TEMP]
 inc rax
 cmp rax, 16777216
 ja .format
 mov [rsp+BD_MLEN], rax
 mov qword [rsp+BD_PRODUCED], 0
 ; ISUNCOMPRESSED exists only when not last.
 cmp qword [rsp+BD_ISLAST], 0
 jne .compressed_header
 mov rdi, rsp
 mov esi, 1
 lea rdx, [rsp+BD_TEMP]
 call bitreader_read
 test eax, eax
 jnz .trunc
 cmp qword [rsp+BD_TEMP], 0
 je .compressed_header
 ; ---- uncompressed meta-block ----
 call .align_zero
 test eax, eax
 jnz .fail
 ; The stored bytes go straight from the input spans to the output, as
 ; many as fit; errors are classified in stream order, as for literals:
 ; input ending before the output fills is truncation, the output filling
 ; before MLEN bytes is overflow.
 mov r12, [rsp+BD_MLEN]
 mov r13, [rsp+BD_OUTPOS]
 mov r15, [rsp+BD_CAP]
 sub r15, r13                   ; output space left
 cmp r15, r12
 cmova r15, r12
 mov rdi, rsp
 mov rsi, [rsp+BD_DST]
 add rsi, r13
 mov rdx, r15
 call bitreader_read_bytes
 test eax, eax
 jnz .trunc
 cmp r15, r12
 jb .overflow
 add r13, r12
 mov [rsp+BD_OUTPOS], r13
 mov rdi, [rsp+BD_DST]
 mov rsi, r13
 mov rdx, r12
 call .update_context
 jmp .meta_loop

.compressed_header:
 ; ---- block categories ----
 mov dword [rsp+BD_TEMP2], 0
 lea rdi, [rsp+BD_TEMP2]
 mov [rdi+BC_BR], rsp
 lea rax, [rsp+BD_NBL_L]
 mov [rdi+BC_NBLOUT], rax
 lea rax, [rsp+BD_BLK_L]
 mov [rdi+BC_REC], rax
 lea rax, [rbx+BD_WS_BTYPE_TABLES]
 mov [rdi+BC_TTAB], rax
 lea rax, [rbx+BD_WS_BTYPE_SYMS]
 mov [rdi+BC_TSYM], rax
 lea rax, [rbx+BD_WS_BLEN_TABLES]
 mov [rdi+BC_CTAB], rax
 lea rax, [rbx+BD_WS_BLEN_SYMS]
 mov [rdi+BC_CSYM], rax
 lea rax, [rbx+BD_WS_LENGTHS]
 mov [rdi+BC_LEN], rax
 call .read_category
 test eax, eax
 jnz .fail

 ; insert-and-copy block category
 mov dword [rsp+BD_TEMP2], 0
 lea rdi, [rsp+BD_TEMP2]
 mov [rdi+BC_BR], rsp
 lea rax, [rsp+BD_NBL_I]
 mov [rdi+BC_NBLOUT], rax
 lea rax, [rsp+BD_BLK_I]
 mov [rdi+BC_REC], rax
 lea rax, [rbx+BD_WS_BTYPE_TABLES+88]
 mov [rdi+BC_TTAB], rax
 lea rax, [rbx+BD_WS_BTYPE_SYMS+1032]
 mov [rdi+BC_TSYM], rax
 lea rax, [rbx+BD_WS_BLEN_TABLES+88]
 mov [rdi+BC_CTAB], rax
 lea rax, [rbx+BD_WS_BLEN_SYMS+104]
 mov [rdi+BC_CSYM], rax
 lea rax, [rbx+BD_WS_LENGTHS]
 mov [rdi+BC_LEN], rax
 call .read_category
 test eax, eax
 jnz .fail

 ; distance block category
 mov dword [rsp+BD_TEMP2], 0
 lea rdi, [rsp+BD_TEMP2]
 mov [rdi+BC_BR], rsp
 lea rax, [rsp+BD_NBL_D]
 mov [rdi+BC_NBLOUT], rax
 lea rax, [rsp+BD_BLK_D]
 mov [rdi+BC_REC], rax
 lea rax, [rbx+BD_WS_BTYPE_TABLES+176]
 mov [rdi+BC_TTAB], rax
 lea rax, [rbx+BD_WS_BTYPE_SYMS+2064]
 mov [rdi+BC_TSYM], rax
 lea rax, [rbx+BD_WS_BLEN_TABLES+176]
 mov [rdi+BC_CTAB], rax
 lea rax, [rbx+BD_WS_BLEN_SYMS+208]
 mov [rdi+BC_CSYM], rax
 lea rax, [rbx+BD_WS_LENGTHS]
 mov [rdi+BC_LEN], rax
 call .read_category
 test eax, eax
 jnz .fail

 ; NPOSTFIX / NDIRECT
 mov rdi, rsp
 mov esi, 2
 lea rdx, [rsp+BD_TEMP]
 call bitreader_read
 test eax, eax
 jnz .trunc
 mov rax, [rsp+BD_TEMP]
 cmp rax, 3
 ja .format
 mov [rsp+BD_NPOSTFIX], rax
 mov rdi, rsp
 mov esi, 4
 lea rdx, [rsp+BD_TEMP]
 call bitreader_read
 test eax, eax
 jnz .trunc
 mov rcx, [rsp+BD_NPOSTFIX]
 mov rax, [rsp+BD_TEMP]
 shl rax, cl
 cmp rax, 120
 ja .format
 mov [rsp+BD_NDIRECT], rax

 ; literal context modes
 mov rdi, rsp
 mov esi, [rsp+BD_NBL_L]
 lea rdx, [rbx+BD_WS_CMODE]
 call brotli_context_modes_read
 test eax, eax
 jnz .fail

 ; literal context map
 mov rdi, rsp
 call brotli_nbltypes
 cmp rax, -1
 je .fail
 mov [rsp+BD_NTREESL], eax
 mov r12, rax
 cmp rax, 2
 jb .lit_map_zero
 mov rdi, rsp
 mov rsi, [rsp+BD_NBL_L]
 shl rsi, 6
 mov rdx, r12
 lea rcx, [rbx+BD_WS_CMAP_L]
 lea r8, [rbx+BD_WS_CM_WORK]
 call brotli_context_map_read
 test eax, eax
 jnz .fail
 jmp .lit_map_done
.lit_map_zero:
 lea rdi, [rbx+BD_WS_CMAP_L]
 mov rcx, [rsp+BD_NBL_L]
 shl rcx, 6
 xor eax, eax
 rep stosb
.lit_map_done:
 ; distance context map
 mov rdi, rsp
 call brotli_nbltypes
 cmp rax, -1
 je .fail
 mov [rsp+BD_NTREESD], eax
 mov r13, rax
 cmp rax, 2
 jb .dist_map_zero
 mov rdi, rsp
 mov rsi, [rsp+BD_NBL_D]
 shl rsi, 2
 mov rdx, r13
 lea rcx, [rbx+BD_WS_CMAP_D]
 lea r8, [rbx+BD_WS_CM_WORK]
 call brotli_context_map_read
 test eax, eax
 jnz .fail
 jmp .dist_map_done
.dist_map_zero:
 lea rdi, [rbx+BD_WS_CMAP_D]
 mov rcx, [rsp+BD_NBL_D]
 shl rcx, 2
 xor eax, eax
 rep stosb
.dist_map_done:

 ; ---- literal prefix trees ----
 xor r12d, r12d
.lit_tree_loop:
 cmp r12d, [rsp+BD_NTREESL]
 jae .lit_trees_done
 imul rax, r12, 88
 lea rcx, [rbx+BD_WS_L_TABLES+rax]
 mov rax, r12
 shl rax, 10
 lea r8, [rbx+BD_WS_L_SYMS+rax]
 mov rdi, rsp
 mov esi, 256
 lea rdx, [rbx+BD_WS_LENGTHS]
 call brotli_prefix_read
 test eax, eax
 jnz .fail
 inc r12
 jmp .lit_tree_loop
.lit_trees_done:

 ; ---- insert-and-copy prefix trees ----
 xor r12d, r12d
.ins_tree_loop:
 cmp r12, [rsp+BD_NBL_I]
 jae .ins_trees_done
 imul rax, r12, 88
 lea rcx, [rbx+BD_WS_I_TABLES+rax]
 imul rax, r12, 2816
 lea r8, [rbx+BD_WS_I_SYMS+rax]
 mov rdi, rsp
 mov esi, 704
 lea rdx, [rbx+BD_WS_LENGTHS]
 call brotli_prefix_read
 test eax, eax
 jnz .fail
 inc r12
 jmp .ins_tree_loop
.ins_trees_done:

 ; ---- distance prefix trees ----
 xor r12d, r12d
.dist_tree_loop:
 cmp r12d, [rsp+BD_NTREESD]
 jae .dist_trees_done
 mov r15d, 48
 mov ecx, [rsp+BD_NPOSTFIX]
 shl r15, cl
 add r15, 16
 mov eax, [rsp+BD_NDIRECT]
 add r15, rax                   ; distance alphabet
 imul rax, r12, 88
 lea rcx, [rbx+BD_WS_D_TABLES+rax]
 imul rax, r12, 2080
 lea r8, [rbx+BD_WS_D_SYMS+rax]
 mov rdi, rsp
 mov rsi, r15
 lea rdx, [rbx+BD_WS_LENGTHS]
 call brotli_prefix_read
 test eax, eax
 jnz .fail
 inc r12
 jmp .dist_tree_loop
.dist_trees_done:

 ; ---- command stream ----
.command_loop:
 ; Insert-and-copy block switch.
 cmp dword [rsp+BD_BLK_I+BROTLI_BLK_COUNT], 0
 jne .ins_block_ready
 mov rdi, rsp
 lea rsi, [rsp+BD_BLK_I]
 lea rdx, [rbx+BD_WS_BTYPE_TABLES+88]
 lea rcx, [rbx+BD_WS_BLEN_TABLES+88]
 mov r8d, [rsp+BD_NBL_I]
 call .switch_block
 test eax, eax
 jnz .fail
.ins_block_ready:
 dec dword [rsp+BD_BLK_I+BROTLI_BLK_COUNT]
 mov eax, [rsp+BD_BLK_I+BROTLI_BLK_CURRENT]
 imul rax, rax, 88
 lea rsi, [rbx+BD_WS_I_TABLES+rax]
 mov rdi, rsp
 lea rdx, [rsp+BD_CMDLEN]
 call brotli_command_length
 test eax, eax
 jnz .fail
 ; RFC 7932 section 9.3: an insert length past MLEN is invalid, whatever
 ; the output capacity.
 mov r12d, [rsp+BD_CMDLEN]      ; insert length
 mov rax, [rsp+BD_MLEN]
 sub rax, [rsp+BD_PRODUCED]
 cmp r12, rax
 ja .format

.literal_loop:
 test r12, r12
 jz .inserts_done
 ; Literal block switch.
 cmp dword [rsp+BD_BLK_L+BROTLI_BLK_COUNT], 0
 jne .lit_block_ready
 mov rdi, rsp
 lea rsi, [rsp+BD_BLK_L]
 lea rdx, [rbx+BD_WS_BTYPE_TABLES]
 lea rcx, [rbx+BD_WS_BLEN_TABLES]
 mov r8d, [rsp+BD_NBL_L]
 call .switch_block
 test eax, eax
 jnz .fail
.lit_block_ready:
 dec dword [rsp+BD_BLK_L+BROTLI_BLK_COUNT]
 ; Context ID for the literal.
 mov ecx, [rsp+BD_BLK_L+BROTLI_BLK_CURRENT]
 lea rax, [rbx+BD_WS_CMODE]
 movzx edx, byte [rax+rcx]
 mov edi, [rsp+BD_P1]
 mov esi, [rsp+BD_P2]
 call brotli_literal_context
 cmp eax, -1
 je .format
 ; Literal tree through the context map.
 mov ecx, [rsp+BD_BLK_L+BROTLI_BLK_CURRENT]
 shl rcx, 6
 add rcx, rax
 lea rax, [rbx+BD_WS_CMAP_L]
 movzx eax, byte [rax+rcx]
 imul rax, rax, 88
 lea rsi, [rbx+BD_WS_L_TABLES+rax]
 mov rdi, rsp
 call brotli_prefix_decode
 cmp rax, -1
 je .fail
 cmp rax, 255
 ja .format
 ; Emit one literal.
 mov r13, [rsp+BD_OUTPOS]
 cmp r13, [rsp+BD_CAP]
 jae .overflow
 mov rdi, [rsp+BD_DST]
 mov [rdi+r13], al
 inc r13
 mov [rsp+BD_OUTPOS], r13
 inc qword [rsp+BD_PRODUCED]
 mov edx, [rsp+BD_P1]
 mov [rsp+BD_P2], edx
 movzx eax, al
 mov [rsp+BD_P1], eax
 dec r12
 jmp .literal_loop

.inserts_done:
 ; The insert never passes MLEN, so reaching it ends the meta-block.
 mov rax, [rsp+BD_PRODUCED]
 cmp rax, [rsp+BD_MLEN]
 je .meta_done
 ; Distance: implicit zero or an encoded distance.
 cmp dword [rsp+BD_CMDLEN+8], 0
 jne .implicit_distance
 cmp dword [rsp+BD_BLK_D+BROTLI_BLK_COUNT], 0
 jne .dist_block_ready
 mov rdi, rsp
 lea rsi, [rsp+BD_BLK_D]
 lea rdx, [rbx+BD_WS_BTYPE_TABLES+176]
 lea rcx, [rbx+BD_WS_BLEN_TABLES+176]
 mov r8d, [rsp+BD_NBL_D]
 call .switch_block
 test eax, eax
 jnz .fail
.dist_block_ready:
 dec dword [rsp+BD_BLK_D+BROTLI_BLK_COUNT]
 ; Distance context = min(copy_len - 2, 3).
 mov r15d, [rsp+BD_CMDLEN+4]
 cmp r15, 2
 jb .format
 sub r15, 2
 cmp r15, 3
 jbe .dist_cid_ready
 mov r15d, 3
.dist_cid_ready:
 mov ecx, [rsp+BD_BLK_D+BROTLI_BLK_CURRENT]
 shl rcx, 2
 add rcx, r15
 lea rax, [rbx+BD_WS_CMAP_D]
 movzx eax, byte [rax+rcx]
 imul rax, rax, 88
 mov rdi, rsp
 mov [rsp+BD_DISTPARAM+BROTLI_DIST_BR], rdi
 lea rax, [rbx+BD_WS_D_TABLES+rax]
 mov [rsp+BD_DISTPARAM+BROTLI_DIST_TABLE], rax
 lea rax, [rsp+BD_DISTSTATE]
 mov [rsp+BD_DISTPARAM+BROTLI_DIST_STATE], rax
 mov eax, [rsp+BD_NPOSTFIX]
 mov [rsp+BD_DISTPARAM+BROTLI_DIST_NPOSTFIX], eax
 mov eax, [rsp+BD_NDIRECT]
 mov [rsp+BD_DISTPARAM+BROTLI_DIST_NDIRECT], eax
 mov rax, [rsp+BD_OUTPOS]
 mov rcx, [rsp+BD_WINDOW]
 cmp rax, rcx
 cmova rax, rcx
 mov [rsp+BD_DISTPARAM+BROTLI_DIST_MAXBACK], eax
 lea rdi, [rsp+BD_DISTPARAM]
 call brotli_distance_decode
 test eax, eax
 jnz .fail
 mov r14d, [rsp+BD_DISTPARAM+BROTLI_DIST_VALUE]
 jmp .have_distance
.implicit_distance:
 mov r14d, [rsp+BD_DISTSTATE+BROTLI_DIST_LAST0]

.have_distance:
 ; Section 9.3: a copy or dictionary word past MLEN is invalid, checked
 ; before the output capacity, so a malformed command is reported as
 ; malformed and a valid one that does not fit as overflow.
 mov r13, [rsp+BD_OUTPOS]
 mov r12, [rsp+BD_MLEN]
 sub r12, [rsp+BD_PRODUCED]     ; meta-block bytes left
 mov rbp, [rsp+BD_CAP]
 sub rbp, r13                   ; output space left
 ; max_backward = min(window, outpos)
 mov r15, r13
 mov rax, [rsp+BD_WINDOW]
 cmp r15, rax
 cmova r15, rax
 cmp r14, r15
 ja .dictionary_word
 ; Backward copy within the history.
 mov ecx, [rsp+BD_CMDLEN+4]
 cmp rcx, r12
 ja .format
 cmp rcx, rbp
 ja .overflow
 mov rax, rcx                   ; emitted bytes
 mov rdi, [rsp+BD_DST]
 lea rsi, [rdi+r13]
 sub rsi, r14                   ; source
 add rdi, r13
 cmp r14, rcx
 jae .copy_rep
 ; Overlapping forward copy: byte-by-byte preserves LZ semantics.
.copy_bytes:
 test rcx, rcx
 jz .emitted
 mov dl, [rsi]
 mov [rdi], dl
 inc rsi
 inc rdi
 dec rcx
 jmp .copy_bytes
.copy_rep:
 rep movsb
 jmp .emitted
.dictionary_word:
 ; Static-dictionary reference: the transform writes the word straight
 ; into the output only when it fits; the returned length classifies it.
 lea rdi, [brotli_dictionary_data]
 mov esi, [rsp+BD_CMDLEN+4]
 mov rdx, r14
 mov rcx, r15
 mov r8, [rsp+BD_DST]
 add r8, r13
 mov r9, rbp
 call brotli_dictionary_lookup
 cmp rax, -1
 je .format
 cmp rax, r12
 ja .format
 cmp rax, rbp
 ja .overflow
.emitted:
 ; rax = bytes emitted at r13
 add [rsp+BD_PRODUCED], rax
 add r13, rax
 mov [rsp+BD_OUTPOS], r13
 mov rdi, [rsp+BD_DST]
 mov rsi, r13
 mov rdx, rax
 call .update_context
 mov rcx, [rsp+BD_PRODUCED]
 cmp rcx, [rsp+BD_MLEN]
 je .meta_done
 jmp .command_loop

.meta_done:
 cmp qword [rsp+BD_ISLAST], 0
 je .meta_loop
 jmp .finish

.finish:
 ; Validate fill bits and that the input has no trailing bytes.
 mov rdi, rsp
 call bitreader_position
 cmp rax, -1
 je .format
 mov r12, rax
 and eax, 7
 jnz .fill_pad
 mov rax, r12
 jmp .fill_done
.fill_pad:
 mov esi, 8
 sub esi, eax
 mov rdi, rsp
 lea rdx, [rsp+BD_TEMP]
 call bitreader_read
 test eax, eax
 jnz .trunc
 cmp qword [rsp+BD_TEMP], 0
 jne .format
 mov rdi, rsp
 call bitreader_position
 cmp rax, -1
 je .format
.fill_done:
 mov rdi, rsp
 call bitreader_at_end
 test eax, eax
 jz .format
 mov rax, [rsp+BD_OUTPOS]
 mov rcx, [rsp+BD_OUTLEN]
 mov [rcx], rax
 xor eax, eax
 jmp .out

.align_zero:
 ; Skip to the next byte boundary; skipped bits must be zero.
 sub rsp, 8
 mov rdi, rsp
 add rdi, 16                    ; main frame bit reader
 call bitreader_position
 cmp rax, -1
 je .align_bad
 and eax, 7
 jz .align_ok
 mov esi, 8
 sub esi, eax
 lea rdi, [rsp+16]
 lea rdx, [rsp+16+BD_TEMP]
 call bitreader_read
 test eax, eax
 jnz .align_bad
 cmp qword [rsp+16+BD_TEMP], 0
 jne .align_bad
.align_ok:
 xor eax, eax
 add rsp, 8
 ret
.align_bad:
 mov eax, 1
 add rsp, 8
 ret

.update_context:
 ; rdi=dst, rsi=new position, rdx=bytes emitted
 test rdx, rdx
 jz .ctx_done
 mov rax, [rsp+8+BD_P1]
 cmp rdx, 1
 jne .ctx_many
 mov [rsp+8+BD_P2], eax
 jmp .ctx_last
.ctx_many:
 movzx eax, byte [rdi+rsi-2]
 mov [rsp+8+BD_P2], eax
.ctx_last:
 movzx eax, byte [rdi+rsi-1]
 mov [rsp+8+BD_P1], eax
.ctx_done:
 ret

.switch_block:
 ; rdi=br, rsi=record, rdx=type table, rcx=count table, r8d=nbltypes
 push rbx
 push r12
 push r13
 push r14
 push r15
 mov rbx, rdi
 mov r12, rsi
 mov r13, rdx
 mov r14, rcx
 mov r15, r8
 mov rdi, rbx
 mov rsi, r13
 mov rdx, r15
 mov rcx, r12
 call brotli_block_type
 cmp eax, -1
 je .switch_bad
 mov rdi, rbx
 mov rsi, r14
 call brotli_block_count
 cmp rax, -1
 je .switch_bad
 mov [r12+BROTLI_BLK_COUNT], eax
 xor eax, eax
 jmp .switch_out
.switch_bad:
 mov eax, 1
.switch_out:
 pop r15
 pop r14
 pop r13
 pop r12
 pop rbx
 ret

.read_category:
 ; rdi=descriptor (BC_*)
 push rbx
 push r12
 push r13
 push r14
 push r15
 mov rbx, rdi
 mov r12, [rbx+BC_BR]
 mov r13, [rbx+BC_REC]
 mov r14, [rbx+BC_LEN]
 mov rdi, r12
 call brotli_nbltypes
 cmp rax, -1
 je .cat_bad
 mov r15, rax
 mov rcx, [rbx+BC_NBLOUT]
 mov [rcx], rax
 mov dword [r13+BROTLI_BLK_CURRENT], 0
 mov dword [r13+BROTLI_BLK_PREVIOUS], 1
 cmp rax, 2
 jb .cat_single
 ; Block-type tree.
 mov rdi, r12
 lea rsi, [r15+2]
 mov rdx, r14
 mov rcx, [rbx+BC_TTAB]
 mov r8, [rbx+BC_TSYM]
 call brotli_prefix_read
 test eax, eax
 jnz .cat_bad
 ; Block-count tree.
 mov rdi, r12
 mov esi, 26
 mov rdx, r14
 mov rcx, [rbx+BC_CTAB]
 mov r8, [rbx+BC_CSYM]
 call brotli_prefix_read
 test eax, eax
 jnz .cat_bad
 mov rdi, r12
 mov rsi, [rbx+BC_CTAB]
 call brotli_block_count
 cmp rax, -1
 je .cat_bad
 mov [r13+BROTLI_BLK_COUNT], eax
 xor eax, eax
 jmp .cat_out
.cat_single:
 mov dword [r13+BROTLI_BLK_COUNT], 16777216
 xor eax, eax
 jmp .cat_out
.cat_bad:
 mov eax, 1
.cat_out:
 pop r15
 pop r14
 pop r13
 pop r12
 pop rbx
 ret

.fail:
 ; A sub-decoder failed: truncation when a read ran out of input (the bit
 ; reader's terminal BR_EXHAUSTED state), otherwise a format error.
 cmp dword [rsp+BD_BR+BR_VALID], BR_EXHAUSTED
 jne .format
.trunc:
 mov eax, BROTLI_DEC_ETRUNC
 jmp .out
.format:
 mov eax, BROTLI_DEC_EFORMAT
 jmp .out
.overflow:
 mov eax, BROTLI_DEC_EOVERFLOW
 jmp .out
.bad_pop:
 mov eax, BROTLI_DEC_EINVAL
.out:
 add rsp, BD_LOCAL
 pop r15
 pop r14
 pop r13
 pop r12
 pop rbp
 pop rbx
 ret
.bad:
 mov eax, BROTLI_DEC_EINVAL
 ret

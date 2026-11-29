; brotli_prefix.asm - Brotli canonical prefix-code parsing and decoding.
;
; Pure library; caller-owned bit reader, lengths, table and symbol array.

format ELF64
use64

include 'brotli_prefix.inc'
include '../base/bitstream_u8.inc'

extrn bitreader_read
public brotli_prefix_build
public brotli_prefix_read
public brotli_prefix_decode

section '.text' executable

; brotli_prefix_build(rdi=lengths, rsi=alphabet, rdx=table, rcx=symbols,
;                     r8d=max_bits) -> eax 0/1
brotli_prefix_build:
 test rdi, rdi
 jz .bad
 test rdx, rdx
 jz .bad
 test rcx, rcx
 jz .bad
 test rsi, rsi
 jz .bad
 test r8d, r8d
 jz .bad
 cmp r8d, BPT_MAX_BITS
 ja .bad
 push rbx
 push rbp
 push r12
 push r13
 push r14
 push r15
 mov r12, rdi
 mov r13, rsi
 mov r14, rdx
 mov r15, rcx
 mov ebx, r8d
 mov [r14+BPT_SYMBOLS], r15
 ; counts[0..15] = 0
 mov rdi, r14
 xor eax, eax
 mov ecx, 16
 rep stosd
 xor r8d, r8d                    ; symbol
 xor r9d, r9d                    ; nonzero count
 xor r10d, r10d                  ; single symbol
 xor ebp, ebp                    ; maximum length
.count:
 cmp r8, r13
 jae .count_done
 movzx eax, byte [r12 + r8]
 cmp eax, ebx
 ja .bad_pop
 test eax, eax
 jz .count_next
 inc r9
 mov r10d, r8d
 cmp eax, ebp
 cmova ebp, eax
 inc dword [r14 + rax*4]
.count_next:
 inc r8
 jmp .count
.count_done:
 test r9, r9
 jz .bad_pop
 cmp r9, 1
 jne .complete
 ; A single symbol consumes no bits.
 mov dword [r14+BPT_MAXLEN], 0
 mov dword [r14+BPT_SINGLE], 1
 mov [r14+BPT_SINGLE_SYM], r10d
 xor eax, eax
 jmp .out
.complete:
 mov r11d, 1
 mov ecx, ebx
 shl r11d, cl                    ; target Kraft sum
 xor eax, eax                    ; sum
 xor r8d, r8d
.sum:
 cmp r8, r13
 jae .sum_done
 movzx ecx, byte [r12 + r8]
 test ecx, ecx
 jz .sum_next
 mov edx, 1
 mov edi, ebx
 sub edi, ecx
 mov ecx, edi
 shl edx, cl
 add rax, rdx
 cmp rax, r11
 ja .bad_pop
.sum_next:
 inc r8
 jmp .sum
.sum_done:
 cmp eax, r11d
 jne .bad_pop
 ; symbols sorted by (length, symbol)
 xor r8d, r8d                    ; output index
 mov r9d, 1                      ; length
.sort_len:
 cmp r9d, ebx
 ja .sorted
 xor r10d, r10d
.sort_sym:
 cmp r10, r13
 jae .sort_next_len
 movzx eax, byte [r12 + r10]
 cmp eax, r9d
 jne .sort_next_sym
 mov [r15 + r8*4], r10d
 inc r8
.sort_next_sym:
 inc r10
 jmp .sort_sym
.sort_next_len:
 inc r9
 jmp .sort_len
.sorted:
 mov [r14+BPT_MAXLEN], ebp
 mov dword [r14+BPT_SINGLE], 0
 xor eax, eax
 jmp .out
.bad_pop:
 mov eax, 1
.out:
 pop r15
 pop r14
 pop r13
 pop r12
 pop rbp
 pop rbx
 ret
.bad:
 mov eax, 1
 ret

; brotli_prefix_decode(rdi=bit_reader, rsi=table) -> rax symbol or -1
brotli_prefix_decode:
 test rdi, rdi
 jz .bad
 test rsi, rsi
 jz .bad
 push rbx
 push rbp
 push r12
 push r13
 push r14
 push r15
 sub rsp, 8
 mov r12, rdi
 mov r13, rsi
 cmp dword [r13+BPT_SINGLE], 0
 je .tree
 mov eax, [r13+BPT_SINGLE_SYM]
 jmp .out
.tree:
 mov r14d, 1                    ; length
 xor r15d, r15d                  ; code
 xor ebx, ebx                    ; first
 xor ebp, ebp                    ; symbol index
.loop:
 cmp r14d, [r13+BPT_MAXLEN]
 ja .bad_pop
 mov rdi, r12
 mov esi, 1
 mov rdx, rsp
 call bitreader_read
 test eax, eax
 jnz .bad_pop
 shl r15d, 1
 mov eax, [rsp]
 and eax, 1
 or r15d, eax
 mov eax, r15d
 sub eax, ebx
 mov ecx, [r13 + r14*4]
 cmp eax, ecx
 jae .advance
 add eax, ebp
 mov rdx, [r13+BPT_SYMBOLS]
 mov eax, [rdx + rax*4]
 jmp .out
.advance:
 add ebp, ecx
 add ebx, ecx
 shl ebx, 1
 inc r14d
 jmp .loop
.bad_pop:
 mov rax, -1
.out:
 add rsp, 8
 pop r15
 pop r14
 pop r13
 pop r12
 pop rbp
 pop rbx
 ret
.bad:
 mov rax, -1
 ret

; --------------------------------------------------------------------------
; prefix-code reader
; --------------------------------------------------------------------------
BPR_CLTABLE = 0
BPR_CLSYMS = 88
BPR_CLEN = 160
BPR_TEMP = 184
BPR_AUX = 192
BPR_NSYM = 200
BPR_ALPHABITS = 208
BPR_TS = 216
BPR_PREV = 224
BPR_REPEAT = 232
BPR_REPSYM = 240
BPR_IDX = 248
BPR_SYMS = 256
BPR_SUM = 272
BPR_LOCAL = 280

; brotli_prefix_read(rdi=bit_reader, rsi=alphabet, rdx=lengths,
;                    rcx=table, r8=symbols) -> eax 0/1
brotli_prefix_read:
 test rdi, rdi
 jz .bad
 test rdx, rdx
 jz .bad
 test rcx, rcx
 jz .bad
 test r8, r8
 jz .bad
 test rsi, rsi
 jz .bad
 push rbx
 push rbp
 push r12
 push r13
 push r14
 push r15
 sub rsp, BPR_LOCAL
 mov r12, rdi
 mov r13, rsi
 mov r14, rdx
 mov r15, rcx
 mov [rsp+BPR_SYMS], r8
 ; Zero the caller's lengths array.
 mov rdi, r14
 xor eax, eax
 mov rcx, r13
 rep stosb
 ; First two bits select simple (value 1) or complex.
 mov rdi, r12
 mov esi, 2
 lea rdx, [rsp+BPR_TEMP]
 call bitreader_read
 test eax, eax
 jnz .bad_pop
 mov rax, [rsp+BPR_TEMP]
 cmp eax, 1
 je .simple
 ; ---- complex prefix code ----
 mov [rsp+BPR_AUX], rax          ; HSKIP
 ; Zero code-length-code lengths.
 lea rdi, [rsp+BPR_CLEN]
 xor eax, eax
 mov ecx, 18
 rep stosb
 mov rbx, [rsp+BPR_AUX]          ; order index
 xor r8d, r8d                    ; nonzero count
 xor r9d, r9d                    ; Kraft sum
 xor r10d, r10d                  ; single cl symbol
.cl_len_loop:
 cmp rbx, 18
 jae .cl_len_done
 mov rdi, r12
 call .read_cl_value
 cmp eax, -1
 je .bad_pop
 lea rdx, [cl_order]
 movzx edx, byte [rdx+rbx]
 lea rdi, [rsp+BPR_CLEN]
 mov [rdi+rdx], al
 test eax, eax
 jz .cl_next
 inc r8
 mov r10d, edx
 mov ecx, 5
 sub ecx, eax
 mov edi, 1
 shl edi, cl
 add r9d, edi
 cmp r9d, 32
 ja .bad_pop
.cl_next:
 inc rbx
 cmp r9d, 32
 jne .cl_len_loop
.cl_len_done:
 test r8, r8
 jz .bad_pop
 ; Build the code-length alphabet. One nonzero length is the zero-bit code.
 lea rdi, [rsp+BPR_CLEN]
 mov esi, 18
 lea rdx, [rsp+BPR_CLTABLE]
 lea rcx, [rsp+BPR_CLSYMS]
 mov r8d, 5
 call brotli_prefix_build
 test eax, eax
 jnz .bad_pop
 ; Decode the alphabet lengths.
 mov qword [rsp+BPR_IDX], 0
 mov qword [rsp+BPR_PREV], 8
 mov qword [rsp+BPR_REPEAT], 0
 mov qword [rsp+BPR_REPSYM], 0
 mov qword [rsp+BPR_SUM], 0
.al_lengths:
 cmp qword [rsp+BPR_SUM], 32768
 je .al_done
 mov rax, [rsp+BPR_IDX]
 cmp rax, r13
 jae .al_done
 ; A pending trailing 16-run may already complete the Kraft sum.
 cmp qword [rsp+BPR_REPSYM], 16
 jne .al_read_symbol
 mov rax, [rsp+BPR_REPEAT]
 mov ecx, 15
 sub ecx, [rsp+BPR_PREV]
 shl rax, cl
 add rax, [rsp+BPR_SUM]
 cmp rax, 32768
 je .al_done
 ja .bad_pop
.al_read_symbol:
 lea rdi, [rsp+BPR_CLTABLE]
 mov rdi, r12
 lea rsi, [rsp+BPR_CLTABLE]
 call brotli_prefix_decode
 cmp rax, -1
 je .bad_pop
 cmp rax, 15
 ja .al_repeat
 ; Literal code length, after flushing any pending repeat.
 mov [rsp+BPR_TEMP], rax
 lea rdi, [r14]
 mov rsi, r13
 mov rdx, [rsp+BPR_IDX]
 mov rcx, [rsp+BPR_REPSYM]
 mov r8, [rsp+BPR_REPEAT]
 mov r9, [rsp+BPR_PREV]
 lea r10, [rsp+BPR_SUM]
 call .flush_repeat
 cmp rax, -1
 je .bad_pop
 mov [rsp+BPR_IDX], rax
 mov qword [rsp+BPR_REPSYM], 0
 mov qword [rsp+BPR_REPEAT], 0
 cmp qword [rsp+BPR_SUM], 32768
 je .bad_pop
 mov rdx, [rsp+BPR_IDX]
 cmp rdx, r13
 jae .bad_pop
 mov rax, [rsp+BPR_TEMP]
 mov [r14 + rdx], al
 test al, al
 jz .al_lit_next
 mov edx, 1
 mov ecx, 15
 sub ecx, eax
 shl edx, cl
 add [rsp+BPR_SUM], rdx
 cmp qword [rsp+BPR_SUM], 32768
 ja .bad_pop
 mov [rsp+BPR_PREV], rax
.al_lit_next:
 inc qword [rsp+BPR_IDX]
 cmp qword [rsp+BPR_SUM], 32768
 je .al_done
 jmp .al_lengths
.al_repeat:
 cmp rax, 16
 je .al_16
 cmp rax, 17
 je .al_17
 jmp .bad_pop
.al_16:
 mov rdi, r12
 mov esi, 2
 lea rdx, [rsp+BPR_TEMP]
 call bitreader_read
 test eax, eax
 jnz .bad_pop
 mov rax, [rsp+BPR_TEMP]
 add rax, 3
 mov [rsp+BPR_TEMP], rax
 mov rcx, [rsp+BPR_REPSYM]
 cmp rcx, 16
 jne .al_16_new
 mov rdx, [rsp+BPR_REPEAT]
 sub rdx, 2
 shl rdx, 2
 add rdx, rax
 mov [rsp+BPR_REPEAT], rdx
 jmp .al_lengths
.al_16_new:
 cmp rcx, 17
 jne .al_16_store
 ; Flush a preceding zero run.
 lea rdi, [r14]
 mov rsi, r13
 mov rdx, [rsp+BPR_IDX]
 mov rcx, [rsp+BPR_REPSYM]
 mov r8, [rsp+BPR_REPEAT]
 mov r9, [rsp+BPR_PREV]
 lea r10, [rsp+BPR_SUM]
 call .flush_repeat
 cmp rax, -1
 je .bad_pop
 mov [rsp+BPR_IDX], rax
.al_16_store:
 mov qword [rsp+BPR_REPSYM], 16
 mov rax, [rsp+BPR_TEMP]
 mov [rsp+BPR_REPEAT], rax
 jmp .al_lengths
.al_17:
 mov rdi, r12
 mov esi, 3
 lea rdx, [rsp+BPR_TEMP]
 call bitreader_read
 test eax, eax
 jnz .bad_pop
 mov rax, [rsp+BPR_TEMP]
 add rax, 3
 mov [rsp+BPR_TEMP], rax
 mov rcx, [rsp+BPR_REPSYM]
 cmp rcx, 17
 jne .al_17_new
 mov rdx, [rsp+BPR_REPEAT]
 sub rdx, 2
 shl rdx, 3
 add rdx, rax
 mov [rsp+BPR_REPEAT], rdx
 jmp .al_lengths
.al_17_new:
 cmp rcx, 16
 jne .al_17_store
 lea rdi, [r14]
 mov rsi, r13
 mov rdx, [rsp+BPR_IDX]
 mov rcx, [rsp+BPR_REPSYM]
 mov r8, [rsp+BPR_REPEAT]
 mov r9, [rsp+BPR_PREV]
 lea r10, [rsp+BPR_SUM]
 call .flush_repeat
 cmp rax, -1
 je .bad_pop
 mov [rsp+BPR_IDX], rax
 cmp qword [rsp+BPR_SUM], 32768
 je .bad_pop
.al_17_store:
 mov qword [rsp+BPR_REPSYM], 17
 mov rax, [rsp+BPR_TEMP]
 mov [rsp+BPR_REPEAT], rax
 jmp .al_lengths
.al_done:
 ; A trailing zero run is forbidden; a trailing 16 run is emitted.
 cmp qword [rsp+BPR_REPSYM], 17
 je .bad_pop
 lea rdi, [r14]
 mov rsi, r13
 mov rdx, [rsp+BPR_IDX]
 mov rcx, [rsp+BPR_REPSYM]
 mov r8, [rsp+BPR_REPEAT]
 mov r9, [rsp+BPR_PREV]
 lea r10, [rsp+BPR_SUM]
 call .flush_repeat
 cmp rax, -1
 je .bad_pop
 mov [rsp+BPR_IDX], rax
 cmp qword [rsp+BPR_SUM], 32768
 jne .bad_pop
 ; A complex alphabet needs at least two non-zero lengths.
 xor r8d, r8d
 xor r9d, r9d
.real_count:
 cmp r8, r13
 jae .real_count_done
 cmp byte [r14+r8], 0
 je .real_next
 inc r9
.real_next:
 inc r8
 jmp .real_count
.real_count_done:
 cmp r9, 2
 jb .bad_pop
 mov rdi, r14
 mov rsi, r13
 mov rdx, r15
 mov rcx, [rsp+BPR_SYMS]
 mov r8d, 15
 call brotli_prefix_build
 test eax, eax
 jnz .bad_pop
 xor eax, eax
 jmp .out

; ---- simple prefix code ----
.simple:
 mov rdi, r12
 mov esi, 2
 lea rdx, [rsp+BPR_TEMP]
 call bitreader_read
 test eax, eax
 jnz .bad_pop
 mov rax, [rsp+BPR_TEMP]
 inc rax
 mov [rsp+BPR_NSYM], rax
 ; ALPHABET_BITS = floor(log2(alphabet-1)) + 1 (0 for alphabet 1).
 mov rax, r13
 dec rax
 xor ecx, ecx
 test rax, rax
 jz .abits_done
 bsr rcx, rax
 inc ecx
.abits_done:
 mov [rsp+BPR_ALPHABITS], rcx
 xor ebx, ebx
.simple_syms:
 cmp rbx, [rsp+BPR_NSYM]
 jae .simple_syms_done
 mov qword [rsp+BPR_TEMP], 0
 mov rdi, r12
 mov rsi, [rsp+BPR_ALPHABITS]
 lea rdx, [rsp+BPR_TEMP]
 call bitreader_read
 test eax, eax
 jnz .bad_pop
 mov rax, [rsp+BPR_TEMP]
 cmp rax, r13
 jae .bad_pop
 lea rdx, [rsp+BPR_CLSYMS]
 mov [rdx+rbx*4], eax
 inc rbx
 jmp .simple_syms
.simple_syms_done:
 ; Reject duplicate symbols.
 xor r8d, r8d
.dup_outer:
 cmp r8, [rsp+BPR_NSYM]
 jae .dup_done
 lea rdx, [rsp+BPR_CLSYMS]
 mov eax, [rdx+r8*4]
 lea r9, [r8+1]
.dup_inner:
 cmp r9, [rsp+BPR_NSYM]
 jae .dup_next
 cmp eax, [rdx+r9*4]
 je .bad_pop
 inc r9
 jmp .dup_inner
.dup_next:
 inc r8
 jmp .dup_outer
.dup_done:
 mov rax, [rsp+BPR_NSYM]
 cmp rax, 4
 jne .simple_ts_done
 mov rdi, r12
 mov esi, 1
 lea rdx, [rsp+BPR_TEMP]
 call bitreader_read
 test eax, eax
 jnz .bad_pop
 mov rax, [rsp+BPR_TEMP]
 mov [rsp+BPR_TS], rax
.simple_ts_done:
 lea rdx, [rsp+BPR_CLSYMS]
 mov rax, [rsp+BPR_NSYM]
 cmp rax, 1
 jne .simple_two
 ; One symbol: zero-bit code.
 mov eax, [rdx]
 mov [r15+BPT_SINGLE_SYM], eax
 mov dword [r15+BPT_SINGLE], 1
 mov dword [r15+BPT_MAXLEN], 0
 mov rdi, r15
 xor eax, eax
 mov ecx, 16
 rep stosd
 xor eax, eax
 jmp .out
.simple_two:
 cmp rax, 2
 jne .simple_three
 mov eax, [rdx]
 mov byte [r14+rax], 1
 mov eax, [rdx+4]
 mov byte [r14+rax], 1
 jmp .simple_build
.simple_three:
 cmp rax, 3
 jne .simple_four
 mov eax, [rdx]
 mov byte [r14+rax], 1
 mov eax, [rdx+4]
 mov byte [r14+rax], 2
 mov eax, [rdx+8]
 mov byte [r14+rax], 2
 jmp .simple_build
.simple_four:
 cmp qword [rsp+BPR_TS], 0
 jne .simple_four_select
 mov eax, [rdx]
 mov byte [r14+rax], 2
 mov eax, [rdx+4]
 mov byte [r14+rax], 2
 mov eax, [rdx+8]
 mov byte [r14+rax], 2
 mov eax, [rdx+12]
 mov byte [r14+rax], 2
 jmp .simple_build
.simple_four_select:
 mov eax, [rdx]
 mov byte [r14+rax], 1
 mov eax, [rdx+4]
 mov byte [r14+rax], 2
 mov eax, [rdx+8]
 mov byte [r14+rax], 3
 mov eax, [rdx+12]
 mov byte [r14+rax], 3
.simple_build:
 mov rdi, r14
 mov rsi, r13
 mov rdx, r15
 mov rcx, [rsp+BPR_SYMS]
 mov r8d, 15
 call brotli_prefix_build
 test eax, eax
 jnz .bad_pop
 xor eax, eax
 jmp .out

.bad_pop:
 mov eax, 1
.out:
 add rsp, BPR_LOCAL
 pop r15
 pop r14
 pop r13
 pop r12
 pop rbp
 pop rbx
 ret
.bad:
 mov eax, 1
 ret

; Read one code-length-code length value (0..5) from the bit reader.
; rdi=bit_reader -> eax value or -1.
.read_cl_value:
 push rbx
 push rcx
 push rdx
 push rsi
 push rdi
 push r8
 push r9
 push r10
 push r11
 mov rbx, rdi
 sub rsp, 16
 mov rdi, rbx
 mov esi, 1
 mov rdx, rsp
 call bitreader_read
 test eax, eax
 jnz .clv_bad
 mov rax, [rsp]
 test rax, rax
 jnz .clv_one
 mov rdi, rbx
 mov esi, 1
 mov rdx, rsp
 call bitreader_read
 test eax, eax
 jnz .clv_bad
 mov rax, [rsp]
 test rax, rax
 jnz .clv_three
 xor eax, eax
 jmp .clv_out
.clv_three:
 mov eax, 3
 jmp .clv_out
.clv_one:
 mov rdi, rbx
 mov esi, 1
 mov rdx, rsp
 call bitreader_read
 test eax, eax
 jnz .clv_bad
 cmp qword [rsp], 0
 jne .clv_more
 mov eax, 4
 jmp .clv_out
.clv_more:
 mov rdi, rbx
 mov esi, 1
 mov rdx, rsp
 call bitreader_read
 test eax, eax
 jnz .clv_bad
 cmp qword [rsp], 0
 jne .clv_three_bits
 mov eax, 2
 jmp .clv_out
.clv_three_bits:
 mov rdi, rbx
 mov esi, 1
 mov rdx, rsp
 call bitreader_read
 test eax, eax
 jnz .clv_bad
 cmp qword [rsp], 0
 jne .clv_five
 mov eax, 1
 jmp .clv_out
.clv_five:
 mov eax, 5
.clv_out:
 add rsp, 16
 pop r11
 pop r10
 pop r9
 pop r8
 pop rdi
 pop rsi
 pop rdx
 pop rcx
 pop rbx
 ret
.clv_bad:
 mov eax, -1
 add rsp, 16
 pop r11
 pop r10
 pop r9
 pop r8
 pop rdi
 pop rsi
 pop rdx
 pop rcx
 pop rbx
 ret

; Flush a pending repeat. rdi=lengths, rsi=alphabet, rdx=index,
; rcx=repsym, r8=repeat, r9=prev, r10=&Kraft_sum
; -> rax new index or -1.
.flush_repeat:
 test rcx, rcx
 jz .flush_none
 cmp rcx, 16
 jne .flush_count_ready
 mov rax, r8
 mov r11d, 15
 sub r11d, r9d
 mov ecx, r11d
 shl rax, cl
 add [r10], rax
 cmp qword [r10], 32768
 ja .flush_bad
 mov ecx, 16
.flush_count_ready:
 mov r11, rdx
 add r11, r8
 jc .flush_bad
 cmp r11, rsi
 ja .flush_bad
 test r8, r8
 jz .flush_none
.flush_loop:
 cmp rcx, 16
 jne .flush_zero
 mov [rdi+rdx], r9b
 jmp .flush_next
.flush_zero:
 mov byte [rdi+rdx], 0
.flush_next:
 inc rdx
 dec r8
 jnz .flush_loop
.flush_none:
 mov rax, rdx
 ret
.flush_bad:
 mov rax, -1
 ret

section '.rodata' align 16
cl_order: db 1,2,3,4,0,5,17,6,16,7,8,9,10,11,12,13,14,15

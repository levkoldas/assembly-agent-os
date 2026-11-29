; brotli_encode.asm - native Brotli compressed encoder.
;
; Pure library; caller owns input, output and hash workspace.

format ELF64
use64

include 'brotli_encode.inc'
include '../base/bitstream_u8.inc'

extrn bitwriter_init
extrn bitwriter_write
extrn bitwriter_position
extrn cmd_ins_base
extrn cmd_copy_base
extrn cmd_ins_base_values
extrn cmd_copy_base_values
extrn cmd_ins_ebits
extrn cmd_copy_ebits

public brotli_encode

BE_BW = 0
BE_SRC = 32
BE_LEN = 40
BE_DST = 48
BE_CAP = 56
BE_OUTLEN = 64
BE_WS = 72
BE_POS = 80
BE_LIT = 88
BE_TEMP = 96
BE_TEMP2 = 104
BE_LOCAL = 120

section '.text' executable

brotli_encode:
 test rdi, rdi
 jz .bad
 test rsi, rsi
 jz .bad
 cmp rsi, BROTLI_ENCODE_MAX
 ja .bad
 test rdx, rdx
 jz .bad
 test rcx, rcx
 jz .bad
 test r8, r8
 jz .bad
 test r9, r9
 jz .bad
 push rbx
 push rbp
 push r12
 push r13
 push r14
 push r15
 sub rsp, BE_LOCAL
 mov rbp, rsp
 mov rbx, rsp
 mov [rbp+BE_SRC], rdi
 mov [rbp+BE_LEN], rsi
 mov [rbp+BE_DST], rdx
 mov [rbp+BE_CAP], rcx
 mov [rbp+BE_OUTLEN], r8
 mov [rbp+BE_WS], r9
 mov qword [rbp+BE_POS], 0
 mov qword [rbp+BE_LIT], 0
 ; Zero the 65,536-entry position table.
 mov rdi, [rbp+BE_WS]
 xor eax, eax
 mov ecx, 65536
 rep stosd
 mov rdi, rbx
 mov rsi, [rbp+BE_DST]
 mov rdx, [rbp+BE_CAP]
 call bitwriter_init
 test eax, eax
 jnz .bad_pop

 ; ---- stream and meta-block header ----
 xor eax, eax
 mov ecx, 1
 call .write                    ; WBITS = 16 (one zero bit)
 cmp qword [rbp+BE_LEN], 65536
 ja .mni5
 mov r12d, 4
 xor r13d, r13d
 jmp .mni_code
.mni5:
 cmp qword [rbp+BE_LEN], 1048576
 ja .mni6
 mov r12d, 5
 mov r13d, 1
 jmp .mni_code
.mni6:
 mov r12d, 6
 mov r13d, 2
.mni_code:
 mov eax, 1
 mov ecx, 1
 call .write                    ; ISLAST = 1
 xor eax, eax
 mov ecx, 1
 call .write                    ; ISLASTEMPTY = 0
 mov eax, r13d
 mov ecx, 2
 call .write                    ; MNIBBLES
 mov rax, [rbp+BE_LEN]
 dec rax
 mov ecx, r12d
 shl ecx, 2
 call .write                    ; MLEN - 1
 ; NBLTYPESL/I/D = 1
 xor eax, eax
 mov ecx, 1
 call .write
 xor eax, eax
 mov ecx, 1
 call .write
 xor eax, eax
 mov ecx, 1
 call .write
 ; NPOSTFIX = 3, NDIRECT encoded four-bit value 15.
 mov eax, 3
 mov ecx, 2
 call .write
 mov eax, 15
 mov ecx, 4
 call .write
 ; Context mode LSB6 for the single literal block type.
 xor eax, eax
 mov ecx, 2
 call .write
 ; NTREESL = 1, NTREESD = 1.
 xor eax, eax
 mov ecx, 1
 call .write
 xor eax, eax
 mov ecx, 1
 call .write
 ; Literal tree: 256 symbols of length 8.
 mov edi, 256
 mov esi, 8
 call .write_uniform_tree
 test eax, eax
 jnz .bad_pop
 ; Insert/copy tree: 320 nine-bit and 384 ten-bit symbols.
 mov edi, 704
 mov esi, 320
 mov edx, 9
 mov ecx, 10
 call .write_mixed_tree
 test eax, eax
 jnz .bad_pop
 ; Distance tree: 504 nine-bit and 16 ten-bit symbols.
 mov edi, 520
 mov esi, 504
 mov edx, 9
 mov ecx, 10
 call .write_mixed_tree
 test eax, eax
 jnz .bad_pop

 ; ---- greedy hash parse ----
.parse_loop:
 mov r12, [rbp+BE_POS]
 mov rax, [rbp+BE_LEN]
 sub rax, r12
 cmp rax, 4
 jb .tail
 ; Hash the next four bytes and fetch the previous occurrence.
 mov rsi, [rbp+BE_SRC]
 mov eax, [rsi+r12]
 imul eax, 2654435761
 shr eax, 16
 and eax, 0xffff
 mov rdi, [rbp+BE_WS]
 mov r13d, [rdi+rax*4]
 lea rcx, [r12+1]
 mov [rdi+rax*4], ecx
 test r13d, r13d
 jz .literal
 dec r13
 cmp r13, r12
 jae .literal
 mov r14, r12
 sub r14, r13                    ; distance
 cmp r14, 65520
 ja .literal
 ; Verify and extend the match.
 mov eax, [rsi+r13]
 cmp eax, [rsi+r12]
 jne .literal
 mov r15d, 4
.match_extend:
 mov rax, r15
 add rax, r12
 cmp rax, [rbp+BE_LEN]
 jae .match_ready
 mov rdx, r15
 add rdx, r13
 mov al, [rsi+rdx]
 mov rcx, r15
 add rcx, r12
 cmp al, [rsi+rcx]
 jne .match_ready
 inc r15
 jmp .match_extend
.match_ready:
 ; Emit command length, then the inserted literals, then the distance.
 mov rax, r12
 sub rax, [rbp+BE_LIT]
 mov [rbp+BE_TEMP], rax
 mov rdi, rax
 mov rsi, r15
 call .emit_command
 test eax, eax
 jnz .bad_pop
 mov rdi, [rbp+BE_SRC]
 add rdi, [rbp+BE_LIT]
 mov esi, [rbp+BE_TEMP]
 call .write_literals
 test eax, eax
 jnz .bad_pop
 mov edi, r14d
 call .emit_distance
 test eax, eax
 jnz .bad_pop
 ; Insert hash entries for the covered positions.
 lea r8, [r12+1]
 mov r9, r12
 add r9, r15
.insert_hashes:
 cmp r8, r9
 jae .after_match
 mov rax, [rbp+BE_LEN]
 sub rax, r8
 cmp rax, 4
 jb .after_match
 mov rsi, [rbp+BE_SRC]
 mov eax, [rsi+r8]
 imul eax, 2654435761
 shr eax, 16
 and eax, 0xffff
 mov rdi, [rbp+BE_WS]
 lea rcx, [r8+1]
 mov [rdi+rax*4], ecx
 inc r8
 jmp .insert_hashes
.after_match:
 add [rbp+BE_POS], r15
 mov rax, [rbp+BE_POS]
 mov [rbp+BE_LIT], rax
 jmp .parse_loop
.literal:
 inc qword [rbp+BE_POS]
 jmp .parse_loop

.tail:
 mov r12, [rbp+BE_POS]
 mov rax, [rbp+BE_LEN]
 cmp [rbp+BE_LIT], rax
 jae .finish
 ; Final insert-only command; the copy and distance are ignored.
 mov rdi, rax
 sub rdi, [rbp+BE_LIT]
 mov [rbp+BE_TEMP], rdi
 mov esi, 2
 call .emit_command
 test eax, eax
 jnz .bad_pop
 mov rdi, [rbp+BE_SRC]
 add rdi, [rbp+BE_LIT]
 mov esi, [rbp+BE_TEMP]
 call .write_literals
 test eax, eax
 jnz .bad_pop
.finish:
 mov rdi, rbx
 call bitwriter_position
 cmp rax, -1
 je .bad_pop
 add rax, 7
 shr rax, 3
 mov rcx, [rbp+BE_OUTLEN]
 mov [rcx], rax
 xor eax, eax
 jmp .out
.bad_pop:
 mov eax, 1
.out:
 add rsp, BE_LOCAL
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

; .write: eax=value, ecx=count -> eax status. Uses RBX as writer context.
.write:
 mov rdx, rax
 mov rsi, rcx
 mov rdi, rbx
 jmp bitwriter_write

; .write_rev: eax=canonical code, ecx=bits -> eax status.
; Brotli transmits canonical codes most-significant bit first, while the raw
; bit writer emits the low bit of its value first.
.write_rev:
 mov r8d, ecx
 mov r11d, eax
 xor r9d, r9d
 xor r10d, r10d
.rev_loop:
 cmp r10d, r8d
 jae .rev_done
 mov edx, r11d
 mov ecx, r10d
 shr edx, cl
 and edx, 1
 mov ecx, r8d
 dec ecx
 sub ecx, r10d
 shl edx, cl
 or r9d, edx
 inc r10d
 jmp .rev_loop
.rev_done:
 mov eax, r9d
 mov ecx, r8d
 jmp .write

; .write_literals(rdi=bytes, esi=count) -> eax status
.write_literals:
 push r12
 push r13
 push r14
 push r15
 sub rsp, 8
 mov r12, rdi
 mov r13d, esi
.wl_loop:
 test r13d, r13d
 jz .wl_ok
 movzx eax, byte [r12]
 mov ecx, 8
 call .write_rev
 test eax, eax
 jnz .wl_bad
 inc r12
 dec r13d
 jmp .wl_loop
.wl_ok:
 xor eax, eax
 jmp .wl_out
.wl_bad:
 mov eax, 1
.wl_out:
 add rsp, 8
 pop r15
 pop r14
 pop r13
 pop r12
 ret

; .write_cl_len: eax=0..2 -> eax status
.write_cl_len:
 cmp eax, 0
 jne .wcl_one
 xor eax, eax
 mov ecx, 2
 jmp .write
.wcl_one:
 cmp eax, 1
 jne .wcl_two
 mov eax, 7
 mov ecx, 4
 jmp .write
.wcl_two:
 mov eax, 3
 mov ecx, 3
 jmp .write

; .emit_run(edi=count, esi=lit_code, edx=lit_bits,
;            ecx=rep_code, r8d=rep_bits)
.emit_run:
 push r12
 push r13
 push r14
 push r15
 sub rsp, 8
 mov r12d, edi
 mov r13d, esi
 mov r14d, edx
 mov r15d, ecx
 mov [rsp], r8d
.run_loop:
 test r12d, r12d
 jz .run_ok
 mov eax, r13d
 mov ecx, r14d
 call .write
 test eax, eax
 jnz .run_bad
 dec r12d
 jz .run_ok
 cmp r12d, 6
 jb .run_short
 mov eax, r15d
 mov ecx, [rsp]
 call .write
 test eax, eax
 jnz .run_bad
 mov eax, 3
 mov ecx, 2
 call .write
 test eax, eax
 jnz .run_bad
 sub r12d, 6
 jmp .run_loop
.run_short:
 cmp r12d, 3
 jb .run_loop
 mov eax, r15d
 mov ecx, [rsp]
 call .write
 test eax, eax
 jnz .run_bad
 mov eax, r12d
 sub eax, 3
 mov ecx, 2
 call .write
 test eax, eax
 jnz .run_bad
 xor r12d, r12d
 jmp .run_loop
.run_ok:
 xor eax, eax
 jmp .run_out
.run_bad:
 mov eax, 1
.run_out:
 add rsp, 8
 pop r15
 pop r14
 pop r13
 pop r12
 ret

; .write_cl_lengths(edi=sym1, esi=sym2, edx=sym3,
;                    ecx=val1, r8d=val2, r9d=val3)
; Writes code-length-code lengths in RFC order until the Kraft sum is 32.
.write_cl_lengths:
 push rbx
 push r12
 push r13
 push r14
 push r15
 sub rsp, 32
 mov [rsp], edi
 mov [rsp+4], esi
 mov [rsp+8], edx
 mov [rsp+12], ecx
 mov [rsp+16], r8d
 mov [rsp+20], r9d
 mov r12d, 0                   ; order index
 mov r13d, 0                   ; Kraft sum
.cll_loop:
 cmp r12d, 18
 jae .cll_ok
 lea rax, [cl_order]
 movzx eax, byte [rax+r12]
 xor r14d, r14d                ; value
 cmp eax, [rsp]
 jne .cll_s2
 mov r14d, [rsp+12]
 jmp .cll_have
.cll_s2:
 cmp eax, [rsp+4]
 jne .cll_s3
 mov r14d, [rsp+16]
 jmp .cll_have
.cll_s3:
 cmp eax, [rsp+8]
 jne .cll_have
 mov r14d, [rsp+20]
.cll_have:
 mov eax, r14d
 call .write_cl_len
 test eax, eax
 jnz .cll_bad
 test r14d, r14d
 jz .cll_next
 cmp r14d, 1
 jne .cll_add2
 add r13d, 16
 jmp .cll_next
.cll_add2:
 add r13d, 8
.cll_next:
 inc r12d
 cmp r13d, 32
 jne .cll_loop
.cll_ok:
 xor eax, eax
 jmp .cll_out
.cll_bad:
 mov eax, 1
.cll_out:
 add rsp, 32
 pop r15
 pop r14
 pop r13
 pop r12
 pop rbx
 ret

; .write_uniform_tree(edi=alphabet, esi=length) -> eax
.write_uniform_tree:
 push r12
 push r13
 push r14
 push r15
 sub rsp, 8
 mov r12d, edi
 mov r13d, esi
 ; Complex prefix code, HSKIP 0.
 xor eax, eax
 mov ecx, 2
 call .write
 ; Code-length-code lengths: symbol length=1, symbol16=1.
 mov edi, r13d
 mov esi, 16
 mov edx, -1
 mov ecx, 1
 mov r8d, 1
 mov r9d, 0
 call .write_cl_lengths
 test eax, eax
 jnz .ut_bad
 ; Alphabet lengths: literal(length), then repeat-16 runs.
 mov edi, r12d
 xor esi, esi                   ; literal code 0
 mov edx, 1
 mov ecx, 1                     ; repeat-16 code 1
 mov r8d, 1
 call .emit_run
 test eax, eax
 jnz .ut_bad
 xor eax, eax
 jmp .ut_out
.ut_bad:
 mov eax, 1
.ut_out:
 add rsp, 8
 pop r15
 pop r14
 pop r13
 pop r12
 ret

; .write_mixed_tree(edi=alphabet, esi=nshort, edx=short, ecx=long)
.write_mixed_tree:
 push r12
 push r13
 push r14
 push r15
 sub rsp, 24
 mov r12d, edi
 mov r13d, esi
 mov r14d, edx
 mov r15d, ecx
 ; Complex prefix code, HSKIP 0; cl symbols [short,long,16] with 1,2,2.
 xor eax, eax
 mov ecx, 2
 call .write
 mov edi, r14d
 mov esi, r15d
 mov edx, 16
 mov ecx, 1
 mov r8d, 2
 mov r9d, 2
 call .write_cl_lengths
 test eax, eax
 jnz .mt_bad
 ; Short lengths: cl literal code 0/1 bit; repeat-16 code 3/2 bits.
 mov edi, r13d
 xor esi, esi
 mov edx, 1
 mov ecx, 3
 mov r8d, 2
 call .emit_run
 test eax, eax
 jnz .mt_bad
 ; Long lengths: cl literal code 1/2 bits.
 mov edi, r12d
 sub edi, r13d
 mov esi, 1
 mov edx, 2
 mov ecx, 3
 mov r8d, 2
 call .emit_run
 test eax, eax
 jnz .mt_bad
 xor eax, eax
 jmp .mt_out
.mt_bad:
 mov eax, 1
.mt_out:
 add rsp, 24
 pop r15
 pop r14
 pop r13
 pop r12
 ret

; .emit_command(edi=insert_len, esi=copy_len, edx=distance) -> eax
.emit_command:
 push rbx
 push r12
 push r13
 push r14
 push r15
 sub rsp, 64
 mov [rsp], edi                 ; insert length
 mov [rsp+4], esi               ; copy length
 mov [rsp+8], edx               ; distance
 ; Find insert code.
 xor r12d, r12d
.ic_loop:
 cmp r12d, 24
 jae .cmd_bad
 lea rax, [cmd_ins_base_values]
 movzx r13d, word [rax+r12*2]
 lea rax, [cmd_ins_ebits]
 movzx r14d, byte [rax+r12]
 mov r15d, 1
 mov ecx, r14d
 shl r15d, cl
 dec r15d                     ; extra range
 add r15d, r13d
 mov eax, [rsp]
 cmp eax, r13d
 jb .ic_next
 cmp eax, r15d
 ja .ic_next
 sub eax, r13d
 mov [rsp+12], eax             ; insert extra
 mov [rsp+16], r14d            ; insert ebits
 mov [rsp+20], r12d            ; insert code
 jmp .ic_done
.ic_next:
 inc r12d
 jmp .ic_loop
.ic_done:
 ; Find copy code.
 xor r12d, r12d
.cc_loop:
 cmp r12d, 24
 jae .cmd_bad
 lea rax, [cmd_copy_base_values]
 movzx r13d, word [rax+r12*2]
 lea rax, [cmd_copy_ebits]
 movzx r14d, byte [rax+r12]
 mov r15d, 1
 mov ecx, r14d
 shl r15d, cl
 dec r15d
 add r15d, r13d
 mov eax, [rsp+4]
 cmp eax, r13d
 jb .cc_next
 cmp eax, r15d
 ja .cc_next
 sub eax, r13d
 mov [rsp+24], eax
 mov [rsp+28], r14d
 mov [rsp+32], r12d
 jmp .cc_done
.cc_next:
 inc r12d
 jmp .cc_loop
.cc_done:
 ; Find a command symbol >= 128 with the chosen codes.
 mov r15d, 128
.sym_loop:
 cmp r15d, 704
 jae .cmd_bad
 mov eax, r15d
 shr eax, 6                    ; cell
 lea rdx, [cmd_ins_base]
 movzx r12d, byte [rdx+rax]
 mov ecx, r15d
 shr ecx, 3
 and ecx, 7
 add r12d, ecx
 cmp r12d, [rsp+20]
 jne .sym_next
 lea rdx, [cmd_copy_base]
 movzx r13d, byte [rdx+rax]
 mov ecx, r15d
 and ecx, 7
 add r13d, ecx
 cmp r13d, [rsp+32]
 jne .sym_next
 jmp .sym_found
.sym_next:
 inc r15d
 jmp .sym_loop
.sym_found:
 mov eax, r15d
 mov ecx, 9
 cmp r15d, 320
 jb .sym_write
 add eax, 320                  ; first ten-bit canonical code
 mov ecx, 10
.sym_write:
 call .write_rev
 test eax, eax
 jnz .cmd_bad
 mov eax, [rsp+12]
 mov ecx, [rsp+16]
 call .write
 test eax, eax
 jnz .cmd_bad
 mov eax, [rsp+24]
 mov ecx, [rsp+28]
 call .write
 test eax, eax
 jnz .cmd_bad
 ; Distance is written by the caller after the inserted literals.
 xor eax, eax
 jmp .cmd_out
.cmd_bad:
 mov eax, 1
.cmd_out:
 add rsp, 64
 pop r15
 pop r14
 pop r13
 pop r12
 pop rbx
 ret

; .emit_distance(edi=distance) -> eax
.emit_distance:
 push r12
 push r13
 push r14
 push r15
 sub rsp, 24
 mov [rsp], edi
 mov eax, edi
 cmp eax, 120
 ja .dist_extra
 add eax, 15
 mov [rsp+4], eax              ; dcode
 mov dword [rsp+8], 0          ; dextra
 mov dword [rsp+12], 0         ; nbits
 jmp .dist_write
.dist_extra:
 mov r12d, 136
.de_loop:
 cmp r12d, 520
 jae .dist_bad
 mov eax, r12d
 sub eax, 136
 mov r14d, eax
 shr r14d, 3                    ; hcode
 and eax, 7                    ; lcode
 mov edx, r14d
 shr edx, 1
 inc edx                       ; nbits
 mov r13d, 1
 mov ecx, edx
 shl r13d, cl
 dec r13d                      ; max extra
 mov r15d, r14d
 and r15d, 1
 add r15d, 2
 mov ecx, edx
 shl r15d, cl
 sub r15d, 4
 shl r15d, 3
 add r15d, eax
 add r15d, 121
 mov eax, [rsp]
 cmp eax, r15d
 jb .de_next
 sub eax, r15d
 test eax, 7
 jnz .de_next
 shr eax, 3
 cmp eax, r13d
 ja .de_next
 mov [rsp+4], r12d
 mov [rsp+8], eax
 mov [rsp+12], edx
 jmp .dist_write
.de_next:
 inc r12d
 jmp .de_loop
.dist_write:
 mov eax, [rsp+4]
 mov ecx, 9
 cmp eax, 504
 jb .dist_code_write
 add eax, 504                  ; first ten-bit canonical code
 mov ecx, 10
.dist_code_write:
 call .write_rev
 test eax, eax
 jnz .dist_bad
 mov eax, [rsp+8]
 mov ecx, [rsp+12]
 call .write
 test eax, eax
 jnz .dist_bad
 xor eax, eax
 jmp .dist_out
.dist_bad:
 mov eax, 1
.dist_out:
 add rsp, 24
 pop r15
 pop r14
 pop r13
 pop r12
 ret

section '.rodata'
cl_order: db 1,2,3,4,0,5,17,6,16,7,8,9,10,11,12,13,14,15

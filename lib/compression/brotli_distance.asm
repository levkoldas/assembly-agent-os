; brotli_distance.asm - Brotli backward-distance decoding.
;
; Pure library; caller-owned bit reader, prefix table, state and result.

format ELF64
use64

include 'brotli_distance.inc'
include 'brotli_prefix.inc'
include '../base/bitstream_u8.inc'

extrn bitreader_read
extrn brotli_prefix_decode
public brotli_distance_init
public brotli_distance_decode

section '.text' executable

brotli_distance_init:
 test rdi, rdi
 jz .bad
 mov dword [rdi+BROTLI_DIST_LAST0], 4
 mov dword [rdi+BROTLI_DIST_LAST1], 11
 mov dword [rdi+BROTLI_DIST_LAST2], 15
 mov dword [rdi+BROTLI_DIST_LAST3], 16
 xor eax, eax
 ret
.bad:
 mov eax, 1
 ret

brotli_distance_decode:
 test rdi, rdi
 jz .bad
 push rbx
 push r12
 push r13
 push r14
 push r15
 sub rsp, 48
 mov rbx, rdi
 mov r12, [rbx+BROTLI_DIST_BR]
 mov r13, [rbx+BROTLI_DIST_TABLE]
 mov r14, [rbx+BROTLI_DIST_STATE]
 test r12, r12
 jz .bad_pop
 test r13, r13
 jz .bad_pop
 test r14, r14
 jz .bad_pop
 cmp dword [rbx+BROTLI_DIST_NPOSTFIX], 3
 ja .bad_pop
 cmp dword [rbx+BROTLI_DIST_NDIRECT], 120
 ja .bad_pop
 mov rdi, r12
 mov rsi, r13
 call brotli_prefix_decode
 cmp rax, -1
 je .bad_pop
 mov r15, rax                   ; distance symbol
 ; Alphabet bound: 16 + NDIRECT + (48 << NPOSTFIX).
 mov ecx, [rbx+BROTLI_DIST_NPOSTFIX]
 mov rax, 48
 shl rax, cl
 add rax, 16
 mov ecx, [rbx+BROTLI_DIST_NDIRECT]
 add rax, rcx
 cmp r15, rax
 jae .bad_pop
 mov qword [rsp+8], 1           ; push flag
 cmp r15, 16
 jae .not_special
 ; ---- special history symbols ----
 test r15, r15
 jnz .special_not_zero
 mov eax, [r14+BROTLI_DIST_LAST0]
 mov [rsp], eax
 mov qword [rsp+8], 0
 jmp .distance_ready
.special_not_zero:
 cmp r15, 4
 jae .special_delta
 ; Symbols 1..3 select second/third/fourth history values.
 mov eax, [r14 + r15*4]
 mov [rsp], eax
 jmp .distance_ready
.special_delta:
 ; Symbols 4..9 modify last, 10..15 modify second-to-last.
 mov eax, [r14+BROTLI_DIST_LAST0]
 mov ecx, r15d
 sub ecx, 4
 cmp r15, 10
 jb .delta_index_ready
 mov eax, [r14+BROTLI_DIST_LAST1]
 sub ecx, 6
.delta_index_ready:
 mov r8d, ecx
 shr r8d, 1
 inc r8d                         ; 1..3
 test cl, 1
 jnz .delta_positive
 sub eax, r8d
 jmp .delta_checked
.delta_positive:
 add eax, r8d
.delta_checked:
 test eax, eax
 jle .bad_pop
 mov [rsp], eax
 jmp .distance_ready

.not_special:
 mov ecx, [rbx+BROTLI_DIST_NDIRECT]
 lea rax, [rcx+16]
 cmp r15, rax
 jae .extra_distance
 ; Direct distances 1..NDIRECT.
 mov rax, r15
 sub rax, 15
 mov [rsp], eax
 jmp .distance_ready
.extra_distance:
 ; Extra-bit distance.
 mov rax, r15
 sub rax, 16
 sub rax, rcx                    ; dcode - NDIRECT - 16
 mov r8, rax                     ; base code
 mov [rsp+32], rax
 mov ecx, [rbx+BROTLI_DIST_NPOSTFIX]
 mov rdx, rax
 shr rdx, cl                     ; hcode
 mov r9, 1
 shl r9, cl
 dec r9
 and rax, r9                     ; lcode
 mov [rsp+16], rax
 mov rcx, [rbx+BROTLI_DIST_NPOSTFIX]
 inc ecx
 mov rax, [rsp+32]
 shr rax, cl
 inc rax                         ; ndistbits
 mov r15, rax
 mov rdi, r12
 mov rsi, r15
 lea rdx, [rsp+24]
 call bitreader_read
 test eax, eax
 jnz .bad_pop
 mov rcx, [rbx+BROTLI_DIST_NPOSTFIX]
 mov rax, [rsp+32]
 shr rax, cl                     ; hcode
 and eax, 1
 add eax, 2
 mov ecx, r15d
 shl rax, cl
 sub rax, 4                      ; offset
 add rax, [rsp+24]
 mov ecx, [rbx+BROTLI_DIST_NPOSTFIX]
 shl rax, cl
 add rax, [rsp+16]               ; lcode
 mov ecx, [rbx+BROTLI_DIST_NDIRECT]
 add rax, rcx
 inc rax
 mov [rsp], eax
.distance_ready:
 mov rax, [rsp]
 mov ecx, [rbx+BROTLI_DIST_MAXBACK]
 cmp eax, ecx
 ja .dictionary
 mov dword [rbx+BROTLI_DIST_ISDICT], 0
 cmp qword [rsp+8], 0
 je .store
 ; Push into history: last0..last2 shift right.
 mov edx, [r14+BROTLI_DIST_LAST2]
 mov [r14+BROTLI_DIST_LAST3], edx
 mov edx, [r14+BROTLI_DIST_LAST1]
 mov [r14+BROTLI_DIST_LAST2], edx
 mov edx, [r14+BROTLI_DIST_LAST0]
 mov [r14+BROTLI_DIST_LAST1], edx
 mov [r14+BROTLI_DIST_LAST0], eax
 jmp .store
.dictionary:
 mov dword [rbx+BROTLI_DIST_ISDICT], 1
.store:
 mov [rbx+BROTLI_DIST_VALUE], eax
 xor eax, eax
 jmp .out
.bad_pop:
 mov eax, 1
.out:
 add rsp, 48
 pop r15
 pop r14
 pop r13
 pop r12
 pop rbx
 ret
.bad:
 mov eax, 1
 ret

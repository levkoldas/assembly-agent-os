; Canonical Huffman code assignment from symbol code lengths.
;
;   huffman_codes_from_lengths(rdi=lengths, rsi=nsyms, rdx=codes,
;                              rcx=max_bits) -> eax 0/1
;
; lengths is a byte array of nsyms code lengths (0 means unused); codes receives
; nsyms u32 canonical codes, most-significant bit first as DEFLATE expects
; before its bit reversal. max_bits must be 1..32. The routine counts lengths,
; derives per-length starting codes and assigns symbols in order, rejecting a
; length above max_bits or an oversubscribed set. No allocation or global state.

format ELF64
include 'huffman_codes.inc'

section '.text' executable
public huffman_codes_from_lengths

huffman_codes_from_lengths:
 test rdi, rdi
 jz .bad
 test rdx, rdx
 jz .bad
 test rcx, rcx
 jz .bad
 cmp rcx, 32
 ja .bad
 push rbx
 push rbp
 push r12
 push r13
 push r14
 push r15
 sub rsp, 272
 mov r12, rdi
 mov r13, rsi
 mov r14, rdx
 mov r15, rcx
 ; bl_count[0..32] and next_code[0..32] at rsp and rsp+136.
 xor eax, eax
 mov rdi, rsp
 mov ecx, 68
 rep stosd
 xor r8d, r8d
.count:
 cmp r8, r13
 jae .counts_ready
 movzx eax, byte [r12 + r8]
 cmp rax, r15
 ja .bad_pop
 test eax, eax
 jz .count_next
 inc dword [rsp + rax*4]
.count_next:
 inc r8
 jmp .count
.counts_ready:
 xor eax, eax
 xor r9d, r9d
 mov r10d, 1
.next:
 cmp r10, r15
 ja .assign
 mov r11d, [rsp + r10*4 - 4]
 add r9d, r11d
 shl r9d, 1
 mov [rsp + 136 + r10*4], r9d
 inc r10
 jmp .next
.assign:
 xor r8d, r8d
.sym:
 cmp r8, r13
 jae .done
 movzx eax, byte [r12 + r8]
 test eax, eax
 jz .zero
 cmp rax, r15
 ja .bad_pop
 mov r9d, [rsp + 136 + rax*4]
 mov ecx, eax
 mov edx, 1
 shl rdx, cl
 cmp r9, rdx
 jae .bad_pop
 inc dword [rsp + 136 + rax*4]
 mov [r14 + r8*4], r9d
 inc r8
 jmp .sym
.zero:
 mov dword [r14 + r8*4], 0
 inc r8
 jmp .sym
.done:
 xor eax, eax
 jmp .out
.bad_pop:
 mov eax, 1
.out:
 add rsp, 272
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

; huffman_lengths_from_freq_u64(rdi=freq u64*, rsi=nsyms, rdx=lengths u8*,
;                               rcx=max_bits, r8=weights u64*, r9=parents u32*)
;   -> eax 0 on success, 1 on invalid input or an over-deep tree.
; O(nsyms^2) two-minimum selection over at most 2*nsyms-1 nodes.
public huffman_lengths_from_freq_u64

huffman_lengths_from_freq_u64:
 test rdi, rdi
 jz .bad
 test rdx, rdx
 jz .bad
 test r8, r8
 jz .bad
 test r9, r9
 jz .bad
 test rsi, rsi
 jz .bad
 test rcx, rcx
 jz .bad
 cmp rcx, HUFFMAN_MAX_BITS
 ja .bad
 push rbx
 push rbp
 push r12
 push r13
 push r14
 push r15
 sub rsp, 24
 mov r12, rdi                    ; frequencies
 mov r13, rsi                    ; symbol count
 mov r14, rdx                    ; output lengths
 mov r15, rcx                    ; maximum depth
 mov rbx, r8                     ; node weights
 mov rbp, r9                     ; parent indices
 xor r8d, r8d                    ; symbol index
 xor r9d, r9d                    ; positive symbols
 xor r10d, r10d                  ; first positive symbol
.init:
 cmp r8, r13
 jae .init_done
 mov rax, [r12 + r8*8]
 mov [rbx + r8*8], rax
 mov dword [rbp + r8*4], -1
 mov byte [r14 + r8], 0
 test rax, rax
 jnz .positive
 ; exclude absent symbols from the merge set
 mov dword [rbp + r8*4], -2
 jmp .init_next
.positive:
 test r9, r9
 jnz .count_positive
 mov r10, r8
.count_positive:
 inc r9
.init_next:
 inc r8
 jmp .init
.init_done:
 test r9, r9
 jz .bad_pop
 cmp r9, 1
 jne .tree
 ; A lone symbol still needs one bit so it has a decodable code.
 mov byte [r14 + r10], 1
 xor eax, eax
 jmp .out
.tree:
 mov rdi, r13                    ; next free node
 mov rsi, r9                     ; active roots remaining
.merge:
 cmp rsi, 1
 jbe .depths
 xor r10d, r10d                  ; min1, -1 means unset
 xor r11d, r11d                  ; min2
 mov qword [rsp], -1
 mov qword [rsp + 8], -1
 xor r8d, r8d
.scan:
 cmp r8, rdi
 jae .scan_done
 cmp dword [rbp + r8*4], -1
 jne .scan_next
 mov rax, [rbx + r8*8]
 cmp qword [rsp], -1
 je .take1
 mov rdx, [rsp]
 cmp rax, [rbx + rdx*8]
 jb .take1
 cmp qword [rsp + 8], -1
 je .take2
 mov rdx, [rsp + 8]
 cmp rax, [rbx + rdx*8]
 jae .scan_next
.take2:
 mov [rsp + 8], r8
 jmp .scan_next
.take1:
 mov rax, [rsp]
 mov [rsp + 8], rax
 mov [rsp], r8
.scan_next:
 inc r8
 jmp .scan
.scan_done:
 cmp qword [rsp + 8], -1
 je .bad_pop
 mov r8, [rsp]
 mov r9, [rsp + 8]
 mov rax, [rbx + r8*8]
 add rax, [rbx + r9*8]
 jc .bad_pop
 mov [rbx + rdi*8], rax
 mov dword [rbp + rdi*4], -1
 mov [rbp + r8*4], edi
 mov [rbp + r9*4], edi
 inc rdi
 dec rsi
 jmp .merge
.depths:
 xor r8d, r8d
.depth_loop:
 cmp r8, r13
 jae .done
 cmp qword [r12 + r8*8], 0
 je .depth_next
 mov r9, r8
 xor ecx, ecx
.depth_walk:
 mov eax, [rbp + r9*4]
 cmp eax, -1
 je .depth_ready
 mov r9d, eax
 inc ecx
 cmp ecx, r15d
 jbe .depth_walk
 jmp .bad_pop
.depth_ready:
 test ecx, ecx
 jnz .depth_store
 mov ecx, 1
.depth_store:
 mov [r14 + r8], cl
.depth_next:
 inc r8
 jmp .depth_loop
.done:
 xor eax, eax
 jmp .out
.bad_pop:
 mov eax, 1
.out:
 add rsp, 24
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

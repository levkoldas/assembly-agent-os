; sliding_extreme_f32.asm - monotone-deque sliding minimum and maximum.
;
; Pure library; caller-owned input, output and deque.

format ELF64
use64

include 'sliding_extreme_f32.inc'

public sliding_min_f32
public sliding_max_f32

section '.text' executable

; Common validation for both directions. On success the caller has saved its
; output pointer and the deque is ready to scan.
; rdi=input, rsi=n, rdx=output, rcx=window, r8=deque

sliding_min_f32:
 test rdi, rdi
 jz .bad
 test rsi, rsi
 jz .bad
 test rdx, rdx
 jz .bad
 test r8, r8
 jz .bad
 test rcx, rcx
 jz .bad
 cmp rcx, rsi
 ja .bad
 cmp rdi, rdx
 je .bad
 push rbx
 mov rbx, rdx
 xor r9d, r9d
.finite:
 cmp r9, rsi
 jae .run
 mov eax, [rdi + r9*4]
 and eax, 0x7FFFFFFF
 cmp eax, 0x7F800000
 jae .bad_pop
 inc r9
 jmp .finite
.run:
 xor r9d, r9d                    ; head
 xor r10d, r10d                  ; tail
 xor r11d, r11d                  ; i
.scan:
 cmp r11, rsi
 jae .ok_pop
.pop:
 cmp r9, r10
 jae .push
 mov eax, [r8 + r10*4 - 4]
 movss xmm0, [rdi + rax*4]
 movss xmm1, [rdi + r11*4]
 ucomiss xmm0, xmm1
 jb .push
 dec r10
 jmp .pop
.push:
 mov [r8 + r10*4], r11d
 inc r10
.expire:
 cmp r11, rcx
 jb .emit
 cmp r9, r10
 jae .emit
 mov eax, [r8 + r9*4]
 mov rdx, r11
 sub rdx, rcx
 cmp eax, edx
 ja .emit
 inc r9
 jmp .expire
.emit:
 lea rdx, [r11 + 1]
 cmp rdx, rcx
 jb .next
 sub rdx, rcx
 mov eax, [r8 + r9*4]
 movss xmm0, [rdi + rax*4]
 movss [rbx + rdx*4], xmm0
.next:
 inc r11
 jmp .scan
.ok_pop:
 pop rbx
 xor eax, eax
 ret
.bad_pop:
 pop rbx
.bad:
 mov eax, 1
 ret

sliding_max_f32:
 test rdi, rdi
 jz .bad
 test rsi, rsi
 jz .bad
 test rdx, rdx
 jz .bad
 test r8, r8
 jz .bad
 test rcx, rcx
 jz .bad
 cmp rcx, rsi
 ja .bad
 cmp rdi, rdx
 je .bad
 push rbx
 mov rbx, rdx
 xor r9d, r9d
.finite:
 cmp r9, rsi
 jae .run
 mov eax, [rdi + r9*4]
 and eax, 0x7FFFFFFF
 cmp eax, 0x7F800000
 jae .bad_pop
 inc r9
 jmp .finite
.run:
 xor r9d, r9d
 xor r10d, r10d
 xor r11d, r11d
.scan:
 cmp r11, rsi
 jae .ok_pop
.pop:
 cmp r9, r10
 jae .push
 mov eax, [r8 + r10*4 - 4]
 movss xmm0, [rdi + rax*4]
 movss xmm1, [rdi + r11*4]
 ucomiss xmm0, xmm1
 ja .push
 dec r10
 jmp .pop
.push:
 mov [r8 + r10*4], r11d
 inc r10
.expire:
 cmp r11, rcx
 jb .emit
 cmp r9, r10
 jae .emit
 mov eax, [r8 + r9*4]
 mov rdx, r11
 sub rdx, rcx
 cmp eax, edx
 ja .emit
 inc r9
 jmp .expire
.emit:
 lea rdx, [r11 + 1]
 cmp rdx, rcx
 jb .next
 sub rdx, rcx
 mov eax, [r8 + r9*4]
 movss xmm0, [rdi + rax*4]
 movss [rbx + rdx*4], xmm0
.next:
 inc r11
 jmp .scan
.ok_pop:
 pop rbx
 xor eax, eax
 ret
.bad_pop:
 pop rbx
.bad:
 mov eax, 1
 ret

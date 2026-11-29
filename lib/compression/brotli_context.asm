; brotli_context.asm - Brotli literal context modes and context IDs.
;
; Pure library; caller-owned bit reader and mode array.

format ELF64
use64

include 'brotli_context.inc'
include '../base/bitstream_u8.inc'

extrn bitreader_read
public brotli_literal_context
public brotli_context_modes_read

section '.text' executable

brotli_literal_context:
 movzx eax, dil
 movzx ecx, sil
 and eax, 255
 and ecx, 255
 cmp edx, BROTLI_CMODE_SIGNED
 ja .bad
 test edx, edx
 jz .lsb6
 cmp edx, 1
 je .msb6
 cmp edx, 2
 je .utf8
 ; Signed: (Lut2[p1] << 3) | Lut2[p2].
 lea r8, [lut2]
 movzx r9d, byte [r8+rax]
 movzx ecx, byte [r8+rcx]
 shl r9d, 3
 or r9d, ecx
 mov eax, r9d
 ret
.lsb6:
 and eax, 0x3f
 ret
.msb6:
 shr eax, 2
 ret
.utf8:
 lea r8, [lut0]
 lea r9, [lut1]
 movzx eax, byte [r8+rax]
 movzx ecx, byte [r9+rcx]
 or eax, ecx
 ret
.bad:
 mov eax, -1
 ret

; brotli_context_modes_read(rdi=bit_reader, rsi=nbltypes, rdx=modes)
brotli_context_modes_read:
 test rdi, rdi
 jz .bad
 test rdx, rdx
 jz .bad
 test rsi, rsi
 jz .bad
 cmp rsi, 256
 ja .bad
 push rbx
 push r12
 push r13
 sub rsp, 16
 mov rbx, rdi
 mov r12, rsi
 mov r13, rdx
.loop:
 mov rdi, rbx
 mov esi, 2
 mov rdx, rsp
 call bitreader_read
 test eax, eax
 jnz .bad_pop
 mov al, [rsp]
 mov [r13], al
 inc r13
 dec r12
 jnz .loop
 xor eax, eax
 jmp .out
.bad_pop:
 mov eax, 1
.out:
 add rsp, 16
 pop r13
 pop r12
 pop rbx
 ret
.bad:
 mov eax, 1
 ret

section '.rodata' align 16
lut0:
 db 0,0,0,0,0,0,0,0,0,4,4,0,0,4,0,0
 db 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
 db 8,12,16,12,12,20,12,16,24,28,12,12,32,12,36,12
 db 44,44,44,44,44,44,44,44,44,44,32,32,24,40,28,12
 db 12,48,52,52,52,48,52,52,52,48,52,52,52,52,52,48
 db 52,52,52,52,52,48,52,52,52,52,52,24,12,28,12,12
 db 12,56,60,60,60,56,60,60,60,56,60,60,60,60,60,56
 db 60,60,60,60,60,56,60,60,60,60,60,24,12,28,12,0
 db 0,1,0,1,0,1,0,1,0,1,0,1,0,1,0,1
 db 0,1,0,1,0,1,0,1,0,1,0,1,0,1,0,1
 db 0,1,0,1,0,1,0,1,0,1,0,1,0,1,0,1
 db 0,1,0,1,0,1,0,1,0,1,0,1,0,1,0,1
 db 2,3,2,3,2,3,2,3,2,3,2,3,2,3,2,3
 db 2,3,2,3,2,3,2,3,2,3,2,3,2,3,2,3
 db 2,3,2,3,2,3,2,3,2,3,2,3,2,3,2,3
 db 2,3,2,3,2,3,2,3,2,3,2,3,2,3,2,3
lut1:
 db 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
 db 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
 db 0,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1
 db 2,2,2,2,2,2,2,2,2,2,1,1,1,1,1,1
 db 1,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2
 db 2,2,2,2,2,2,2,2,2,2,2,1,1,1,1,1
 db 1,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3
 db 3,3,3,3,3,3,3,3,3,3,3,1,1,1,1,0
 db 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
 db 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
 db 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
 db 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
 db 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
 db 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
 db 2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2
 db 2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2
lut2:
 db 0,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1
 db 2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2
 db 2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2
 db 2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2
 db 3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3
 db 3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3
 db 3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3
 db 3,3,3,3,3,3,3,3,3,3,3,3,3,3,3,3
 db 4,4,4,4,4,4,4,4,4,4,4,4,4,4,4,4
 db 4,4,4,4,4,4,4,4,4,4,4,4,4,4,4,4
 db 4,4,4,4,4,4,4,4,4,4,4,4,4,4,4,4
 db 4,4,4,4,4,4,4,4,4,4,4,4,4,4,4,4
 db 5,5,5,5,5,5,5,5,5,5,5,5,5,5,5,5
 db 5,5,5,5,5,5,5,5,5,5,5,5,5,5,5,5
 db 5,5,5,5,5,5,5,5,5,5,5,5,5,5,5,5
 db 6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,7

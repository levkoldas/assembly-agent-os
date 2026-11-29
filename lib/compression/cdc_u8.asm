; cdc_u8.asm - normalized gear-hash content-defined chunking.
;
; Pure library; no writable module state, allocation or upward imports.

format ELF64
use64

include 'cdc_u8.inc'

public cdc_init
public cdc_chunk_u8

section '.text' executable

; cdc_init(rdi=context, rsi=min, rdx=avg, rcx=max, r8=gear table) -> eax 0/1
; Derives two low-bit masks from the average size and stores the parameters.
cdc_init:
 test rdi, rdi
 jz .bad
 test r8, r8
 jz .bad
 test rsi, rsi
 jz .bad
 cmp rcx, rsi
 jb .bad
 cmp rdx, rsi
 jb .bad
 cmp rdx, rcx
 ja .bad
 mov [rdi + CDC_MIN], rsi
 mov [rdi + CDC_AVG], rdx
 mov [rdi + CDC_MAX], rcx
 mov [rdi + CDC_TABLE], r8
 ; bits = floor(log2(avg)); avg is nonzero and within [min,max].
 bsr rax, rdx
 mov rcx, rax                    ; strict mask bit count, capped at 63
 add rcx, 2
 cmp rcx, 63
 jbe .strict_bits
 mov ecx, 63
.strict_bits:
 mov r8, 1
 shl r8, cl
 dec r8
 mov [rdi + CDC_MASK_S], r8
 ; Loose mask uses bits-2, with a minimum of one bit.
 mov ecx, eax
 sub ecx, 2
 jnc .loose_bits
 mov ecx, 1
.loose_bits:
 test ecx, ecx
 jnz .loose_ready
 mov ecx, 1
.loose_ready:
 mov r8, 1
 shl r8, cl
 dec r8
 mov [rdi + CDC_MASK_L], r8
 xor eax, eax
 ret
.bad:
 mov eax, 1
 ret

; cdc_chunk_u8(rdi=context, rsi=data, rdx=length) -> rax chunk length or -1
cdc_chunk_u8:
 test rdi, rdi
 jz .bad
 test rdx, rdx
 jz .empty
 test rsi, rsi
 jz .bad
 mov r9, rsi                    ; data
 mov rcx, [rdi + CDC_MIN]
 test rcx, rcx
 jz .bad
 mov rax, [rdi + CDC_MAX]
 cmp rax, rcx
 jb .bad
 mov rsi, [rdi + CDC_AVG]
 cmp rsi, rcx
 jb .bad
 cmp rsi, rax
 ja .bad
 mov r11, [rdi + CDC_TABLE]
 test r11, r11
 jz .bad
 push rbx
 push r12
 mov rbx, [rdi + CDC_MASK_S]
 mov r12, [rdi + CDC_MASK_L]
 mov r10, rdx                   ; length
 mov rsi, [rdi + CDC_AVG]
 mov rdi, rax                   ; maximum
 xor r8d, r8d                   ; offset
 xor edx, edx                   ; gear hash
.low:
 cmp r8, rcx
 jae .low_done
 cmp r8, r10
 jae .done
 movzx eax, byte [r9 + r8]
 shl rdx, 1
 add rdx, [r11 + rax*8]
 inc r8
 jmp .low
.low_done:
 cmp r8, r10
 jae .done
.mid:
 cmp r8, rsi
 jae .high
 cmp r8, r10
 jae .done
 movzx eax, byte [r9 + r8]
 shl rdx, 1
 add rdx, [r11 + rax*8]
 inc r8
 test rdx, rbx
 jz .done
 jmp .mid
.high:
 cmp r8, rdi
 jae .done
 cmp r8, r10
 jae .done
 movzx eax, byte [r9 + r8]
 shl rdx, 1
 add rdx, [r11 + rax*8]
 inc r8
 test rdx, r12
 jz .done
 jmp .high
.done:
 mov rax, r8
 pop r12
 pop rbx
 ret
.empty:
 xor eax, eax
 ret
.bad:
 mov rax, -1
 ret

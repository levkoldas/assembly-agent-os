; superres.asm - AV1 horizontal super-resolution upscaling (spec 7.16).
;
; Exact first-party implementation of the AV1 upscaling process for one u16
; plane (av1_superres_upscale, run by av1_post.asm): 64 phases x 8 Q7 taps
; from the normative Upscale_Filter table, source columns clamped to the
; plane, 14-bit positions, output rounded by FILTER_BITS = 7 and clipped to
; BitDepth.  AV1 superres scales width only; height is unchanged.  Contract
; in superres.inc.

format ELF64
use64

section '.rodata' align 16
include 'lib/media/av1_superres.inc'
public av1_superres_filter

section '.text' executable

SUPERRES_SCALE_BITS_ = 14
SUPERRES_EXTRA_BITS_ = 8

public av1_superres_upscale

; ---------------------------------------------------------------------------
; av1_superres_upscale - spec 7.16 for one u16 plane (see superres.inc).
; Registers in the row loop: r12 dst row, r13 src row, r14d upW, r15d maxX,
; ebx stepX, ebp srcX; locals: [rsp+0] initialSubpelX, [rsp+4] rows left,
; [rsp+8] pixel max, [rsp+16] dst stride, [rsp+24] src stride.
av1_superres_upscale:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 40
    mov r10d, [rsp + 88 + 24]       ; BitDepth
    cmp r10d, 8
    je .bd_ok
    cmp r10d, 10
    jne .bad
.bd_ok:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    cmp rdi, rsi
    je .bad
    test edx, edx
    jz .bad
    cmp edx, ecx
    jae .bad                        ; upscaledPlaneW > downscaledPlaneW
    test r9d, r9d
    jz .bad
    test r8d, r8d
    js .bad
    mov eax, 1
    xchg ecx, r10d                  ; ecx = BitDepth, r10d = upW
    shl eax, cl
    dec eax
    mov [rsp + 8], eax              ; (1 << BitDepth) - 1
    mov r14d, r10d                  ; upW
    mov r15d, r8d                   ; maxX
    mov [rsp + 4], r9d
    mov eax, [rsp + 88 + 8]
    mov [rsp + 16], rax
    mov eax, [rsp + 88 + 16]
    mov [rsp + 24], rax
    mov r12, rdi
    mov r13, rsi
    ; stepX = ((downW << 14) + upW / 2) / upW
    mov r8d, edx                    ; downW
    mov eax, r8d
    shl eax, SUPERRES_SCALE_BITS_
    mov ecx, r14d
    shr ecx, 1
    add eax, ecx
    xor edx, edx
    div r14d
    mov ebx, eax                    ; stepX
    ; err = upW * stepX - (downW << 14)
    mov ecx, r14d
    imul ecx, ebx
    mov eax, r8d
    shl eax, SUPERRES_SCALE_BITS_
    sub ecx, eax                    ; err (signed)
    ; initialSubpelX = (-((upW - downW) << 13) + upW / 2) / upW
    ;                  + (1 << 7) - err / 2, masked to 14 bits
    mov eax, r14d
    sub eax, r8d
    shl eax, SUPERRES_SCALE_BITS_ - 1
    neg eax
    mov edx, r14d
    shr edx, 1
    add eax, edx
    cdq
    idiv r14d                       ; truncates toward zero
    mov edx, ecx
    shr edx, 31
    add ecx, edx
    sar ecx, 1                      ; err / 2 toward zero
    sub eax, ecx
    add eax, 1 shl (SUPERRES_EXTRA_BITS_ - 1)
    and eax, (1 shl SUPERRES_SCALE_BITS_) - 1
    mov [rsp + 0], eax
.row:
    mov ebp, [rsp + 0]
    sub ebp, 1 shl SUPERRES_SCALE_BITS_   ; srcX for x = 0
    xor r11d, r11d                  ; x
.col:
    mov eax, ebp
    sar eax, SUPERRES_SCALE_BITS_   ; srcXPx
    mov edx, ebp
    and edx, (1 shl SUPERRES_SCALE_BITS_) - 1
    shr edx, SUPERRES_EXTRA_BITS_   ; srcXSubpel
    shl edx, 4
    lea r9, [av1_superres_filter + rdx]
    sub eax, 3                      ; srcXPx + (k - SUPERRES_FILTER_OFFSET), k = 0
    xor r10d, r10d                  ; sum
    xor ecx, ecx                    ; k
.tap:
    lea edx, [rax + rcx]
    test edx, edx
    jns .lo_ok
    xor edx, edx
.lo_ok:
    cmp edx, r15d
    jle .hi_ok
    mov edx, r15d
.hi_ok:
    movzx edx, word [r13 + rdx*2]
    movsx r8d, word [r9 + rcx*2]
    imul edx, r8d
    add r10d, edx
    inc ecx
    cmp ecx, 8
    jb .tap
    add r10d, 1 shl (7 - 1)
    sar r10d, 7                     ; Round2(sum, FILTER_BITS)
    jns .pos
    xor r10d, r10d
.pos:
    cmp r10d, [rsp + 8]
    jle .store
    mov r10d, [rsp + 8]
.store:
    mov [r12 + r11*2], r10w
    add ebp, ebx
    inc r11d
    cmp r11d, r14d
    jb .col
    add r12, [rsp + 16]
    add r13, [rsp + 24]
    dec dword [rsp + 4]
    jnz .row
    xor eax, eax
    jmp .out
.bad:
    mov eax, 1
.out:
    add rsp, 40
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

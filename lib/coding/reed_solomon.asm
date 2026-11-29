; reed_solomon.asm - systematic 8+2 Reed-Solomon erasure coding.
;
; The coding matrix is [I; C] with C a Cauchy matrix over GF(256).  Cauchy
; structure makes every 8-row subset invertible, so any eight surviving
; shards reconstruct the data.  Recovery inverts the selected 8x8 system by
; Gauss-Jordan elimination, applies it to the missing data shards, then
; recomputes parity.
;
; Every shard product is rs_dot8: one output shard = sum of eight input
; shards times their GF(256) coefficients.  Multiplication by a constant c
; is linear over GF(2)^8 whatever the field polynomial, so the kernels are
; (caps-selected, same bytes): GFNI VGF2P8AFFINEQB with c's 8x8 bit matrix
; (the instruction's own GF2P8MULB fixes polynomial 0x11B, not this code's
; 0x11D); AVX2 VPSHUFB on c's low- and high-nibble product tables (the
; split-table method of Plank, Greenan and Miller, "Screaming Fast Galois
; Field Arithmetic Using Intel SIMD Instructions", FAST 2013); the same
; tables a byte at a time for tails and without AVX2.
;
; No global state.  All matrices and work vectors live on this module's
; stack frame.  gf_mul preserves every register except RAX, RCX, RDI, RSI, R8.

format ELF64
use64

include 'reed_solomon.inc'
include '../../defs.inc'

public rs8x2_encode
public rs8x2_recover

MAT   = 0
COEF  = 128
SEL   = 192
SCR   = 208
SRC   = 216                         ; 8 selected source pointers
CAPS  = 280
LOCAL = 296

section '.text' executable

; gf_mul(edi=a, esi=b) -> EAX = a*b in GF(256).
gf_mul:
    xor eax, eax
    mov ecx, 8
.loop:
    test esi, 1
    jz .noadd
    xor eax, edi
.noadd:
    shl edi, 1
    test edi, 0x100
    jz .nomask
    xor edi, RS_FIELD_POLY
.nomask:
    shr esi, 1
    dec ecx
    jnz .loop
    and eax, 0xFF
    ret

; gf_inv(edi=a) -> EAX = a^254, or 0 for zero input.
gf_inv:
    test edi, edi
    jz .zero
    push rbx
    push rbp
    push r12
    mov r12d, edi            ; base
    mov ebx, 1               ; result
    mov ebp, 254
.loop:
    test ebp, 1
    jz .square
    mov edi, ebx
    mov esi, r12d
    call gf_mul
    mov ebx, eax
.square:
    mov edi, r12d
    mov esi, r12d
    call gf_mul
    mov r12d, eax
    shr ebp, 1
    jnz .loop
    mov eax, ebx
    pop r12
    pop rbp
    pop rbx
    ret
.zero:
    xor eax, eax
    ret

; build_coeffs(rdi=out 16 bytes) - C[i][j] = inv((i+1) ^ (3+j)).
build_coeffs:
    push rbx
    push rbp
    push r12
    mov r12, rdi
    xor ebx, ebx
.iloop:
    cmp ebx, RS_PARITY_SHARDS
    jae .done
    xor ebp, ebp
.jloop:
    cmp ebp, RS_DATA_SHARDS
    jae .jdone
    lea edi, [rbx + 1]
    lea eax, [rbp + 3]
    xor edi, eax
    call gf_inv
    mov ecx, ebx
    shl ecx, 3
    add ecx, ebp
    mov [r12 + rcx], al
    inc ebp
    jmp .jloop
.jdone:
    inc ebx
    jmp .iloop
.done:
    pop r12
    pop rbp
    pop rbx
    ret

; rs_dot8(rdi = out, rsi = 8 coefficients, rdx = 8 source pointers, rcx =
; bytes, r8d = caps): out[i] = sum_j coef[j] * src_j[i].  out must not alias
; a source.
DT_NIB = 0                          ; 8 x 64: low-nibble products (x2), high (x2)
DT_MAT = 512                        ; 8 x 32: affine matrices (x4)
DT_CAPS = 768                       ; u32 caps
DT_FRAME = 800
rs_dot8:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbp, rsp
    sub rsp, DT_FRAME
    and rsp, -32
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx
    mov [rsp + DT_CAPS], r8d
    ; per coefficient: c * n and c * (n << 4) for n < 16, and the bit matrix
    ; whose row 7 - i holds bit i of c * 2^j in bit j
    xor ebx, ebx
.coef:
    xor r9d, r9d
.nib:
    movzx edi, byte [r13 + rbx]
    mov esi, r9d
    call gf_mul
    mov r10, rbx
    shl r10, 6
    add r10, rsp
    mov [r10 + r9 + DT_NIB], al
    mov [r10 + r9 + DT_NIB + 16], al
    movzx edi, byte [r13 + rbx]
    mov esi, r9d
    shl esi, 4
    call gf_mul
    mov r10, rbx
    shl r10, 6
    add r10, rsp
    mov [r10 + r9 + DT_NIB + 32], al
    mov [r10 + r9 + DT_NIB + 48], al
    inc r9d
    cmp r9d, 16
    jb .nib
    xor r11d, r11d                  ; matrix
    xor r9d, r9d                    ; j
.mcol:
    movzx edi, byte [r13 + rbx]
    mov esi, 1
    mov ecx, r9d
    shl esi, cl
    call gf_mul                     ; c * 2^j
    xor ecx, ecx                    ; i
.mrow:
    bt eax, ecx
    jnc .mnext
    mov r10d, 7
    sub r10d, ecx
    shl r10d, 3
    add r10d, r9d                   ; bit (7 - i) * 8 + j
    bts r11, r10
.mnext:
    inc ecx
    cmp ecx, 8
    jb .mrow
    inc r9d
    cmp r9d, 8
    jb .mcol
    mov r10, rbx
    shl r10, 5
    mov [rsp + DT_MAT + r10], r11
    mov [rsp + DT_MAT + r10 + 8], r11
    mov [rsp + DT_MAT + r10 + 16], r11
    mov [rsp + DT_MAT + r10 + 24], r11
    inc ebx
    cmp ebx, RS_DATA_SHARDS
    jb .coef
    xor ebx, ebx                    ; byte position
    mov eax, [rsp + DT_CAPS]
    test eax, CAP_AVX2
    jz .tail
    test eax, CAP_GFNI
    jz .shuf
.gfni:
    lea rax, [rbx + 32]
    cmp rax, r15
    ja .done_vec
    vpxor ymm0, ymm0, ymm0
    mov rax, [r14 + 0]
    vmovdqu ymm1, [rax + rbx]
    vgf2p8affineqb ymm1, ymm1, [rsp + DT_MAT + 0], 0
    vpxor ymm0, ymm0, ymm1
    mov rax, [r14 + 8]
    vmovdqu ymm1, [rax + rbx]
    vgf2p8affineqb ymm1, ymm1, [rsp + DT_MAT + 32], 0
    vpxor ymm0, ymm0, ymm1
    mov rax, [r14 + 16]
    vmovdqu ymm1, [rax + rbx]
    vgf2p8affineqb ymm1, ymm1, [rsp + DT_MAT + 64], 0
    vpxor ymm0, ymm0, ymm1
    mov rax, [r14 + 24]
    vmovdqu ymm1, [rax + rbx]
    vgf2p8affineqb ymm1, ymm1, [rsp + DT_MAT + 96], 0
    vpxor ymm0, ymm0, ymm1
    mov rax, [r14 + 32]
    vmovdqu ymm1, [rax + rbx]
    vgf2p8affineqb ymm1, ymm1, [rsp + DT_MAT + 128], 0
    vpxor ymm0, ymm0, ymm1
    mov rax, [r14 + 40]
    vmovdqu ymm1, [rax + rbx]
    vgf2p8affineqb ymm1, ymm1, [rsp + DT_MAT + 160], 0
    vpxor ymm0, ymm0, ymm1
    mov rax, [r14 + 48]
    vmovdqu ymm1, [rax + rbx]
    vgf2p8affineqb ymm1, ymm1, [rsp + DT_MAT + 192], 0
    vpxor ymm0, ymm0, ymm1
    mov rax, [r14 + 56]
    vmovdqu ymm1, [rax + rbx]
    vgf2p8affineqb ymm1, ymm1, [rsp + DT_MAT + 224], 0
    vpxor ymm0, ymm0, ymm1
    vmovdqu [r12 + rbx], ymm0
    add rbx, 32
    jmp .gfni
.shuf:
    vmovdqa ymm7, [rs_nibble_mask]
.shuf_loop:
    lea rax, [rbx + 32]
    cmp rax, r15
    ja .done_vec
    vpxor ymm0, ymm0, ymm0
    mov rax, [r14 + 0]
    vmovdqu ymm1, [rax + rbx]
    vpsrlw ymm2, ymm1, 4
    vpand ymm1, ymm1, ymm7
    vpand ymm2, ymm2, ymm7
    vmovdqu ymm3, [rsp + DT_NIB + 0]
    vpshufb ymm1, ymm3, ymm1
    vmovdqu ymm3, [rsp + DT_NIB + 32]
    vpshufb ymm2, ymm3, ymm2
    vpxor ymm0, ymm0, ymm1
    vpxor ymm0, ymm0, ymm2
    mov rax, [r14 + 8]
    vmovdqu ymm1, [rax + rbx]
    vpsrlw ymm2, ymm1, 4
    vpand ymm1, ymm1, ymm7
    vpand ymm2, ymm2, ymm7
    vmovdqu ymm3, [rsp + DT_NIB + 64]
    vpshufb ymm1, ymm3, ymm1
    vmovdqu ymm3, [rsp + DT_NIB + 96]
    vpshufb ymm2, ymm3, ymm2
    vpxor ymm0, ymm0, ymm1
    vpxor ymm0, ymm0, ymm2
    mov rax, [r14 + 16]
    vmovdqu ymm1, [rax + rbx]
    vpsrlw ymm2, ymm1, 4
    vpand ymm1, ymm1, ymm7
    vpand ymm2, ymm2, ymm7
    vmovdqu ymm3, [rsp + DT_NIB + 128]
    vpshufb ymm1, ymm3, ymm1
    vmovdqu ymm3, [rsp + DT_NIB + 160]
    vpshufb ymm2, ymm3, ymm2
    vpxor ymm0, ymm0, ymm1
    vpxor ymm0, ymm0, ymm2
    mov rax, [r14 + 24]
    vmovdqu ymm1, [rax + rbx]
    vpsrlw ymm2, ymm1, 4
    vpand ymm1, ymm1, ymm7
    vpand ymm2, ymm2, ymm7
    vmovdqu ymm3, [rsp + DT_NIB + 192]
    vpshufb ymm1, ymm3, ymm1
    vmovdqu ymm3, [rsp + DT_NIB + 224]
    vpshufb ymm2, ymm3, ymm2
    vpxor ymm0, ymm0, ymm1
    vpxor ymm0, ymm0, ymm2
    mov rax, [r14 + 32]
    vmovdqu ymm1, [rax + rbx]
    vpsrlw ymm2, ymm1, 4
    vpand ymm1, ymm1, ymm7
    vpand ymm2, ymm2, ymm7
    vmovdqu ymm3, [rsp + DT_NIB + 256]
    vpshufb ymm1, ymm3, ymm1
    vmovdqu ymm3, [rsp + DT_NIB + 288]
    vpshufb ymm2, ymm3, ymm2
    vpxor ymm0, ymm0, ymm1
    vpxor ymm0, ymm0, ymm2
    mov rax, [r14 + 40]
    vmovdqu ymm1, [rax + rbx]
    vpsrlw ymm2, ymm1, 4
    vpand ymm1, ymm1, ymm7
    vpand ymm2, ymm2, ymm7
    vmovdqu ymm3, [rsp + DT_NIB + 320]
    vpshufb ymm1, ymm3, ymm1
    vmovdqu ymm3, [rsp + DT_NIB + 352]
    vpshufb ymm2, ymm3, ymm2
    vpxor ymm0, ymm0, ymm1
    vpxor ymm0, ymm0, ymm2
    mov rax, [r14 + 48]
    vmovdqu ymm1, [rax + rbx]
    vpsrlw ymm2, ymm1, 4
    vpand ymm1, ymm1, ymm7
    vpand ymm2, ymm2, ymm7
    vmovdqu ymm3, [rsp + DT_NIB + 384]
    vpshufb ymm1, ymm3, ymm1
    vmovdqu ymm3, [rsp + DT_NIB + 416]
    vpshufb ymm2, ymm3, ymm2
    vpxor ymm0, ymm0, ymm1
    vpxor ymm0, ymm0, ymm2
    mov rax, [r14 + 56]
    vmovdqu ymm1, [rax + rbx]
    vpsrlw ymm2, ymm1, 4
    vpand ymm1, ymm1, ymm7
    vpand ymm2, ymm2, ymm7
    vmovdqu ymm3, [rsp + DT_NIB + 448]
    vpshufb ymm1, ymm3, ymm1
    vmovdqu ymm3, [rsp + DT_NIB + 480]
    vpshufb ymm2, ymm3, ymm2
    vpxor ymm0, ymm0, ymm1
    vpxor ymm0, ymm0, ymm2
    vmovdqu [r12 + rbx], ymm0
    add rbx, 32
    jmp .shuf_loop
.done_vec:
    vzeroupper
.tail:
    cmp rbx, r15
    jae .out
    xor edx, edx
    xor r9d, r9d
.tsum:
    mov rax, [r14 + r9*8]
    movzx eax, byte [rax + rbx]
    mov ecx, eax
    and eax, 15
    shr ecx, 4
    mov r10, r9
    shl r10, 6
    add r10, rsp
    xor dl, [r10 + DT_NIB + rax]
    xor dl, [r10 + DT_NIB + rcx + 32]
    inc r9d
    cmp r9d, RS_DATA_SHARDS
    jb .tsum
    mov [r12 + rbx], dl
    inc rbx
    jmp .tail
.out:
    mov rsp, rbp
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rs8x2_encode(rdi=ptrs, rsi=len, edx=caps)
rs8x2_encode:
    test rdi, rdi
    jz .bad_direct
    xor ecx, ecx
.check:
    cmp ecx, RS_TOTAL_SHARDS
    jae .ok
    cmp qword [rdi + rcx*8], 0
    je .bad_direct
    inc ecx
    jmp .check
.ok:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 24
    mov r12, rdi
    mov r13, rsi
    mov ebx, edx
    lea rdi, [rsp]
    call build_coeffs
    xor r14d, r14d
.ploop:
    mov rdi, [r12 + 64 + r14*8]
    lea rsi, [rsp + r14*8]
    mov rdx, r12
    mov rcx, r13
    mov r8d, ebx
    call rs_dot8
    inc r14d
    cmp r14d, RS_PARITY_SHARDS
    jb .ploop
    add rsp, 24
    pop r14
    pop r13
    pop r12
    pop rbx
    xor eax, eax
    ret
.bad_direct:
    mov eax, 1
    ret

; rs8x2_recover(rdi=ptrs, rsi=mask, rdx=len, ecx=caps)
rs8x2_recover:
    mov r9d, ecx
    test rdi, rdi
    jz .bad_direct
    xor ecx, ecx
.check:
    cmp ecx, RS_TOTAL_SHARDS
    jae .count
    cmp qword [rdi + rcx*8], 0
    je .bad_direct
    inc ecx
    jmp .check
.count:
    mov r8d, esi
    xor eax, eax
    xor ecx, ecx
.pc:
    bt r8d, ecx
    jnc .pcnext
    inc eax
.pcnext:
    inc ecx
    cmp ecx, RS_TOTAL_SHARDS
    jb .pc
    cmp eax, RS_DATA_SHARDS
    jb .few
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, LOCAL
    mov r12, rdi
    mov r13, rdx
    mov r14, rsi
    mov r15d, r9d                   ; caps
    ; clear matrix and work area
    lea rdi, [rsp]
    xor eax, eax
    mov ecx, CAPS / 8
    rep stosq
    mov [rsp + CAPS], r15d
    lea rdi, [rsp + COEF]
    call build_coeffs
    ; select the first eight present shards
    xor ebx, ebx
    xor ebp, ebp
.select:
    cmp ebp, RS_TOTAL_SHARDS
    jae .selected
    bt r14d, ebp
    jnc .selnext
    cmp ebx, RS_DATA_SHARDS
    jae .selnext
    mov [rsp + SEL + rbx], bpl
    mov eax, ebx
    shl eax, 4
    lea r11, [rsp + rax]
    xor ecx, ecx
.col:
    cmp ecx, RS_DATA_SHARDS
    jae .aug
    cmp ebp, RS_DATA_SHARDS
    jae .coef
    xor edx, edx
    cmp ecx, ebp
    jne .put
    mov edx, 1
.put:
    mov [r11 + rcx], dl
    jmp .colnext
.coef:
    mov edx, ebp
    sub edx, RS_DATA_SHARDS
    shl edx, 3
    add edx, ecx
    mov dl, [rsp + COEF + rdx]
    mov [r11 + rcx], dl
.colnext:
    inc ecx
    jmp .col
.aug:
    mov byte [r11 + 8 + rbx], 1
    inc ebx
.selnext:
    inc ebp
    jmp .select
.selected:
    xor ebx, ebx             ; pivot column
.gj_col:
    cmp ebx, RS_DATA_SHARDS
    jae .gj_done
    mov ebp, ebx
.find:
    mov eax, ebp
    shl eax, 4
    lea r11, [rsp + rax]
    cmp byte [r11 + rbx], 0
    jne .found
    inc ebp
    cmp ebp, RS_DATA_SHARDS
    jb .find
    jmp .bad_frame
.found:
    cmp ebp, ebx
    je .no_swap
    mov eax, ebx
    shl eax, 4
    lea r11, [rsp + rax]
    mov edx, ebp
    shl edx, 4
    lea r10, [rsp + rdx]
    xor ecx, ecx
.swap:
    cmp ecx, 16
    jae .no_swap
    mov r8b, [r11 + rcx]
    mov r9b, [r10 + rcx]
    mov [r11 + rcx], r9b
    mov [r10 + rcx], r8b
    inc ecx
    jmp .swap
.no_swap:
    mov eax, ebx
    shl eax, 4
    lea r11, [rsp + rax]
    movzx edi, byte [r11 + rbx]
    call gf_inv
    mov r15d, eax
    xor ecx, ecx
.scale:
    cmp ecx, 16
    jae .elim
    movzx edi, byte [r11 + rcx]
    mov esi, r15d
    mov [rsp + SCR], ecx
    call gf_mul
    mov ecx, [rsp + SCR]
    mov [r11 + rcx], al
    inc ecx
    jmp .scale
.elim:
    xor ebp, ebp
.erow:
    cmp ebp, RS_DATA_SHARDS
    jae .enext_col
    cmp ebp, ebx
    je .erow_next
    mov eax, ebp
    shl eax, 4
    lea r10, [rsp + rax]
    movzx edi, byte [r10 + rbx]
    test edi, edi
    jz .erow_next
    mov [rsp + SCR + 4], edi
    mov eax, ebx
    shl eax, 4
    lea r11, [rsp + rax]
    xor ecx, ecx
.ecol:
    cmp ecx, 16
    jae .erow_next
    movzx edi, byte [r11 + rcx]
    mov esi, [rsp + SCR + 4]
    mov [rsp + SCR], ecx
    call gf_mul
    mov ecx, [rsp + SCR]
    xor [r10 + rcx], al
    inc ecx
    jmp .ecol
.erow_next:
    inc ebp
    jmp .erow
.enext_col:
    inc ebx
    jmp .gj_col
.gj_done:
    ; copy inverse columns 8..15 into COEF
    xor ebx, ebx
.ir:
    cmp ebx, RS_DATA_SHARDS
    jae .apply
    mov eax, ebx
    shl eax, 4
    lea r11, [rsp + rax]
    mov eax, ebx
    shl eax, 3
    lea r10, [rsp + COEF + rax]
    xor ecx, ecx
.ic:
    cmp ecx, RS_DATA_SHARDS
    jae .ir_next
    mov dl, [r11 + 8 + rcx]
    mov [r10 + rcx], dl
    inc ecx
    jmp .ic
.ir_next:
    inc ebx
    jmp .ir
.apply:
    ; selected source pointers, then one rs_dot8 per missing data shard
    xor r9d, r9d
.srcs:
    movzx eax, byte [rsp + SEL + r9]
    mov rax, [r12 + rax*8]
    mov [rsp + SRC + r9*8], rax
    inc r9d
    cmp r9d, RS_DATA_SHARDS
    jb .srcs
    xor ebx, ebx
.missing:
    bt r14d, ebx
    jc .next_missing
    mov rdi, [r12 + rbx*8]
    lea rsi, [rsp + COEF + rbx*8]
    lea rdx, [rsp + SRC]
    mov rcx, r13
    mov r8d, [rsp + CAPS]
    call rs_dot8
.next_missing:
    inc ebx
    cmp ebx, RS_DATA_SHARDS
    jb .missing
.parity:
    mov rdi, r12
    mov rsi, r13
    mov edx, [rsp + CAPS]
    call rs8x2_encode
    test eax, eax
    jnz .bad_frame
    add rsp, LOCAL
    xor eax, eax
    jmp .out
.bad_frame:
    add rsp, LOCAL
    mov eax, 1
    jmp .out
.few:
    mov eax, 2
    ret
.bad_direct:
    mov eax, 1
    ret
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

section '.rodata' align 32
rs_nibble_mask: times 32 db 0x0F

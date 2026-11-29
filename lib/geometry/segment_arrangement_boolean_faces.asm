include 'segment_arrangement_boolean_faces.inc'

format ELF64
use64

section '.text' executable

public segment_arrangement_boolean_faces

; int segment_arrangement_boolean_faces(const BF *ctx)
segment_arrangement_boolean_faces:
    test rdi, rdi
    jz .invalid
    mov ecx, [rdi + BF_FACE_COUNT]
    cmp [rdi + BF_OUT_CAP], ecx
    jb .invalid
    mov r8d, [rdi + BF_OP]
    cmp r8d, BF_DIFFERENCE_B
    ja .invalid
    mov rsi, [rdi + BF_BITS]
    test rsi, rsi
    jz .invalid
    mov rdx, [rdi + BF_OUT]
    test rdx, rdx
    jz .invalid

    xor r9d, r9d
.loop:
    cmp r9d, ecx
    jae .success
    movzx eax, byte [rsi + r9]
    mov r10d, eax
    and r10d, 1
    shr eax, 1
    and eax, 1
    cmp r8d, BF_UNION
    je .union
    cmp r8d, BF_INTERSECTION
    je .intersection
    cmp r8d, BF_DIFFERENCE_A
    je .diff_a
    ; B - A
    xor r10d, 1
    and eax, r10d
    jmp .store
.union:
    or eax, r10d
    jmp .store
.intersection:
    and eax, r10d
    jmp .store
.diff_a:
    xor eax, 1
    and eax, r10d
.store:
    mov [rdx + r9], al
    inc r9d
    jmp .loop

.success:
    xor eax, eax
    ret
.invalid:
    mov eax, BF_INVALID
    ret

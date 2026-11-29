; font_cff.inc - CFF / CFF2 outline reader, included by font.asm.
;
; Formats: Adobe TN #5176 (CFF: header, INDEX, DICT, charset, FDSelect 0/3,
; CID-keyed FDArray with per-FD Private DICT and local Subrs), Adobe TN #5177
; (Type 2 charstrings) and the OpenType 'CFF2' chapter (32-bit INDEX counts,
; Top DICT without Private, FDSelect 0/3/4, VariationStore, vsindex/blend,
; no width and no endchar).  Structural data is validated on use: every INDEX
; access checks its offsets against the table end, so no CFF byte is read
; outside FONT_CFF..FONT_CFF_END.
;
; Interpreter: a direct byte-dispatch loop over one charstring with an
; explicit argument stack in the work record (48 entries for CFF, 513 for
; CFF2, 16.16 values held in 64 bits), subroutine calls by native recursion
; bounded by FT_CFF_DEPTH = 10, and an operation budget of FT_CFF_MAX_OPS
; operators+operands per glyph that bounds work even for loops through
; subroutines.  Hint operators are consumed (hintmask/cntrmask skip
; ceil(stems/8) bytes, counting implicit vstems); the optional advance-width
; operand of the first stack-clearing operator is dropped (advances come from
; hmtx).  endchar with four extra operands is the seac accent composition:
; base and accent are found through the Standard Encoding and the font's
; charset and drawn with the accent offset (adx, ady), as HarfBuzz does.
; Flex operators always produce their two curves.  CFF2 blend adds
; sum(delta_j * scalar_j) for the regions of the active vsindex, with scalars
; computed once per glyph and vsindex from the face's normalized instance.
; Cost: O(operations) <= FT_CFF_MAX_OPS per glyph; scalars O(regions*axes).

; ---------------------------------------------------------------- INDEX ---
; r9=offset array, edx=entry, r8d=offSize -> eax offset.  Clobbers rcx, rdx.
cff_off:
    imul edx, r8d
    add rdx, r9
    mov ecx, r8d
    xor eax, eax
.byte:
    shl eax, 8
    mov al, [rdx]
    inc rdx
    dec ecx
    jnz .byte
    ret

; rdi=INDEX, rsi=table end, ecx=CFF2 flag -> eax count or -1; r8d offSize,
; r9 offset array, r10 data base - 1, r11 first byte after the INDEX.
cff_index_info:
    test ecx, ecx
    jnz .count32
    lea rax, [rdi + 2]
    cmp rax, rsi
    ja .bad
    ldu16 eax, [rdi]
    lea r9, [rdi + 2]
    jmp .have
.count32:
    lea rax, [rdi + 4]
    cmp rax, rsi
    ja .bad
    ldu32 eax, [rdi]
    lea r9, [rdi + 4]
.have:
    test eax, eax
    jnz .entries
    mov r11, r9
    mov r10, r9
    xor r8d, r8d
    ret
.entries:
    cmp eax, 0x00FFFFFF
    ja .bad
    lea rdx, [r9 + 1]
    cmp rdx, rsi
    ja .bad
    movzx r8d, byte [r9]
    inc r9
    lea edx, [r8 - 1]
    cmp edx, 3
    ja .bad
    lea edx, [rax + 1]
    imul rdx, r8
    lea r10, [r9 + rdx]
    cmp r10, rsi
    ja .bad
    dec r10
    push rax
    mov edx, eax
    call cff_off
    lea r11, [r10 + rax]
    pop rax
    cmp r11, rsi
    ja .bad
    ret
.bad:
    mov eax, -1
    ret

; rdi=INDEX, rsi=table end, ecx=CFF2 flag, edx=entry -> rax data, rdx length;
; rax = 0 when the entry is absent or its offsets are invalid.
cff_index_get:
    push rbx
    push rbp
    mov ebx, edx
    call cff_index_info
    test eax, eax
    js .bad
    cmp ebx, eax
    jae .bad
    mov edx, ebx
    call cff_off
    mov ebp, eax
    lea edx, [rbx + 1]
    call cff_off
    test ebp, ebp
    jz .bad
    cmp eax, ebp
    jb .bad
    lea rcx, [r10 + rax]
    cmp rcx, r11
    ja .bad
    sub eax, ebp
    mov edx, eax
    lea rax, [r10 + rbp]
    jmp .out
.bad:
    xor eax, eax
    xor edx, edx
.out:
    pop rbp
    pop rbx
    ret

; Subroutine bias (TN #5177 §4.7): eax=count -> eax bias.
cff_bias:
    cmp eax, 1240
    jae .mid
    mov eax, 107
    ret
.mid:
    cmp eax, 33900
    jae .big
    mov eax, 1131
    ret
.big:
    mov eax, 32768
    ret

; ----------------------------------------------------------------- DICT ---
; rdi=DICT, rsi=end, edx=operator (escaped operators 0x100 | b1) -> eax 1
; found (rcx last operand, rdx the one before), 0 absent, -1 malformed.
; Real operands evaluate to 0 (no consumer needs one).  Last occurrence wins.
cff_dict_get:
    push rbx
    push r12
    mov r12d, edx
    xor ebx, ebx
    xor r8d, r8d
    xor r9d, r9d
    xor r10d, r10d
    xor r11d, r11d
.loop:
    cmp rdi, rsi
    jae .end
    movzx eax, byte [rdi]
    cmp eax, 28
    je .i16
    cmp eax, 29
    je .i32
    cmp eax, 30
    je .real
    cmp eax, 31
    je .bad
    cmp eax, 255
    je .bad
    cmp eax, 32
    jae .small
    inc rdi
    cmp eax, 12
    jne .op
    cmp rdi, rsi
    jae .bad
    movzx eax, byte [rdi]
    inc rdi
    or eax, 0x100
.op:
    cmp eax, r12d
    jne .consume
    mov ebx, 1
    mov r8, r10
    mov r9, r11
.consume:
    xor r10d, r10d
    xor r11d, r11d
    jmp .loop
.small:
    cmp eax, 247
    jae .two
    sub eax, 139
    inc rdi
    movsxd rax, eax
    jmp .push
.two:
    lea rcx, [rdi + 2]
    cmp rcx, rsi
    ja .bad
    movzx ecx, byte [rdi + 1]
    add rdi, 2
    cmp eax, 251
    jae .neg
    sub eax, 247
    shl eax, 8
    lea eax, [rax + rcx + 108]
    movsxd rax, eax
    jmp .push
.neg:
    sub eax, 251
    shl eax, 8
    lea eax, [rax + rcx + 108]
    neg eax
    movsxd rax, eax
    jmp .push
.i16:
    lea rcx, [rdi + 3]
    cmp rcx, rsi
    ja .bad
    lds16 eax, [rdi + 1]
    add rdi, 3
    movsxd rax, eax
    jmp .push
.i32:
    lea rcx, [rdi + 5]
    cmp rcx, rsi
    ja .bad
    ldu32 eax, [rdi + 1]
    add rdi, 5
    movsxd rax, eax
    jmp .push
.real:
    inc rdi
.nibbles:
    cmp rdi, rsi
    jae .bad
    movzx eax, byte [rdi]
    inc rdi
    mov ecx, eax
    and ecx, 15
    shr eax, 4
    cmp eax, 15
    je .real_done
    cmp ecx, 15
    jne .nibbles
.real_done:
    xor eax, eax
.push:
    mov r11, r10
    mov r10, rax
    jmp .loop
.end:
    mov eax, ebx
    mov rcx, r8
    mov rdx, r9
    jmp .out
.bad:
    mov eax, -1
.out:
    pop r12
    pop rbx
    ret

; ----------------------------------------------------------------- init ---
; r14=face with FONT_CFF set -> eax 0 / FONT_ERR_*.
; Frame: [rsp] Top DICT end.
cff1_init:
    push rbx
    push rbp
    push r12
    push r13
    sub rsp, 8
    mov r12, [r14 + FONT_CFF]
    mov r13, [r14 + FONT_CFF_END]
    mov rax, r13
    sub rax, r12
    cmp rax, 4
    jb .mal
    cmp byte [r12], 1
    jne .unsup
    movzx eax, byte [r12 + 2]
    cmp eax, 4
    jb .mal
    lea rdi, [r12 + rax]             ; Name INDEX
    mov rsi, r13
    xor ecx, ecx
    call cff_index_info
    test eax, eax
    js .mal
    mov rbx, r11                     ; Top DICT INDEX
    mov rdi, rbx
    mov rsi, r13
    xor ecx, ecx
    xor edx, edx
    call cff_index_get
    test rax, rax
    jz .mal
    mov rbp, rax
    add rdx, rax
    mov [rsp], rdx
    mov rdi, rbx
    mov rsi, r13
    xor ecx, ecx
    call cff_index_info
    mov rdi, r11                     ; String INDEX
    mov rsi, r13
    xor ecx, ecx
    call cff_index_info
    test eax, eax
    js .mal
    mov [r14 + FONT_CFF_GSUBRS], r11
    mov rdi, r11
    mov rsi, r13
    xor ecx, ecx
    call cff_index_info
    test eax, eax
    js .mal
    ; CharstringType must be 2
    mov rdi, rbp
    mov rsi, [rsp]
    mov edx, 0x106
    call cff_dict_get
    test eax, eax
    js .mal
    jz .cs
    cmp rcx, 2
    jne .unsup
.cs:
    mov rdi, rbp
    mov rsi, [rsp]
    mov edx, 17
    call cff_dict_get
    cmp eax, 1
    jne .mal
    call .offset
    jc .mal
    mov [r14 + FONT_CFF_CHARSTRINGS], rax
    mov rdi, rax
    mov rsi, r13
    xor ecx, ecx
    call cff_index_info
    test eax, eax
    js .mal
    ; charset: 0..2 predefined, else offset
    mov rdi, rbp
    mov rsi, [rsp]
    mov edx, 15
    call cff_dict_get
    test eax, eax
    js .mal
    jz .ros
    cmp rcx, 2
    jbe .charset_id
    call .offset
    jc .mal
    mov rcx, rax
.charset_id:
    mov [r14 + FONT_CFF_CHARSET], rcx
.ros:
    mov rdi, rbp
    mov rsi, [rsp]
    mov edx, 0x11E
    call cff_dict_get
    test eax, eax
    js .mal
    jz .private
    ; CID-keyed: FDArray and FDSelect
    mov rdi, rbp
    mov rsi, [rsp]
    mov edx, 0x124
    call cff_dict_get
    cmp eax, 1
    jne .mal
    call .offset
    jc .mal
    mov [r14 + FONT_CFF_FDARRAY], rax
    mov rdi, rax
    mov rsi, r13
    xor ecx, ecx
    call cff_index_info
    test eax, eax
    js .mal
    mov rdi, rbp
    mov rsi, [rsp]
    mov edx, 0x125
    call cff_dict_get
    cmp eax, 1
    jne .mal
    call .offset
    jc .mal
    mov [r14 + FONT_CFF_FDSELECT], rax
    jmp .ok
.private:
    mov rdi, rbp
    mov rsi, [rsp]
    mov edx, 18
    call cff_dict_get
    cmp eax, 1
    jne .mal
    ; rcx = offset, rdx = size
    mov rax, r13
    sub rax, r12
    cmp rcx, rax
    ja .mal
    cmp rdx, rax
    ja .mal
    lea r8, [rcx + rdx]
    cmp r8, rax
    ja .mal
    lea rdi, [r12 + rcx]
    lea rsi, [rdi + rdx]
    mov rbx, rdi
    mov edx, 19
    call cff_dict_get
    test eax, eax
    js .mal
    jz .vs
    mov rax, r13
    sub rax, rbx
    cmp rcx, rax
    jae .mal
    lea rdi, [rbx + rcx]
    mov [r14 + FONT_CFF_LSUBRS], rdi
    mov rsi, r13
    xor ecx, ecx
    call cff_index_info
    test eax, eax
    js .mal
.vs:
.ok:
    xor eax, eax
    jmp .out
; rcx = offset from the CFF start -> rax address, CF when outside the table
.offset:
    mov rax, r13
    sub rax, r12
    cmp rcx, rax
    jae .off_bad
    lea rax, [r12 + rcx]
    clc
    ret
.off_bad:
    stc
    ret
.unsup:
    mov eax, FONT_ERR_UNSUPPORTED
    jmp .out
.mal:
    mov eax, FONT_ERR_MALFORMED
.out:
    add rsp, 8
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; r14=face with FONT_CFF set to a CFF2 table -> eax 0 / FONT_ERR_*.
cff2_init:
    push rbx
    push rbp
    push r12
    push r13
    sub rsp, 8
    mov r12, [r14 + FONT_CFF]
    mov r13, [r14 + FONT_CFF_END]
    mov rax, r13
    sub rax, r12
    cmp rax, 5
    jb .mal
    cmp byte [r12], 2
    jne .unsup
    movzx eax, byte [r12 + 2]
    cmp eax, 5
    jb .mal
    ldu16 ecx, [r12 + 3]
    lea rbp, [r12 + rax]             ; Top DICT
    lea rbx, [rbp + rcx]             ; its end = global Subrs INDEX
    cmp rbx, r13
    ja .mal
    mov [r14 + FONT_CFF_GSUBRS], rbx
    mov rdi, rbx
    mov rsi, r13
    mov ecx, 1
    call cff_index_info
    test eax, eax
    js .mal
    mov rdi, rbp
    mov rsi, rbx
    mov edx, 17
    call cff_dict_get
    cmp eax, 1
    jne .mal
    call .offset
    jc .mal
    mov [r14 + FONT_CFF_CHARSTRINGS], rax
    mov rdi, rax
    mov rsi, r13
    mov ecx, 1
    call cff_index_info
    test eax, eax
    js .mal
    mov rdi, rbp
    mov rsi, rbx
    mov edx, 0x124
    call cff_dict_get
    cmp eax, 1
    jne .mal
    call .offset
    jc .mal
    mov [r14 + FONT_CFF_FDARRAY], rax
    mov rdi, rax
    mov rsi, r13
    mov ecx, 1
    call cff_index_info
    test eax, eax
    js .mal
    mov rdi, rbp
    mov rsi, rbx
    mov edx, 0x125
    call cff_dict_get
    test eax, eax
    js .mal
    jz .vstore
    call .offset
    jc .mal
    mov [r14 + FONT_CFF_FDSELECT], rax
.vstore:
    mov rdi, rbp
    mov rsi, rbx
    mov edx, 24
    call cff_dict_get
    test eax, eax
    js .mal
    jz .ok
    call .offset
    jc .mal
    lea rcx, [rax + 2]
    cmp rcx, r13
    ja .mal
    ldu16 edx, [rax]
    lea rax, [rax + 2]
    lea rcx, [rax + rdx]
    cmp rcx, r13
    ja .mal
    mov [r14 + FONT_CFF_VSTORE], rax
    mov [r14 + FONT_CFF_VSTORE_END], rcx
.ok:
    xor eax, eax
    jmp .out
.offset:
    mov rax, r13
    sub rax, r12
    cmp rcx, rax
    jae .off_bad
    lea rax, [r12 + rcx]
    clc
    ret
.off_bad:
    stc
    ret
.unsup:
    mov eax, FONT_ERR_UNSUPPORTED
    jmp .out
.mal:
    mov eax, FONT_ERR_MALFORMED
.out:
    add rsp, 8
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; --------------------------------------------------------------- lookups --
; r12=face, esi=gid -> eax font DICT index or -1 (FDSelect 0, 3, 4; ranges
; by binary search, O(log ranges)).
cff_fdselect:
    mov rdi, [r12 + FONT_CFF_FDSELECT]
    mov r11, [r12 + FONT_CFF_END]
    lea rax, [rdi + 1]
    cmp rax, r11
    ja .bad
    movzx eax, byte [rdi]
    test eax, eax
    jz .f0
    cmp eax, 3
    je .f3
    cmp eax, 4
    jne .bad
    cmp byte [r12 + FONT_OUTLINE], FONT_OUTLINE_CFF2
    jne .bad
    lea rax, [rdi + 5]
    cmp rax, r11
    ja .bad
    ldu32 ecx, [rdi + 1]             ; nRanges
    test ecx, ecx
    jz .bad
    imul rax, rcx, 6
    lea rax, [rdi + 5 + rax + 4]
    cmp rax, r11
    ja .bad
    lea r8, [rdi + 5]
    xor edx, edx                     ; lo
    mov r9d, ecx                     ; hi
.bs4:
    cmp edx, r9d
    jae .bs4_done
    lea eax, [rdx + r9]
    shr eax, 1
    imul r10, rax, 6
    ldu32 r10d, [r8 + r10]
    cmp r10d, esi
    ja .bs4_hi
    lea edx, [rax + 1]
    jmp .bs4
.bs4_hi:
    mov r9d, eax
    jmp .bs4
.bs4_done:
    test edx, edx
    jz .bad
    imul r10, rdx, 6                 ; next range first (or sentinel)
    ldu32 eax, [r8 + r10]
    cmp esi, eax
    jae .bad
    ldu16 eax, [r8 + r10 - 2]
    ret
.f0:
    mov eax, esi
    lea rax, [rdi + 1 + rax]
    cmp rax, r11
    jae .bad
    movzx eax, byte [rax]
    ret
.f3:
    lea rax, [rdi + 3]
    cmp rax, r11
    ja .bad
    ldu16 ecx, [rdi + 1]
    test ecx, ecx
    jz .bad
    imul rax, rcx, 3
    lea rax, [rdi + 3 + rax + 2]
    cmp rax, r11
    ja .bad
    lea r8, [rdi + 3]
    xor edx, edx
    mov r9d, ecx
.bs3:
    cmp edx, r9d
    jae .bs3_done
    lea eax, [rdx + r9]
    shr eax, 1
    imul r10, rax, 3
    ldu16 r10d, [r8 + r10]
    cmp r10d, esi
    ja .bs3_hi
    lea edx, [rax + 1]
    jmp .bs3
.bs3_hi:
    mov r9d, eax
    jmp .bs3
.bs3_done:
    test edx, edx
    jz .bad
    imul r10, rdx, 3
    ldu16 eax, [r8 + r10]
    cmp esi, eax
    jae .bad
    movzx eax, byte [r8 + r10 - 1]
    ret
.bad:
    mov eax, -1
    ret

; r12=face, edi=Standard Encoding code -> eax gid (0 = none).  Charset
; formats 0, 1, 2 and the predefined ISOAdobe charset; O(charset entries).
cff_std_gid:
    cmp edi, 255
    ja .none
    movzx eax, byte [cff_std_encoding + rdi]
    test eax, eax
    jz .none
    movzx r8d, word [r12 + FONT_NGLYPHS]
    mov rdx, [r12 + FONT_CFF_CHARSET]
    test rdx, rdx
    jnz .custom
    cmp eax, r8d
    jae .none
    ret
.custom:
    cmp rdx, 2
    jbe .none
    mov r11, [r12 + FONT_CFF_END]
    lea rcx, [rdx + 1]
    cmp rcx, r11
    ja .none
    movzx ecx, byte [rdx]
    inc rdx
    mov r9d, 1                       ; gid
    test ecx, ecx
    jnz .ranges
.f0:
    cmp r9d, r8d
    jae .none
    lea rcx, [rdx + 2]
    cmp rcx, r11
    ja .none
    ldu16 ecx, [rdx]
    cmp ecx, eax
    je .hit
    add rdx, 2
    inc r9d
    jmp .f0
.ranges:
    cmp ecx, 2
    ja .none
    mov r10d, ecx                    ; format
.range:
    cmp r9d, r8d
    jae .none
    lea rcx, [rdx + r10 + 2]
    cmp rcx, r11
    ja .none
    ldu16 esi, [rdx]                 ; first SID
    cmp r10d, 1
    jne .nleft16
    movzx ecx, byte [rdx + 2]
    add rdx, 3
    jmp .nleft
.nleft16:
    ldu16 ecx, [rdx + 2]
    add rdx, 4
.nleft:
    cmp eax, esi
    jb .skip
    lea edi, [rsi + rcx]
    cmp eax, edi
    ja .skip
    sub eax, esi
    add eax, r9d
    cmp eax, r8d
    jae .none
    ret
.skip:
    lea r9d, [r9 + rcx + 1]
    jmp .range
.hit:
    mov eax, r9d
    ret
.none:
    xor eax, eax
    ret

; r12=face, r15=work, eax=vsindex -> eax 0 / FONT_ERR_*.  Loads the region
; count and, for a varied instance, the region scalars of that
; ItemVariationData.
cff_set_vsindex:
    push rbx
    push rbp
    push r13
    mov [r15 + FONT_WORK_VSINDEX], eax
    mov dword [r15 + FONT_WORK_NREGIONS], 0
    mov rdi, [r12 + FONT_CFF_VSTORE]
    test rdi, rdi
    jz .none
    mov rsi, [r12 + FONT_CFF_VSTORE_END]
    mov edx, eax
    call ivs_data
    test rax, rax
    jz .mal
    mov rbx, rax
    mov rbp, rdx
    ldu16 ecx, [rbx + 4]
    cmp ecx, FT_MAX_REGIONS
    ja .unsup
    lea rax, [rbx + 6 + rcx*2]
    cmp rax, [r12 + FONT_CFF_VSTORE_END]
    ja .mal
    mov [r15 + FONT_WORK_NREGIONS], ecx
    xor r13d, r13d
.region:
    cmp r13d, [r15 + FONT_WORK_NREGIONS]
    jae .ok
    xorpd xmm0, xmm0
    cmp byte [r12 + FONT_VARIED], 0
    je .store
    ldu16 edx, [rbx + 6 + r13*2]
    mov rdi, rbp
    mov rsi, [r12 + FONT_CFF_VSTORE_END]
    call ivs_region_scalar
.store:
    movsd [r15 + FONT_WORK_SCALARS + r13*8], xmm0
    inc r13d
    jmp .region
.none:
    test eax, eax
    jnz .mal
.ok:
    xor eax, eax
    jmp .out
.unsup:
    mov eax, FONT_ERR_UNSUPPORTED
    jmp .out
.mal:
    mov eax, FONT_ERR_MALFORMED
.out:
    pop r13
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------- glyph ---
; r12=face, r15=work, esi=gid -> eax 0 / FONT_ERR_*.  Selects the local
; Subrs (per FD for CID-keyed CFF and CFF2), resets interpreter state and runs
; the glyph's charstring.  Frame: +0 vsindex, +8 Private start, +16 its end.
cff_glyph:
    push rbx
    push rbp
    push r13
    push r14
    sub rsp, 24
    mov ebx, esi
    xor r14d, r14d
    cmp byte [r12 + FONT_OUTLINE], FONT_OUTLINE_CFF2
    sete r14b
    mov dword [r15 + FONT_WORK_STACK_LIMIT], 48
    test r14d, r14d
    jz .limit
    mov dword [r15 + FONT_WORK_STACK_LIMIT], FT_CFF_STACK
.limit:
    mov [r15 + FONT_WORK_WIDTH_DONE], r14d
    mov rdi, [r12 + FONT_CFF_CHARSTRINGS]
    mov rsi, [r12 + FONT_CFF_END]
    mov ecx, r14d
    mov edx, ebx
    call cff_index_get
    test rax, rax
    jz .mal
    mov rbp, rax
    lea r13, [rax + rdx]
    mov rax, [r12 + FONT_CFF_LSUBRS]
    mov [r15 + FONT_WORK_LSUBRS], rax
    movzx eax, word [r12 + FONT_CFF_VSINDEX]
    mov [rsp], eax
    cmp qword [r12 + FONT_CFF_FDARRAY], 0
    je .subrs
    xor eax, eax
    cmp qword [r12 + FONT_CFF_FDSELECT], 0
    je .fd
    mov esi, ebx
    call cff_fdselect
    test eax, eax
    js .mal
.fd:
    mov rdi, [r12 + FONT_CFF_FDARRAY]
    mov rsi, [r12 + FONT_CFF_END]
    mov ecx, r14d
    mov edx, eax
    call cff_index_get
    test rax, rax
    jz .mal
    mov qword [r15 + FONT_WORK_LSUBRS], 0
    mov dword [rsp], 0
    mov rdi, rax
    lea rsi, [rax + rdx]
    mov edx, 18
    call cff_dict_get
    test eax, eax
    js .mal
    jz .subrs
    mov rax, [r12 + FONT_CFF_END]
    sub rax, [r12 + FONT_CFF]
    cmp rcx, rax
    ja .mal
    cmp rdx, rax
    ja .mal
    lea r8, [rcx + rdx]
    cmp r8, rax
    ja .mal
    mov rdi, [r12 + FONT_CFF]
    add rdi, rcx
    lea rsi, [rdi + rdx]
    mov [rsp + 8], rdi
    mov [rsp + 16], rsi
    mov edx, 19
    call cff_dict_get
    test eax, eax
    js .mal
    jz .pvs
    mov rax, [r12 + FONT_CFF_END]
    sub rax, [rsp + 8]
    cmp rcx, rax
    jae .mal
    add rcx, [rsp + 8]
    mov [r15 + FONT_WORK_LSUBRS], rcx
.pvs:
    mov rdi, [rsp + 8]
    mov rsi, [rsp + 16]
    mov edx, 22
    call cff_dict_get
    test eax, eax
    js .mal
    jz .subrs
    mov [rsp], ecx
.subrs:
    mov rdi, [r12 + FONT_CFF_GSUBRS]
    mov [r15 + FONT_WORK_GSUBRS], rdi
    mov rsi, [r12 + FONT_CFF_END]
    mov ecx, r14d
    call cff_index_info
    test eax, eax
    js .mal
    mov [r15 + FONT_WORK_GCOUNT], eax
    call cff_bias
    mov [r15 + FONT_WORK_GBIAS], eax
    mov dword [r15 + FONT_WORK_LCOUNT], 0
    mov rdi, [r15 + FONT_WORK_LSUBRS]
    test rdi, rdi
    jz .vsindex
    mov rsi, [r12 + FONT_CFF_END]
    mov ecx, r14d
    call cff_index_info
    test eax, eax
    js .mal
    mov [r15 + FONT_WORK_LCOUNT], eax
    call cff_bias
    mov [r15 + FONT_WORK_LBIAS], eax
.vsindex:
    mov eax, [rsp]
    call cff_set_vsindex
    test eax, eax
    jnz .out
    xor eax, eax
    mov [r15 + FONT_WORK_SP], eax
    mov [r15 + FONT_WORK_STEMS], eax
    mov [r15 + FONT_WORK_PENX], rax
    mov [r15 + FONT_WORK_PENY], rax
    mov rdi, rbp
    mov rsi, r13
    call cff_exec
    test eax, eax
    js .err
    xor eax, eax
    jmp .out
.err:
    mov eax, [r15 + FONT_WORK_ERROR]
    jmp .out
.mal:
    mov eax, FONT_ERR_MALFORMED
.out:
    add rsp, 24
    pop r14
    pop r13
    pop rbp
    pop rbx
    ret

; ----------------------------------------------------------- interpreter --
macro stk reg, idx {
    mov reg, [r15 + FONT_WORK_STACK + (idx) * 8]
}

; r12=face, r15=work, rdi=charstring, rsi=end -> eax 0 at end/return,
; 1 after endchar, -1 with FONT_WORK_ERROR.
; Frame: +0 adx, +8 ady, +16 accent gid (seac).
cff_exec:
    push rbx
    push rbp
    push r13
    push r14
    sub rsp, 40
    mov r13, rdi
    mov r14, rsi
.loop:
    cmp r13, r14
    jae .end
    inc dword [r15 + FONT_WORK_OPS]
    cmp dword [r15 + FONT_WORK_OPS], FT_CFF_MAX_OPS
    ja .ops
    movzx eax, byte [r13]
    cmp eax, 32
    jae .num
    cmp eax, 28
    je .short
    inc r13
    cmp eax, 12
    je .escape
    lea rcx, [cff_ops]
    movsxd rax, dword [rcx + rax*4]
    add rax, rcx
    jmp rax
.escape:
    cmp r13, r14
    jae .mal
    movzx eax, byte [r13]
    inc r13
    test eax, eax
    jz .clear                        ; dotsection
    cmp eax, 34
    je .hflex
    cmp eax, 35
    je .flex
    cmp eax, 36
    je .hflex1
    cmp eax, 37
    je .flex1
    jmp .unsup
; ---- operands
.num:
    cmp eax, 247
    jae .num2
    sub eax, 139
    inc r13
    movsxd rax, eax
    shl rax, 16
    jmp .push
.num2:
    cmp eax, 255
    je .fixed
    lea rcx, [r13 + 2]
    cmp rcx, r14
    ja .mal
    movzx ecx, byte [r13 + 1]
    add r13, 2
    cmp eax, 251
    jae .nneg
    sub eax, 247
    shl eax, 8
    lea eax, [rax + rcx + 108]
    jmp .n2
.nneg:
    sub eax, 251
    shl eax, 8
    lea eax, [rax + rcx + 108]
    neg eax
.n2:
    movsxd rax, eax
    shl rax, 16
    jmp .push
.fixed:
    lea rcx, [r13 + 5]
    cmp rcx, r14
    ja .mal
    ldu32 eax, [r13 + 1]
    add r13, 5
    movsxd rax, eax
    jmp .push
.short:
    lea rcx, [r13 + 3]
    cmp rcx, r14
    ja .mal
    lds16 eax, [r13 + 1]
    add r13, 3
    movsxd rax, eax
    shl rax, 16
.push:
    mov ecx, [r15 + FONT_WORK_SP]
    cmp ecx, [r15 + FONT_WORK_STACK_LIMIT]
    jae .stack
    mov [r15 + FONT_WORK_STACK + rcx*8], rax
    inc dword [r15 + FONT_WORK_SP]
    jmp .loop
; ---- hints
.stem:
    call .w_parity
    mov eax, [r15 + FONT_WORK_SP]
    sub eax, ebx
    shr eax, 1
    add [r15 + FONT_WORK_STEMS], eax
    jmp .clear
.hintmask:
    call .w_parity
    mov eax, [r15 + FONT_WORK_SP]
    sub eax, ebx
    shr eax, 1
    add [r15 + FONT_WORK_STEMS], eax
    mov eax, [r15 + FONT_WORK_STEMS]
    add eax, 7
    shr eax, 3
    add r13, rax
    cmp r13, r14
    ja .mal
    jmp .clear
; ---- moves
.rmoveto:
    mov ecx, 2
    call .w_more
    mov eax, [r15 + FONT_WORK_SP]
    sub eax, ebx
    cmp eax, 2
    jb .stack
    stk rax, rbx
    add [r15 + FONT_WORK_PENX], rax
    stk rax, rbx + 1
    add [r15 + FONT_WORK_PENY], rax
    call .moveto
    jmp .clear
.hmoveto:
    mov ecx, 1
    call .w_more
    cmp [r15 + FONT_WORK_SP], ebx
    jbe .stack
    stk rax, rbx
    add [r15 + FONT_WORK_PENX], rax
    call .moveto
    jmp .clear
.vmoveto:
    mov ecx, 1
    call .w_more
    cmp [r15 + FONT_WORK_SP], ebx
    jbe .stack
    stk rax, rbx
    add [r15 + FONT_WORK_PENY], rax
    call .moveto
    jmp .clear
; ---- lines
.rlineto:
    xor ebx, ebx
.rl:
    lea eax, [rbx + 2]
    cmp eax, [r15 + FONT_WORK_SP]
    ja .clear
    stk rdi, rbx
    stk rsi, rbx + 1
    call .lineto
    add ebx, 2
    jmp .rl
.hlineto:
    xor ebp, ebp
    jmp .hv_line
.vlineto:
    mov ebp, 1
.hv_line:
    xor ebx, ebx
.hvl:
    cmp ebx, [r15 + FONT_WORK_SP]
    jae .clear
    stk rax, rbx
    xor edi, edi
    xor esi, esi
    test ebp, ebp
    jnz .vl
    mov rdi, rax
    jmp .hvl_go
.vl:
    mov rsi, rax
.hvl_go:
    call .lineto
    xor ebp, 1
    inc ebx
    jmp .hvl
; ---- curves
.rrcurveto:
    xor ebx, ebx
.rr:
    lea eax, [rbx + 6]
    cmp eax, [r15 + FONT_WORK_SP]
    ja .clear
    call .curve6
    add ebx, 6
    jmp .rr
.rcurveline:
    xor ebx, ebx
.rcl:
    mov eax, [r15 + FONT_WORK_SP]
    sub eax, ebx
    cmp eax, 8
    jl .rcl_line
    call .curve6
    add ebx, 6
    jmp .rcl
.rcl_line:
    cmp eax, 2
    jl .clear
    stk rdi, rbx
    stk rsi, rbx + 1
    call .lineto
    jmp .clear
.rlinecurve:
    xor ebx, ebx
.rlc:
    mov eax, [r15 + FONT_WORK_SP]
    sub eax, ebx
    cmp eax, 8
    jl .rlc_curve
    stk rdi, rbx
    stk rsi, rbx + 1
    call .lineto
    add ebx, 2
    jmp .rlc
.rlc_curve:
    cmp eax, 6
    jl .clear
    call .curve6
    jmp .clear
.vvcurveto:
    xor ebx, ebx
    xor ebp, ebp
    test dword [r15 + FONT_WORK_SP], 1
    jz .vv
    stk rbp, 0
    mov ebx, 1
.vv:
    lea eax, [rbx + 4]
    cmp eax, [r15 + FONT_WORK_SP]
    ja .clear
    mov rdi, rbp
    stk rsi, rbx
    stk rdx, rbx + 1
    stk rcx, rbx + 2
    xor r8d, r8d
    stk r9, rbx + 3
    call .curve
    xor ebp, ebp
    add ebx, 4
    jmp .vv
.hhcurveto:
    xor ebx, ebx
    xor ebp, ebp
    test dword [r15 + FONT_WORK_SP], 1
    jz .hh
    stk rbp, 0
    mov ebx, 1
.hh:
    lea eax, [rbx + 4]
    cmp eax, [r15 + FONT_WORK_SP]
    ja .clear
    stk rdi, rbx
    mov rsi, rbp
    stk rdx, rbx + 1
    stk rcx, rbx + 2
    stk r8, rbx + 3
    xor r9d, r9d
    call .curve
    xor ebp, ebp
    add ebx, 4
    jmp .hh
.hvcurveto:
    xor ebp, ebp
    jmp .alt
.vhcurveto:
    mov ebp, 1
.alt:
    xor ebx, ebx
.al:
    mov eax, [r15 + FONT_WORK_SP]
    sub eax, ebx
    cmp eax, 4
    jl .clear
    xor r10d, r10d
    cmp eax, 5
    jne .al_go
    stk r10, rbx + 4
.al_go:
    test ebp, ebp
    jnz .al_v
    stk rdi, rbx
    xor esi, esi
    stk rdx, rbx + 1
    stk rcx, rbx + 2
    mov r8, r10
    stk r9, rbx + 3
    jmp .al_draw
.al_v:
    xor edi, edi
    stk rsi, rbx
    stk rdx, rbx + 1
    stk rcx, rbx + 2
    stk r8, rbx + 3
    mov r9, r10
.al_draw:
    call .curve
    xor ebp, 1
    add ebx, 4
    jmp .al
; ---- flex family (always drawn as two curves)
.flex:
    cmp dword [r15 + FONT_WORK_SP], 13
    jb .stack
    xor ebx, ebx
    call .curve6
    mov ebx, 6
    call .curve6
    jmp .clear
.hflex:
    cmp dword [r15 + FONT_WORK_SP], 7
    jb .stack
    stk rdi, 0
    xor esi, esi
    stk rdx, 1
    stk rcx, 2
    stk r8, 3
    xor r9d, r9d
    call .curve
    stk rdi, 4
    xor esi, esi
    stk rdx, 5
    stk rcx, 2
    neg rcx
    stk r8, 6
    xor r9d, r9d
    call .curve
    jmp .clear
.hflex1:
    cmp dword [r15 + FONT_WORK_SP], 9
    jb .stack
    stk rdi, 0
    stk rsi, 1
    stk rdx, 2
    stk rcx, 3
    stk r8, 4
    xor r9d, r9d
    call .curve
    stk rdi, 5
    xor esi, esi
    stk rdx, 6
    stk rcx, 7
    stk r8, 8
    stk r9, 1
    add r9, [r15 + FONT_WORK_STACK + 3*8]
    add r9, rcx
    neg r9
    call .curve
    jmp .clear
.flex1:
    cmp dword [r15 + FONT_WORK_SP], 11
    jb .stack
    xor eax, eax                     ; sum dx
    xor edx, edx                     ; sum dy
    xor ecx, ecx
.f1sum:
    add rax, [r15 + FONT_WORK_STACK + rcx*8]
    add rdx, [r15 + FONT_WORK_STACK + rcx*8 + 8]
    add ecx, 2
    cmp ecx, 10
    jb .f1sum
    mov [rsp + 0], rax
    mov [rsp + 8], rdx
    xor ebx, ebx
    call .curve6
    mov rax, [rsp + 0]
    mov rdx, [rsp + 8]
    mov rcx, rax
    neg rcx
    cmovs rcx, rax                   ; |dx|
    mov r8, rdx
    neg r8
    cmovs r8, rdx                    ; |dy|
    stk rdi, 6
    stk rsi, 7
    cmp rcx, r8
    jle .f1_vertical
    stk r8, 10
    neg rdx
    mov r9, rdx
    jmp .f1_draw
.f1_vertical:
    neg rax
    mov r8, rax
    stk r9, 10
.f1_draw:
    ; second curve: (dx4,dy4), (dx5,dy5), (r8,r9) relative to its own start
    mov [rsp + 0], r8
    mov [rsp + 8], r9
    stk rdx, 8
    stk rcx, 9
    mov r8, [rsp + 0]
    mov r9, [rsp + 8]
    call .curve
    jmp .clear
; ---- subroutines
.callsubr:
    mov rdi, [r15 + FONT_WORK_LSUBRS]
    mov edx, [r15 + FONT_WORK_LBIAS]
    mov r8d, [r15 + FONT_WORK_LCOUNT]
    jmp .call
.callgsubr:
    mov rdi, [r15 + FONT_WORK_GSUBRS]
    mov edx, [r15 + FONT_WORK_GBIAS]
    mov r8d, [r15 + FONT_WORK_GCOUNT]
.call:
    mov ecx, [r15 + FONT_WORK_SP]
    test ecx, ecx
    jz .stack
    dec ecx
    mov [r15 + FONT_WORK_SP], ecx
    mov rax, [r15 + FONT_WORK_STACK + rcx*8]
    sar rax, 16
    add rax, rdx
    cmp rax, r8
    jae .mal
    test rdi, rdi
    jz .mal
    cmp dword [r15 + FONT_WORK_DEPTH], FT_CFF_DEPTH
    jae .depth
    mov edx, eax
    mov rsi, [r12 + FONT_CFF_END]
    xor ecx, ecx
    cmp byte [r12 + FONT_OUTLINE], FONT_OUTLINE_CFF2
    sete cl
    call cff_index_get
    test rax, rax
    jz .mal
    inc dword [r15 + FONT_WORK_DEPTH]
    mov rdi, rax
    lea rsi, [rax + rdx]
    call cff_exec
    dec dword [r15 + FONT_WORK_DEPTH]
    test eax, eax
    jnz .ret
    jmp .loop
.return:
    xor eax, eax
    jmp .ret
; ---- endchar and seac
.endchar:
    cmp byte [r12 + FONT_OUTLINE], FONT_OUTLINE_CFF2
    je .unsup
    call .w_parity
    mov eax, [r15 + FONT_WORK_SP]
    sub eax, ebx
    cmp eax, 4
    jb .endc_done
    cmp dword [r15 + FONT_WORK_IN_SEAC], 0
    jne .mal
    mov dword [r15 + FONT_WORK_IN_SEAC], 1
    mov ecx, [r15 + FONT_WORK_SP]
    mov rax, [r15 + FONT_WORK_STACK + rcx*8 - 32]
    mov [rsp + 0], rax
    mov rax, [r15 + FONT_WORK_STACK + rcx*8 - 24]
    mov [rsp + 8], rax
    mov rdi, [r15 + FONT_WORK_STACK + rcx*8 - 8]
    sar rdi, 16
    call cff_std_gid
    test eax, eax
    jz .mal
    mov [rsp + 16], eax
    mov ecx, [r15 + FONT_WORK_SP]
    mov rdi, [r15 + FONT_WORK_STACK + rcx*8 - 16]
    sar rdi, 16
    call cff_std_gid
    test eax, eax
    jz .mal
    mov ebx, eax
    call fs_close
    mov esi, ebx
    call cff_glyph
    test eax, eax
    jnz .sub_err
    call fs_close
    mov rax, [rsp + 0]
    mov [r15 + FONT_WORK_OFFX], eax
    mov rax, [rsp + 8]
    mov [r15 + FONT_WORK_OFFY], eax
    mov esi, [rsp + 16]
    call cff_glyph
    test eax, eax
    jnz .sub_err
    xor eax, eax
    mov [r15 + FONT_WORK_OFFX], eax
    mov [r15 + FONT_WORK_OFFY], eax
.endc_done:
    call fs_close
    mov dword [r15 + FONT_WORK_SP], 0
    mov eax, 1
    jmp .ret
.sub_err:
    cmp dword [r15 + FONT_WORK_ERROR], 0
    jne .fail
    mov [r15 + FONT_WORK_ERROR], eax
    jmp .fail
; ---- CFF2 variation operators
.vsindex:
    cmp byte [r12 + FONT_OUTLINE], FONT_OUTLINE_CFF2
    jne .unsup
    mov ecx, [r15 + FONT_WORK_SP]
    test ecx, ecx
    jz .stack
    mov rax, [r15 + FONT_WORK_STACK + rcx*8 - 8]
    sar rax, 16
    call cff_set_vsindex
    test eax, eax
    jnz .sub_err
    jmp .clear
.blend:
    cmp byte [r12 + FONT_OUTLINE], FONT_OUTLINE_CFF2
    jne .unsup
    mov ecx, [r15 + FONT_WORK_SP]
    test ecx, ecx
    jz .stack
    dec ecx
    mov rax, [r15 + FONT_WORK_STACK + rcx*8]
    sar rax, 16
    js .stack
    cmp rax, FT_CFF_STACK
    ja .stack
    mov ebp, eax                     ; n
    mov r8d, [r15 + FONT_WORK_NREGIONS]
    lea eax, [r8 + 1]
    imul eax, ebp                    ; n * (k + 1)
    cmp eax, ecx
    ja .stack
    sub ecx, eax
    mov ebx, ecx                     ; base
    lea eax, [rbx + rbp]
    mov [r15 + FONT_WORK_SP], eax
    test r8d, r8d
    jz .loop
    cmp byte [r12 + FONT_VARIED], 0
    je .loop
    lea r9d, [rbx + rbp]             ; first delta
    xor edx, edx                     ; i
.bl_value:
    cmp edx, ebp
    jae .loop
    xorpd xmm0, xmm0
    xor ecx, ecx                     ; j
.bl_delta:
    cmp ecx, r8d
    jae .bl_store
    cvtsi2sd xmm1, qword [r15 + FONT_WORK_STACK + r9*8]
    mulsd xmm1, [r15 + FONT_WORK_SCALARS + rcx*8]
    addsd xmm0, xmm1
    inc r9d
    inc ecx
    jmp .bl_delta
.bl_store:
    cvtsd2si rax, xmm0
    lea r10d, [rbx + rdx]
    add [r15 + FONT_WORK_STACK + r10*8], rax
    inc edx
    jmp .bl_value
; ---- exits
.clear:
    mov dword [r15 + FONT_WORK_SP], 0
    jmp .loop
.end:
    xor eax, eax
    jmp .ret
.ops:
    mov eax, FONT_ERR_OPS
    jmp .error
.depth:
    mov eax, FONT_ERR_DEPTH
    jmp .error
.stack:
    mov eax, FONT_ERR_STACK
    jmp .error
.unsup:
    mov eax, FONT_ERR_UNSUPPORTED
    jmp .error
.mal:
    mov eax, FONT_ERR_MALFORMED
.error:
    cmp dword [r15 + FONT_WORK_ERROR], 0
    jne .fail
    mov [r15 + FONT_WORK_ERROR], eax
.fail:
    mov eax, -1
.ret:
    add rsp, 40
    pop r14
    pop r13
    pop rbp
    pop rbx
    ret
; ---- local helpers (near calls inside the interpreter)
; Width operand of the first stack-clearing operator -> ebx argument base.
.w_parity:                           ; present when the count is odd
    xor ebx, ebx
    cmp dword [r15 + FONT_WORK_WIDTH_DONE], 0
    jne .w_ret
    mov dword [r15 + FONT_WORK_WIDTH_DONE], 1
    mov ebx, [r15 + FONT_WORK_SP]
    and ebx, 1
.w_ret:
    ret
.w_more:                             ; present when the count exceeds ecx
    xor ebx, ebx
    cmp dword [r15 + FONT_WORK_WIDTH_DONE], 0
    jne .w_ret
    mov dword [r15 + FONT_WORK_WIDTH_DONE], 1
    cmp [r15 + FONT_WORK_SP], ecx
    seta bl
    ret
.moveto:
    mov edi, [r15 + FONT_WORK_PENX]
    add edi, [r15 + FONT_WORK_OFFX]
    mov esi, [r15 + FONT_WORK_PENY]
    add esi, [r15 + FONT_WORK_OFFY]
    jmp fs_move
; rdi, rsi = 16.16 deltas
.lineto:
    add [r15 + FONT_WORK_PENX], rdi
    add [r15 + FONT_WORK_PENY], rsi
    jmp .moveto_line
.moveto_line:
    mov edi, [r15 + FONT_WORK_PENX]
    add edi, [r15 + FONT_WORK_OFFX]
    mov esi, [r15 + FONT_WORK_PENY]
    add esi, [r15 + FONT_WORK_OFFY]
    jmp fs_line
; six deltas from the stack at ebx
.curve6:
    stk rdi, rbx
    stk rsi, rbx + 1
    stk rdx, rbx + 2
    stk rcx, rbx + 3
    stk r8, rbx + 4
    stk r9, rbx + 5
; rdi..r9 = three relative points
.curve:
    add rdi, [r15 + FONT_WORK_PENX]
    add rsi, [r15 + FONT_WORK_PENY]
    add rdx, rdi
    add rcx, rsi
    add r8, rdx
    add r9, rcx
    mov [r15 + FONT_WORK_PENX], r8
    mov [r15 + FONT_WORK_PENY], r9
    add edi, [r15 + FONT_WORK_OFFX]
    add esi, [r15 + FONT_WORK_OFFY]
    add edx, [r15 + FONT_WORK_OFFX]
    add ecx, [r15 + FONT_WORK_OFFY]
    add r8d, [r15 + FONT_WORK_OFFX]
    add r9d, [r15 + FONT_WORK_OFFY]
    jmp fs_cubic

; One-byte operator dispatch, offsets relative to the table.
align 4
cff_ops:
    dd cff_exec.unsup - cff_ops       ; 0
    dd cff_exec.stem - cff_ops        ; 1 hstem
    dd cff_exec.unsup - cff_ops       ; 2
    dd cff_exec.stem - cff_ops        ; 3 vstem
    dd cff_exec.vmoveto - cff_ops     ; 4
    dd cff_exec.rlineto - cff_ops     ; 5
    dd cff_exec.hlineto - cff_ops     ; 6
    dd cff_exec.vlineto - cff_ops     ; 7
    dd cff_exec.rrcurveto - cff_ops   ; 8
    dd cff_exec.unsup - cff_ops       ; 9
    dd cff_exec.callsubr - cff_ops    ; 10
    dd cff_exec.return - cff_ops      ; 11
    dd cff_exec.unsup - cff_ops       ; 12 (escape, handled before dispatch)
    dd cff_exec.unsup - cff_ops       ; 13
    dd cff_exec.endchar - cff_ops     ; 14
    dd cff_exec.vsindex - cff_ops     ; 15
    dd cff_exec.blend - cff_ops       ; 16
    dd cff_exec.unsup - cff_ops       ; 17
    dd cff_exec.stem - cff_ops        ; 18 hstemhm
    dd cff_exec.hintmask - cff_ops    ; 19
    dd cff_exec.hintmask - cff_ops    ; 20 cntrmask
    dd cff_exec.rmoveto - cff_ops     ; 21
    dd cff_exec.hmoveto - cff_ops     ; 22
    dd cff_exec.stem - cff_ops        ; 23 vstemhm
    dd cff_exec.rcurveline - cff_ops  ; 24
    dd cff_exec.rlinecurve - cff_ops  ; 25
    dd cff_exec.vvcurveto - cff_ops   ; 26
    dd cff_exec.hhcurveto - cff_ops   ; 27
    dd cff_exec.unsup - cff_ops       ; 28 (shortint, handled before dispatch)
    dd cff_exec.callgsubr - cff_ops   ; 29
    dd cff_exec.vhcurveto - cff_ops   ; 30
    dd cff_exec.hvcurveto - cff_ops   ; 31

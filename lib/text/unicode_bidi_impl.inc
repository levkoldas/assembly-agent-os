; Resolve one isolating run sequence.
; rdi=sequence indices, esi=length, edx=sos (0 L, 1 R), ecx=eos.
; Uses the caller's type/orig/flags arrays through r15/r14/r13 and has its own
; bounded bracket-pair working area.
bidi_resolve_sequence:
    push rbp
    mov rbp, rsp
    sub rsp, 2048
    mov [rbp - 8], rdi
    mov [rbp - 12], esi
    mov [rbp - 16], edx
    mov [rbp - 20], ecx
    mov rax, r15
    mov [rbp - 32], rax           ; type base
    lea rax, [r15 + r14]
    mov [rbp - 40], rax           ; orig base
    lea rax, [r15 + r14*2]
    mov [rbp - 48], rax           ; flags base
    add rax, r14
    mov [rbp - 80], rax           ; explicit-level copy

; W1: NSM takes the previous type, or ON after an isolate initiator/PDI.
    mov [rbp - 24], dword 0       ; k
    mov eax, [rbp - 16]
    mov [rbp - 56], eax           ; prev
.w1_loop:
    mov ecx, [rbp - 24]
    cmp ecx, [rbp - 12]
    jae .w2
    mov rdi, [rbp - 8]
    mov edx, [rdi + rcx*4]
    mov rax, [rbp - 32]
    movzx r8d, byte [rax + rdx]
    cmp r8d, BC_NSM
    jne .w1_set_prev
    mov r9d, [rbp - 56]
    cmp r9d, BC_LRI
    je .w1_on
    cmp r9d, BC_RLI
    je .w1_on
    cmp r9d, BC_FSI
    je .w1_on
    cmp r9d, BC_PDI
    jne .w1_use_prev
.w1_on:
    mov r9d, BC_ON
.w1_use_prev:
    mov [rax + rdx], r9b
    mov [rbp - 56], r9d
    jmp .w1_next
.w1_set_prev:
    mov [rbp - 56], r8d
.w1_next:
    inc dword [rbp - 24]
    jmp .w1_loop

; W2: EN after the last strong AL becomes AN.
.w2:
    mov eax, [rbp - 16]
    mov [rbp - 56], eax           ; last strong
    mov dword [rbp - 24], 0
.w2_loop:
    mov ecx, [rbp - 24]
    cmp ecx, [rbp - 12]
    jae .w3
    mov rdi, [rbp - 8]
    mov edx, [rdi + rcx*4]
    mov rax, [rbp - 32]
    movzx r8d, byte [rax + rdx]
    cmp r8d, BC_L
    je .w2_strong
    cmp r8d, BC_R
    je .w2_strong
    cmp r8d, BC_AL
    je .w2_strong
    cmp r8d, BC_EN
    jne .w2_next
    cmp dword [rbp - 56], BC_AL
    jne .w2_next
    mov byte [rax + rdx], BC_AN
    jmp .w2_next
.w2_strong:
    mov [rbp - 56], r8d
.w2_next:
    inc dword [rbp - 24]
    jmp .w2_loop

; W3: AL -> R.
.w3:
    mov dword [rbp - 24], 0
.w3_loop:
    mov ecx, [rbp - 24]
    cmp ecx, [rbp - 12]
    jae .w4
    mov rdi, [rbp - 8]
    mov edx, [rdi + rcx*4]
    mov rax, [rbp - 32]
    cmp byte [rax + rdx], BC_AL
    jne .w3_next
    mov byte [rax + rdx], BC_R
.w3_next:
    inc dword [rbp - 24]
    jmp .w3_loop

; W4: ES/CS between the appropriate numbers.
.w4:
    mov dword [rbp - 24], 1
.w4_loop:
    mov ecx, [rbp - 24]
    mov eax, [rbp - 12]
    dec eax
    cmp ecx, eax
    jae .w5
    mov rdi, [rbp - 8]
    mov edx, [rdi + rcx*4]
    mov rax, [rbp - 32]
    movzx r8d, byte [rax + rdx]
    cmp r8d, BC_ES
    je .w4_es
    cmp r8d, BC_CS
    jne .w4_next
    mov r9d, [rdi + rcx*4 - 4]
    mov r10d, [rdi + rcx*4 + 4]
    movzx r9d, byte [rax + r9]
    movzx r10d, byte [rax + r10]
    cmp r9d, BC_EN
    jne .w4_cs_an
    cmp r10d, BC_EN
    jne .w4_next
    mov byte [rax + rdx], BC_EN
    jmp .w4_next
.w4_cs_an:
    cmp r9d, BC_AN
    jne .w4_next
    cmp r10d, BC_AN
    jne .w4_next
    mov byte [rax + rdx], BC_AN
    jmp .w4_next
.w4_es:
    mov r9d, [rdi + rcx*4 - 4]
    mov r10d, [rdi + rcx*4 + 4]
    movzx r9d, byte [rax + r9]
    movzx r10d, byte [rax + r10]
    cmp r9d, BC_EN
    jne .w4_next
    cmp r10d, BC_EN
    jne .w4_next
    mov byte [rax + rdx], BC_EN
.w4_next:
    inc dword [rbp - 24]
    jmp .w4_loop

; W5: an ET run adjacent to EN becomes EN.
.w5:
    mov dword [rbp - 24], 0
.w5_loop:
    mov ecx, [rbp - 24]
    cmp ecx, [rbp - 12]
    jae .w6
    mov rdi, [rbp - 8]
    mov edx, [rdi + rcx*4]
    mov rax, [rbp - 32]
    cmp byte [rax + rdx], BC_ET
    jne .w5_next
    mov r8d, ecx                  ; run start
    mov r9d, ecx                  ; scan
.w5_run:
    cmp r9d, [rbp - 12]
    jae .w5_run_end
    mov r10d, [rdi + r9*4]
    cmp byte [rax + r10], BC_ET
    jne .w5_run_end
    inc r9d
    jmp .w5_run
.w5_run_end:
    ; Previous side.
    mov r10d, BC_ON
    test r8d, r8d
    jz .w5_prev_sos
    mov r11d, [rdi + r8*4 - 4]
    movzx r10d, byte [rax + r11]
    jmp .w5_check
.w5_prev_sos:
    mov r10d, [rbp - 16]
.w5_check:
    cmp r10d, BC_EN
    je .w5_set
    cmp r9d, [rbp - 12]
    jae .w5_next
    mov r11d, [rdi + r9*4]
    movzx r11d, byte [rax + r11]
    cmp r11d, BC_EN
    jne .w5_next
.w5_set:
    mov r10d, r8d
.w5_set_loop:
    cmp r10d, r9d
    jae .w5_advance
    mov r11d, [rdi + r10*4]
    mov byte [rax + r11], BC_EN
    inc r10d
    jmp .w5_set_loop
.w5_advance:
    mov [rbp - 24], r9d
    jmp .w5_loop
.w5_next:
    inc dword [rbp - 24]
    jmp .w5_loop

; W6: remaining ES/ET/CS become ON.
.w6:
    mov dword [rbp - 24], 0
.w6_loop:
    mov ecx, [rbp - 24]
    cmp ecx, [rbp - 12]
    jae .w7
    mov rdi, [rbp - 8]
    mov edx, [rdi + rcx*4]
    mov rax, [rbp - 32]
    movzx r8d, byte [rax + rdx]
    cmp r8d, BC_ES
    je .w6_on
    cmp r8d, BC_ET
    je .w6_on
    cmp r8d, BC_CS
    jne .w6_next
.w6_on:
    mov byte [rax + rdx], BC_ON
.w6_next:
    inc dword [rbp - 24]
    jmp .w6_loop

; W7: EN after the last strong L becomes L.
.w7:
    mov eax, [rbp - 16]
    mov [rbp - 56], eax
    mov dword [rbp - 24], 0
.w7_loop:
    mov ecx, [rbp - 24]
    cmp ecx, [rbp - 12]
    jae .n0
    mov rdi, [rbp - 8]
    mov edx, [rdi + rcx*4]
    mov rax, [rbp - 32]
    movzx r8d, byte [rax + rdx]
    cmp r8d, BC_L
    je .w7_strong
    cmp r8d, BC_R
    je .w7_strong
    cmp r8d, BC_EN
    jne .w7_next
    cmp dword [rbp - 56], BC_L
    jne .w7_next
    mov byte [rax + rdx], BC_L
    jmp .w7_next
.w7_strong:
    mov [rbp - 56], r8d
.w7_next:
    inc dword [rbp - 24]
    jmp .w7_loop

; N0: paired brackets.
.n0:
    mov dword [rbp - 56], 0       ; bracket stack pointer
    mov dword [rbp - 60], 0       ; pair count
    mov dword [rbp - 24], 0
.n0_scan:
    mov ecx, [rbp - 24]
    cmp ecx, [rbp - 12]
    jae .n0_sort
    mov rdi, [rbp - 8]
    mov edx, [rdi + rcx*4]
    mov rax, [rbp - 32]
    cmp byte [rax + rdx], BC_ON
    jne .n0_next
    mov edi, [r12 + rdx*4]
    call bidi_bracket_cp
    mov [rbp - 72], eax
    mov edi, eax
    call bidi_bracket
    cmp eax, -1
    je .n0_next
    test edx, edx
    jnz .n0_close
    ; Open bracket.
    mov ecx, [rbp - 56]
    cmp ecx, 63
    jae .n1
    mov dword [rsp + rcx*8 + 0], eax
    mov edx, [rbp - 24]
    mov dword [rsp + rcx*8 + 4], edx
    inc dword [rbp - 56]
    jmp .n0_next
.n0_close:
    ; Search the stack for the matching open bracket.
    mov ecx, [rbp - 56]
    dec ecx
.n0_find:
    test ecx, ecx
    js .n0_next
    mov r8d, [rbp - 72]
    cmp [rsp + rcx*8 + 0], r8d
    je .n0_found
    dec ecx
    jmp .n0_find
.n0_found:
    mov edx, [rbp - 60]
    cmp edx, 63
    jae .n0_drop
    mov r8d, [rsp + rcx*8 + 4]
    mov [rsp + 512 + rdx*8 + 0], r8d
    mov r8d, [rbp - 24]
    mov [rsp + 512 + rdx*8 + 4], r8d
    inc dword [rbp - 60]
.n0_drop:
    mov [rbp - 56], ecx
.n0_next:
    inc dword [rbp - 24]
    jmp .n0_scan

; Sort pairs by opening position (insertion sort).
.n0_sort:
    mov dword [rbp - 24], 1
.n0_sort_loop:
    mov ecx, [rbp - 24]
    cmp ecx, [rbp - 60]
    jae .n0_pairs
    mov eax, [rsp + 512 + rcx*8 + 0]
    mov edx, [rsp + 512 + rcx*8 + 4]
    mov r8d, ecx
    dec r8d
.n0_sort_shift:
    test r8d, r8d
    js .n0_sort_place
    cmp [rsp + 512 + r8*8 + 0], eax
    jbe .n0_sort_place
    mov r9d, [rsp + 512 + r8*8 + 0]
    mov [rsp + 512 + r8*8 + 8], r9d
    mov r9d, [rsp + 512 + r8*8 + 4]
    mov [rsp + 512 + r8*8 + 12], r9d
    dec r8d
    jmp .n0_sort_shift
.n0_sort_place:
    inc r8d
    mov [rsp + 512 + r8*8 + 0], eax
    mov [rsp + 512 + r8*8 + 4], edx
    inc dword [rbp - 24]
    jmp .n0_sort_loop

.n0_pairs:
    mov dword [rbp - 24], 0
.n0_pair_loop:
    mov ecx, [rbp - 24]
    cmp ecx, [rbp - 60]
    jae .n1
    mov r8d, [rsp + 512 + rcx*8 + 0]   ; open position
    mov r9d, [rsp + 512 + rcx*8 + 4]   ; close position
    mov rdi, [rbp - 8]
    mov edx, [rdi + r8*4]
    mov rax, [rbp - 80]
    movzx eax, byte [rax + rdx]
    and eax, 1
    mov [rbp - 64], eax               ; embedding direction (0 L,1 R)
    xor r10d, r10d                    ; found same
    xor r11d, r11d                    ; found opposite
    mov ecx, r8d
    inc ecx
.n0_inner:
    cmp ecx, r9d
    jae .n0_inner_done
    mov rdi, [rbp - 8]
    mov edx, [rdi + rcx*4]
    mov rax, [rbp - 32]
    movzx eax, byte [rax + rdx]
    cmp eax, BC_EN
    je .n0_map_r
    cmp eax, BC_AN
    jne .n0_map_done
.n0_map_r:
    mov eax, BC_R
.n0_map_done:
    cmp eax, BC_L
    je .n0_strong
    cmp eax, BC_R
    jne .n0_inner_next
.n0_strong:
    cmp eax, [rbp - 64]
    jne .n0_opp
    mov r10d, 1
    jmp .n0_inner_next
.n0_opp:
    mov r11d, 1
.n0_inner_next:
    inc ecx
    jmp .n0_inner
.n0_inner_done:
    test r10d, r10d
    jnz .n0_target_emb
    test r11d, r11d
    jz .n0_pair_next
    ; Find the preceding strong type before the opening bracket.
    mov r11d, [rbp - 16]
    mov ecx, r8d
    dec ecx
.n0_prev:
    test ecx, ecx
    js .n0_prev_done
    mov rdi, [rbp - 8]
    mov edx, [rdi + rcx*4]
    mov rdi, [rbp - 32]
    movzx eax, byte [rdi + rdx]
    cmp eax, BC_EN
    je .n0_prev_r
    cmp eax, BC_AN
    jne .n0_prev_check
.n0_prev_r:
    mov eax, BC_R
.n0_prev_check:
    cmp eax, BC_L
    je .n0_prev_strong
    cmp eax, BC_R
    jne .n0_prev_cont
.n0_prev_strong:
    mov r11d, eax
    jmp .n0_prev_done
.n0_prev_cont:
    dec ecx
    jmp .n0_prev
.n0_prev_done:
    mov eax, r11d
    cmp eax, [rbp - 64]
    je .n0_target_emb
    mov [rbp - 68], eax
    jmp .n0_apply
.n0_target_emb:
    mov eax, [rbp - 64]
    mov [rbp - 68], eax
.n0_apply:
    ; Set both brackets and immediately following original NSMs.
    mov ecx, [rbp - 24]
    mov rdi, [rbp - 8]
    mov r8d, [rsp + 512 + rcx*8 + 0]
    mov r9d, [rsp + 512 + rcx*8 + 4]
    mov edx, [rdi + r8*4]
    mov rax, [rbp - 32]
    mov r10d, [rbp - 68]
    mov [rax + rdx], r10b
    mov ecx, r8d
    inc ecx
.n0_nsm_open:
    cmp ecx, r9d
    jae .n0_close_set
    mov edx, [rdi + rcx*4]
    mov rax, [rbp - 40]
    cmp byte [rax + rdx], BC_NSM
    jne .n0_close_set
    mov rax, [rbp - 32]
    mov [rax + rdx], r10b
    inc ecx
    jmp .n0_nsm_open
.n0_close_set:
    mov edx, [rdi + r9*4]
    mov rax, [rbp - 32]
    mov [rax + rdx], r10b
    mov ecx, r9d
    inc ecx
.n0_nsm_close:
    cmp ecx, [rbp - 12]
    jae .n0_pair_next
    mov edx, [rdi + rcx*4]
    mov rax, [rbp - 40]
    cmp byte [rax + rdx], BC_NSM
    jne .n0_pair_next
    mov rax, [rbp - 32]
    mov [rax + rdx], r10b
    inc ecx
    jmp .n0_nsm_close
.n0_pair_next:
    inc dword [rbp - 24]
    jmp .n0_pair_loop

; N1: NI runs between matching strong directions.
.n1:
    mov dword [rbp - 24], 0
.n1_scan:
    mov ecx, [rbp - 24]
    cmp ecx, [rbp - 12]
    jae .n2
    mov rdi, [rbp - 8]
    mov edx, [rdi + rcx*4]
    mov rax, [rbp - 32]
    movzx edi, byte [rax + rdx]
    call bidi_is_ni
    test eax, eax
    jz .n1_next
    mov r8d, [rbp - 24]           ; run start
    mov r9d, r8d
.n1_run:
    cmp r9d, [rbp - 12]
    jae .n1_run_done
    mov rdi, [rbp - 8]
    mov edx, [rdi + r9*4]
    mov rax, [rbp - 32]
    movzx edi, byte [rax + rdx]
    call bidi_is_ni
    test eax, eax
    jz .n1_run_done
    inc r9d
    jmp .n1_run
.n1_run_done:
    ; Preceding direction, using sos if none.
    mov r11d, [rbp - 16]
    mov ecx, r8d
    dec ecx
.n1_prev:
    test ecx, ecx
    js .n1_prev_done
    mov rdi, [rbp - 8]
    mov edx, [rdi + rcx*4]
    mov rdi, [rbp - 32]
    movzx eax, byte [rdi + rdx]
    cmp eax, BC_EN
    je .n1_prev_r
    cmp eax, BC_AN
    jne .n1_prev_check
.n1_prev_r:
    mov eax, BC_R
.n1_prev_check:
    cmp eax, BC_L
    je .n1_prev_strong
    cmp eax, BC_R
    jne .n1_prev_cont
.n1_prev_strong:
    mov r11d, eax
    jmp .n1_prev_done
.n1_prev_cont:
    dec ecx
    jmp .n1_prev
.n1_prev_done:
    mov eax, r11d
    mov [rbp - 68], eax           ; previous strong
    ; Following direction, using eos if none.
    mov r11d, [rbp - 20]
    mov ecx, r9d
.n1_next_scan:
    cmp ecx, [rbp - 12]
    jae .n1_next_done
    mov rdi, [rbp - 8]
    mov edx, [rdi + rcx*4]
    mov rdi, [rbp - 32]
    movzx eax, byte [rdi + rdx]
    cmp eax, BC_EN
    je .n1_next_r
    cmp eax, BC_AN
    jne .n1_next_check
.n1_next_r:
    mov eax, BC_R
.n1_next_check:
    cmp eax, BC_L
    je .n1_next_strong
    cmp eax, BC_R
    jne .n1_next_cont
.n1_next_strong:
    mov r11d, eax
    jmp .n1_next_done
.n1_next_cont:
    inc ecx
    jmp .n1_next_scan
.n1_next_done:
    mov eax, r11d
    cmp eax, [rbp - 68]
    jne .n1_advance
    mov ecx, r8d
    mov rdi, [rbp - 8]
    mov rax, [rbp - 32]
    mov r10d, [rbp - 68]
.n1_set:
    cmp ecx, r9d
    jae .n1_advance
    mov edx, [rdi + rcx*4]
    mov [rax + rdx], r10b
    inc ecx
    jmp .n1_set
.n1_advance:
    mov [rbp - 24], r9d
    jmp .n1_scan
.n1_next:
    inc dword [rbp - 24]
    jmp .n1_scan

; N2: remaining NIs take the embedding direction.
.n2:
    mov dword [rbp - 24], 0
.n2_loop:
    mov ecx, [rbp - 24]
    cmp ecx, [rbp - 12]
    jae .implicit
    mov rdi, [rbp - 8]
    mov edx, [rdi + rcx*4]
    mov rax, [rbp - 32]
    movzx edi, byte [rax + rdx]
    call bidi_is_ni
    test eax, eax
    jz .n2_next
    mov rdi, [rbp - 8]
    mov edx, [rdi + rcx*4]
    mov rdi, [rbp - 80]
    movzx eax, byte [rdi + rdx]
    and eax, 1
    add eax, BC_L
    mov rdi, [rbp - 32]
    mov rdi, [rbp - 32]
    mov [rdi + rdx], al
.n2_next:
    inc dword [rbp - 24]
    jmp .n2_loop

; I1/I2: implicit levels.
.implicit:
    mov dword [rbp - 24], 0
.imp_loop:
    mov ecx, [rbp - 24]
    cmp ecx, [rbp - 12]
    jae .done
    mov rdi, [rbp - 8]
    mov edx, [rdi + rcx*4]
    mov rax, [rbp - 32]
    movzx r8d, byte [rax + rdx]
    mov rax, [rbp - 80]
    movzx eax, byte [rax + rdx]
    test eax, 1
    jnz .imp_odd
    cmp r8d, BC_R
    jne .imp_even_num
    inc eax
    jmp .imp_store
.imp_even_num:
    cmp r8d, BC_EN
    je .imp_add2
    cmp r8d, BC_AN
    jne .imp_store
.imp_add2:
    add eax, 2
    jmp .imp_store
.imp_odd:
    cmp r8d, BC_L
    je .imp_add1
    cmp r8d, BC_EN
    je .imp_add1
    cmp r8d, BC_AN
    jne .imp_store
.imp_add1:
    inc eax
.imp_store:
    mov [r13 + rdx], al
    inc dword [rbp - 24]
    jmp .imp_loop
.done:
    mov rsp, rbp
    pop rbp
    ret


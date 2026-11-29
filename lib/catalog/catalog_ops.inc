; catalog_ops.inc - lookup, prefix enumeration and publish for catalog.asm.
;
; Each operation has a begin entry that validates its arguments, stores them
; in the context's operation locals and runs the operation through
; cat_resume, and a runner (cat_run_*) that cat_resume re-enters after every
; completed request.  Runners keep everything that must survive a request in
; the context; their stack frames hold only values computed within one step.

; rdi=ctx, rsi=name, rdx=name_len, rcx=out_id
catalog_lookup:
    test rdi, rdi
    jz .einval
    CAT_IDLE
    test rsi, rsi
    jz .einval
    test rcx, rcx
    jz .einval
    test rdx, rdx
    jz .ename
    cmp rdx, CAT_NAME_MAX
    ja .ename
    test dword [rdi + CTX_FLAGS], CAT_CTX_OPEN
    jz .estate
    cmp qword [rdi + CTX_COUNT], 0
    je .notfound
    mov eax, [rdi + CTX_LEVELS]
    test eax, eax
    jz .corrupt
    mov [rdi + LK_LEVEL], eax
    mov [rdi + LK_NAME], rsi
    mov [rdi + LK_LEN], edx
    mov [rdi + LK_OUT], rcx
    mov rax, [rdi + CTX_ROOT]
    mov [rdi + LK_OFF], rax
    CAT_START CAT_OP_LOOKUP
    jmp cat_resume
.notfound:
    mov eax, CAT_ENOTFOUND
    ret
.estate:
    mov eax, CAT_ESTATE
    ret
.ename:
    mov eax, CAT_ENAME
    ret
.corrupt:
    mov eax, CAT_ECORRUPT
    ret
.einval:
    mov eax, CAT_EINVAL
    ret

; rdi=ctx -> eax status or CAT_NEED_READ.  Restartable at LK_OFF/LK_LEVEL.
cat_run_lookup:
    CAT_PROLOGUE 24
    mov r12, rdi
    mov r13, [r12 + LK_NAME]
    mov r14d, [r12 + LK_LEN]
.descend:
    mov edx, CAT_PAGE_INTERNAL
    cmp dword [r12 + LK_LEVEL], 0
    jne .get
    mov edx, CAT_PAGE_LEAF
.get:
    mov rdi, r12
    mov rsi, [r12 + LK_OFF]
    mov ecx, [r12 + LK_LEVEL]
    xor r8d, r8d
    call cat_page_get
    test rax, rax
    jz .page_status
    mov [rsp + 0], rax
    cmp dword [r12 + LK_LEVEL], 0
    je .leaf
    mov rdi, rax
    mov rsi, r13
    mov edx, r14d
    call cat_internal_pick
    mov ebx, eax
    imul ebx, CAT_ENTRY_STRIDE
    mov rax, [rsp + 0]
    lea rax, [rax + rbx + PG_ENTRIES]
    mov rax, [rax + PI_CHILD]
    test rax, rax
    jz .corrupt
    mov [r12 + LK_OFF], rax
    dec dword [r12 + LK_LEVEL]
    jmp .descend
.leaf:
    mov rdi, rax
    mov rsi, r13
    mov edx, r14d
    call cat_leaf_lower
    mov ebx, eax
    mov rax, [rsp + 0]
    movzx ecx, word [rax + PG_COUNT]
    cmp ebx, ecx
    jae .notfound
    imul ebx, CAT_ENTRY_STRIDE
    lea rdx, [rax + rbx + PG_ENTRIES]
    mov [rsp + 8], rdx
    mov rdi, r13
    mov esi, r14d
    call cat_key_entry_cmp
    test eax, eax
    jnz .notfound
    mov rdx, [rsp + 8]
    mov rax, [rdx + PE_ID]
    mov rcx, [r12 + LK_OUT]
    mov [rcx], rax
    xor eax, eax
    jmp .out
.page_status:
    mov eax, r9d
    jmp .out
.notfound:
    mov eax, CAT_ENOTFOUND
    jmp .out
.corrupt:
    mov eax, CAT_ECORRUPT
.out:
    CAT_EPILOGUE 24

; rdi=ctx, rsi=prefix, rdx=prefix_len, rcx=out, r8=capacity, r9=out_count
catalog_prefix:
    test rdi, rdi
    jz .einval
    CAT_IDLE
    test rdx, rdx
    jz .prefix_ok
    test rsi, rsi
    jz .einval
.prefix_ok:
    cmp rdx, CAT_NAME_MAX
    ja .ename
    test dword [rdi + CTX_FLAGS], CAT_CTX_OPEN
    jz .estate
    test r9, r9
    jz .einval
    test r8, r8
    jz .out_ptr_ok
    test rcx, rcx
    jz .einval
.out_ptr_ok:
    mov qword [r9], 0
    cmp qword [rdi + CTX_COUNT], 0
    je .ok
    mov eax, [rdi + CTX_LEVELS]
    test eax, eax
    jz .corrupt
    mov [rdi + PF_LEVEL], eax
    mov [rdi + PF_PREFIX], rsi
    mov [rdi + PF_LEN], edx
    mov [rdi + PF_OUT], rcx
    mov [rdi + PF_CAP], r8
    mov [rdi + PF_COUNTP], r9
    mov qword [rdi + PF_WRITTEN], 0
    mov qword [rdi + PF_VISITED], 0
    mov dword [rdi + PF_IDX], 0
    mov dword [rdi + PF_MODE], 0
    mov rax, [rdi + CTX_ROOT]
    mov [rdi + PF_OFF], rax
    CAT_START CAT_OP_PREFIX
    jmp cat_resume
.ok:
    xor eax, eax
    ret
.estate:
    mov eax, CAT_ESTATE
    ret
.ename:
    mov eax, CAT_ENAME
    ret
.corrupt:
    mov eax, CAT_ECORRUPT
    ret
.einval:
    mov eax, CAT_EINVAL
    ret

; rdi=ctx -> eax status or CAT_NEED_READ.  PF_MODE selects the restart: a
; descent restarts at PF_OFF/PF_LEVEL, a leaf scan refetches the leaf at
; PF_OFF and continues at PF_IDX.  PF_VISITED counts each page once, when its
; fetch succeeds.
cat_run_prefix:
    CAT_PROLOGUE 24
    mov r12, rdi
    mov r13, [r12 + PF_PREFIX]
    mov r14d, [r12 + PF_LEN]
    cmp dword [r12 + PF_MODE], 0
    jne .scan_fetch
.descend:
    mov edx, CAT_PAGE_INTERNAL
    cmp dword [r12 + PF_LEVEL], 0
    jne .get
    mov edx, CAT_PAGE_LEAF
.get:
    mov rdi, r12
    mov rsi, [r12 + PF_OFF]
    mov ecx, [r12 + PF_LEVEL]
    xor r8d, r8d
    call cat_page_get
    test rax, rax
    jz .page_status
    mov [r12 + PF_PAGE], rax
    inc qword [r12 + PF_VISITED]
    cmp dword [r12 + PF_LEVEL], 0
    je .leaf
    mov rdi, rax
    mov rsi, r13
    mov edx, r14d
    call cat_internal_pick
    mov ebx, eax
    imul ebx, CAT_ENTRY_STRIDE
    mov rax, [r12 + PF_PAGE]
    lea rax, [rax + rbx + PG_ENTRIES]
    mov rax, [rax + PI_CHILD]
    test rax, rax
    jz .corrupt
    mov [r12 + PF_OFF], rax
    dec dword [r12 + PF_LEVEL]
    jmp .descend
.leaf:
    mov rdi, rax
    mov rsi, r13
    mov edx, r14d
    call cat_leaf_lower
    mov [r12 + PF_IDX], eax
    mov dword [r12 + PF_MODE], 1
.entry_loop:
    mov rax, [r12 + PF_WRITTEN]
    cmp rax, [r12 + CTX_COUNT]
    jae .ok                             ; every published entry emitted
    mov rax, [r12 + PF_PAGE]
    movzx ecx, word [rax + PG_COUNT]
    mov edx, [r12 + PF_IDX]
    cmp edx, ecx
    jae .next_leaf
    imul edx, CAT_ENTRY_STRIDE
    lea rax, [rax + rdx + PG_ENTRIES]
    mov [rsp + 0], rax                  ; entry pointer
    movzx ecx, word [rax + PE_LEN]
    cmp ecx, CAT_NAME_MAX
    ja .corrupt
    test r14d, r14d
    jz .emit
    cmp ecx, r14d
    jb .ok                              ; a shorter key cannot extend the prefix
    ; Compare the stored prefix bytes.
    mov rdi, r13
    lea rsi, [rax + PE_NAME]
    mov ecx, r14d
    cld
    repe cmpsb
    jne .ok
.emit:
    mov rax, [r12 + PF_WRITTEN]
    cmp rax, [r12 + PF_CAP]
    jae .full
    ; Write one catalog_name record.
    imul rax, CN_SIZE
    add rax, [r12 + PF_OUT]
    mov [rsp + 8], rax
    mov rdi, rax
    xor eax, eax
    mov ecx, CN_SIZE / 8
    rep stosq
    mov rdx, [rsp + 0]
    mov rax, [rsp + 8]
    mov rcx, [rdx + PE_ID]
    mov [rax + CN_ID], rcx
    movzx ecx, word [rdx + PE_LEN]
    mov [rax + CN_LEN], ecx
    lea rdi, [rax + CN_NAME]
    lea rsi, [rdx + PE_NAME]
    cld
    rep movsb
    inc qword [r12 + PF_WRITTEN]
    inc dword [r12 + PF_IDX]
    jmp .entry_loop
.next_leaf:
    mov rax, [r12 + PF_PAGE]
    mov rax, [rax + PG_NEXT]
    test rax, rax
    jz .ok
    mov [r12 + PF_OFF], rax
    mov rcx, [r12 + CTX_LEAVES]
    cmp [r12 + PF_VISITED], rcx
    ja .corrupt
    ; A new leaf starts at its beginning.
    mov dword [r12 + PF_IDX], 0
.scan_fetch:
    mov rdi, r12
    mov rsi, [r12 + PF_OFF]
    mov edx, CAT_PAGE_LEAF
    xor ecx, ecx
    xor r8d, r8d
    call cat_page_get
    test rax, rax
    jz .page_status
    mov [r12 + PF_PAGE], rax
    inc qword [r12 + PF_VISITED]
    jmp .entry_loop
.full:
    mov rax, [r12 + PF_COUNTP]
    mov rcx, [r12 + PF_WRITTEN]
    mov [rax], rcx
    mov eax, CAT_EFULL
    jmp .out
.ok:
    mov rax, [r12 + PF_COUNTP]
    mov rcx, [r12 + PF_WRITTEN]
    mov [rax], rcx
    xor eax, eax
    jmp .out
.page_status:
    mov eax, r9d
    jmp .out
.corrupt:
    mov eax, CAT_ECORRUPT
.out:
    CAT_EPILOGUE 24

; rdi=ctx, rsi=records, rdx=count, rcx=work, r8=work_cap
catalog_publish:
    test rdi, rdi
    jz .einval
    CAT_IDLE
    test dword [rdi + CTX_FLAGS], CAT_CTX_OPEN
    jz .estate
    cmp rdx, CAT_MAX_ENTRIES
    ja .ework
    test rdx, rdx
    jz .args_ok
    test rsi, rsi
    jz .einval
.args_ok:
    test rcx, rcx
    jz .einval
    mov [rdi + PB_RECS], rsi
    mov [rdi + PB_COUNT], rdx
    mov [rdi + PB_WORK], rcx
    push rdi
    push r8
    mov rdi, rdx
    call catalog_publish_work
    pop r8
    pop rdi
    test rax, rax
    jz .ework
    cmp rax, r8
    ja .ework
    CAT_START CAT_OP_PUBLISH
    jmp cat_resume
.ework:
    mov eax, CAT_EWORK
    ret
.estate:
    mov eax, CAT_ESTATE
    ret
.einval:
    mov eax, CAT_EINVAL
    ret

; Publish state machine.  Phases:
;   0 start, 1 reading the header, 2 object length known,
;   3 leaf page written, 4 internal page written, 5 header written.
cat_run_publish:
    CAT_PROLOGUE 72
    mov r12, rdi
    mov r13, [r12 + PB_RECS]
    mov r14, [r12 + PB_COUNT]
    mov r15, [r12 + PB_WORK]
    mov eax, [r12 + CTX_PHASE]
    cmp eax, 1
    je .hdr_read
    cmp eax, 2
    je .sized
    cmp eax, 3
    je .leaf_written
    cmp eax, 4
    je .internal_written
    cmp eax, 5
    je .committed
    ; Refresh the header so this writer appends after the current generation.
    mov rdi, r12
    xor esi, esi
    call cat_invalidate
    mov dword [r12 + CTX_PHASE], 1
.hdr_read:
    mov rdi, r12
    call cat_read_header
    test eax, eax
    jnz .out
    mov rax, [r12 + CTX_GEN]
    inc rax
    jnz .gen_ok
    mov eax, 1
.gen_ok:
    mov [r12 + PB_GEN], rax
    mov dword [r12 + CTX_PHASE], 2
    mov qword [r12 + CTX_REQ_OFF], 0
    mov qword [r12 + CTX_REQ_PTR], 0
    mov qword [r12 + CTX_REQ_LEN], 0
    CAT_POST CAT_NEED_SIZE
    mov eax, CAT_NEED_SIZE
    jmp .out
.sized:
    mov rax, [r12 + CTX_RESULT]
    add rax, CAT_PAGE_SIZE - 1
    jc .eio
    and rax, -CAT_PAGE_SIZE
    mov [r12 + PB_APPEND], rax
    ; Carve the caller work buffer.
    mov [rsp + 0], r15                  ; ART context
    lea rax, [r15 + 64]
    mov [rsp + 8], rax                  ; node arena
    mov rcx, r14
    imul rcx, 4
    add rcx, 64
    imul rcx, ART_NODE_SIZE
    add rax, rcx
    add rax, 15
    and rax, -16
    mov [rsp + 16], rax                 ; prefix arena
    mov rcx, r14
    imul rcx, CAT_MAX_LEVELS * CAT_NAME_MAX + 16
    add rcx, 256                        ; prefix capacity
    add rax, rcx
    add rax, 15
    and rax, -16
    mov [r12 + PB_INDEX], rax
    mov rcx, r14
    shl rcx, 2
    add rax, rcx
    add rax, 15
    and rax, -16
    mov [r12 + PB_DESC], rax
    lea rax, [r14 + CAT_PAGE_ENTRY_CAP - 1]
    xor edx, edx
    mov rcx, CAT_PAGE_ENTRY_CAP
    div rcx
    inc rax
    imul rax, PI_SIZE
    mov rcx, [r12 + PB_DESC]
    add rcx, rax
    add rcx, 15
    and rcx, -16
    mov [r12 + PB_PAGE], rcx
    ; Build the mutable ART index and reject duplicate names.
    mov rdi, [rsp + 0]
    mov rsi, [rsp + 8]
    mov rdx, r14
    imul rdx, 4
    add rdx, 64
    mov rcx, [rsp + 16]
    mov r8, r14
    imul r8, CAT_MAX_LEVELS * CAT_NAME_MAX + 16
    add r8, 256
    call art_u64_init
    test eax, eax
    jnz .eart
    mov qword [rsp + 24], 0             ; i
.art_loop:
    mov rax, [rsp + 24]
    cmp rax, r14
    jae .art_done
    imul rax, CR_SIZE
    add rax, r13
    mov [rsp + 32], rax
    mov edx, [rax + CR_LEN]
    test edx, edx
    jz .ename
    cmp edx, CAT_NAME_MAX
    ja .ename
    mov rsi, [rax + CR_NAME]
    test rsi, rsi
    jz .einval
    mov rdi, [rsp + 0]
    lea rcx, [rsp + 40]
    call art_u64_lookup
    cmp eax, 1
    je .art_insert
    test eax, eax
    jz .edup
    jmp .einval
.art_insert:
    mov rax, [rsp + 32]
    mov rdi, [rsp + 0]
    mov rsi, [rax + CR_NAME]
    mov edx, [rax + CR_LEN]
    mov rcx, [rax + CR_ID]
    call art_u64_insert
    test eax, eax
    jz .art_next
    cmp eax, ART_EINVAL
    je .einval
    jmp .eart
.art_next:
    inc qword [rsp + 24]
    jmp .art_loop
.art_done:
    ; Build the record index and sort it by name.
    mov rax, [r12 + PB_INDEX]
    xor ecx, ecx
.idx_loop:
    cmp rcx, r14
    jae .idx_done
    mov [rax + rcx*4], ecx
    inc rcx
    jmp .idx_loop
.idx_done:
    mov rdi, rax
    mov rsi, r14
    mov rbx, r13
    call cat_index_sort
    ; Leaf count.
    lea rax, [r14 + CAT_PAGE_ENTRY_CAP - 1]
    xor edx, edx
    mov rcx, CAT_PAGE_ENTRY_CAP
    div rcx
    mov [r12 + PB_LEAVES], rax
    mov qword [r12 + PB_PAGES], 0
    mov qword [r12 + PB_ORD], 0
    mov qword [r12 + PB_LEVEL], 0
.leaf_loop:
    mov rax, [r12 + PB_ORD]
    cmp rax, [r12 + PB_LEAVES]
    jae .leaves_done
    ; entry count = min(50, n - leaf*50)
    mov rcx, rax
    imul rcx, CAT_PAGE_ENTRY_CAP
    mov rdx, r14
    sub rdx, rcx
    cmp rdx, CAT_PAGE_ENTRY_CAP
    jbe .leaf_cnt_ok
    mov edx, CAT_PAGE_ENTRY_CAP
.leaf_cnt_ok:
    mov [rsp + 48], rdx                 ; count
    mov rdi, [r12 + PB_PAGE]
    call cat_zero_page
    mov rbx, [r12 + PB_PAGE]
    mov dword [rbx + PG_MAGIC], CAT_PAGE_MAGIC
    mov word [rbx + PG_TYPE], CAT_PAGE_LEAF
    mov word [rbx + PG_LEVEL], 0
    mov eax, [rsp + 48]
    mov [rbx + PG_COUNT], ax
    imul eax, CAT_ENTRY_STRIDE
    add eax, CAT_PAGE_HDR
    mov [rbx + PG_USED], ax
    mov rax, [r12 + PB_GEN]
    mov [rbx + PG_GEN], rax
    mov rax, [r12 + PB_ORD]
    inc rax
    cmp rax, [r12 + PB_LEAVES]
    jae .leaf_last
    mov rax, [r12 + PB_APPEND]
    add rax, CAT_PAGE_SIZE
    jmp .leaf_next_ok
.leaf_last:
    xor eax, eax
.leaf_next_ok:
    mov [rbx + PG_NEXT], rax
    ; Fill entries from the sorted index.
    mov qword [rsp + 56], 0
.leaf_fill:
    mov rax, [rsp + 56]
    cmp rax, [rsp + 48]
    jae .leaf_seal
    mov rcx, [r12 + PB_ORD]
    imul rcx, CAT_PAGE_ENTRY_CAP
    add rcx, rax
    mov rdx, [r12 + PB_INDEX]
    mov ecx, [rdx + rcx*4]              ; record index
    imul rcx, CR_SIZE
    add rcx, r13
    mov eax, [rsp + 56]
    imul eax, CAT_ENTRY_STRIDE
    lea rdi, [rbx + rax + PG_ENTRIES]
    mov rax, [rcx + CR_ID]
    mov [rdi + PE_ID], rax
    mov eax, [rcx + CR_LEN]
    mov [rdi + PE_LEN], ax
    mov rsi, [rcx + CR_NAME]
    lea rdi, [rdi + PE_NAME]
    mov ecx, eax
    cld
    rep movsb
    inc qword [rsp + 56]
    jmp .leaf_fill
.leaf_seal:
    mov rdi, rbx
    call cat_page_seal
    mov dword [r12 + CTX_PHASE], 3
    jmp .post_page
.leaf_written:
    ; Leaf descriptor: child offset plus its first key.
    mov rax, [r12 + PB_ORD]
    imul rax, PI_SIZE
    add rax, [r12 + PB_DESC]
    mov [rsp + 0], rax
    mov rdi, rax
    xor eax, eax
    mov ecx, PI_SIZE / 8
    rep stosq
    mov rax, [rsp + 0]
    mov rcx, [r12 + PB_APPEND]
    mov [rax + PI_CHILD], rcx
    mov rdx, [r12 + PB_PAGE]
    movzx ecx, word [rdx + PG_ENTRIES + PE_LEN]
    mov [rax + PI_LEN], cx
    lea rdi, [rax + PI_NAME]
    lea rsi, [rdx + PG_ENTRIES + PE_NAME]
    cld
    rep movsb
    add qword [r12 + PB_APPEND], CAT_PAGE_SIZE
    inc qword [r12 + PB_PAGES]
    inc qword [r12 + PB_ORD]
    jmp .leaf_loop
.leaves_done:
    mov rax, [r12 + PB_LEAVES]
    mov [r12 + PB_DESCN], rax
    test rax, rax
    jz .empty_root
.internal_loop:
    cmp qword [r12 + PB_DESCN], 1
    jne .build_level
    cmp qword [r12 + PB_LEVEL], 0
    jne .root_ready
.build_level:
    mov rax, [r12 + PB_LEVEL]
    inc rax
    mov [r12 + PB_NLEVEL], rax
    mov qword [r12 + PB_OUTC], 0
    mov qword [r12 + PB_BASE], 0
.level_pack:
    mov rax, [r12 + PB_BASE]
    cmp rax, [r12 + PB_DESCN]
    jae .level_done
    mov rcx, [r12 + PB_DESCN]
    sub rcx, rax
    cmp rcx, CAT_PAGE_ENTRY_CAP
    jbe .gcnt_ok
    mov ecx, CAT_PAGE_ENTRY_CAP
.gcnt_ok:
    mov [r12 + PB_GROUP], rcx
    mov rdi, [r12 + PB_PAGE]
    call cat_zero_page
    mov rbx, [r12 + PB_PAGE]
    mov dword [rbx + PG_MAGIC], CAT_PAGE_MAGIC
    mov word [rbx + PG_TYPE], CAT_PAGE_INTERNAL
    mov eax, [r12 + PB_NLEVEL]
    mov [rbx + PG_LEVEL], ax
    mov eax, [r12 + PB_GROUP]
    mov [rbx + PG_COUNT], ax
    imul eax, CAT_ENTRY_STRIDE
    add eax, CAT_PAGE_HDR
    mov [rbx + PG_USED], ax
    mov rax, [r12 + PB_GEN]
    mov [rbx + PG_GEN], rax
    ; The group's descriptors are contiguous and PI_SIZE equals the entry
    ; stride, so they copy as one block.
    mov rsi, [r12 + PB_BASE]
    imul rsi, PI_SIZE
    add rsi, [r12 + PB_DESC]
    lea rdi, [rbx + PG_ENTRIES]
    mov rcx, [r12 + PB_GROUP]
    imul rcx, PI_SIZE / 8
    cld
    rep movsq
    mov rdi, rbx
    call cat_page_seal
    mov dword [r12 + CTX_PHASE], 4
    jmp .post_page
.internal_written:
    ; Parent descriptor for the internal page just written.  Its slot lies
    ; below the group just copied, so no unread descriptor is overwritten.
    mov rax, [r12 + PB_OUTC]
    imul rax, PI_SIZE
    add rax, [r12 + PB_DESC]
    mov [rsp + 0], rax
    mov rdi, rax
    xor eax, eax
    mov ecx, PI_SIZE / 8
    rep stosq
    mov rax, [rsp + 0]
    mov rcx, [r12 + PB_APPEND]
    mov [rax + PI_CHILD], rcx
    mov rdx, [r12 + PB_PAGE]
    movzx ecx, word [rdx + PG_ENTRIES + PI_LEN]
    mov [rax + PI_LEN], cx
    lea rdi, [rax + PI_NAME]
    lea rsi, [rdx + PG_ENTRIES + PI_NAME]
    cld
    rep movsb
    add qword [r12 + PB_APPEND], CAT_PAGE_SIZE
    inc qword [r12 + PB_PAGES]
    inc qword [r12 + PB_OUTC]
    mov rax, [r12 + PB_GROUP]
    add [r12 + PB_BASE], rax
    jmp .level_pack
.level_done:
    mov rax, [r12 + PB_OUTC]
    mov [r12 + PB_DESCN], rax
    mov rax, [r12 + PB_NLEVEL]
    mov [r12 + PB_LEVEL], rax
    jmp .internal_loop
.root_ready:
    mov rax, [r12 + PB_DESC]
    mov rax, [rax + PI_CHILD]
    mov [r12 + PB_ROOT], rax
    jmp .write_header
.empty_root:
    mov qword [r12 + PB_ROOT], 0
.write_header:
    ; Header page, committed last: this is the publish point.
    mov rdi, [r12 + PB_PAGE]
    call cat_zero_page
    mov rbx, [r12 + PB_PAGE]
    mov dword [rbx + PG_MAGIC], CAT_PAGE_MAGIC
    mov word [rbx + PG_TYPE], CAT_PAGE_HEADER
    mov word [rbx + PG_LEVEL], 0
    mov word [rbx + PG_COUNT], 0
    mov word [rbx + PG_USED], CAT_PAGE_HDR
    mov qword [rbx + PG_NEXT], 0
    mov rax, [r12 + PB_GEN]
    mov [rbx + PG_GEN], rax
    mov rax, [r12 + PB_ROOT]
    mov [rbx + PG_ROOT], rax
    mov [rbx + PG_TOTAL], r14
    mov rax, [r12 + PB_PAGES]
    mov [rbx + PG_PAGES], rax
    mov rax, [r12 + PB_LEAVES]
    mov [rbx + PG_LEAVES], rax
    mov eax, [r12 + PB_LEVEL]
    mov [rbx + PG_LEVELS], ax
    mov rdi, rbx
    call cat_page_seal
    mov dword [r12 + CTX_PHASE], 5
    mov qword [r12 + CTX_REQ_OFF], 0
    jmp .post_write
.post_page:
    mov rax, [r12 + PB_APPEND]
    mov [r12 + CTX_REQ_OFF], rax
.post_write:
    mov rax, [r12 + PB_PAGE]
    mov [r12 + CTX_REQ_PTR], rax
    mov qword [r12 + CTX_REQ_LEN], CAT_PAGE_SIZE
    CAT_POST CAT_NEED_WRITE
    mov eax, CAT_NEED_WRITE
    jmp .out
.committed:
    ; Publish the new generation to this context.
    mov rax, [r12 + PB_GEN]
    mov [r12 + CTX_GEN], rax
    mov rax, [r12 + PB_ROOT]
    mov [r12 + CTX_ROOT], rax
    mov [r12 + CTX_COUNT], r14
    mov rax, [r12 + PB_LEAVES]
    mov [r12 + CTX_LEAVES], rax
    mov rax, [r12 + PB_PAGES]
    mov [r12 + CTX_PAGES], rax
    mov eax, [r12 + PB_LEVEL]
    mov [r12 + CTX_LEVELS], eax
    mov rdi, r12
    xor esi, esi
    call cat_invalidate
    xor eax, eax
    jmp .out
.ename:
    mov eax, CAT_ENAME
    jmp .out
.edup:
    mov eax, CAT_EDUP
    jmp .out
.eart:
    mov eax, CAT_EART
    jmp .out
.eio:
    mov eax, CAT_EIO
    jmp .out
.einval:
    mov eax, CAT_EINVAL
.out:
    CAT_EPILOGUE 72

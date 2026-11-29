; bitset_slots.asm - hierarchical bitmap for bounded slot universes.
;
; Every set/clear updates the full-word summary bits from level 0 to the
; single-word root, so first-free search descends in O(log_64 bits) word
; loads.  First-set is a linear word scan, which is adequate for the small
; populated sets that consume this operation.

format ELF64
use64

include 'bitset_slots.inc'

public bs_init
public bs_test
public bs_set
public bs_clear
public bs_find_first_zero
public bs_find_first_set

section '.text' executable

; bs_init(rdi=ctx, rsi=words, rdx=bits, rcx=summary, r8d=summary_words)
bs_init:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test rcx, rcx
    jz .bad
    test rdx, rdx
    jz .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx
    mov ebp, r8d
    ; number of level-0 words
    lea eax, [r14 + 63]
    shr eax, 6
    mov [r12 + BS_NWORDS], eax
    ; build level sizes
    mov ebx, 1               ; level count
    mov edx, 0               ; total summary words
    mov ecx, eax             ; child count
    mov dword [r12 + BS_OFF], 0
.level_loop:
    cmp ecx, 1
    jbe .level_done
    lea eax, [ecx + 63]
    shr eax, 6
    mov edx, dword [r12 + BS_TOTAL]
    ; record offset for this new level
    mov edx, [r12 + BS_TOTAL]
    mov [r12 + BS_OFF + rbx*4], edx
    add edx, eax
    mov [r12 + BS_TOTAL], edx
    mov ecx, eax
    inc ebx
    cmp ebx, BS_LEVELS
    jb .level_loop
.level_done:
    mov [r12 + BS_NLEVELS], ebx
    cmp [r12 + BS_TOTAL], ebp
    ja .small
    ; store pointers and capacity
    mov [r12 + BS_WORDS], r13
    mov [r12 + BS_SUMMARY], r15
    mov [r12 + BS_BITS], r14d
    ; zero level 0 and summary
    mov rdi, r13
    xor eax, eax
    mov ecx, [r12 + BS_NWORDS]
    rep stosq
    mov rdi, r15
    xor eax, eax
    mov ecx, [r12 + BS_TOTAL]
    rep stosq
    ; mark level-0 tail bits unavailable
    mov eax, [r12 + BS_NWORDS]
    dec eax
    shl eax, 6
    mov ecx, r14d
    sub ecx, eax             ; valid bits in last word (1..64)
    cmp ecx, 64
    jae .tail_done
    mov rdx, -1
    mov eax, ecx
    mov ecx, eax
    shl rdx, cl
    mov eax, [r12 + BS_NWORDS]
    dec eax
    or [r13 + rax*8], rdx
.tail_done:
    ; build every summary level bottom-up from full words
    xor ebx, ebx             ; child level (0-based)
.build_level:
    mov eax, [r12 + BS_NLEVELS]
    dec eax
    cmp ebx, eax
    jae .built
    ; parent word count = offset difference or total
    mov rdi, r12
    mov esi, ebx
    call bs_rebuild_level
    inc ebx
    jmp .build_level
.built:
    xor eax, eax
    jmp .out
.small:
    mov eax, 2
    jmp .out
.bad:
    mov eax, 1
    ret
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; bs_level_words(ctx, level) -> EAX count of words at that level.
; level 0 = nwords; level k>0 = offsets[k+1]-offsets[k] or total-offsets[k].
; edi=ctx, esi=level
bs_level_words:
    mov eax, esi
    test eax, eax
    jz .l0
    mov ecx, [rdi + BS_NLEVELS]
    lea edx, [rsi + 1]
    cmp edx, ecx
    jae .last
    mov eax, [rdi + BS_OFF + (rsi+1)*4]
    sub eax, [rdi + BS_OFF + rsi*4]
    ret
.last:
    mov eax, [rdi + BS_TOTAL]
    sub eax, [rdi + BS_OFF + rsi*4]
    ret
.l0:
    mov eax, [rdi + BS_NWORDS]
    ret

; bs_level_ptr(ctx, level) -> RAX pointer to that level's words.
bs_level_ptr:
    test esi, esi
    jz .l0
    mov eax, [rdi + BS_OFF + rsi*4]
    mov rdx, [rdi + BS_SUMMARY]
    lea rax, [rdx + rax*8]
    ret
.l0:
    mov rax, [rdi + BS_WORDS]
    ret

; bs_rebuild_level(ctx, child_level) - recompute parent bits and tail.
bs_rebuild_level:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov r12, rdi
    mov r13d, esi
    mov rdi, r12
    mov esi, r13d
    call bs_level_ptr
    mov r14, rax             ; child words
    mov rdi, r12
    mov esi, r13d
    call bs_level_words
    mov ebp, eax             ; child count
    lea eax, [rbp + 63]
    shr eax, 6
    mov r15d, eax            ; parent word count
    mov rdi, r12
    lea esi, [r13 + 1]
    call bs_level_ptr
    mov rbx, rax             ; parent words
    xor r10d, r10d           ; child index
.cloop:
    cmp r10d, ebp
    jae .tail
    mov rax, [r14 + r10*8]
    cmp rax, -1
    jne .next
    mov eax, r10d
    shr eax, 6
    mov ecx, r10d
    and ecx, 63
    mov rdx, 1
    shl rdx, cl
    or [rbx + rax*8], rdx
.next:
    inc r10d
    jmp .cloop
.tail:
    ; mark parent bits beyond child count as unavailable
    mov eax, ebp
    and eax, 63
    jz .done
    mov ecx, eax
    mov rdx, -1
    shl rdx, cl
    mov eax, ebp
    shr eax, 6
    or [rbx + rax*8], rdx
.done:
    add rsp, 8
    xor eax, eax
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; bs_recompute_full(ctx, child_level, word_index) - update the one parent bit.
; edi=ctx, esi=child_level, edx=child_word_index
bs_update_parent:
    push rbx
    push r12
    push r13
    mov r12, rdi
    mov r13d, esi
    mov ebx, edx
    ; parent pointers
    mov rdi, r12
    mov esi, r13d
    call bs_level_ptr
    mov r8, rax              ; child words
    mov rdi, r12
    lea esi, [r13 + 1]
    call bs_level_ptr
    mov r9, rax              ; parent words
    mov rax, [r8 + rbx*8]
    mov edx, ebx
    shr edx, 6
    mov ecx, ebx
    and ecx, 63
    mov r10, 1
    shl r10, cl
    cmp rax, -1
    jne .clear
    or [r9 + rdx*8], r10
    jmp .up
.clear:
    not r10
    and [r9 + rdx*8], r10
.up:
    ; if parent word changed full state, propagate further up
    mov rax, [r9 + rdx*8]
    ; determine if the parent word's own full state changed: just propagate
    ; unconditionally up to the root; bounded by level count.
    lea eax, [r13 + 1]
    mov ecx, [r12 + BS_NLEVELS]
    dec ecx
    cmp eax, ecx
    jae .done
    mov rdi, r12
    mov esi, eax
    mov edx, ebx
    shr edx, 6
    call bs_update_parent
.done:
    pop r13
    pop r12
    pop rbx
    ret

; bs_set(rdi=ctx, esi=bit)
bs_set:
    test rdi, rdi
    jz .bad
    cmp esi, [rdi + BS_BITS]
    jae .bad
    push rbx
    push r12
    mov r12, rdi
    mov ebx, esi
    mov eax, esi
    shr eax, 6
    mov ecx, esi
    and ecx, 63
    mov rdx, 1
    shl rdx, cl
    mov r8, [r12 + BS_WORDS]
    or [r8 + rax*8], rdx
    xor edi, edi
    mov esi, 0
    mov edx, eax
    mov rdi, r12
    call bs_update_parent
    xor eax, eax
    pop r12
    pop rbx
    ret
.bad:
    mov eax, 1
    ret

; bs_clear(rdi=ctx, esi=bit)
bs_clear:
    test rdi, rdi
    jz .bad
    cmp esi, [rdi + BS_BITS]
    jae .bad
    push rbx
    push r12
    mov r12, rdi
    mov ebx, esi
    mov eax, esi
    shr eax, 6
    mov ecx, esi
    and ecx, 63
    mov rdx, 1
    shl rdx, cl
    not rdx
    mov r8, [r12 + BS_WORDS]
    and [r8 + rax*8], rdx
    mov rdi, r12
    xor esi, esi
    mov edx, eax
    call bs_update_parent
    xor eax, eax
    pop r12
    pop rbx
    ret
.bad:
    mov eax, 1
    ret

; bs_test(rdi=ctx, esi=bit) -> EAX 0/1
bs_test:
    test rdi, rdi
    jz .zero
    cmp esi, [rdi + BS_BITS]
    jae .zero
    mov eax, esi
    shr eax, 6
    mov ecx, esi
    and ecx, 63
    mov rdx, 1
    shl rdx, cl
    mov r8, [rdi + BS_WORDS]
    mov rax, [r8 + rax*8]
    and rax, rdx
    setnz al
    movzx eax, al
    ret
.zero:
    xor eax, eax
    ret

; bs_find_first_zero(rdi=ctx) -> EAX index or -1
bs_find_first_zero:
    test rdi, rdi
    jz .none
    push rbx
    push rbp
    push r12
    mov r12, rdi
    ; top level pointer and its single word
    mov esi, [r12 + BS_NLEVELS]
    dec esi
    call bs_level_ptr
    mov rax, [rax]
    not rax
    test rax, rax
    jz .none_pop
    bsf rax, rax
    mov ebx, eax             ; index at top level
    mov ebp, [r12 + BS_NLEVELS]
    dec ebp                  ; current level
.descend:
    test ebp, ebp
    jz .leaf
    dec ebp
    mov rdi, r12
    mov esi, ebp
    call bs_level_ptr
    mov rax, [rax + rbx*8]
    not rax
    test rax, rax
    jz .none_pop
    bsf rax, rax
    shl ebx, 6
    add ebx, eax
    jmp .descend
.leaf:
    cmp ebx, [r12 + BS_BITS]
    jae .none_pop
    mov eax, ebx
    pop r12
    pop rbp
    pop rbx
    ret
.none_pop:
    pop r12
    pop rbp
    pop rbx
.none:
    mov eax, -1
    ret

; bs_find_first_set(rdi=ctx) -> EAX index or -1
bs_find_first_set:
    test rdi, rdi
    jz .none
    mov r8, [rdi + BS_WORDS]
    mov ecx, [rdi + BS_NWORDS]
    xor eax, eax
.loop:
    cmp eax, ecx
    jae .none
    mov rdx, [r8 + rax*8]
    test rdx, rdx
    jnz .found
    inc eax
    jmp .loop
.found:
    bsf rdx, rdx
    shl eax, 6
    add eax, edx
    cmp eax, [rdi + BS_BITS]
    jae .none
    ret
.none:
    mov eax, -1
    ret

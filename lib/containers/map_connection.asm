; map_connection.asm - Swiss-table slot index with a 16-byte-key front end.
;
; Design, invariants, complexity and ownership: map_connection.inc.  Groups
; are 16-aligned 16-slot windows of the control array; lookups stop after the
; first group that holds an EMPTY byte, and every group load stays inside the
; caller's control array.  All mutable state is caller-owned and serialized
; by the caller.

format ELF64
use64

include 'map_connection.inc'

public map_connection_init_slots
public map_connection_find
public map_connection_find_next
public map_connection_claim
public map_connection_erase
public map_connection_count
public map_connection_init
public map_connection_get
public map_connection_put
public map_connection_del

extrn crypto_siphash24

section '.text' executable

; map_connection_init_slots(rdi=ctx, rsi=ctrl, edx=capacity) -> EAX 0, 1 bad
; Clears the control array to EMPTY and the keyed fields to 0.  O(capacity).
map_connection_init_slots:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test sil, MC_GROUP_SLOTS - 1
    jnz .bad
    cmp edx, MC_GROUP_SLOTS
    jb .bad
    lea eax, [rdx - 1]
    test eax, edx
    jnz .bad
    mov [rdi + MC_CTRL], rsi
    xor eax, eax
    mov [rdi + MC_KEYS], rax
    mov [rdi + MC_VALS], rax
    mov [rdi + MC_SEED], rax
    mov [rdi + MC_SEED + 8], rax
    mov [rdi + MC_COUNT], eax
    mov [rdi + MC_TOMB], eax
    mov [rdi + MC_CAP], edx
    mov eax, edx
    shr eax, 4
    dec eax
    mov [rdi + MC_GROUP_MASK], eax
    mov rdi, rsi
    mov ecx, edx
    mov eax, MC_EMPTY
    rep stosb
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; map_connection_find(rdi=ctx, rsi=hash, rdx=cursor) -> EAX slot or MC_NONE
; Starts the probe at group H1 = (hash >> 7) & group_mask with H2 = hash &
; 0x7F, then returns the first candidate exactly as find_next does.
map_connection_find:
    mov eax, esi
    and eax, 0x7F
    mov [rdx + MCQ_H2], al
    mov byte [rdx + MCQ_LAST], 0
    shr rsi, 7
    and esi, [rdi + MC_GROUP_MASK]
    mov [rdx + MCQ_GROUP], esi
    xor eax, eax
    mov [rdx + MCQ_MATCH], eax
    mov [rdx + MCQ_PROBES], eax
    mov rsi, rdx

; map_connection_find_next(rdi=ctx, rsi=cursor) -> EAX slot or MC_NONE
; Pending H2 matches of the current group are returned lowest slot first.
; When none remain, the chain ends if the current group held an EMPTY byte or
; all G groups were loaded; otherwise the next group of the triangular
; sequence g += i (i = groups loaded so far) is loaded.
map_connection_find_next:
    mov eax, [rsi + MCQ_MATCH]
    test eax, eax
    jz .load
    bsf ecx, eax
    lea edx, [rax - 1]
    and edx, eax
    mov [rsi + MCQ_MATCH], edx
    mov eax, [rsi + MCQ_GROUP]
    shl eax, 4
    add eax, ecx
    ret
.load:
    cmp byte [rsi + MCQ_LAST], 0
    jne .none
    mov ecx, [rsi + MCQ_PROBES]
    mov eax, [rdi + MC_CAP]
    shr eax, 4
    cmp ecx, eax
    jae .none
    mov edx, [rsi + MCQ_GROUP]
    add edx, ecx
    and edx, [rdi + MC_GROUP_MASK]
    mov [rsi + MCQ_GROUP], edx
    inc ecx
    mov [rsi + MCQ_PROBES], ecx
    shl edx, 4
    mov r8, [rdi + MC_CTRL]
    movdqa xmm0, [r8 + rdx]
    movzx eax, byte [rsi + MCQ_H2]
    imul eax, eax, 0x01010101
    movd xmm1, eax
    pshufd xmm1, xmm1, 0
    pcmpeqb xmm1, xmm0
    pmovmskb eax, xmm1
    mov [rsi + MCQ_MATCH], eax
    mov eax, MC_EMPTY * 0x01010101
    movd xmm2, eax
    pshufd xmm2, xmm2, 0
    pcmpeqb xmm2, xmm0
    pmovmskb eax, xmm2
    test eax, eax
    setnz byte [rsi + MCQ_LAST]
    jmp map_connection_find_next
.none:
    mov eax, MC_NONE
    ret

; map_connection_claim(rdi=ctx, rsi=hash) -> EAX slot or MC_NONE (load bound)
; Takes the lowest EMPTY/DELETED slot (control high bit set) of the first
; group in the probe sequence that has one.  The load bound leaves at least
; capacity/8 EMPTY bytes, so the loop ends within G groups.
map_connection_claim:
    mov eax, [rdi + MC_COUNT]
    add eax, [rdi + MC_TOMB]
    mov ecx, [rdi + MC_CAP]
    mov edx, ecx
    shr edx, 3
    sub ecx, edx
    cmp eax, ecx
    jae .full
    mov r8, [rdi + MC_CTRL]
    mov rdx, rsi
    shr rdx, 7
    and edx, [rdi + MC_GROUP_MASK]
    xor ecx, ecx
.probe:
    mov eax, edx
    shl eax, 4
    movdqa xmm0, [r8 + rax]
    pmovmskb eax, xmm0
    test eax, eax
    jnz .found
    inc ecx
    add edx, ecx
    and edx, [rdi + MC_GROUP_MASK]
    jmp .probe
.found:
    bsf eax, eax
    shl edx, 4
    add eax, edx
    cmp byte [r8 + rax], MC_DELETED
    jne .store
    dec dword [rdi + MC_TOMB]
.store:
    and esi, 0x7F
    mov [r8 + rax], sil
    inc dword [rdi + MC_COUNT]
    ret
.full:
    mov eax, MC_NONE
    ret

; map_connection_erase(rdi=ctx, esi=slot) -> EAX 0 erased, 1 not a FULL slot
; EMPTY when the slot's group already holds an EMPTY byte (no probe chain
; passes through that group), otherwise DELETED.
map_connection_erase:
    cmp esi, [rdi + MC_CAP]
    jae .bad
    mov r8, [rdi + MC_CTRL]
    mov eax, esi
    test byte [r8 + rax], 0x80
    jnz .bad
    and esi, not (MC_GROUP_SLOTS - 1)
    movdqa xmm0, [r8 + rsi]
    mov ecx, MC_EMPTY * 0x01010101
    movd xmm1, ecx
    pshufd xmm1, xmm1, 0
    pcmpeqb xmm1, xmm0
    pmovmskb ecx, xmm1
    mov dl, MC_EMPTY
    test ecx, ecx
    jnz .write
    mov dl, MC_DELETED
    inc dword [rdi + MC_TOMB]
.write:
    mov [r8 + rax], dl
    dec dword [rdi + MC_COUNT]
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; map_connection_count(rdi=ctx) -> EAX live entries, 0 for NULL
map_connection_count:
    test rdi, rdi
    jz .zero
    mov eax, [rdi + MC_COUNT]
    ret
.zero:
    xor eax, eax
    ret

; map_connection_init(rdi=ctx, rsi=ctrl, rdx=keys, rcx=vals, r8d=capacity,
;                     r9=seed16) -> EAX 0, 1 invalid
map_connection_init:
    test rdx, rdx
    jz .bad
    test rcx, rcx
    jz .bad
    test r9, r9
    jz .bad
    push rdi
    push rdx
    push rcx
    mov edx, r8d
    call map_connection_init_slots
    pop rcx
    pop rdx
    pop rdi
    test eax, eax
    jnz .out
    mov [rdi + MC_KEYS], rdx
    mov [rdi + MC_VALS], rcx
    mov rax, [r9]
    mov [rdi + MC_SEED], rax
    mov rax, [r9 + 8]
    mov [rdi + MC_SEED + 8], rax
    xor eax, eax
.out:
    ret
.bad:
    mov eax, 1
    ret

; mc_key_hash(rdi=ctx, rsi=key16) -> RAX SipHash-2-4(seed, key16)
mc_key_hash:
    lea rdi, [rdi + MC_SEED]
    mov edx, MC_KEY_BYTES
    jmp crypto_siphash24

; mc_key_lookup(rdi=ctx, rsi=key16, rdx=hash, rcx=cursor) -> EAX slot or
; MC_NONE.  Confirms each H2 candidate with the complete 16-byte key.
mc_key_lookup:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rcx
    mov rsi, rdx
    mov rdx, rcx
    call map_connection_find
.check:
    cmp eax, MC_NONE
    je .out
    mov rcx, [rbx + MC_KEYS]
    mov edx, eax
    shl rdx, 4
    mov r8, [r12]
    cmp r8, [rcx + rdx]
    jne .next
    mov r8, [r12 + 8]
    cmp r8, [rcx + rdx + 8]
    je .out
.next:
    mov rdi, rbx
    mov rsi, r13
    call map_connection_find_next
    jmp .check
.out:
    pop r13
    pop r12
    pop rbx
    ret

; map_connection_get(rdi=ctx, rsi=key16, rdx=value_out) -> EAX 1 found, 0
map_connection_get:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test rdx, rdx
    jz .bad
    cmp qword [rdi + MC_KEYS], 0
    je .bad
    push rbx
    push r12
    push r13
    sub rsp, MCQ_SIZE
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    call mc_key_hash
    mov rdi, rbx
    mov rsi, r12
    mov rdx, rax
    mov rcx, rsp
    call mc_key_lookup
    cmp eax, MC_NONE
    je .miss
    mov rcx, [rbx + MC_VALS]
    mov eax, [rcx + rax*4]
    mov [r13], eax
    mov eax, 1
    jmp .out
.miss:
    xor eax, eax
.out:
    add rsp, MCQ_SIZE
    pop r13
    pop r12
    pop rbx
    ret
.bad:
    xor eax, eax
    ret

; map_connection_put(rdi=ctx, rsi=key16, edx=value) -> EAX 0 ok, 1 full/bad
; An existing key is updated even at the load bound.
map_connection_put:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    cmp qword [rdi + MC_KEYS], 0
    je .bad
    push rbx
    push r12
    push r13
    push r14
    sub rsp, MCQ_SIZE + 8
    mov rbx, rdi
    mov r12, rsi
    mov r13d, edx
    call mc_key_hash
    mov r14, rax
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r14
    mov rcx, rsp
    call mc_key_lookup
    cmp eax, MC_NONE
    jne .set_value
    mov rdi, rbx
    mov rsi, r14
    call map_connection_claim
    cmp eax, MC_NONE
    je .full
    mov rcx, [rbx + MC_KEYS]
    mov edx, eax
    shl rdx, 4
    mov r8, [r12]
    mov [rcx + rdx], r8
    mov r8, [r12 + 8]
    mov [rcx + rdx + 8], r8
.set_value:
    mov rcx, [rbx + MC_VALS]
    mov [rcx + rax*4], r13d
    xor eax, eax
    jmp .out
.full:
    mov eax, 1
.out:
    add rsp, MCQ_SIZE + 8
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.bad:
    mov eax, 1
    ret

; map_connection_del(rdi=ctx, rsi=key16) -> EAX 0 deleted, 1 absent/bad
map_connection_del:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    cmp qword [rdi + MC_KEYS], 0
    je .bad
    push rbx
    push r12
    sub rsp, MCQ_SIZE + 8
    mov rbx, rdi
    mov r12, rsi
    call mc_key_hash
    mov rdi, rbx
    mov rsi, r12
    mov rdx, rax
    mov rcx, rsp
    call mc_key_lookup
    cmp eax, MC_NONE
    je .absent
    mov rdi, rbx
    mov esi, eax
    call map_connection_erase
    jmp .out
.absent:
    mov eax, 1
.out:
    add rsp, MCQ_SIZE + 8
    pop r12
    pop rbx
    ret
.bad:
    mov eax, 1
    ret

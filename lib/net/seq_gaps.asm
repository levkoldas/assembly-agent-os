; seq_gaps.asm - out-of-order receive index over 32-bit TCP sequence space
; (contract and layouts: seq_gaps.inc).
;
; Representation. A red-black tree of disjoint, non-adjacent half-open ranges
; keyed by (start - base) mod 2^32. RFC 1982 serial arithmetic (RFC 9293
; section 3.4 SEQ_LT) orders two sequence numbers only when they are less
; than 2^31 apart; every stored range lies in [base, base + 2^31 - 1], so the
; u32 offset from base is a total order consistent with sequence order and
; the tree stays valid while base advances (remove_below drops what falls
; below it). Insert and delete are CLRS 3rd ed. ch. 13 (RB-INSERT-FIXUP,
; RB-TRANSPLANT, RB-DELETE, RB-DELETE-FIXUP) with the nil sentinel in node
; slot 0. RB-DELETE moves nodes rather than copying keys, so node identities
; held by the recency list survive deletion of other nodes.
;
; Interval merge on insert (the same coalescing as an interval union over a
; sorted set of disjoint ranges): one descent finds the predecessor P (the
; last range starting at or below the new start s) and the successor S (the
; first starting above s). If P reaches s, P absorbs the new range; otherwise
; if S starts at or below the new end e, S's start moves down to s (order is
; preserved because P ends below s). The absorbing range then swallows its
; in-order successors while they start at or below its end, deleting each.
; Only an insert touching no stored range needs a node, and the free list is
; checked before any write, so exhaustion leaves the tree untouched.
;
; Recency for SACK (RFC 2018 section 4). The first SACK block must contain
; the segment that triggered the ACK; the rest should repeat the most
; recently reported blocks. Each insert moves the range holding its segment
; to the head of a doubly linked recency list threaded through the nodes and
; circular through the sentinel, so the list order is exactly the order in
; which ranges were last the first SACK block (when every out-of-order
; segment is acknowledged immediately, RFC 5681 section 4.2). Merged ranges
; inherit the newest position because the merging segment is the newest.
; This costs two u32 links per node and O(1) per update, against an O(g)
; scan or an augmented tree for an arrival stamp.
;
; Complexity for g stored ranges: insert O((k + 1) log g) for k absorbed
; ranges and remove_below O((k + 1) log g) for k dropped ranges; each range
; is absorbed or dropped once after the insert that created it, so both are
; amortised O(log g). first O(log g); sack O(max); count and clear O(1);
; init O(cap). Peak bytes: 24-byte header + 32 * (cap + 1) node array, all
; caller-owned; stack under 80 bytes; no recursion.
;
; Alternatives: a sorted array of ranges (O(g) shifting per insert, faster
; only for a handful of gaps; the design asks for a balanced structure), a
; per-byte bitmap of the window (2^30-byte windows make it unbounded), and a
; linked list (O(g) insert; the pre-RB Linux out-of-order queue). Linux 4.9
; replaced its list with a red-black tree for the same reason ("tcp: use an
; RB tree for ooo receive queue", Wang and Dumazet, 2016).
;
; Register convention inside the module: RDI = header, RBX = node array
; base, links are zero-extended u32 offsets addressed as [rbx + r + field].

format ELF64
use64

include 'seq_gaps.inc'

public seq_gaps_init
public seq_gaps_insert
public seq_gaps_first
public seq_gaps_remove_below
public seq_gaps_sack
public seq_gaps_count
public seq_gaps_clear

section '.text' executable

; rdi = hdr, rsi = nodes, edx = cap -> eax SG_OK / SG_EINVAL
seq_gaps_init:
    test rsi, rsi
    jz .bad
    lea eax, [rdx - 1]
    cmp eax, SG_CAP_MAX - 1
    ja .bad
    mov [rdi + SG_NODES], rsi
    mov dword [rdi + SG_ROOT], 0
    mov dword [rdi + SG_FREE], SGN_SIZE
    mov dword [rdi + SG_COUNT], 0
    mov [rdi + SG_CAP], edx
    xor eax, eax
    mov [rsi], rax                      ; sentinel: nil links, empty list,
    mov [rsi + 8], rax                  ; black
    mov [rsi + 16], rax
    mov [rsi + 24], rax
    mov eax, SGN_SIZE                   ; node offset
    mov ecx, edx
.thread:
    lea r8d, [rax + SGN_SIZE]
    dec ecx
    jnz .link
    xor r8d, r8d                        ; last node ends the free list
.link:
    mov [rsi + rax + SGN_OLDER], r8d
    mov eax, r8d
    test ecx, ecx
    jnz .thread
    xor eax, eax
    ret
.bad:
    mov eax, SG_EINVAL
    ret

seq_gaps_count:
    mov eax, [rdi + SG_COUNT]
    ret

; rdi = hdr -> rax = address of the lowest node, 0 when empty
seq_gaps_first:
    mov eax, [rdi + SG_ROOT]
    test eax, eax
    jz .none
    mov rcx, [rdi + SG_NODES]
.min:
    mov edx, [rcx + rax + SGN_LEFT]
    test edx, edx
    jz .found
    mov eax, edx
    jmp .min
.found:
    add rax, rcx
.none:
    ret

; rdi = hdr, rsi = out (u32 start, end pairs), edx = max -> eax = written
seq_gaps_sack:
    mov r8, [rdi + SG_NODES]
    mov ecx, [r8 + SGN_OLDER]           ; most recent range
    xor eax, eax
.next:
    test ecx, ecx
    jz .done
    cmp eax, edx
    jae .done
    mov r9d, [r8 + rcx + SGN_START]
    mov [rsi + rax*8], r9d
    mov r9d, [r8 + rcx + SGN_END]
    mov [rsi + rax*8 + 4], r9d
    inc eax
    mov ecx, [r8 + rcx + SGN_OLDER]
    jmp .next
.done:
    ret

; rdi = hdr. The recency list holds exactly the stored nodes, so splicing it
; (head .. tail via the older links) onto the free list frees them all.
seq_gaps_clear:
    mov rcx, [rdi + SG_NODES]
    mov eax, [rcx + SGN_OLDER]          ; head
    test eax, eax
    jz .empty
    mov edx, [rcx + SGN_NEWER]          ; tail
    mov r8d, [rdi + SG_FREE]
    mov [rcx + rdx + SGN_OLDER], r8d
    mov [rdi + SG_FREE], eax
    mov dword [rcx + SGN_OLDER], 0
    mov dword [rcx + SGN_NEWER], 0
.empty:
    mov dword [rdi + SG_ROOT], 0
    mov dword [rdi + SG_COUNT], 0
    ret

; rdi = hdr, esi = base, edx = start, ecx = end -> eax SG_OK/SG_ENOMEM/SG_EINVAL
; Registers: r12 relative start then the absorbing node, r13 relative end,
; r14 base, r15 absolute start, ebp absolute end.
seq_gaps_insert:
    mov eax, ecx
    sub eax, edx                        ; length
    jz .invalid
    js .invalid                         ; length >= 2^31
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r12d, edx
    sub r12d, esi
    movsxd r12, r12d                    ; signed start offset
    lea r13, [r12 + rax]                ; signed end offset
    test r13, r13
    jle .ok                             ; wholly below base: already delivered
    cmp r13, 0x7FFFFFFF
    jg .invalid_pop
    mov r15d, edx
    test r12, r12
    jns .clipped
    xor r12d, r12d                      ; clip to base
    mov r15d, esi
.clipped:
    mov ebp, ecx
    mov r14d, esi
    mov rbx, [rdi + SG_NODES]

    ; descent: r8 = predecessor (start <= s), r9 = successor, r10 = parent
    xor r8d, r8d
    xor r9d, r9d
    xor r10d, r10d
    mov eax, [rdi + SG_ROOT]
.descend:
    test eax, eax
    jz .placed
    mov r10d, eax
    mov ecx, [rbx + rax + SGN_START]
    sub ecx, r14d
    cmp ecx, r12d
    ja .go_left
    mov r8d, eax
    mov eax, [rbx + rax + SGN_RIGHT]
    jmp .descend
.go_left:
    mov r9d, eax
    mov eax, [rbx + rax + SGN_LEFT]
    jmp .descend

.placed:
    test r8d, r8d
    jz .try_successor
    mov eax, [rbx + r8 + SGN_END]
    sub eax, r14d
    cmp eax, r12d
    jb .try_successor
    mov r12d, r8d                       ; predecessor reaches s
    jmp .merge
.try_successor:
    test r9d, r9d
    jz .new_node
    mov eax, [rbx + r9 + SGN_START]
    sub eax, r14d
    cmp eax, r13d
    ja .new_node
    mov [rbx + r9 + SGN_START], r15d    ; successor starts at or below e
    mov r12d, r9d

.merge:
    mov eax, [rbx + r12 + SGN_END]
    sub eax, r14d
    cmp eax, r13d
    jae .absorb
    mov [rbx + r12 + SGN_END], ebp
.absorb:
    mov esi, r12d
    call sg_successor
    test eax, eax
    jz .absorbed
    mov ecx, [rbx + rax + SGN_START]
    sub ecx, r14d
    mov edx, [rbx + r12 + SGN_END]
    sub edx, r14d
    cmp ecx, edx
    ja .absorbed                        ; next range starts past our end
    mov ecx, [rbx + rax + SGN_END]
    sub ecx, r14d
    cmp ecx, edx
    jbe .drop
    mov ecx, [rbx + rax + SGN_END]
    mov [rbx + r12 + SGN_END], ecx
.drop:
    mov r8d, eax
    call sg_delete
    jmp .absorb
.absorbed:
    mov eax, [rbx + r12 + SGN_NEWER]    ; unlink from the recency list
    mov ecx, [rbx + r12 + SGN_OLDER]
    mov [rbx + rax + SGN_OLDER], ecx
    mov [rbx + rcx + SGN_NEWER], eax
    jmp .touch

.new_node:
    mov eax, [rdi + SG_FREE]
    test eax, eax
    jz .nomem
    mov ecx, [rbx + rax + SGN_OLDER]
    mov [rdi + SG_FREE], ecx
    mov dword [rbx + rax + SGN_LEFT], 0
    mov dword [rbx + rax + SGN_RIGHT], 0
    mov [rbx + rax + SGN_PARENT], r10d
    mov [rbx + rax + SGN_START], r15d
    mov [rbx + rax + SGN_END], ebp
    mov byte [rbx + rax + SGN_COLOR], SG_RED
    test r10d, r10d
    jnz .child
    mov [rdi + SG_ROOT], eax
    jmp .linked
.child:
    mov ecx, [rbx + r10 + SGN_START]
    sub ecx, r14d
    cmp r12d, ecx
    jb .left_child
    mov [rbx + r10 + SGN_RIGHT], eax
    jmp .linked
.left_child:
    mov [rbx + r10 + SGN_LEFT], eax
.linked:
    inc dword [rdi + SG_COUNT]
    mov r12d, eax
    mov r8d, eax
    call sg_insert_fixup

.touch:                                 ; r12 becomes the most recent range
    mov eax, [rbx + SGN_OLDER]
    mov dword [rbx + r12 + SGN_NEWER], 0
    mov [rbx + r12 + SGN_OLDER], eax
    mov [rbx + rax + SGN_NEWER], r12d   ; empty list: sentinel tail = r12
    mov [rbx + SGN_OLDER], r12d
.ok:
    xor eax, eax
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.nomem:
    mov eax, SG_ENOMEM
    jmp .out
.invalid_pop:
    mov eax, SG_EINVAL
    jmp .out
.invalid:
    mov eax, SG_EINVAL
    ret

; rdi = hdr, esi = seq
seq_gaps_remove_below:
    push rbx
    push r12
    mov rbx, [rdi + SG_NODES]
    mov r12d, esi
.lowest:
    mov eax, [rdi + SG_ROOT]
    test eax, eax
    jz .done
.min:
    mov ecx, [rbx + rax + SGN_LEFT]
    test ecx, ecx
    jz .check
    mov eax, ecx
    jmp .min
.check:
    mov ecx, [rbx + rax + SGN_END]
    sub ecx, r12d
    test ecx, ecx
    jg .straddle                        ; end - seq > 0 (serial)
    mov r8d, eax
    call sg_delete
    jmp .lowest
.straddle:
    mov ecx, [rbx + rax + SGN_START]
    sub ecx, r12d
    jns .done                           ; start - seq >= 0 (serial)
    mov [rbx + rax + SGN_START], r12d
.done:
    pop r12
    pop rbx
    ret

; esi = node -> eax = in-order successor, 0 when none. Clobbers ecx, esi.
sg_successor:
    mov eax, [rbx + rsi + SGN_RIGHT]
    test eax, eax
    jz .up
.min:
    mov ecx, [rbx + rax + SGN_LEFT]
    test ecx, ecx
    jz .ret
    mov eax, ecx
    jmp .min
.up:
    mov eax, [rbx + rsi + SGN_PARENT]
.climb:
    test eax, eax
    jz .ret
    cmp [rbx + rax + SGN_RIGHT], esi
    jne .ret
    mov esi, eax
    mov eax, [rbx + rax + SGN_PARENT]
    jmp .climb
.ret:
    ret

; CLRS LEFT-ROTATE / RIGHT-ROTATE: esi = x. Clobbers eax, ecx, edx.
macro sg_rotate name, A, B
{
name:
    mov eax, [rbx + rsi + B]            ; y = x.B
    mov ecx, [rbx + rax + A]
    mov [rbx + rsi + B], ecx            ; x.B = y.A
    test ecx, ecx
    jz ..#name#_inner
    mov [rbx + rcx + SGN_PARENT], esi
..#name#_inner:
    mov edx, [rbx + rsi + SGN_PARENT]
    mov [rbx + rax + SGN_PARENT], edx   ; y.p = x.p
    test edx, edx
    jnz ..#name#_child
    mov [rdi + SG_ROOT], eax
    jmp ..#name#_link
..#name#_child:
    cmp [rbx + rdx + A], esi
    jne ..#name#_other
    mov [rbx + rdx + A], eax
    jmp ..#name#_link
..#name#_other:
    mov [rbx + rdx + B], eax
..#name#_link:
    mov [rbx + rax + A], esi            ; y.A = x
    mov [rbx + rsi + SGN_PARENT], eax   ; x.p = y
    ret
}
sg_rotate sg_rotate_left, SGN_LEFT, SGN_RIGHT
sg_rotate sg_rotate_right, SGN_RIGHT, SGN_LEFT

; One mirror half of RB-INSERT-FIXUP: r8 = z, r9 = z.p (red, the A child of
; r10 = z.p.p). Loops back to sg_insert_fixup.loop.
macro sg_insert_half A, B, rotA, rotB, tag
{
    mov r11d, [rbx + r10 + B]           ; uncle
    cmp byte [rbx + r11 + SGN_COLOR], SG_RED
    jne ..#tag#_rotate
    mov byte [rbx + r9 + SGN_COLOR], SG_BLACK   ; case 1: recolour, move up
    mov byte [rbx + r11 + SGN_COLOR], SG_BLACK
    mov byte [rbx + r10 + SGN_COLOR], SG_RED
    mov r8d, r10d
    jmp sg_insert_fixup.loop
..#tag#_rotate:
    cmp [rbx + r9 + B], r8d
    jne ..#tag#_outer
    mov r8d, r9d                        ; case 2: rotate z.p
    mov esi, r9d
    call rotA
    mov r9d, [rbx + r8 + SGN_PARENT]
..#tag#_outer:
    mov byte [rbx + r9 + SGN_COLOR], SG_BLACK   ; case 3
    mov byte [rbx + r10 + SGN_COLOR], SG_RED
    mov esi, r10d
    call rotB
    jmp sg_insert_fixup.loop
}

; CLRS RB-INSERT-FIXUP: r8 = new red node. Clobbers eax, ecx, edx, esi, r8-r11.
sg_insert_fixup:
.loop:
    mov r9d, [rbx + r8 + SGN_PARENT]
    cmp byte [rbx + r9 + SGN_COLOR], SG_RED
    jne .done                           ; nil parent is black
    mov r10d, [rbx + r9 + SGN_PARENT]
    cmp [rbx + r10 + SGN_LEFT], r9d
    jne .mirror
    sg_insert_half SGN_LEFT, SGN_RIGHT, sg_rotate_left, sg_rotate_right, sg_ins_l
.mirror:
    sg_insert_half SGN_RIGHT, SGN_LEFT, sg_rotate_right, sg_rotate_left, sg_ins_r
.done:
    mov eax, [rdi + SG_ROOT]
    mov byte [rbx + rax + SGN_COLOR], SG_BLACK
    ret

; CLRS RB-TRANSPLANT: replace subtree u = esi by v = edx (v may be nil, whose
; parent is then set as RB-DELETE-FIXUP requires). Clobbers eax.
sg_transplant:
    mov eax, [rbx + rsi + SGN_PARENT]
    test eax, eax
    jnz .child
    mov [rdi + SG_ROOT], edx
    jmp .set
.child:
    cmp [rbx + rax + SGN_LEFT], esi
    jne .right
    mov [rbx + rax + SGN_LEFT], edx
    jmp .set
.right:
    mov [rbx + rax + SGN_RIGHT], edx
.set:
    mov [rbx + rdx + SGN_PARENT], eax
    ret

; CLRS RB-DELETE of r8 = z, then unlink z from the recency list and push it on
; the free list. Clobbers eax, ecx, edx, esi, r9-r11; keeps r8.
sg_delete:
    mov r9d, r8d                        ; y = z
    movzx r11d, byte [rbx + r8 + SGN_COLOR]
    mov ecx, [rbx + r8 + SGN_LEFT]
    mov r10d, [rbx + r8 + SGN_RIGHT]
    test ecx, ecx
    jnz .has_left
    mov esi, r8d                        ; x = z.right
    mov edx, r10d
    call sg_transplant
    jmp .fixup
.has_left:
    test r10d, r10d
    jnz .two_children
    mov r10d, ecx                       ; x = z.left
    mov esi, r8d
    mov edx, ecx
    call sg_transplant
    jmp .fixup
.two_children:
    mov r9d, r10d                       ; y = minimum(z.right)
.min:
    mov eax, [rbx + r9 + SGN_LEFT]
    test eax, eax
    jz .min_done
    mov r9d, eax
    jmp .min
.min_done:
    movzx r11d, byte [rbx + r9 + SGN_COLOR]
    mov r10d, [rbx + r9 + SGN_RIGHT]    ; x = y.right
    cmp [rbx + r9 + SGN_PARENT], r8d
    jne .far
    mov [rbx + r10 + SGN_PARENT], r9d   ; x.p = y (x may be nil)
    jmp .splice
.far:
    mov esi, r9d
    mov edx, r10d
    call sg_transplant                  ; transplant(y, y.right)
    mov eax, [rbx + r8 + SGN_RIGHT]
    mov [rbx + r9 + SGN_RIGHT], eax
    mov [rbx + rax + SGN_PARENT], r9d
.splice:
    mov esi, r8d
    mov edx, r9d
    call sg_transplant                  ; transplant(z, y)
    mov eax, [rbx + r8 + SGN_LEFT]
    mov [rbx + r9 + SGN_LEFT], eax
    mov [rbx + rax + SGN_PARENT], r9d
    mov al, [rbx + r8 + SGN_COLOR]
    mov [rbx + r9 + SGN_COLOR], al
.fixup:
    cmp r11d, SG_BLACK
    jne .release
    call sg_delete_fixup
.release:
    mov eax, [rbx + r8 + SGN_NEWER]
    mov ecx, [rbx + r8 + SGN_OLDER]
    mov [rbx + rax + SGN_OLDER], ecx
    mov [rbx + rcx + SGN_NEWER], eax
    mov eax, [rdi + SG_FREE]
    mov [rbx + r8 + SGN_OLDER], eax
    mov [rdi + SG_FREE], r8d
    dec dword [rdi + SG_COUNT]
    ret

; One mirror half of RB-DELETE-FIXUP: r10 = x, the A child of r11 = x.p;
; r9 = sibling w (non-nil: x's side lost one black). Loops back to
; sg_delete_fixup.loop.
macro sg_delete_half A, B, rotA, rotB, tag
{
    mov r9d, [rbx + r11 + B]            ; w
    cmp byte [rbx + r9 + SGN_COLOR], SG_RED
    jne ..#tag#_black_sibling
    mov byte [rbx + r9 + SGN_COLOR], SG_BLACK   ; case 1
    mov byte [rbx + r11 + SGN_COLOR], SG_RED
    mov esi, r11d
    call rotA
    mov r9d, [rbx + r11 + B]
..#tag#_black_sibling:
    mov eax, [rbx + r9 + A]
    mov ecx, [rbx + r9 + B]
    cmp byte [rbx + rcx + SGN_COLOR], SG_BLACK
    jne ..#tag#_far_red
    cmp byte [rbx + rax + SGN_COLOR], SG_BLACK
    jne ..#tag#_near_red
    mov byte [rbx + r9 + SGN_COLOR], SG_RED     ; case 2: move up
    mov r10d, r11d
    jmp sg_delete_fixup.loop
..#tag#_near_red:
    mov byte [rbx + rax + SGN_COLOR], SG_BLACK  ; case 3
    mov byte [rbx + r9 + SGN_COLOR], SG_RED
    mov esi, r9d
    call rotB
    mov r9d, [rbx + r11 + B]
..#tag#_far_red:
    mov al, [rbx + r11 + SGN_COLOR]             ; case 4
    mov [rbx + r9 + SGN_COLOR], al
    mov byte [rbx + r11 + SGN_COLOR], SG_BLACK
    mov ecx, [rbx + r9 + B]
    mov byte [rbx + rcx + SGN_COLOR], SG_BLACK
    mov esi, r11d
    call rotA
    mov r10d, [rdi + SG_ROOT]
    jmp sg_delete_fixup.loop
}

; CLRS RB-DELETE-FIXUP: r10 = x (may be nil, with the sentinel's parent set).
; Clobbers eax, ecx, edx, esi, r9-r11.
sg_delete_fixup:
.loop:
    cmp r10d, [rdi + SG_ROOT]
    je .done
    cmp byte [rbx + r10 + SGN_COLOR], SG_BLACK
    jne .done
    mov r11d, [rbx + r10 + SGN_PARENT]
    cmp [rbx + r11 + SGN_LEFT], r10d
    jne .mirror
    sg_delete_half SGN_LEFT, SGN_RIGHT, sg_rotate_left, sg_rotate_right, sg_del_l
.mirror:
    sg_delete_half SGN_RIGHT, SGN_LEFT, sg_rotate_right, sg_rotate_left, sg_del_r
.done:
    mov byte [rbx + r10 + SGN_COLOR], SG_BLACK
    ret

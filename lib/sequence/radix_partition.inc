; radix_partition.inc - one-pass parallel radix partitioning of u64 keys,
; shared by hash_join_u64 and partitioned_aggregate_u64.
;
; Method.  Radix clustering (Manegold, Boncz and Kersten, "What happens
; during a join?  Dissecting CPU and memory optimization effects", VLDB
; 2000) splits the input by hash bits into partitions small enough that a
; partition's hash table stays cache resident.  Its parallel form follows
; Balkesen, Teubner, Alonso and Ozsu, "Main-memory hash joins on multi-core
; CPUs: tuning to the underlying hardware", ICDE 2013: every part builds a
; histogram of its contiguous input block, a prefix sum in (partition, part)
; order gives every part a disjoint output range inside every partition,
; every part scatters its block, then partitions are processed as
; independent tasks.  Because blocks are contiguous and ascending and the
; prefix order is (partition, part), each partition holds its records in
; original input order whatever the number of parts: the partitioned arrays
; depend only on the input.
;
; Partition of a key: the top `bits` bits of its splitmix64 finalizer hash
; (Steele, Lea and Flood, "Fast splittable pseudorandom number generators",
; OOPSLA 2014).  The low hash bits stay free for the per-partition table, so
; partitioning does not cluster the table slots.  bits is
; clamp(ceil(log2 n) - RP_TARGET_SHIFT, RP_BITS_MIN, RP_BITS_MAX) for the
; table-side count n: about 2^12 records per partition on uniform keys, and
; a fan-out of at most 2^10 so one scatter pass writes to at most 1024
; streams (Balkesen et al. limit single-pass fan-out by TLB reach).  bits
; depends only on n, never on the part count, so every split produces the
; same partitions.
;
; Input blocks: rp_blocks gives min(parts, max(1, n >> RP_BLOCK_SHIFT))
; blocks, block t covering [t*n/T, (t+1)*n/T).
;
; RP_PROCS instantiates the shared local procedures in the including object:
;   rp_bits(rdi = n) -> eax bits                       clobbers rcx
;   rp_blocks(rdi = n, esi = parts) -> eax blocks      clobbers rcx
;   rp_block(rdi = n, esi = t, edx = T) -> rax lo, rdx hi
;                                                      clobbers rcx, r8, r9
;   rp_count(rdi = keys, rsi = lo, rdx = hi, r8 = row u64[P], ecx = 64-bits,
;            r9d = P)                                  clobbers rax, rdx,
;       zeroes row and counts keys[lo..hi) per partition    rsi, r10, r11
;   rp_prefix(rdi = hist u64[T][P], rsi = starts u64[P+1], edx = P, ecx = T)
;       starts[p] = records in partitions < p; hist[t][p] becomes part t's
;       first slot in partition p, (partition, part) order.
;                                                      clobbers rax, r8-r11
;   rp_ranges(rdi = A u64[P+1], rsi = B u64[P+1], rdx = R u64[T+1],
;             ecx = P, r8d = T)
;       A and B are nondecreasing prefix sums; with W(p) = A[p] + B[p]
;       (saturating) partition p belongs to part
;       min(T - 1, floor(W(p) * T / W(P))), so part t owns the contiguous
;       partitions [R[t], R[t+1]) and parts get about equal weight.
;                                                      clobbers rax, rcx,
;                                                      rdx, r9-r11

RP_BITS_MIN     = 4
RP_BITS_MAX     = 10
RP_TARGET_SHIFT = 12
RP_BLOCK_SHIFT  = 11

; rax = splitmix64 finalizer(key).  Clobbers rdx only.
macro RP_HASH key {
    mov rax, key
    mov rdx, rax
    shr rdx, 30
    xor rax, rdx
    mov rdx, 0xbf58476d1ce4e5b9
    imul rax, rdx
    mov rdx, rax
    shr rdx, 27
    xor rax, rdx
    mov rdx, 0x94d049bb133111eb
    imul rax, rdx
    mov rdx, rax
    shr rdx, 31
    xor rax, rdx
}

; dst = smallest power of two >= src for 1 <= src <= 2^63 (registers):
; floor(log2(2*src - 1)) = ceil(log2 src).  Clobbers rcx.
macro RP_NP2 dst, src {
    lea rcx, [src * 2 - 1]
    bsr rcx, rcx
    mov dst, 1
    shl dst, cl
}

macro RP_PROCS {
rp_bits:
    mov eax, RP_BITS_MIN
    cmp rdi, 2
    jb .done
    lea rcx, [rdi - 1]
    bsr rcx, rcx
    inc ecx
    sub ecx, RP_TARGET_SHIFT
    cmp ecx, eax
    jle .done
    mov eax, ecx
    cmp eax, RP_BITS_MAX
    jbe .done
    mov eax, RP_BITS_MAX
.done:
    ret

rp_blocks:
    mov rax, rdi
    shr rax, RP_BLOCK_SHIFT
    jnz .some
    mov eax, 1
.some:
    mov ecx, esi
    cmp rax, rcx
    jbe .done
    mov eax, esi
.done:
    ret

rp_block:
    mov ecx, edx
    mov r8, rdi
    mov eax, esi
    mul r8
    div rcx
    mov r9, rax
    lea eax, [esi + 1]
    mul r8
    div rcx
    mov rdx, rax
    mov rax, r9
    ret

rp_count:
    mov r10, rdx
    xor eax, eax
    mov r11d, r9d
.zero:
    test r11d, r11d
    jz .count
    dec r11d
    mov [r8 + r11 * 8], rax
    jmp .zero
.count:
    cmp rsi, r10
    jae .done
    RP_HASH [rdi + rsi * 8]
    shr rax, cl
    inc qword [r8 + rax * 8]
    inc rsi
    jmp .count
.done:
    ret

rp_prefix:
    xor eax, eax
    xor r8d, r8d
.col:
    cmp r8d, edx
    jae .end
    mov [rsi + r8 * 8], rax
    lea r9, [rdi + r8 * 8]
    mov r10d, ecx
.row:
    test r10d, r10d
    jz .col_next
    mov r11, [r9]
    mov [r9], rax
    add rax, r11
    lea r9, [r9 + rdx * 8]
    dec r10d
    jmp .row
.col_next:
    inc r8d
    jmp .col
.end:
    mov [rsi + r8 * 8], rax
    ret

rp_ranges:
    push rbx
    push r12
    push r13
    mov r12, rdx
    mov r13d, ecx
    mov r9, [rdi + r13 * 8]
    add r9, [rsi + r13 * 8]
    sbb r10, r10
    or r9, r10                      ; W(P), saturated
    xor r11d, r11d                  ; last part whose start is set
    mov qword [r12], 0
    xor ebx, ebx                    ; partition
.part:
    cmp ebx, r13d
    jae .tail
    xor eax, eax
    test r9, r9
    jz .advance
    mov rax, [rdi + rbx * 8]
    add rax, [rsi + rbx * 8]
    sbb rcx, rcx
    or rax, rcx                     ; W(p) <= W(P)
    mov ecx, r8d
    mul rcx
    div r9                          ; floor(W(p) * T / W(P)) <= T
    lea ecx, [r8d - 1]
    cmp rax, rcx
    jbe .advance
    mov eax, ecx
.advance:
    cmp r11, rax
    jae .next
    inc r11
    mov [r12 + r11 * 8], rbx
    jmp .advance
.next:
    inc ebx
    jmp .part
.tail:
    cmp r11d, r8d
    jae .done
    inc r11
    mov [r12 + r11 * 8], rbx
    jmp .tail
.done:
    pop r13
    pop r12
    pop rbx
    ret
}

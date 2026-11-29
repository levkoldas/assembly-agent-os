include 'suffix_array_u8.inc'

format ELF64

section '.text' executable

public sa_u8_build_plan
public sa_u8_build_part
public sa_u8_build_merge
public sa_u8_build
public sa_u8_lcp_plan
public sa_u8_lcp_part
public sa_u8_lcp_merge
public sa_u8_search

SA_EMPTY = 0xFFFFFFFF

; Phase kinds (SA_STEP).  See suffix_array_u8.inc for the algorithm.
SAS_BASE   = 0                      ; root below SA_SAIS_MIN: insertion sort
SAS_CLS    = 1                      ; text parts: L/S types
SAS_CNT    = 2                      ; text parts: histograms, LMS counts
SAS_CSUM   = 3                      ; symbol parts: bucket starts
SAS_LIST   = 4                      ; text parts: LMS list, SA cleared
SAS_SEEDG  = 5                      ; block parts: seed gather
SAS_SEEDP  = 6                      ; block parts: scatter
SAS_LG     = 7                      ; block parts: L-induction gather
SAS_LP     = 8
SAS_SG     = 9                      ; block parts: S-induction gather
SAS_SP     = 10
SAS_N0     = 11                     ; SA parts: count LMS suffixes
SAS_N1     = 12                     ; SA parts: compact LMS suffixes
SAS_N2     = 13                     ; list parts: mark new names
SAS_N3     = 14                     ; list parts: write names
SAS_N4     = 15                     ; text parts: reduced string
SAS_DIRECT = 16                     ; reduced parts: invert distinct names
SAS_BUILD_END = 17
SAS_PHI    = 17                     ; SA parts: Phi
SAS_PLCP   = 18                     ; text parts: PLCP over Phi
SAS_LCPOUT = 19                     ; SA parts: LCP
SAS_LCP_END = 20

; Part record: u64 text-part LMS offset, u64 per-phase scratch.
REC_LMS     = 0
REC_SCRATCH = 8

; Load symbol idx+d of a string of w-byte symbols (1: bytes, 4: u32).
macro SA_LDS w, dst, base, idx, d {
 if w = 1
  movzx dst, byte [base + idx + d]
 else
  mov dst, [base + idx*4 + d*4]
 end if
}

; ---------------------------------------------------------------------------
; Shared helpers.  rbx is the context in every helper.

; sa_split: rax = t, rcx = len, r8 = parts -> rax = t*len/parts; clobbers rdx.
sa_split:
 imul rax, rcx
 xor edx, edx
 div r8
 ret

; sa_range: r14 = part -> [r12, r13) = part of [SA_RLO, SA_RLO + SA_RLEN)
; split evenly into PT_PARTS.  Clobbers rax, rcx, rdx, r8.
sa_range:
 mov rcx, [rbx + SA_RLEN]
 mov r8d, [rbx + PT_PARTS]
 mov rax, r14
 call sa_split
 mov r12, rax
 lea rax, [r14 + 1]
 call sa_split
 mov r13, rax
 mov rax, [rbx + SA_RLO]
 add r12, rax
 add r13, rax
 ret

; sa_rec: rax = part -> rax = its record.
sa_rec:
 shl rax, 4
 add rax, [rbx + PT_SHARED]
 add rax, [rbx + SA_OFF_REC]
 ret

; sa_tparts: rax = items -> eax = min(SA_P, max(1, ceil(items / SA_PART_MIN))).
; Clobbers rcx.
sa_tparts:
 add rax, SA_PART_MIN - 1
 shr rax, SA_PART_SHIFT
 jnz .some
 mov eax, 1
.some:
 mov ecx, [rbx + SA_P]
 cmp rax, rcx
 jbe .ok
 mov rax, rcx
.ok:
 ret

; sa_prefix: rdi = first record field, ecx = records -> rax = total; the
; field becomes the exclusive prefix sum.  Clobbers rdx, rdi, ecx.
sa_prefix:
 xor eax, eax
 test ecx, ecx
 jz .done
.loop:
 mov rdx, [rdi]
 mov [rdi], rax
 add rax, rdx
 add rdi, 16
 dec ecx
 jnz .loop
.done:
 ret

; sa_sym: rcx = index -> eax = symbol of the level string.  Clobbers rsi.
sa_sym:
 mov rsi, [rbx + SA_CS]
 cmp dword [rbx + SA_CBYTE], 0
 je .dword
 movzx eax, byte [rsi + rcx]
 ret
.dword:
 mov eax, [rsi + rcx*4]
 ret

; sa_phase: eax = step, rcx = range start, rdx = range length, r8d = parts.
; Starts the next phase and returns eax = PARTS_MORE.
sa_phase:
 mov [rbx + SA_RLO], rcx
 mov [rbx + SA_RLEN], rdx
 mov [rbx + PT_PARTS], r8d
sa_same_phase:                      ; eax = step, same range and parts
 mov [rbx + SA_STEP], eax
 inc dword [rbx + PT_PHASE]
 mov eax, PARTS_MORE
 ret

; sa_block_phase: eax = step over the block [SA_B0, SA_B1).
sa_block_phase:
 push rax
 mov rax, [rbx + SA_B1]
 sub rax, [rbx + SA_B0]
 call sa_tparts
 mov r8d, eax
 pop rax
 mov rcx, [rbx + SA_B0]
 mov rdx, [rbx + SA_B1]
 sub rdx, rcx
 jmp sa_phase

; sa_enter_level: loads level SA_LV's string, length, alphabet, suffix
; array and text parts.  Level 0 is the text; level j > 0 is the reduced
; string at its parent's arena offset with its suffix array right after.
; Reduced levels keep histograms in SA_SA after k+1 bucket starts, so their
; counting parts are capped at (n - k - 1) / k; since k < m <= n/2 the cap
; is at least 1.
sa_enter_level:
 mov eax, [rbx + SA_LV]
 mov rdx, rax
 shl rdx, 4
 lea rdx, [rbx + SA_STACK + rdx]
 mov ecx, [rdx]
 mov [rbx + SA_CM], rcx
 mov r8d, [rdx + 4]
 mov [rbx + SA_CK], r8
 test eax, eax
 jnz .reduced
 mov rax, [rbx + SA_DATA]
 mov [rbx + SA_CS], rax
 mov rax, [rbx + SA_SA]
 mov [rbx + SA_CSA], rax
 mov dword [rbx + SA_CBYTE], 1
 mov rax, rcx
 call sa_tparts
 mov [rbx + SA_PCNT], eax
 ret
.reduced:
 mov rax, [rdx - 16 + 8]
 add rax, [rbx + PT_SHARED]
 add rax, [rbx + SA_OFF_ARENA]
 mov [rbx + SA_CS], rax
 lea rax, [rax + rcx*4]
 mov [rbx + SA_CSA], rax
 mov dword [rbx + SA_CBYTE], 0
 mov rax, [rbx + SA_N]
 sub rax, r8
 dec rax
 xor edx, edx
 div r8
 push rax
 mov rax, rcx
 call sa_tparts
 pop rcx
 cmp rax, rcx
 jbe .cap
 mov rax, rcx
.cap:
 mov [rbx + SA_PCNT], eax
 ret

; sa_bind_level: bucket tables and histograms of the current level.
sa_bind_level:
 cmp dword [rbx + SA_LV], 0
 jne .reduced
 mov rax, [rbx + PT_SHARED]
 add rax, [rbx + SA_OFF_TAB0]
 mov [rbx + SA_START], rax
 add rax, 257 * 4
 mov [rbx + SA_PTR], rax
 mov rax, [rbx + PT_SHARED]
 add rax, [rbx + SA_OFF_HIST0]
 mov [rbx + SA_HIST], rax
 ret
.reduced:
 mov rax, [rbx + SA_SA]
 mov [rbx + SA_START], rax
 mov rcx, [rbx + SA_CK]
 lea rax, [rax + rcx*4 + 4]
 mov [rbx + SA_PTR], rax
 mov [rbx + SA_HIST], rax
 ret

; sa_ptr_starts / sa_ptr_ends: bucket pointers = bucket starts / ends.
sa_ptr_starts:
 mov rsi, [rbx + SA_START]
 jmp sa_ptr_copy
sa_ptr_ends:
 mov rsi, [rbx + SA_START]
 add rsi, 4
sa_ptr_copy:
 mov rdi, [rbx + SA_PTR]
 mov rcx, [rbx + SA_CK]
 rep movsd
 ret

; ---------------------------------------------------------------------------
; Build parts.  Every part routine gets rbx = context, [r12, r13) = its
; range and r14 = part index; it may clobber every other register.

; L/S types of the text block [a, b).  The trailing run of symbols equal to
; S[b] is left to the merge and its start k recorded (k = b without a run).
; The last block ends at the implicit sentinel, so its last position is L.
macro SA_PART_CLS name, w {
name:
 mov rsi, [rbx + SA_CS]
 mov rdi, [rbx + PT_SHARED]
 mov r8, [rbx + SA_CM]
 mov r10, r13
 cmp r12, r13
 jae .store
 lea rcx, [r13 - 1]
 xor r9d, r9d
 cmp r13, r8
 jne .run
 mov byte [rdi + rcx], 0
 jmp .next
.run:
 SA_LDS w, eax, rsi, rcx, 0
 SA_LDS w, edx, rsi, rcx, 1
 cmp eax, edx
 jne .run_end
 cmp rcx, r12
 je .all_run
 dec rcx
 jmp .run
.all_run:
 mov r10, r12
 jmp .store
.run_end:
 lea r10, [rcx + 1]
.loop:
 xor r11d, r11d
 SA_LDS w, eax, rsi, rcx, 0
 SA_LDS w, edx, rsi, rcx, 1
 cmp eax, edx
 setb r11b
 cmovne r9d, r11d
 mov [rdi + rcx], r9b
.next:
 cmp rcx, r12
 je .store
 dec rcx
 jmp .loop
.store:
 mov rax, r14
 call sa_rec
 mov [rax + REC_SCRATCH], r10
 ret
}

; Symbol histogram of the text block into this part's k-entry row and the
; number of LMS positions in the block.
macro SA_PART_CNT name, w {
name:
 mov rsi, [rbx + SA_CS]
 mov r15, [rbx + PT_SHARED]
 mov r9, [rbx + SA_CK]
 mov rdi, r9
 imul rdi, r14
 shl rdi, 2
 add rdi, [rbx + SA_HIST]
 mov rbp, rdi
 mov rcx, r9
 xor eax, eax
 rep stosd
 mov rcx, r12
 cmp rcx, r13
 jae .lms
.hist:
 SA_LDS w, eax, rsi, rcx, 0
 inc dword [rbp + rax*4]
 inc rcx
 cmp rcx, r13
 jb .hist
.lms:
 xor r10d, r10d
 mov rcx, r12
 test rcx, rcx
 jnz .lms_go
 inc rcx
.lms_go:
 cmp rcx, r13
 jae .store
.lms_loop:
 mov al, [r15 + rcx - 1]
 cmp al, [r15 + rcx]
 adc r10, 0
 inc rcx
 cmp rcx, r13
 jb .lms_loop
.store:
 mov rax, r14
 call sa_rec
 mov [rax + REC_LMS], r10
 ret
}

; Seed gather over list items [lo, hi): pass 1 seeds the text-order LMS list
; in SA_CHSA; pass 2 maps the reduced suffix array in SA_CHSA through the
; text-order LMS list in SA_CHSTR.  Entry = {bucket symbol, suffix}.
macro SA_PART_SEEDG name, w {
name:
 mov rsi, [rbx + SA_CS]
 mov r8, [rbx + SA_CHSA]
 mov r9, [rbx + SA_CHSTR]
 mov rdi, [rbx + PT_SHARED]
 add rdi, [rbx + SA_OFF_CACHE]
 mov rax, [rbx + SA_B0]
 shl rax, 3
 sub rdi, rax
 mov rcx, r12
 cmp rcx, r13
 jae .done
 cmp dword [rbx + SA_PASS], 1
 jne .final
.first:
 mov edx, [r8 + rcx*4]
 SA_LDS w, eax, rsi, rdx, 0
 mov [rdi + rcx*8], eax
 mov [rdi + rcx*8 + 4], edx
 inc rcx
 cmp rcx, r13
 jb .first
 ret
.final:
 mov edx, [r8 + rcx*4]
 mov edx, [r9 + rdx*4]
 SA_LDS w, eax, rsi, rdx, 0
 mov [rdi + rcx*8], eax
 mov [rdi + rcx*8 + 4], edx
 inc rcx
 cmp rcx, r13
 jb .final
.done:
 ret
}

; Induction gather over SA slots [lo, hi): slot v > 0 whose predecessor
; v-1 has type tv yields {S[v-1], v-1}, any other slot the empty marker.
macro SA_PART_GATHER name, w, tv {
name:
 mov rsi, [rbx + SA_CS]
 mov r8, [rbx + PT_SHARED]
 mov rdi, r8
 add rdi, [rbx + SA_OFF_CACHE]
 mov rax, [rbx + SA_B0]
 shl rax, 3
 sub rdi, rax
 mov r9, [rbx + SA_CSA]
 mov rcx, r12
 cmp rcx, r13
 jae .done
.loop:
 mov edx, [r9 + rcx*4]
 dec edx
 cmp edx, SA_EMPTY - 1
 jae .none
 cmp byte [r8 + rdx], tv
 jne .none
 SA_LDS w, eax, rsi, rdx, 0
 mov [rdi + rcx*8], eax
 mov [rdi + rcx*8 + 4], edx
 inc rcx
 cmp rcx, r13
 jb .loop
 ret
.none:
 mov dword [rdi + rcx*8], SA_EMPTY
 inc rcx
 cmp rcx, r13
 jb .loop
.done:
 ret
}

SA_PART_CLS sa_p_cls1, 1
SA_PART_CLS sa_p_cls4, 4
SA_PART_CNT sa_p_cnt1, 1
SA_PART_CNT sa_p_cnt4, 4
SA_PART_SEEDG sa_p_seedg1, 1
SA_PART_SEEDG sa_p_seedg4, 4
SA_PART_GATHER sa_p_lg1, 1, 0
SA_PART_GATHER sa_p_lg4, 4, 0
SA_PART_GATHER sa_p_sg1, 1, 1
SA_PART_GATHER sa_p_sg4, 4, 1

; Symbol range [c0, c1): column sums of the part histograms as a local
; exclusive prefix in the bucket starts; the range total goes to the record.
sa_p_csum:
 mov rsi, [rbx + SA_HIST]
 mov rdi, [rbx + SA_START]
 mov r8, [rbx + SA_CK]
 shl r8, 2
 mov r9d, [rbx + SA_PCNT]
 xor r10d, r10d
 mov rcx, r12
.sym:
 cmp rcx, r13
 jae .store
 lea rdx, [rsi + rcx*4]
 xor eax, eax
 mov r11, r9
.part:
 add eax, [rdx]
 add rdx, r8
 dec r11
 jnz .part
 mov [rdi + rcx*4], r10d
 add r10d, eax
 inc rcx
 jmp .sym
.store:
 mov rax, r14
 call sa_rec
 mov [rax + REC_SCRATCH], r10
 ret

; Text block [a, b): add the symbol range's offset to its bucket starts
; (zero when the starts are already final), clear SA[a, b) and write the
; block's LMS positions at its LMS offset of SA_LIST.
sa_p_list:
 mov rax, r14
 call sa_rec
 mov r15, rax
 mov rcx, [rbx + SA_CK]
 mov r8d, [rbx + SA_PCNT]
 mov rax, r14
 call sa_split
 mov rsi, rax
 lea rax, [r14 + 1]
 call sa_split
 mov rdi, rax
 mov rdx, [r15 + REC_SCRATCH]
 mov r9, [rbx + SA_START]
.fix:
 cmp rsi, rdi
 jae .fill
 add [r9 + rsi*4], edx
 inc rsi
 jmp .fix
.fill:
 mov rdi, [rbx + SA_CSA]
 lea rdi, [rdi + r12*4]
 mov rcx, r13
 sub rcx, r12
 mov eax, SA_EMPTY
 rep stosd
 mov rdi, [rbx + SA_LIST]
 mov rax, [r15 + REC_LMS]
 lea rdi, [rdi + rax*4]
 mov rsi, [rbx + PT_SHARED]
 mov rcx, r12
 test rcx, rcx
 jnz .go
 inc rcx
.go:
 cmp rcx, r13
 jae .done
.lms:
 mov al, [rsi + rcx - 1]
 cmp al, [rsi + rcx]
 jae .next
 mov [rdi], ecx
 add rdi, 4
.next:
 inc rcx
 cmp rcx, r13
 jb .lms
.done:
 ret

; Cache items [lo, hi) of the block: SA[slot] = suffix.
sa_p_scatter:
 mov rdi, [rbx + PT_SHARED]
 add rdi, [rbx + SA_OFF_CACHE]
 mov rax, [rbx + SA_B0]
 shl rax, 3
 sub rdi, rax
 mov rsi, [rbx + SA_CSA]
 mov rcx, r12
 cmp rcx, r13
 jae .done
.loop:
 mov eax, [rdi + rcx*8]
 cmp eax, SA_EMPTY
 je .next
 mov edx, [rdi + rcx*8 + 4]
 mov [rsi + rax*4], edx
.next:
 inc rcx
 cmp rcx, r13
 jb .loop
.done:
 ret

; SA slots [lo, hi) after the first induction: count LMS suffixes.
sa_p_n0:
 mov r9, [rbx + SA_CSA]
 mov r8, [rbx + PT_SHARED]
 xor r10d, r10d
 mov rcx, r12
 cmp rcx, r13
 jae .store
.loop:
 mov edx, [r9 + rcx*4]
 test edx, edx
 jz .next
 mov al, [r8 + rdx - 1]
 cmp al, [r8 + rdx]
 adc r10, 0
.next:
 inc rcx
 cmp rcx, r13
 jb .loop
.store:
 mov rax, r14
 call sa_rec
 mov [rax + REC_SCRATCH], r10
 ret

; Same slots: write the LMS suffixes in SA order at the part's offset of
; the list in SA_CHSA.
sa_p_n1:
 mov rax, r14
 call sa_rec
 mov rdi, [rax + REC_SCRATCH]
 shl rdi, 2
 add rdi, [rbx + SA_CHSA]
 mov r9, [rbx + SA_CSA]
 mov r8, [rbx + PT_SHARED]
 mov rcx, r12
 cmp rcx, r13
 jae .done
.loop:
 mov edx, [r9 + rcx*4]
 test edx, edx
 jz .next
 mov al, [r8 + rdx - 1]
 cmp al, [r8 + rdx]
 jae .next
 mov [rdi], edx
 add rdi, 4
.next:
 inc rcx
 cmp rcx, r13
 jb .loop
.done:
 ret

; List items [lo, hi): SA[p] = 1 when the LMS substring at p differs from
; its predecessor in the list (always for item 0), else 0; count the ones.
; SA is free here: the list holds everything the first induction produced.
sa_p_n2:
 push r14
 xor r14d, r14d
 mov rbp, [rbx + SA_CHSA]
 mov r15, [rbx + SA_CSA]
 cmp r12, r13
 jae .store
.loop:
 mov r9d, [rbp + r12*4]
 mov eax, 1
 test r12, r12
 jz .mark
 mov r8d, [rbp + r12*4 - 4]
 mov rdi, [rbx + SA_CS]
 mov rsi, [rbx + SA_CM]
 mov edx, [rbx + SA_CBYTE]
 mov rcx, [rbx + PT_SHARED]
 call sa_lms_equal
 xor eax, 1
.mark:
 mov [r15 + r9*4], eax
 add r14, rax
 inc r12
 cmp r12, r13
 jb .loop
.store:
 mov rcx, r14
 pop rax
 call sa_rec
 mov [rax + REC_SCRATCH], rcx
 ret

; Same items: SA[p] = name, the running mark count from the part's offset
; minus one.
sa_p_n3:
 mov rax, r14
 call sa_rec
 mov r10, [rax + REC_SCRATCH]
 mov rbp, [rbx + SA_CHSA]
 mov r9, [rbx + SA_CSA]
 mov rcx, r12
 cmp rcx, r13
 jae .done
.loop:
 mov edx, [rbp + rcx*4]
 add r10d, [r9 + rdx*4]
 lea eax, [r10 - 1]
 mov [r9 + rdx*4], eax
 inc rcx
 cmp rcx, r13
 jb .loop
.done:
 ret

; Text block: names of the block's LMS positions, in text order, into the
; reduced string at the block's LMS offset.
sa_p_n4:
 mov rax, r14
 call sa_rec
 mov rdi, [rax + REC_LMS]
 shl rdi, 2
 add rdi, [rbx + SA_CHSTR]
 mov r9, [rbx + SA_CSA]
 mov r8, [rbx + PT_SHARED]
 mov rcx, r12
 test rcx, rcx
 jnz .go
 inc rcx
.go:
 cmp rcx, r13
 jae .done
.loop:
 mov al, [r8 + rcx - 1]
 cmp al, [r8 + rcx]
 jae .next
 mov eax, [r9 + rcx*4]
 mov [rdi], eax
 add rdi, 4
.next:
 inc rcx
 cmp rcx, r13
 jb .loop
.done:
 ret

; Reduced items with distinct names: SA1[name] = item.
sa_p_direct:
 mov r8, [rbx + SA_CHSTR]
 mov r9, [rbx + SA_CHSA]
 mov rcx, r12
 cmp rcx, r13
 jae .done
.loop:
 mov eax, [r8 + rcx*4]
 mov [r9 + rax*4], ecx
 inc rcx
 cmp rcx, r13
 jb .loop
.done:
 ret

; Root shorter than SA_SAIS_MIN.
sa_p_base:
 mov rdi, [rbx + SA_DATA]
 mov rsi, [rbx + SA_N]
 mov edx, 1
 mov rcx, [rbx + SA_SA]
 jmp sa_base_sort

; sa_u8_build_part(rdi=ctx, esi=part, rdx=part work) -> eax 0 or SA_EINVAL
sa_u8_build_part:
 test rdi, rdi
 jz .bad0
 push rbx
 push rbp
 push r12
 push r13
 push r14
 push r15
 mov rbx, rdi
 mov r14d, esi
 cmp esi, [rbx + PT_PARTS]
 jae .bad
 mov eax, [rbx + SA_STEP]
 cmp eax, SAS_BUILD_END
 jae .bad
 call sa_range
 mov eax, [rbx + SA_STEP]
 mov r15d, [rbx + SA_CBYTE]
 cmp eax, SAS_CLS
 je .cls
 cmp eax, SAS_CNT
 je .cnt
 cmp eax, SAS_SEEDG
 je .seedg
 cmp eax, SAS_LG
 je .lg
 cmp eax, SAS_SG
 je .sg
 cmp eax, SAS_SEEDP
 je .scatter
 cmp eax, SAS_LP
 je .scatter
 cmp eax, SAS_SP
 je .scatter
 cmp eax, SAS_CSUM
 je .csum
 cmp eax, SAS_LIST
 je .list
 cmp eax, SAS_N0
 je .n0
 cmp eax, SAS_N1
 je .n1
 cmp eax, SAS_N2
 je .n2
 cmp eax, SAS_N3
 je .n3
 cmp eax, SAS_N4
 je .n4
 cmp eax, SAS_DIRECT
 je .direct
 call sa_p_base
 jmp .ok
.cls:
 test r15d, r15d
 jz .cls4
 call sa_p_cls1
 jmp .ok
.cls4:
 call sa_p_cls4
 jmp .ok
.cnt:
 test r15d, r15d
 jz .cnt4
 call sa_p_cnt1
 jmp .ok
.cnt4:
 call sa_p_cnt4
 jmp .ok
.seedg:
 test r15d, r15d
 jz .seedg4
 call sa_p_seedg1
 jmp .ok
.seedg4:
 call sa_p_seedg4
 jmp .ok
.lg:
 test r15d, r15d
 jz .lg4
 call sa_p_lg1
 jmp .ok
.lg4:
 call sa_p_lg4
 jmp .ok
.sg:
 test r15d, r15d
 jz .sg4
 call sa_p_sg1
 jmp .ok
.sg4:
 call sa_p_sg4
 jmp .ok
.scatter:
 call sa_p_scatter
 jmp .ok
.csum:
 call sa_p_csum
 jmp .ok
.list:
 call sa_p_list
 jmp .ok
.n0:
 call sa_p_n0
 jmp .ok
.n1:
 call sa_p_n1
 jmp .ok
.n2:
 call sa_p_n2
 jmp .ok
.n3:
 call sa_p_n3
 jmp .ok
.n4:
 call sa_p_n4
 jmp .ok
.direct:
 call sa_p_direct
.ok:
 xor eax, eax
 jmp .out
.bad:
 mov eax, SA_EINVAL
.out:
 pop r15
 pop r14
 pop r13
 pop r12
 pop rbp
 pop rbx
 ret
.bad0:
 mov eax, SA_EINVAL
 ret

; ---------------------------------------------------------------------------
; sa_u8_build_plan(rdi=ctx, esi=parts) -> eax 0 or SA_EINVAL
sa_u8_build_plan:
 test rdi, rdi
 jz .bad0
 test esi, esi
 jz .bad0
 push rbx
 mov rbx, rdi
 mov dword [rbx + SA_VALID], 0
 mov rax, [rbx + SA_N]
 mov rcx, 0xFFFFFFFF
 cmp rax, rcx
 ja .bad
 test rax, rax
 jz .sizes
 cmp qword [rbx + SA_DATA], 0
 je .bad
 cmp qword [rbx + SA_SA], 0
 je .bad
.sizes:
 cmp esi, SA_PARTS_MAX
 jbe .parts
 mov esi, SA_PARTS_MAX
.parts:
 mov [rbx + SA_P], esi
 mov dword [rbx + PT_PHASE], 0
 mov qword [rbx + PT_PART_WORK], 0
 mov qword [rbx + SA_RLO], 0
 mov [rbx + SA_RLEN], rax
 cmp rax, SA_SAIS_MIN
 jae .sais
 mov dword [rbx + SA_STEP], SAS_BASE
 mov dword [rbx + PT_PARTS], 1
 mov qword [rbx + PT_SHARED_WORK], 0
 jmp .ok
.sais:
 ; Shared work: types, arena, byte-level tables, histograms, cache, records.
 lea rdx, [rax + 7]
 and rdx, -8
 mov [rbx + SA_OFF_ARENA], rdx
 lea rdx, [rdx + rax*8]
 mov [rbx + SA_OFF_TAB0], rdx
 add rdx, SA_WORK_FIXED
 mov [rbx + SA_OFF_HIST0], rdx
 mov ecx, esi
 shl rcx, 10
 add rdx, rcx
 mov [rbx + SA_OFF_CACHE], rdx
 mov ecx, esi
 imul rcx, SA_BLOCK
 mov [rbx + SA_CAP], rcx
 lea rdx, [rdx + rcx*8]
 mov [rbx + SA_OFF_REC], rdx
 mov ecx, esi
 shl rcx, 4
 add rdx, rcx
 mov [rbx + PT_SHARED_WORK], rdx
 ; Level 0 is the text over the byte alphabet.
 mov dword [rbx + SA_LV], 0
 mov dword [rbx + SA_PASS], 1
 mov [rbx + SA_STACK], eax
 mov dword [rbx + SA_STACK + 4], 256
 mov qword [rbx + SA_STACK + 8], 0
 call sa_enter_level
 mov dword [rbx + SA_STEP], SAS_CLS
 mov eax, [rbx + SA_PCNT]
 mov [rbx + PT_PARTS], eax
.ok:
 xor eax, eax
 pop rbx
 ret
.bad:
 mov eax, SA_EINVAL
 pop rbx
 ret
.bad0:
 mov eax, SA_EINVAL
 ret

; ---------------------------------------------------------------------------
; sa_u8_build_merge(rdi=ctx) -> eax 0, PARTS_MORE or SA_EINVAL
sa_u8_build_merge:
 test rdi, rdi
 jz .bad0
 push rbx
 push rbp
 push r12
 push r13
 push r14
 push r15
 mov rbx, rdi
 mov eax, [rbx + SA_STEP]
 cmp eax, SAS_CLS
 je .cls
 cmp eax, SAS_CNT
 je .cnt
 cmp eax, SAS_CSUM
 je .csum
 cmp eax, SAS_LIST
 je .list
 cmp eax, SAS_SEEDG
 je .seedg
 cmp eax, SAS_SEEDP
 je .seedp
 cmp eax, SAS_LG
 je .lg
 cmp eax, SAS_LP
 je .lp
 cmp eax, SAS_SG
 je .sg
 cmp eax, SAS_SP
 je .sp
 cmp eax, SAS_N0
 je .n0
 cmp eax, SAS_N1
 je .n1
 cmp eax, SAS_N2
 je .n2
 cmp eax, SAS_N3
 je .n3
 cmp eax, SAS_N4
 je .n4
 cmp eax, SAS_DIRECT
 je .ascend_here
 cmp eax, SAS_BASE
 je .finish
 mov eax, SA_EINVAL
 jmp .out

.finish:
 mov dword [rbx + SA_VALID], 1
 xor eax, eax
 jmp .out

; Close the open runs right to left: [k, b) takes the type of b, which the
; next part computed or this loop already filled.
.cls:
 call sa_bind_level
 mov rsi, [rbx + PT_SHARED]
 mov r12d, [rbx + SA_PCNT]
.cls_part:
 test r12d, r12d
 jz .cls_done
 dec r12d
 lea rax, [r12 + 1]
 mov rcx, [rbx + SA_CM]
 mov r8d, [rbx + SA_PCNT]
 call sa_split
 mov r13, rax
 mov rax, r12
 call sa_rec
 mov rdi, [rax + REC_SCRATCH]
 cmp rdi, r13
 jae .cls_part
 mov rcx, r13
 sub rcx, rdi
 add rdi, rsi
 mov al, [rsi + r13]
 rep stosb
 jmp .cls_part
.cls_done:
 mov eax, SAS_CNT
 xor ecx, ecx
 mov rdx, [rbx + SA_CM]
 mov r8d, [rbx + SA_PCNT]
 call sa_phase
 jmp .out

; LMS offsets of the text parts; the level's child regions.
.cnt:
 xor eax, eax
 call sa_rec
 mov rdi, rax
 mov ecx, [rbx + SA_PCNT]
 call sa_prefix
 mov [rbx + SA_MLMS], rax
 mov edx, [rbx + SA_LV]
 shl rdx, 4
 mov rdx, [rbx + SA_STACK + rdx + 8]
 add rdx, [rbx + PT_SHARED]
 add rdx, [rbx + SA_OFF_ARENA]
 mov [rbx + SA_CHSTR], rdx
 lea rdx, [rdx + rax*4]
 mov [rbx + SA_CHSA], rdx
 mov eax, SAS_CSUM
 xor ecx, ecx
 mov rdx, [rbx + SA_CK]
 mov r8d, [rbx + SA_PCNT]
 call sa_phase
 jmp .out

.csum:
 xor eax, eax
 call sa_rec
 lea rdi, [rax + REC_SCRATCH]
 mov ecx, [rbx + SA_PCNT]
 call sa_prefix
 mov rdi, [rbx + SA_START]
 mov rax, [rbx + SA_CK]
 mov edx, [rbx + SA_CM]
 mov [rdi + rax*4], edx
.enter_list:
 mov rax, [rbx + SA_CHSA]
 cmp dword [rbx + SA_PASS], 1
 je .list_dst
 mov rax, [rbx + SA_CHSTR]
.list_dst:
 mov [rbx + SA_LIST], rax
 mov eax, SAS_LIST
 xor ecx, ecx
 mov rdx, [rbx + SA_CM]
 mov r8d, [rbx + SA_PCNT]
 call sa_phase
 jmp .out

; Seeds go to bucket ends in descending list order, one cache block at a
; time.  Without LMS positions the sentinel alone induces the final order.
.list:
 cmp qword [rbx + SA_MLMS], 0
 jne .seed_setup
 mov dword [rbx + SA_PASS], 2
 jmp .induce_setup
.seed_setup:
 call sa_ptr_ends
 mov rax, [rbx + SA_MLMS]
 mov [rbx + SA_B1], rax
.seed_block:
 mov rcx, [rbx + SA_B1]
 sub rcx, [rbx + SA_CAP]
 jae .seed_b0
 xor ecx, ecx
.seed_b0:
 mov [rbx + SA_B0], rcx
 mov eax, SAS_SEEDG
 call sa_block_phase
 jmp .out

.seedg:
 mov rdi, [rbx + PT_SHARED]
 add rdi, [rbx + SA_OFF_CACHE]
 mov r8, [rbx + SA_PTR]
 mov rcx, [rbx + SA_B1]
 sub rcx, [rbx + SA_B0]
.seedg_loop:
 dec rcx
 mov eax, [rdi + rcx*8]
 mov edx, [r8 + rax*4]
 dec edx
 mov [r8 + rax*4], edx
 mov [rdi + rcx*8], edx
 test rcx, rcx
 jnz .seedg_loop
 mov eax, SAS_SEEDP
 call sa_same_phase
 jmp .out

.seedp:
 mov rax, [rbx + SA_B0]
 test rax, rax
 jz .induce_setup
 mov [rbx + SA_B1], rax
 jmp .seed_block

; The implicit sentinel induces the last suffix, always L, at its bucket
; start; then L induction runs left to right block by block.
.induce_setup:
 call sa_ptr_starts
 mov rcx, [rbx + SA_CM]
 dec rcx
 call sa_sym
 mov rdi, [rbx + SA_PTR]
 mov edx, [rdi + rax*4]
 inc dword [rdi + rax*4]
 mov rsi, [rbx + SA_CSA]
 mov [rsi + rdx*4], ecx
 mov qword [rbx + SA_B0], 0
.l_block:
 mov rax, [rbx + SA_B0]
 add rax, [rbx + SA_CAP]
 cmp rax, [rbx + SA_CM]
 jbe .l_b1
 mov rax, [rbx + SA_CM]
.l_b1:
 mov [rbx + SA_B1], rax
 mov eax, SAS_LG
 call sa_block_phase
 jmp .out

; Assign L slots in scan order.  A slot inside the block lies right of the
; scanned one (bucket pointers only advance past filled slots) and was
; empty at gather time, so its own induction is gathered here.
.lg:
 mov rdi, [rbx + PT_SHARED]
 add rdi, [rbx + SA_OFF_CACHE]
 mov rax, [rbx + SA_B0]
 shl rax, 3
 sub rdi, rax
 mov r13, [rbx + SA_PTR]
 mov r14, [rbx + PT_SHARED]
 mov r15, [rbx + SA_B1]
 mov rbp, [rbx + SA_B0]
.lg_loop:
 cmp rbp, r15
 jae .lg_done
 mov eax, [rdi + rbp*8]
 cmp eax, SA_EMPTY
 je .lg_next
 mov edx, [r13 + rax*4]
 lea r8d, [rdx + 1]
 mov [r13 + rax*4], r8d
 mov [rdi + rbp*8], edx
 cmp rdx, r15
 jae .lg_next
 mov ecx, [rdi + rbp*8 + 4]
 dec ecx
 cmp ecx, SA_EMPTY - 1
 jae .lg_none
 cmp byte [r14 + rcx], 0
 jne .lg_none
 call sa_sym
 mov [rdi + rdx*8], eax
 mov [rdi + rdx*8 + 4], ecx
 jmp .lg_next
.lg_none:
 mov dword [rdi + rdx*8], SA_EMPTY
.lg_next:
 inc rbp
 jmp .lg_loop
.lg_done:
 mov eax, SAS_LP
 call sa_same_phase
 jmp .out

.lp:
 mov rax, [rbx + SA_B1]
 mov [rbx + SA_B0], rax
 cmp rax, [rbx + SA_CM]
 jb .l_block
 call sa_ptr_ends
 mov rax, [rbx + SA_CM]
 mov [rbx + SA_B1], rax
.s_block:
 mov rcx, [rbx + SA_B1]
 sub rcx, [rbx + SA_CAP]
 jae .s_b0
 xor ecx, ecx
.s_b0:
 mov [rbx + SA_B0], rcx
 mov eax, SAS_SG
 call sa_block_phase
 jmp .out

; Assign S slots in reverse scan order; an in-block slot lies left of the
; scanned one and its stale gather (a seed or nothing) is replaced.
.sg:
 mov rdi, [rbx + PT_SHARED]
 add rdi, [rbx + SA_OFF_CACHE]
 mov rax, [rbx + SA_B0]
 shl rax, 3
 sub rdi, rax
 mov r13, [rbx + SA_PTR]
 mov r14, [rbx + PT_SHARED]
 mov r12, [rbx + SA_B0]
 mov rbp, [rbx + SA_B1]
.sg_loop:
 cmp rbp, r12
 jbe .sg_done
 dec rbp
 mov eax, [rdi + rbp*8]
 cmp eax, SA_EMPTY
 je .sg_loop
 mov edx, [r13 + rax*4]
 dec edx
 mov [r13 + rax*4], edx
 mov [rdi + rbp*8], edx
 cmp rdx, r12
 jb .sg_loop
 mov ecx, [rdi + rbp*8 + 4]
 dec ecx
 cmp ecx, SA_EMPTY - 1
 jae .sg_none
 cmp byte [r14 + rcx], 1
 jne .sg_none
 call sa_sym
 mov [rdi + rdx*8], eax
 mov [rdi + rdx*8 + 4], ecx
 jmp .sg_loop
.sg_none:
 mov dword [rdi + rdx*8], SA_EMPTY
 jmp .sg_loop
.sg_done:
 mov eax, SAS_SP
 call sa_same_phase
 jmp .out

.sp:
 mov rax, [rbx + SA_B0]
 test rax, rax
 jz .induced
 mov [rbx + SA_B1], rax
 jmp .s_block
.induced:
 cmp dword [rbx + SA_PASS], 1
 jne .level_done
 mov rax, [rbx + SA_CM]
 call sa_tparts
 mov r8d, eax
 mov eax, SAS_N0
 xor ecx, ecx
 mov rdx, [rbx + SA_CM]
 call sa_phase
 jmp .out
.level_done:
 mov eax, [rbx + SA_LV]
 test eax, eax
 jz .finish
 dec eax
 mov [rbx + SA_LV], eax
 call sa_enter_level
 mov dword [rbx + SA_PASS], 2
.cls_phase:
 mov eax, SAS_CLS
 xor ecx, ecx
 mov rdx, [rbx + SA_CM]
 mov r8d, [rbx + SA_PCNT]
 call sa_phase
 jmp .out

.n0:
 xor eax, eax
 call sa_rec
 lea rdi, [rax + REC_SCRATCH]
 mov ecx, [rbx + PT_PARTS]
 call sa_prefix
 mov eax, SAS_N1
 call sa_same_phase
 jmp .out

.n1:
 mov rax, [rbx + SA_MLMS]
 call sa_tparts
 mov r8d, eax
 mov eax, SAS_N2
 xor ecx, ecx
 mov rdx, [rbx + SA_MLMS]
 call sa_phase
 jmp .out

.n2:
 xor eax, eax
 call sa_rec
 lea rdi, [rax + REC_SCRATCH]
 mov ecx, [rbx + PT_PARTS]
 call sa_prefix
 mov [rbx + SA_KNEW], rax
 mov eax, SAS_N3
 call sa_same_phase
 jmp .out

.n3:
 mov eax, SAS_N4
 xor ecx, ecx
 mov rdx, [rbx + SA_CM]
 mov r8d, [rbx + SA_PCNT]
 call sa_phase
 jmp .out

; Distinct names: invert directly.  Short reduced strings: insertion sort.
; Otherwise descend; the child's string and suffix array sit at this
; level's arena offset and its own children right after them.
.n4:
 mov rax, [rbx + SA_KNEW]
 cmp rax, [rbx + SA_MLMS]
 jne .reduce
 mov rax, [rbx + SA_MLMS]
 call sa_tparts
 mov r8d, eax
 mov eax, SAS_DIRECT
 xor ecx, ecx
 mov rdx, [rbx + SA_MLMS]
 call sa_phase
 jmp .out
.reduce:
 cmp qword [rbx + SA_MLMS], SA_SAIS_MIN
 jae .push
 mov rdi, [rbx + SA_CHSTR]
 mov rsi, [rbx + SA_MLMS]
 xor edx, edx
 mov rcx, [rbx + SA_CHSA]
 call sa_base_sort
 jmp .ascend_here
.push:
 mov ecx, [rbx + SA_LV]
 shl rcx, 4
 lea rdx, [rbx + SA_STACK + rcx]
 mov rax, [rbx + SA_MLMS]
 lea r8, [rax*8]
 add r8, [rdx + 8]
 mov [rdx + 16], eax
 mov eax, [rbx + SA_KNEW]
 mov [rdx + 20], eax
 mov [rdx + 24], r8
 inc dword [rbx + SA_LV]
 call sa_enter_level
 mov dword [rbx + SA_PASS], 1
 jmp .cls_phase

; The child of this level is solved and no deeper level overwrote this
; level's types, bucket starts or LMS offsets: list the LMS positions into
; the dead reduced string (starts already final, so no offsets) and seed.
.ascend_here:
 mov dword [rbx + SA_PASS], 2
 xor eax, eax
 call sa_rec
 mov ecx, [rbx + SA_PCNT]
.zero_rec:
 mov qword [rax + REC_SCRATCH], 0
 add rax, 16
 dec ecx
 jnz .zero_rec
 jmp .enter_list

.out:
 pop r15
 pop r14
 pop r13
 pop r12
 pop rbp
 pop rbx
 ret
.bad0:
 mov eax, SA_EINVAL
 ret

; sa_u8_build(rdi=ctx) -> eax 0 or SA_EINVAL
; Plans one part and runs every phase serially; the caller bound PT_SHARED.
sa_u8_build:
 test rdi, rdi
 jz .bad0
 push rbx
 push r12
 push r13
 mov rbx, rdi
 mov esi, 1
 call sa_u8_build_plan
 test eax, eax
 jnz .out
 cmp qword [rbx + PT_SHARED_WORK], 0
 je .phase
 cmp qword [rbx + PT_SHARED], 0
 je .bad
.phase:
 xor r12d, r12d
.part:
 cmp r12d, [rbx + PT_PARTS]
 jae .merge
 mov rdi, rbx
 mov esi, r12d
 xor edx, edx
 call sa_u8_build_part
 test eax, eax
 jnz .out
 inc r12d
 jmp .part
.merge:
 mov rdi, rbx
 call sa_u8_build_merge
 cmp eax, PARTS_MORE
 je .phase
.out:
 pop r13
 pop r12
 pop rbx
 ret
.bad:
 mov eax, SA_EINVAL
 jmp .out
.bad0:
 mov eax, SA_EINVAL
 ret

; ---------------------------------------------------------------------------
; Serial helpers.

; sa_lms_equal(rdi=s, rsi=n, edx=byte flag, rcx=type, r8=a, r9=b) -> eax 1
; when the LMS substrings at a and b are equal.  Equal symbols up to a common
; LMS end imply equal types, and a substring reaching the sentinel is unique.
; Clobbers r10, r11.
sa_lms_equal:
 xor r10, r10
.loop:
 lea r11, [r8 + r10]
 cmp r11, rsi
 jae .false
 lea rax, [r9 + r10]
 cmp rax, rsi
 jae .false
 test edx, edx
 jz .u32
 movzx r11d, byte [rdi + r11]
 movzx eax, byte [rdi + rax]
 jmp .cmp
.u32:
 mov r11d, [rdi + r11*4]
 mov eax, [rdi + rax*4]
.cmp:
 cmp r11d, eax
 jne .false
 test r10, r10
 jz .next
 lea r11, [r8 + r10]
 lea rax, [r9 + r10]
 cmp byte [rcx + r11], 1
 jne .a_not_lms
 cmp byte [rcx + r11 - 1], 0
 jne .a_not_lms
 cmp byte [rcx + rax], 1
 jne .false
 cmp byte [rcx + rax - 1], 0
 jne .false
 mov eax, 1
 ret
.a_not_lms:
 cmp byte [rcx + rax], 1
 jne .next
 cmp byte [rcx + rax - 1], 0
 jne .next
 xor eax, eax
 ret
.next:
 inc r10
 jmp .loop
.false:
 xor eax, eax
 ret

; sa_suffix_less(rdi=s, rsi=n, ecx=byte flag, r8=a, r9=b) -> eax 1 if a < b
sa_suffix_less:
.loop:
 cmp r8, rsi
 jae .a_end
 cmp r9, rsi
 jae .greater
 test ecx, ecx
 jz .u32
 movzx eax, byte [rdi + r8]
 movzx edx, byte [rdi + r9]
 jmp .cmp
.u32:
 mov eax, [rdi + r8*4]
 mov edx, [rdi + r9*4]
.cmp:
 cmp eax, edx
 jb .less
 ja .greater
 inc r8
 inc r9
 jmp .loop
.a_end:
 cmp r9, rsi
 jae .greater
.less:
 mov eax, 1
 ret
.greater:
 xor eax, eax
 ret

; sa_base_sort(rdi=s, rsi=n, edx=byte flag, rcx=sa)
; Insertion sort with direct suffix comparison, n < SA_SAIS_MIN.
sa_base_sort:
 push r12
 push r13
 push r14
 push r15
 sub rsp, 16
 mov r12, rdi
 mov r13, rsi
 mov r14d, edx
 mov r15, rcx
 xor r8, r8
.init:
 cmp r8, r13
 jae .outer_init
 mov [r15 + r8*4], r8d
 inc r8
 jmp .init
.outer_init:
 mov qword [rsp], 1
.outer:
 mov rax, [rsp]
 cmp rax, r13
 jae .done
 mov [rsp + 8], rax
.inner:
 mov rcx, [rsp + 8]
 test rcx, rcx
 jz .place
 mov r9d, [r15 + rcx*4 - 4]
 mov rdi, r12
 mov rsi, r13
 mov ecx, r14d
 mov r8, [rsp]
 call sa_suffix_less
 test eax, eax
 jz .place
 mov rcx, [rsp + 8]
 mov r9d, [r15 + rcx*4 - 4]
 mov [r15 + rcx*4], r9d
 dec qword [rsp + 8]
 jmp .inner
.place:
 mov rcx, [rsp + 8]
 mov r9d, [rsp]
 mov [r15 + rcx*4], r9d
 inc qword [rsp]
 jmp .outer
.done:
 add rsp, 16
 pop r15
 pop r14
 pop r13
 pop r12
 ret

; ---------------------------------------------------------------------------
; LCP parts (Phi in the shared work, PLCP over it in place).

sa_p_phi:
 mov r9, [rbx + SA_SA]
 mov rdi, [rbx + PT_SHARED]
 mov rcx, r12
 cmp rcx, r13
 jae .done
.loop:
 mov eax, [r9 + rcx*4]
 mov edx, SA_EMPTY
 test rcx, rcx
 jz .store
 mov edx, [r9 + rcx*4 - 4]
.store:
 mov [rdi + rax*4], edx
 inc rcx
 cmp rcx, r13
 jb .loop
.done:
 ret

; PLCP[i] for the text block, restarting from 0 at its first position.
sa_p_plcp:
 mov rsi, [rbx + SA_DATA]
 mov r8, [rbx + SA_N]
 mov rdi, [rbx + PT_SHARED]
 xor r9d, r9d
 mov rcx, r12
 cmp rcx, r13
 jae .done
.loop:
 mov edx, [rdi + rcx*4]
 cmp edx, SA_EMPTY
 jne .extend
 xor r9d, r9d
 mov dword [rdi + rcx*4], 0
 jmp .next
.extend:
 lea r10, [rsi + rcx]
 lea r11, [rsi + rdx]
 mov rax, rcx
 cmp rax, rdx
 jae .max
 mov rax, rdx
.max:
 mov r15, r8
 sub r15, rax
.word:
 lea rax, [r9 + 8]
 cmp rax, r15
 ja .byte
 mov rax, [r10 + r9]
 xor rax, [r11 + r9]
 jnz .diff
 add r9, 8
 jmp .word
.diff:
 bsf rax, rax
 shr eax, 3
 add r9, rax
 jmp .store
.byte:
 cmp r9, r15
 jae .store
 mov al, [r10 + r9]
 cmp al, [r11 + r9]
 jne .store
 inc r9
 jmp .byte
.store:
 mov [rdi + rcx*4], r9d
 test r9, r9
 jz .next
 dec r9
.next:
 inc rcx
 cmp rcx, r13
 jb .loop
.done:
 ret

sa_p_lcpout:
 mov r9, [rbx + SA_SA]
 mov rdi, [rbx + PT_SHARED]
 mov r10, [rbx + SA_LCP]
 mov rcx, r12
 cmp rcx, r13
 jae .done
.loop:
 mov eax, [r9 + rcx*4]
 mov eax, [rdi + rax*4]
 mov [r10 + rcx*4], eax
 inc rcx
 cmp rcx, r13
 jb .loop
.done:
 ret

; sa_u8_lcp_plan(rdi=ctx, esi=parts) -> eax 0 or SA_EINVAL
sa_u8_lcp_plan:
 test rdi, rdi
 jz .bad0
 test esi, esi
 jz .bad0
 push rbx
 mov rbx, rdi
 cmp dword [rbx + SA_VALID], 1
 jne .bad
 mov rax, [rbx + SA_N]
 test rax, rax
 jz .sizes
 cmp qword [rbx + SA_LCP], 0
 je .bad
.sizes:
 cmp esi, SA_PARTS_MAX
 jbe .parts
 mov esi, SA_PARTS_MAX
.parts:
 mov [rbx + SA_P], esi
 mov dword [rbx + PT_PHASE], 0
 mov qword [rbx + PT_PART_WORK], 0
 lea rcx, [rax*4]
 mov [rbx + PT_SHARED_WORK], rcx
 mov dword [rbx + SA_STEP], SAS_PHI
 mov qword [rbx + SA_RLO], 0
 mov [rbx + SA_RLEN], rax
 call sa_tparts
 mov [rbx + PT_PARTS], eax
 xor eax, eax
 pop rbx
 ret
.bad:
 mov eax, SA_EINVAL
 pop rbx
 ret
.bad0:
 mov eax, SA_EINVAL
 ret

; sa_u8_lcp_part(rdi=ctx, esi=part, rdx=part work) -> eax 0 or SA_EINVAL
sa_u8_lcp_part:
 test rdi, rdi
 jz .bad0
 push rbx
 push rbp
 push r12
 push r13
 push r14
 push r15
 mov rbx, rdi
 mov r14d, esi
 cmp esi, [rbx + PT_PARTS]
 jae .bad
 mov eax, [rbx + SA_STEP]
 cmp eax, SAS_PHI
 jb .bad
 cmp eax, SAS_LCP_END
 jae .bad
 call sa_range
 mov eax, [rbx + SA_STEP]
 cmp eax, SAS_PHI
 je .phi
 cmp eax, SAS_PLCP
 je .plcp
 call sa_p_lcpout
 jmp .ok
.phi:
 call sa_p_phi
 jmp .ok
.plcp:
 call sa_p_plcp
.ok:
 xor eax, eax
 jmp .out
.bad:
 mov eax, SA_EINVAL
.out:
 pop r15
 pop r14
 pop r13
 pop r12
 pop rbp
 pop rbx
 ret
.bad0:
 mov eax, SA_EINVAL
 ret

; sa_u8_lcp_merge(rdi=ctx) -> eax 0, PARTS_MORE or SA_EINVAL
sa_u8_lcp_merge:
 test rdi, rdi
 jz .bad
 push rbx
 mov rbx, rdi
 mov eax, [rbx + SA_STEP]
 cmp eax, SAS_PHI
 je .next
 cmp eax, SAS_PLCP
 je .next
 cmp eax, SAS_LCPOUT
 jne .bad_pop
 xor eax, eax
 pop rbx
 ret
.next:
 inc eax
 call sa_same_phase
 pop rbx
 ret
.bad_pop:
 mov eax, SA_EINVAL
 pop rbx
 ret
.bad:
 mov eax, SA_EINVAL
 ret

; ---------------------------------------------------------------------------
; sa_u8_search(rdi=ctx, rsi=pattern, edx=length, rcx=lo*, r8=hi*)
sa_u8_search:
 test rdi, rdi
 jz .bad
 test rsi, rsi
 jz .bad
 test edx, edx
 jz .bad
 test rcx, rcx
 jz .bad
 test r8, r8
 jz .bad
 push rbx
 push rbp
 push r12
 push r13
 push r14
 push r15
 sub rsp, 16
 mov [rsp], rcx
 mov [rsp + 8], r8
 mov rbx, rdi
 cmp dword [rbx + SA_VALID], 1
 jne .bad_pop
 mov r12, [rbx + SA_N]
 mov r13, [rbx + SA_DATA]
 mov r14, [rbx + SA_SA]
 mov r15, rsi
 mov ebp, edx

 ; Lower bound: first suffix >= pattern.
 xor r8d, r8d
 mov r9, r12
.lower:
 cmp r8, r9
 jae .lower_done
 lea r10, [r8 + r9]
 shr r10, 1
 mov r11d, [r14 + r10*4]
 xor eax, eax
.lower_cmp:
 cmp rax, rbp
 jae .lower_left
 mov rdx, r12
 sub rdx, r11
 cmp rax, rdx
 jae .lower_right
 lea rcx, [r11 + rax]
 mov dl, [r15 + rax]
 cmp dl, [r13 + rcx]
 jb .lower_left
 ja .lower_right
 inc rax
 jmp .lower_cmp
.lower_right:
 lea r8, [r10 + 1]
 jmp .lower
.lower_left:
 mov r9, r10
 jmp .lower
.lower_done:
 mov rax, [rsp]
 mov [rax], r8

 ; Upper bound: first suffix that does not start with the pattern.
 mov r9, r12
.upper:
 cmp r8, r9
 jae .upper_done
 lea r10, [r8 + r9]
 shr r10, 1
 mov r11d, [r14 + r10*4]
 xor eax, eax
.upper_cmp:
 cmp rax, rbp
 jae .starts
 mov rdx, r12
 sub rdx, r11
 cmp rax, rdx
 jae .not_starts
 lea rcx, [r11 + rax]
 mov dl, [r15 + rax]
 cmp dl, [r13 + rcx]
 jne .not_starts
 inc rax
 jmp .upper_cmp
.starts:
 lea r8, [r10 + 1]
 jmp .upper
.not_starts:
 mov r9, r10
 jmp .upper
.upper_done:
 mov rax, [rsp + 8]
 mov [rax], r9
 xor eax, eax
 jmp .out
.bad_pop:
 mov eax, SA_EINVAL
.out:
 add rsp, 16
 pop r15
 pop r14
 pop r13
 pop r12
 pop rbp
 pop rbx
 ret
.bad:
 mov eax, SA_EINVAL
 ret

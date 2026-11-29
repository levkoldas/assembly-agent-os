; Suffix array and LCP array over a byte string, split into parts per
; lib/base/parts.inc.
;
;   sa_u8_build_plan(rdi=ctx, esi=parts) -> eax 0 or SA_EINVAL
;   sa_u8_build_part(rdi=ctx, esi=part, rdx=part work) -> eax 0 or SA_EINVAL
;   sa_u8_build_merge(rdi=ctx) -> eax 0, PARTS_MORE or SA_EINVAL
;   sa_u8_build(rdi=ctx) -> eax 0 or SA_EINVAL
;   sa_u8_lcp_plan(rdi=ctx, esi=parts) -> eax 0 or SA_EINVAL
;   sa_u8_lcp_part(rdi=ctx, esi=part, rdx=part work) -> eax 0 or SA_EINVAL
;   sa_u8_lcp_merge(rdi=ctx) -> eax 0, PARTS_MORE or SA_EINVAL
;   sa_u8_search(rdi=ctx, rsi=pattern, edx=length, rcx=lo*, r8=hi*)
;       -> eax 0 or SA_EINVAL
;
; The caller fills SA_DATA (n bytes, read-only during the build), SA_N
; (0 <= n <= 0xFFFFFFFF) and SA_SA (n u32) in an SA_CTX_SIZE context, plans
; with parts >= 1, binds PT_SHARED to PT_SHARED_WORK bytes (8-byte aligned,
; disjoint from the text, SA_SA, SA_LCP and the context; its initial contents
; are irrelevant) and runs phases until merge returns 0.  SA_SA then holds
; the suffix offsets in ascending suffix order (a suffix that is a proper
; prefix of another sorts first) and SA_VALID is 1.  Part work is never used
; (PT_PART_WORK is 0).  The build's shared work is SA_WORK_BYTES:
;
;   0                                               when n < SA_SAIS_MIN
;   align8(n) + 8n + SA_WORK_FIXED + parts' * SA_WORK_PART   otherwise,
;
; where parts' = min(parts, SA_PARTS_MAX).  sa_u8_build is the serial entry
; for callers without an executor: the caller binds PT_SHARED (for one part)
; before the call and it runs plan(1), the parts in index order and the
; merges.  Data and SA_SA may be null only when n is 0.
;
; LCP: after a successful build the caller sets SA_LCP (n u32), plans the
; lcp operation, binds PT_SHARED to its PT_SHARED_WORK = 4n bytes and runs
; its phases; SA_LCP[r] is then the longest common prefix of the suffixes at
; SA_SA[r-1] and SA_SA[r] and SA_LCP[0] = 0.
;
; sa_u8_search finds the half-open suffix-array range [lo, hi) of every
; occurrence of a nonzero-length pattern in a valid build with two O(m log n)
; binary searches (first suffix >= pattern, first suffix past the prefix
; run).  No match gives lo == hi, still success.
;
; Every split depends only on n, the text and parts.  The suffix and LCP
; arrays of a text are unique, so every schedule writes identical bytes; no
; part uses atomics, and every intermediate buffer is also identical across
; schedules because each serial step runs in a fixed order in a merge.
;
; Construction: SA-IS induced sorting (Nong, Zhang and Chan, "Two Efficient
; Algorithms for Linear Time Suffix Array Construction", IEEE Trans.
; Computers 60(10), 2011) with the parallel organisation of libsais (Ilya
; Grebnov, https://github.com/IlyaGrebnov/libsais, libsais.c).  One level of
; the recursion over a string S of length m and alphabet k is:
;   1. classify L/S types by text blocks; a part leaves the trailing run of
;      equal symbols of its block open and the merge closes the runs right to
;      left (each run takes the type of the position after it), so a long
;      run costs one memset instead of a cross-part dependency;
;   2. count by text blocks: each part writes a private k-entry symbol
;      histogram and its LMS count; parts over symbol ranges sum the
;      histograms into bucket starts with a range-local prefix, the merge
;      prefixes the range totals and the next phase adds them (libsais
;      count_and_gather_lms_suffixes_*_omp, per-thread buckets);
;   3. list the LMS positions in text order by text blocks at the per-part
;      LMS offsets, and fill SA with the empty marker;
;   4. seed the LMS suffixes at their bucket ends and induce L suffixes left
;      to right and S suffixes right to left.  Every pass runs over blocks of
;      parts * SA_BLOCK slots (libsais partial_sorting_scan_*_block_omp):
;      parts gather, for each scanned slot, the induced suffix and its bucket
;      symbol into the block cache in parallel; the merge assigns bucket slots
;      in scan order (a serial pass over the cache and the bucket pointers
;      only) and, when a slot falls inside the block still to be scanned,
;      gathers that slot's own induction at once (libsais *_block_sort);
;      parts then scatter the cache into SA;
;   5. name the sorted LMS substrings: parts over SA blocks count and then
;      compact the LMS suffixes in SA order, parts over that list mark
;      substrings unequal to their predecessor and count marks, the merge
;      prefixes the counts and parts write names; parts over text blocks
;      gather the names in text order into the reduced string;
;   6. if every name is distinct, parts invert the reduced string into its
;      suffix array; otherwise the reduced string becomes the next level
;      (insertion sort below SA_SAIS_MIN symbols);
;   7. ascending, the reduced suffix array is mapped through the text-order
;      LMS list, seeded in that order and induced once more.
; A string without LMS positions is fully sorted by step 4's induction from
; the implicit sentinel.  The recursion keeps a descriptor per level in the
; context; level j+1 has at most half the symbols of level j and exists only
; when it has at least SA_SAIS_MIN symbols, so at most 27 levels arise for
; n <= 0xFFFFFFFF.  Time is O(n) per level plus O(parts * k) for the
; histograms; the serial merge work is one bucket increment per induced
; suffix plus O(parts * levels + k) bookkeeping.
;
; Shared work layout: types (align8(n) bytes, one level at a time), an arena
; of 8n bytes holding each level's reduced string and reduced suffix array
; (sum of reduced lengths < n), the byte-level bucket tables, the byte-level
; part histograms, the block cache (SA_BLOCK 8-byte entries per part) and
; one 16-byte record per part.  Reduced levels keep their bucket tables and
; histograms in SA_SA, which the root level does not need until it ascends;
; there the number of counting parts is capped so parts * k fits.
;
; LCP: Phi algorithm (Kärkkäinen, Manzini and Puglisi, "Permuted Longest-
; Common-Prefix Array", CPM 2009, LNCS 5577).  Phase 1, parts over SA
; blocks: Phi[SA[r]] = SA[r-1].  Phase 2, parts over text blocks:
; PLCP[i] = lcp(i, Phi[i]) in text order, written over Phi[i] in place; each
; part restarts from 0 at its first position and then uses
; PLCP[i] >= PLCP[i-1] - 1 inside its block, comparing 8 bytes at a time.
; Phase 3, parts over SA blocks: LCP[r] = PLCP[SA[r]].  Work is
; O(n + parts * max LCP) in total and O(n / parts + max LCP) per part.
;
; The text, SA_SA, SA_LCP, the shared work and the context must not overlap.

include '../base/parts.inc'

SA_EINVAL       = 1

SA_PARTS_MAX    = 64
SA_PART_MIN     = 256               ; items per part at least (power of 2)
SA_PART_SHIFT   = 8
SA_BLOCK        = 8192              ; induction cache entries per part
SA_SAIS_MIN     = 32                ; shorter strings use insertion sort
SA_LEVELS       = 28

SA_WORK_FIXED   = 2056              ; byte-level bucket starts and pointers
SA_WORK_PART    = 256 * 4 + SA_BLOCK * 8 + 16

; Context.
SA_DATA         = PT_HDR_SIZE       ; u8* text (caller)
SA_N            = PT_HDR_SIZE + 8   ; u64 bytes (caller)
SA_SA           = PT_HDR_SIZE + 16  ; u32* suffix array, n entries (caller)
SA_LCP          = PT_HDR_SIZE + 24  ; u32* LCP array, n entries (caller)
SA_VALID        = PT_HDR_SIZE + 32  ; u32 1 after a successful build
SA_STEP         = 68                ; u32 current phase kind
SA_P            = 72                ; u32 planned parts
SA_LV           = 76                ; u32 current level
SA_PASS         = 80                ; u32 1 sort LMS substrings, 2 final
SA_CBYTE        = 84                ; u32 1 when the level is the text
SA_OFF_ARENA    = 88                ; u64 shared-work offsets
SA_OFF_TAB0     = 96
SA_OFF_HIST0    = 104
SA_OFF_CACHE    = 112
SA_OFF_REC      = 120
SA_CAP          = 128               ; u64 cache entries
SA_CS           = 136               ; level string
SA_CM           = 144               ; level length
SA_CK           = 152               ; level alphabet
SA_CSA          = 160               ; level suffix array
SA_START        = 168               ; u32[k+1] bucket starts
SA_PTR          = 176               ; u32[k] bucket pointers
SA_HIST         = 184               ; u32[parts][k] histograms
SA_PCNT         = 192               ; u32 text parts of the level
SA_CHSTR        = 200               ; reduced string / text-order LMS list
SA_CHSA         = 208               ; reduced suffix array / LMS lists
SA_MLMS         = 216               ; LMS positions of the level
SA_KNEW         = 224               ; distinct LMS substring names
SA_LIST         = 232               ; destination of the text-order LMS list
SA_B0           = 240               ; current block [B0, B1)
SA_B1           = 248
SA_RLO          = 256               ; current phase range [RLO, RLO+RLEN)
SA_RLEN         = 264
SA_STACK        = 272               ; {u32 m, u32 k, u64 arena offset}[]
SA_CTX_SIZE     = SA_STACK + SA_LEVELS * 16

assert SA_STEP >= SA_VALID + 4
assert SA_CTX_SIZE mod 16 = 0
assert SA_WORK_FIXED >= (257 + 256) * 4
assert SA_PARTS_MAX * SA_BLOCK < 1 shl 32
assert 1 shl SA_PART_SHIFT = SA_PART_MIN

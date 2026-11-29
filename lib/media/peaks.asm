; peaks.asm - streaming min/max peak pyramid (contract: lib/media/peaks.inc).
;
; The waveform summary of the plan's audio player block: min/max per
; 256-frame bucket with each higher level halving the count (a binary
; min/max pyramid, the structure audio editors such as Audacity keep as
; 256-sample and 65536-sample summaries, here with every power of two so
; any zoom reads O(pixels) entries).  Level 0 entries close as frames
; arrive; a closed entry carries upward like a binary counter (level k + 1
; gains an entry whenever level k reaches an even count), so the pyramid is
; always consistent with the frames added: O(1) amortized per sample, one
; SSE2 minps/maxps pass per bucket.  When level 0 fills, the levels shift
; down one and the bucket width doubles (O(stored entries), amortized O(1)
; per entry), bounding memory by the caller's storage for any stream length.
;
; Level k occupies entries [2C - 2(C >> k), 2C - (C >> k)) of the storage
; (C = level 0 capacity), 8 bytes {f32 min, f32 max} each.

format ELF64
use64

include 'lib/media/peaks.inc'

public peaks_init
public peaks_add
public peaks_level

F32_INF     = 0x7F800000
F32_NEG_INF = 0xFF800000

section '.text' executable

; peaks_init(rdi=pk, rsi=storage, rdx=bytes, ecx=channels) -> eax
peaks_init:
        test    rdi, rdi
        jz      .bad
        test    rsi, rsi
        jz      .bad
        cmp     ecx, 1
        jb      .bad
        cmp     ecx, 8
        ja      .bad
        cmp     rdx, PEAKS_MIN_BYTES
        jb      .bad
        mov     r8, rdi
        mov     r9d, ecx
        shr     rdx, 4                          ; 16 * C <= bytes
        bsr     rax, rdx
        cmp     eax, PEAKS_MAX_LEVELS - 1
        jbe     .levels
        mov     eax, PEAKS_MAX_LEVELS - 1
.levels:
        mov     r10d, eax
        mov     ecx, PK_SIZE / 8
        xor     eax, eax
        rep     stosq
        mov     [r8 + PK_STORE], rsi
        mov     eax, 1
        mov     ecx, r10d
        shl     eax, cl
        mov     [r8 + PK_CAP0], eax
        lea     eax, [r10 + 1]
        mov     [r8 + PK_LEVELS], eax
        mov     dword [r8 + PK_WIDTH], PEAKS_BASE_WIDTH
        mov     [r8 + PK_CH], r9d
        mov     dword [r8 + PK_OPEN_MIN], F32_INF
        mov     dword [r8 + PK_OPEN_MAX], F32_NEG_INF
        xor     eax, eax
        ret
.bad:
        mov     eax, 1
        ret

; pk_entry(rbx=pk, ecx=level, rdx=index) -> rax entry address.
; Clobbers r8.
pk_entry:
        mov     eax, [rbx + PK_CAP0]
        mov     r8, rax
        shr     r8, cl
        add     rax, rax
        sub     rax, r8
        sub     rax, r8
        add     rax, rdx
        shl     rax, 3
        add     rax, [rbx + PK_STORE]
        ret

; peaks_level(rdi=pk, esi=level) -> rax entries, edx count
peaks_level:
        push    rbx
        mov     rbx, rdi
        mov     esi, esi
        xor     edx, edx
        mov     ecx, esi
        call    pk_entry
        xor     edx, edx
        cmp     esi, [rbx + PK_LEVELS]
        jae     .out
        mov     edx, [rbx + PK_COUNT + rsi*4]
.out:
        pop     rbx
        ret

; pk_close(rbx=pk): append the open bucket to level 0, carry, reset it, and
; shift the levels down when level 0 is full.
pk_close:
        push    r12
        mov     ecx, 0
        mov     edx, [rbx + PK_COUNT]
        call    pk_entry
        mov     edx, [rbx + PK_OPEN_MIN]
        mov     [rax], edx
        mov     edx, [rbx + PK_OPEN_MAX]
        mov     [rax + 4], edx
        inc     dword [rbx + PK_COUNT]
        mov     dword [rbx + PK_OPEN_N], 0
        mov     dword [rbx + PK_OPEN_MIN], F32_INF
        mov     dword [rbx + PK_OPEN_MAX], F32_NEG_INF
        xor     r12d, r12d                      ; level
.carry:
        mov     edx, [rbx + PK_COUNT + r12*4]
        test    edx, 1
        jnz     .full
        lea     eax, [r12 + 1]
        cmp     eax, [rbx + PK_LEVELS]
        jae     .full
        sub     edx, 2
        mov     ecx, r12d
        call    pk_entry                        ; pair at entries 2i, 2i + 1
        movss   xmm0, [rax]
        minss   xmm0, [rax + 8]
        movss   xmm1, [rax + 4]
        maxss   xmm1, [rax + 12]
        lea     ecx, [r12 + 1]
        mov     edx, [rbx + PK_COUNT + rcx*4]
        call    pk_entry
        movss   [rax], xmm0
        movss   [rax + 4], xmm1
        inc     r12d
        inc     dword [rbx + PK_COUNT + r12*4]
        jmp     .carry
.full:
        mov     eax, [rbx + PK_COUNT]
        cmp     eax, [rbx + PK_CAP0]
        jb      .out
        ; level k <- level k + 1; the width doubles
        shl     dword [rbx + PK_WIDTH], 1
        xor     r12d, r12d
.shift:
        lea     eax, [r12 + 1]
        cmp     eax, [rbx + PK_LEVELS]
        jae     .top
        mov     ecx, eax
        xor     edx, edx
        call    pk_entry
        mov     rsi, rax
        mov     ecx, r12d
        xor     edx, edx
        call    pk_entry
        mov     rdi, rax
        mov     ecx, [rbx + PK_COUNT + r12*4 + 4]
        mov     [rbx + PK_COUNT + r12*4], ecx
        rep     movsq
        inc     r12d
        jmp     .shift
.top:
        mov     dword [rbx + PK_COUNT + r12*4], 0
.out:
        pop     r12
        ret

; peaks_add(rdi=pk, rsi=f32 frames, rdx=frames)
peaks_add:
        push    rbx
        push    r12
        push    r13
        push    r14
        mov     rbx, rdi
        mov     r12, rsi
        mov     r13, rdx
        add     [rbx + PK_FRAMES], rdx
.bucket:
        test    r13, r13
        jz      .done
        mov     r14d, [rbx + PK_WIDTH]
        sub     r14d, [rbx + PK_OPEN_N]         ; frames to close the bucket
        cmp     r14, r13
        jbe     .run
        mov     r14, r13
.run:
        movss   xmm0, [rbx + PK_OPEN_MIN]
        movss   xmm1, [rbx + PK_OPEN_MAX]
        shufps  xmm0, xmm0, 0
        shufps  xmm1, xmm1, 0
        mov     ecx, [rbx + PK_CH]
        imul    rcx, r14                        ; samples
.quad:
        cmp     rcx, 4
        jb      .tail
        movups  xmm2, [r12]
        movaps  xmm3, xmm2
        minps   xmm2, xmm0                      ; NaN sample: keeps the running
        maxps   xmm3, xmm1                      ; value (second operand)
        movaps  xmm0, xmm2
        movaps  xmm1, xmm3
        add     r12, 16
        sub     rcx, 4
        jmp     .quad
.tail:
        test    rcx, rcx
        jz      .reduce
        movss   xmm2, [r12]
        movaps  xmm3, xmm2
        minss   xmm2, xmm0
        maxss   xmm3, xmm1
        movss   xmm0, xmm2
        movss   xmm1, xmm3
        add     r12, 4
        dec     rcx
        jmp     .tail
.reduce:
        movaps  xmm2, xmm0
        shufps  xmm2, xmm2, 0x4E
        minps   xmm0, xmm2
        movaps  xmm2, xmm0
        shufps  xmm2, xmm2, 0xB1
        minps   xmm0, xmm2
        movaps  xmm3, xmm1
        shufps  xmm3, xmm3, 0x4E
        maxps   xmm1, xmm3
        movaps  xmm3, xmm1
        shufps  xmm3, xmm3, 0xB1
        maxps   xmm1, xmm3
        movss   [rbx + PK_OPEN_MIN], xmm0
        movss   [rbx + PK_OPEN_MAX], xmm1
        add     [rbx + PK_OPEN_N], r14d
        sub     r13, r14
        mov     eax, [rbx + PK_OPEN_N]
        cmp     eax, [rbx + PK_WIDTH]
        jb      .bucket
        call    pk_close
        jmp     .bucket
.done:
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret

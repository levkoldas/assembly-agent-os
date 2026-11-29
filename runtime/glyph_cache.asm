; glyph_cache.asm - runtime-owned cache of outline glyph coverage masks.
;
; Ownership and concurrency
; -------------------------
; The render coordinator owns every entry point: the workspace task that
; builds a frame (paint_* calls) and runs render_prepare/render_execute.  No
; lock is needed because no other context calls in.  Tile workers on other
; CPUs only read the mask image of entries that the current frame obtained
; through glyph_cache_get; such entries carry an S3-FIFO epoch pin for the
; frame and cannot be evicted until glyph_cache_retire_frame, which
; render_begin calls after the previous frame's render_execute has joined
; every worker.  Mask storage comes from TLSF and is freed only on eviction.
;
; Key and representation
; ----------------------
; Entries are keyed exactly by {face descriptor address, glyph id, size in
; 16.16 pixels per em, horizontal subpixel bin 0..GLYPH_XBINS-1}.  The face
; record is the face instance's identity (runtime/text_faces.asm owns one
; record per FACE_ID); a face's variation instance is part of it, so a
; caller that changes a face's instance must first retire every entry for
; that face (the built-in faces are static instances, so the render owner
; never does).  The outline is scaled by round(size / unitsPerEm) in 16.16
; pixels per font unit (the rounding the renderer's advances use) and
; shifted xbin / 4 px right before rasterization: a glyph at pen x is drawn
; at whole pixel floor(q / 4) with xbin = q mod 4, q = round(4 x), i.e.
; quarter-pixel horizontal positioning with four cached variants per glyph
; (the four horizontal subpixel bins of Skia's SkStrikeSpec / SkGlyph
; subpixel positioning and WebRender's glyph rasterizer).  Vertical
; positions stay whole pixels.  Masks are A8 analytic area coverage from the
; sparse-strip rasterizer (strip_build + strip_fill_a8, lib/graphics/
; path.asm) over the face's flattened outline, nonzero rule, with the mask's
; GE_X/GE_Y relative to the whole-pixel origin.  Colour is applied at blend
; time by image_blend_mask.
;
; Policy and index: lib/containers/s3fifo_cache (S3-FIFO, Yang et al.,
; SOSP 2023), one instance over GLYPH_CAPACITY slots keyed
; {face address : xbin << 48 | gid << 32 | size}; entry i of glyph_entries is the
; payload of slot i.  Lookup is O(1) expected, eviction amortized O(1) when
; little is pinned.  UI labels re-use a small working set every frame (a hit
; is a frequency increment, no list movement); one-off glyphs from transient
; text leave through the small queue after about GLYPH_CAPACITY / 10 newer
; glyphs, and a glyph that comes back soon after is admitted to the main
; queue from the ghost queue.  Frame pins are S3_PIN_EPOCH pins; retiring
; the frame advances the epoch.
;
; Budgets: at most GLYPH_CAPACITY entries and GLYPH_BUDGET_BYTES of mask
; storage; one mask is at most GLYPH_MAX_DIM squared bytes; a byte-budget
; overrun evicts through the same policy.  Static memory: entries
; GLYPH_CAPACITY * GE_SIZE, the S3-FIFO context and its
; s3_bytes(GLYPH_CAPACITY) buffer, the FONT_WORK record, the pending
; rasters (GLYPH_PENDING_MAX records) and their outline lines
; (GLYPH_POOL_LINES, 2 MiB).
;
; Deferred rasterization.  A miss outlines the glyph, sizes and allocates
; its mask and queues the raster (its mask-relative lines in the line
; pool); rasterization (strip_build + strip_fill_a8 in the caller's strip
; scratch) runs later: as render task-graph nodes in parallel
; (glyph_cache_raster, one per pending index), or on the coordinator
; (glyph_cache_flush) for serial frames, when the queue or the pool is
; full, and at retirement for rasters no frame ran.  A raster runs only
; while no other code touches its entry; the pool and queue are reset at
; glyph_cache_retire_frame.  A glyph whose strips do not fit fails its
; frame once (GS_FAILED), then stays a negative GS_UNUSABLE entry.
;
; Entry points
;   glyph_cache_init(rdi = coordinator strip scratch, rsi = its bytes)
;       -> eax 0, 1 when the cache context cannot be built; the scratch
;       (render slot 0's) serves glyph_cache_flush
;   glyph_cache_pending() -> eax rasters queued this frame (indices 0..)
;   glyph_cache_raster(edi = index, rsi = strip scratch, rdx = bytes)
;       -> eax 0 or GLYPH_EUNUSABLE (the entry is GS_FAILED); any context
;       that owns the scratch, each index once
;   glyph_cache_flush() -> eax 0, or GLYPH_EUNUSABLE when a raster failed:
;       runs every still-pending raster on the coordinator
;   glyph_cache_get(face=rdi, gid=esi, size=edx 16.16 px/em, xbin=ecx)
;       -> rax entry, or rax = 0 with edx = GLYPH_EUNUSABLE (also for a gid
;       above 65535 or xbin >= GLYPH_XBINS) / GLYPH_EEXHAUSTED.  The entry is pinned
;       until the next glyph_cache_retire_frame.
;   glyph_cache_retire_frame() releases every pin of the finished frame.

format ELF64
use64

include 'defs.inc'
include 'graphics.inc'
include 'lib/graphics/font.inc'
include 'runtime/glyph_cache.inc'
include 'lib/containers/s3fifo_cache.inc'

extrn font_work_init
extrn s3_init
extrn s3_get
extrn s3_insert
extrn s3_evict
extrn s3_remove
extrn s3_pin
extrn s3_epoch_advance
extrn s3_count
extrn font_flatten_work
extrn image_init_packed
extrn strip_work_init
extrn strip_build
extrn strip_fill_a8
extrn tlsf_alloc
extrn tlsf_free

public glyph_cache_init
public glyph_cache_get
public glyph_cache_retire_frame
public glyph_cache_pending
public glyph_cache_raster
public glyph_cache_flush

section '.text' executable

s3_storage_bytes GLYPH_META_BYTES, GLYPH_CAPACITY

glyph_cache_init:
    sub rsp, 8
    mov qword [glyph_bytes], 0
    mov [glyph_coord_scratch], rdi
    mov [glyph_coord_bytes], rsi
    mov dword [glyph_pending_count], 0
    mov dword [glyph_pool_used], 0
    mov dword [glyph_failed_count], 0
    lea rdi, [glyph_work]
    mov esi, FONT_WORK_SIZE
    call font_work_init
    lea rdi, [glyph_ctx]
    lea rsi, [glyph_meta]
    mov edx, GLYPH_CAPACITY
    call s3_init
    add rsp, 8
    ret

; Release the finished frame: run rasters no frame ran, turn failed rasters
; into negative entries (mask freed), reset the queue, advance the epoch.
glyph_cache_retire_frame:
    push rbx
    call glyph_cache_flush
    xor ebx, ebx
.failed:
    cmp ebx, [glyph_failed_count]
    jae .reset
    mov rdi, [glyph_failed + rbx*8]
    inc ebx
    cmp dword [rdi + GE_STATE], GS_FAILED
    jne .failed
    mov dword [rdi + GE_STATE], GS_UNUSABLE
    mov eax, [rdi + GE_BYTES]
    sub [glyph_bytes], rax
    mov dword [rdi + GE_BYTES], 0
    mov rax, [rdi + GE_PIXELS]
    mov qword [rdi + GE_PIXELS], 0
    mov rdi, rax
    call tlsf_free
    jmp .failed
.reset:
    mov dword [glyph_failed_count], 0
    mov dword [glyph_pending_count], 0
    mov dword [glyph_pool_used], 0
    lea rdi, [glyph_ctx]
    pop rbx
    jmp s3_epoch_advance

glyph_cache_pending:
    mov eax, [glyph_pending_count]
    ret

; edi = pending index, rsi = strip scratch, rdx = its bytes -> eax 0 or
; GLYPH_EUNUSABLE.
glyph_cache_raster:
    push rbx
    push r12
    sub rsp, SW_SIZE + 24
    mov eax, edi
    imul rax, rax, GP_SIZE
    lea r12, [glyph_pending + rax]
    mov rbx, [r12 + GP_ENTRY]
    lea rdi, [rsp]
    call strip_work_init
    mov qword [rsp + SW_SIZE], 0    ; clip x0, y0
    mov eax, [rbx + GE_MASK + IMG_W]
    mov [rsp + SW_SIZE + 8], eax    ; clip x1 = w
    mov eax, [rbx + GE_MASK + IMG_H]
    mov [rsp + SW_SIZE + 12], eax   ; clip y1 = h
    lea rdi, [rsp]
    mov esi, [r12 + GP_LINES]
    shl rsi, 4
    lea rsi, [glyph_pool + rsi]
    mov edx, [r12 + GP_COUNT]
    mov ecx, PATH_RULE_NONZERO
    lea r8, [rsp + SW_SIZE]
    call strip_build
    test eax, eax
    jnz .fail
    ; stores every mask pixel, so the TLSF block needs no clearing
    lea rdi, [rsp]
    mov rsi, rbx
    call strip_fill_a8
    test eax, eax
    jnz .fail
    mov dword [rbx + GE_STATE], GS_READY
    xor eax, eax
    jmp .out
.fail:
    mov dword [rbx + GE_STATE], GS_FAILED
    mov eax, 1
    lock xadd [glyph_failed_count], eax
    mov [glyph_failed + rax*8], rbx
    mov eax, GLYPH_EUNUSABLE
.out:
    add rsp, SW_SIZE + 24
    pop r12
    pop rbx
    ret

; Coordinator: run every raster still GS_PENDING -> eax 0 / GLYPH_EUNUSABLE.
glyph_cache_flush:
    push rbx
    push r12
    sub rsp, 8
    xor ebx, ebx
    xor r12d, r12d
.next:
    cmp ebx, [glyph_pending_count]
    jae .done
    mov eax, ebx
    imul rax, rax, GP_SIZE
    mov rax, [glyph_pending + rax + GP_ENTRY]
    cmp dword [rax + GE_STATE], GS_PENDING
    jne .skip
    mov edi, ebx
    mov rsi, [glyph_coord_scratch]
    mov rdx, [glyph_coord_bytes]
    call glyph_cache_raster
    or r12d, eax
.skip:
    inc ebx
    jmp .next
.done:
    mov eax, r12d
    add rsp, 8
    pop r12
    pop rbx
    ret

; Cache key of the glyph being looked up: RSI = face (R12), RDX = xbin << 48
; | gid << 32 | size ([rsp + GK_XBIN], R13D < 65536, R14D).
macro glyph_key {
    mov rsi, r12
    mov edx, [rsp + GK_XBIN]
    shl edx, 16
    or edx, r13d
    shl rdx, 32
    or rdx, r14
}

; reg = address of the entry for slot idx (both 64-bit registers)
macro glyph_entry_addr reg, idx {
    imul reg, idx, GE_SIZE
    lea reg, [glyph_entries + reg]
}

GK_XBIN = 56

; Pending raster record (glyph_pending[i]).
GP_ENTRY = 0                        ; qword entry
GP_LINES = 8                        ; u32 first pool line
GP_COUNT = 12                       ; u32 lines
GP_SIZE  = 16                        ; u32 glyph_cache_get local: subpixel bin

glyph_cache_get:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 88
    mov r12, rdi
    mov r13d, esi
    mov r14d, edx
    mov [rsp + GK_XBIN], ecx
    ; OpenType glyph ids are u16 (maxp numGlyphs); four horizontal bins.
    cmp r13d, 0xFFFF
    ja .unusable
    cmp ecx, GLYPH_XBINS
    jae .unusable
    lea rdi, [glyph_ctx]
    glyph_key
    call s3_get
    cmp eax, S3_NONE
    je .miss
    mov ebx, eax
    glyph_entry_addr rax, rbx
    cmp dword [rax + GE_STATE], GS_UNUSABLE
    je .unusable                    ; a glyph whose raster failed
    lea rdi, [glyph_ctx]
    mov esi, ebx
    mov edx, S3_PIN_EPOCH
    call s3_pin
    glyph_entry_addr rax, rbx
    jmp .out
.miss:
    ; Outline the glyph into the cache's work record first: an unusable
    ; glyph must not evict anything.  Scale: round(size / unitsPerEm) in
    ; 16.16 pixels per font unit.
    movzx ecx, word [r12 + FONT_UPEM]
    test ecx, ecx
    jz .unusable
    mov eax, ecx
    shr eax, 1
    add rax, r14
    xor edx, edx
    div rcx
    mov rdx, rax
    shr rdx, 32
    jnz .unusable                   ; scale beyond u32 16.16
    mov ecx, eax
    lea rdi, [glyph_work]
    mov rsi, r12
    mov edx, r13d
    call font_flatten_work
    test eax, eax
    js .unusable
    mov [rsp + 0], eax              ; point count
    xor ebp, ebp                    ; mask bytes
    mov qword [rsp + 8], 0          ; x0, y0 (pixels)
    mov qword [rsp + 16], 0         ; w, h
    test eax, eax
    jz .sized
    ; Subpixel bin: the outline moves xbin / 4 px right (64 in 24.8).
    ; Pixel bounds: x in [floor(min x), ceil(max x)); device y = -y.
    mov ecx, eax
    mov ebx, [rsp + GK_XBIN]
    shl ebx, 6
    mov edx, 0x7FFFFFFF             ; min x
    mov r8d, 0x80000000             ; max x
    mov r9d, 0x7FFFFFFF             ; min y
    mov r10d, 0x80000000            ; max y
    xor eax, eax
.bounds:
    mov r11d, [glyph_work + FONT_WORK_POINTS_X + rax*4]
    add r11d, ebx
    mov [glyph_work + FONT_WORK_POINTS_X + rax*4], r11d
    cmp r11d, edx
    cmovl edx, r11d
    cmp r11d, r8d
    cmovg r8d, r11d
    mov r11d, [glyph_work + FONT_WORK_POINTS_Y + rax*4]
    cmp r11d, r9d
    cmovl r9d, r11d
    cmp r11d, r10d
    cmovg r10d, r11d
    inc eax
    cmp eax, ecx
    jb .bounds
    sar edx, 8                      ; x0 = floor(min x)
    add r8d, 255
    sar r8d, 8                      ; x1 = ceil(max x)
    neg r10d
    sar r10d, 8                     ; y0 = floor(-max y)
    neg r9d
    add r9d, 255
    sar r9d, 8                      ; y1 = ceil(-min y)
    sub r8d, edx
    sub r9d, r10d
    mov [rsp + 8], edx
    mov [rsp + 12], r10d
    test r8d, r8d
    jle .sized_empty
    test r9d, r9d
    jle .sized_empty
    cmp r8d, GLYPH_MAX_DIM
    ja .unusable
    cmp r9d, GLYPH_MAX_DIM
    ja .unusable
    mov [rsp + 16], r8d
    mov [rsp + 20], r9d
    mov ebp, r8d
    imul ebp, r9d
    jmp .sized
.sized_empty:
    mov qword [rsp + 8], 0
.sized:
    ; Admission: room for one more entry and its bytes.
.admit:
    lea rdi, [glyph_ctx]
    call s3_count
    cmp eax, GLYPH_CAPACITY
    jae .evict
    mov rax, [glyph_bytes]
    add rax, rbp
    cmp rax, GLYPH_BUDGET_BYTES
    jbe .admitted
.evict:
    call glyph_evict
    test eax, eax
    jz .exhausted
    jmp .admit
.admitted:
    xor eax, eax
    mov [rsp + 24], rax             ; pixels
    test ebp, ebp
    jz .take_entry
    mov edi, ebp
    call tlsf_alloc
    test rax, rax
    jz .exhausted
    mov [rsp + 24], rax
.take_entry:
    ; Absent (s3_get missed) and below capacity: a fresh slot.
    lea rdi, [glyph_ctx]
    glyph_key
    call s3_insert
    mov [rsp + 32], eax             ; slot
    glyph_entry_addr r15, rax
    mov rdi, r15
    xor eax, eax
    mov ecx, GE_SIZE / 8
    rep stosq
    mov rax, [rsp + 24]
    mov [r15 + GE_PIXELS], rax
    mov [r15 + GE_BYTES], ebp
    mov eax, [rsp + 8]
    mov [r15 + GE_X], eax
    mov eax, [rsp + 12]
    mov [r15 + GE_Y], eax
    test ebp, ebp
    jz .linked
    mov rdi, r15
    mov rsi, [rsp + 24]
    mov edx, [rsp + 16]
    mov ecx, [rsp + 20]
    mov r8d, IMG_FMT_A8
    mov r9d, ebp
    call image_init_packed
    cmp eax, 1
    jne .raster_fail
    ; Queue the raster: room for its lines (one per point) and a record,
    ; else run the queued rasters now and start the pool over.
    mov eax, [glyph_pool_used]
    add eax, [rsp + 0]
    cmp eax, GLYPH_POOL_LINES
    ja .flush
    cmp dword [glyph_pending_count], GLYPH_PENDING_MAX
    jb .queued
.flush:
    call glyph_cache_flush          ; failures stay GS_FAILED for retirement
    mov dword [glyph_pending_count], 0
    mov dword [glyph_pool_used], 0
.queued:
    ; Outline points (24.8, y up, glyph origin) to mask-relative f32 lines:
    ; x / 256 - x0 and -y / 256 - y0 put the mask's top-left pixel at 0.
    cvtsi2ss xmm6, dword [rsp + 8]
    cvtsi2ss xmm7, dword [rsp + 12]
    mov eax, 0x3B800000             ; 1/256
    movd xmm4, eax
    mov eax, 0xBB800000             ; -1/256
    movd xmm5, eax
    mov edi, [glyph_pool_used]
    shl rdi, 4
    lea rdi, [glyph_pool + rdi]
    xor r8d, r8d                    ; contour
    xor r9d, r9d                    ; contour start
.contour:
    cmp r8d, [glyph_work + FONT_WORK_CONTOUR_COUNT]
    jae .lines_done
    mov r10d, [glyph_work + FONT_WORK_CONTOUR_ENDS + r8*4]
    inc r8d
    cmp r10d, [rsp + 0]
    ja .raster_fail
    mov ecx, r9d
.edge:
    cmp ecx, r10d
    jae .contour_next
    lea edx, [rcx + 1]
    cmp edx, r10d
    cmovae edx, r9d
    cvtsi2ss xmm0, dword [glyph_work + FONT_WORK_POINTS_X + rcx*4]
    mulss xmm0, xmm4
    subss xmm0, xmm6
    movss [rdi + LINE_X0], xmm0
    cvtsi2ss xmm0, dword [glyph_work + FONT_WORK_POINTS_Y + rcx*4]
    mulss xmm0, xmm5
    subss xmm0, xmm7
    movss [rdi + LINE_Y0], xmm0
    cvtsi2ss xmm0, dword [glyph_work + FONT_WORK_POINTS_X + rdx*4]
    mulss xmm0, xmm4
    subss xmm0, xmm6
    movss [rdi + LINE_X1], xmm0
    cvtsi2ss xmm0, dword [glyph_work + FONT_WORK_POINTS_Y + rdx*4]
    mulss xmm0, xmm5
    subss xmm0, xmm7
    movss [rdi + LINE_Y1], xmm0
    add rdi, LINE_SIZE
    inc ecx
    jmp .edge
.contour_next:
    mov r9d, r10d
    jmp .contour
.lines_done:
    lea rdx, [glyph_pool]
    sub rdi, rdx
    shr rdi, 4                      ; pool lines used
    mov eax, [glyph_pending_count]
    imul rax, rax, GP_SIZE
    lea rcx, [glyph_pending + rax]
    mov [rcx + GP_ENTRY], r15
    mov eax, [glyph_pool_used]
    mov [rcx + GP_LINES], eax
    mov edx, edi
    sub edx, eax
    mov [rcx + GP_COUNT], edx
    mov [glyph_pool_used], edi
    inc dword [glyph_pending_count]
    mov dword [r15 + GE_STATE], GS_PENDING
.linked:
    ; Pin for the current frame.
    lea rdi, [glyph_ctx]
    mov esi, [rsp + 32]
    mov edx, S3_PIN_EPOCH
    call s3_pin
    mov eax, ebp
    add [glyph_bytes], rax
    mov rax, r15
    jmp .out
.raster_fail:
    mov rdi, [rsp + 24]
    call tlsf_free
    lea rdi, [glyph_ctx]
    glyph_key
    call s3_remove
.unusable:
    xor eax, eax
    mov edx, GLYPH_EUNUSABLE
    jmp .out
.exhausted:
    xor eax, eax
    mov edx, GLYPH_EEXHAUSTED
.out:
    add rsp, 88
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; Evict one unpinned entry -> eax 1 evicted, 0 none evictable.
glyph_evict:
    push rbx
    lea rdi, [glyph_ctx]
    xor esi, esi
    call s3_evict
    cmp eax, S3_NONE
    je .none
    glyph_entry_addr rbx, rax
    mov eax, [rbx + GE_BYTES]
    sub [glyph_bytes], rax
    mov rdi, [rbx + GE_PIXELS]
    call tlsf_free
    mov eax, 1
    pop rbx
    ret
.none:
    xor eax, eax
    pop rbx
    ret

section '.bss' writeable align 16
glyph_entries:  rb GLYPH_CAPACITY * GE_SIZE
glyph_ctx:      rb S3_SIZE
glyph_meta:     rb GLYPH_META_BYTES
glyph_bytes:    rq 1
align 16
glyph_work:     rb FONT_WORK_SIZE
glyph_coord_scratch: rq 1
glyph_coord_bytes: rq 1
glyph_pending_count: rd 1
glyph_pool_used: rd 1
glyph_failed_count: rd 1
align 16
glyph_pending:  rb GLYPH_PENDING_MAX * GP_SIZE
glyph_failed:   rq GLYPH_CAPACITY      ; entries whose raster failed this frame
glyph_pool:     rb GLYPH_POOL_LINES * LINE_SIZE

; image_cache.asm - decoded still-image surfaces keyed by (object, revision,
; decode scale), decoded in the background on media_task, and the GIF/WebP
; animation iterator.  API and records: image_cache.inc.
;
; Decision record
; ---------------
; Representation.  One S3-FIFO instance (lib/containers/s3fifo_cache; Yang,
; Zhang, Qiu, Yue, Rashmi, "FIFO queues are all you need for cache
; eviction", SOSP 2023) over IMGC_CAPACITY entries holds two kinds of entry
; under 16-byte keys {object id | code << 56, revision}:
;   header entries (code IMGC_INFO): the sniffed kind, EXIF orientation,
;       frame count and the display-oriented intrinsic size;
;   surface entries (code k = 0..3): the image decoded at scale 1/2^k, in
;       display orientation, with its Image record and vmap pages.
; Surface entries repeat the header fields, so a header evicted while a
; surface of the object is resident is rebuilt from that surface without
; reading the object again.  Keys carry the fs revision, so a rewritten
; object never matches an old surface; old revisions leave by eviction.
; Byte budget: the sum of resident surface pages plus the reservation of the
; decode in flight never exceeds imgc_budget (IMGC_BUDGET_BYTES in the
; image); a reservation evicts through the same S3-FIFO policy until it
; fits.  Header entries hold no bytes.  The encoded file, codec work and the
; full-size buffer of a reduced decode are transient media_task memory
; outside the budget (peak: file + work + 4 * decode pixels; at most
; IMGC_MAX_FILE + IMGC_MAX_PIXELS * 4 + codec work, which callers bound by
; the IMGC_MAX_* limits).
;
; Pins.  A queued or decoding entry and a surface held with IMGC_HOLD carry
; S3_PIN_HOLD; a surface returned READY without a hold, and every entry the
; media task publishes, carry an S3_PIN_EPOCH pin that imgc_frame_end
; releases (the render owner calls it after the frame that sampled the
; surfaces has finished, so a tile worker never reads an evicted surface).
; Unpinned entries are evictable.  When every candidate is pinned a decode
; fails with the transient IMGC_E_BUSY, delivered once and then forgotten so
; the next request retries.
;
; Decode scale.  The largest 2^-k (k <= 3) whose scaled size still covers
; the display size (imgc_select_scale): the renderer then only minifies by
; less than 2, which its area filter handles at full quality, while the
; surface is up to 64x smaller than the image.  JPEG decodes natively at
; 1/2^k (ITU-T T.81 scaled IDCT in codec_jpeg, libjpeg-turbo's
; scale_denom); PNG, GIF and WebP decode at full size and are reduced by an
; exact box filter over each 2^k x 2^k block (partial blocks at the right
; and bottom edges average their in-bounds pixels) in linear light with
; alpha weighting: out_a = round(sum a / n) and, when sum a > 0,
;   out_c = encode(round(sum(decode(c) * a) / sum a))
; with the color_srgb tables (decode: sRGB byte -> linear UNORM16, encode:
; nearest sRGB byte).  That is the straight colour of the average of the
; premultiplied linear pixels, so transparent pixels contribute no colour
; (no dark fringes) and colour is averaged in light, not in sRGB code
; values.  A request whose exact scale is not resident is served by a
; resident finer scale of the same revision (it also covers the display).
;
; Orientation.  JPEG EXIF Orientation (CIPA DC-008 / TIFF 6.0 tag 0x0112,
; values 1-8: the stored row 0 and column 0 are the visual top/left (1),
; top/right (2), bottom/right (3), bottom/left (4), left/top (5),
; right/top (6), right/bottom (7), left/bottom (8)) is applied once at
; decode: display (x, y) reads stored (sx, sy) with
;   1 (x, y)  2 (w-1-x, y)  3 (w-1-x, h-1-y)  4 (x, h-1-y)
;   5 (y, x)  6 (y, h-1-x)  7 (w-1-y, h-1-x)  8 (w-1-y, x)
; for a stored w x h image; 5-8 swap the dimensions.  The copy walks the
; source with a constant x and y byte step per orientation.
;
; Formats.  media_sniff picks PNG, JPEG, GIF or WebP; a still surface of an
; animation is its first composed frame; imga_* iterate every frame.
; Surfaces are BGRX when every pixel is opaque, else straight-alpha BGRA
; (image_cache.inc).
;
; Concurrency.  imgc_lock (ticket lock) guards the S3-FIFO context, every
; entry field, the decode queue, imgc_used and the waiter set.  Requesters
; (the UI task, boot checks) and media_task take it for O(1) work; no
; allocation, I/O or decode happens under it (evicted pages are freed after
; release).  An entry in IES_DECODING is written only by media_task, outside
; the lock, except IE_DW/IE_DH of a header entry, which requesters update
; under the lock and media_task reads under it.  The single decode job
; (imgc_job, MEDIA_JOB_IMAGE) runs on media_task (runtime/media_task.inc),
; one queued entry at a time: the step loads and probes it, the decode
; itself runs as a sequence of graphs on imgc_graph on the exec workers
; (runtime/exec.inc): an imgc_node prologue (imgc_decode: allocation, and
; the PNG/GIF decode), the JPEG and WebP codecs' own task graphs spread
; over every worker (JPEG: restart groups, the entropy/transform/output
; row pipeline and row bands, codec_jpeg.inc; WebP: the VP8 macroblock-row
; wavefront, alpha plane and output rows, codec_webp.inc) and an imgc_node
; epilogue (reduction, orientation).  The graph in flight owns the entry and imgc_jf until its
; completion resubmits the job; the next step submits the following graph
; or publishes.  Audio refills and video steps therefore never queue
; behind an image decode.  Codec participant work: one block per exec
; worker (cpu_count; JPEG JI_PART after the shared work, WebP WG_PART in
; JF_AUX), also outside the surface budget.
;
; Waiting.  A PENDING request registers its WAIT in a set of IMGC_WAITERS;
; every publication (header, surface or failure) completes and clears the
; whole set after the lock is released.  Requesters re-request after a wake
; (the owner-loop protocol of runtime/wait.inc), so a wake is a hint and
; one set serves every entry.
;
; Complexity: request, release and publication O(1) expected (S3-FIFO
; lookups; eviction amortized O(1), O(capacity) worst case with pins);
; decode O(file + pixels); box reduction O(source pixels), orientation
; O(output pixels).  Static memory: IMGC_CAPACITY * IE_SIZE entries (96 KiB),
; the S3-FIFO buffer and the IMGC_CAPACITY-entry queue.

format ELF64
use64

include 'defs.inc'
include 'graphics.inc'
include 'platform/spinlock.inc'
include 'runtime/wait.inc'
include 'runtime/media_task.inc'
include 'runtime/image_cache.inc'
include 'lib/containers/s3fifo_cache.inc'
include 'lib/media/sniff.inc'
include 'lib/compression/deflate.inc'
include 'lib/media/codec_png.inc'
include 'lib/media/codec_jpeg.inc'
include 'lib/media/codec_gif.inc'
include 'lib/media/codec_webp.inc'
include 'lib/containers/dag.inc'
include 'runtime/exec.inc'

public imgc_init
public imgc_request
public imgc_release
public imgc_frame_end
public imgc_used
public imgc_select_scale
public imgc_media_step
extrn exec_submit
extrn exec_run_serial
extrn wait_prepare
extrn wait_park
extrn sched_started
extrn gif_rebind
extrn webp_rebind
public imga_open
public imga_next
public imga_rewind
public imga_close
if defined BOOT_DIAGNOSTICS
public image_cache_self_test
public imgc_selftest_cases
public imgc_selftest_count
public imgc_selftest_anim_hash
end if

extrn s3_init
extrn s3_get
extrn s3_peek
extrn s3_insert
extrn s3_evict
extrn s3_remove
extrn s3_pin
extrn s3_epoch_advance
extrn media_submit
extrn wait_complete
extrn vmap_alloc
extrn vmap_free
extrn fs_stat
extrn fs_read
extrn media_sniff
extrn png_decode
extrn jpeg_info
extrn jpeg_start
extrn jpeg_node
extrn gif_info
extrn gif_begin
extrn gif_frame_next
extrn webp_info
extrn webp_begin
extrn webp_frame_next
extrn webp_frame_start
extrn webp_frame_node
extrn image_init_packed
extrn color_srgb_decode_u16
extrn color_srgb_encode_u8
extrn cpu_caps
extrn cpu_count
if defined BOOT_DIAGNOSTICS
extrn fs_find
extrn fs_create
extrn fs_write
extrn fs_delete_name
extrn time_now_ns
extrn time_sleep_ns
end if

; Entry payload (one per S3-FIFO slot).
IE_IMG     = 0                      ; Image record (surfaces, READY)
IE_OBJ     = 96                     ; u64
IE_REV     = 104                    ; u64
IE_BASE    = 112                    ; u64 surface pages (vmap) or 0
IE_PAGES   = 120                    ; u64
IE_STATE   = 128                    ; u8 IES_*
IE_SCALE   = 129                    ; u8 k, or IMGC_INFO for a header
IE_KIND    = 130                    ; u8 MEDIA_KIND_*
IE_ORIENT  = 131                    ; u8 EXIF orientation 1..8
IE_HOLDS   = 132                    ; u32 IMGC_HOLD count
IE_IW      = 136                    ; u32 intrinsic size, display orientation
IE_IH      = 140
IE_FRAMES  = 144                    ; u32
IE_ERROR   = 148                    ; u32 IMGC_E_* (IES_ERROR)
IE_DW      = 152                    ; u32 header: display size of the latest
IE_DH      = 156                    ;   request (picks the first surface), or
                                    ;   IE_DW = IMGC_NO_SURFACE (size only)
IE_SIZE    = 192

IES_FREE     = 0
IES_QUEUED   = 1
IES_DECODING = 2
IES_READY    = 3
IES_ERROR    = 4

IMGC_INFO  = 4                      ; key code of header entries
IMGC_NO_SURFACE = 0xFFFFFFFF        ; IE_DW of a header probed for its size only

; Probe record (imgc_probe).
PB_KIND    = 0                      ; u32 MEDIA_KIND_*
PB_W       = 4                      ; u32 stored size
PB_H       = 8
PB_ORIENT  = 12                     ; u32 1..8
PB_FRAMES  = 16
PB_LOOP    = 20
PB_WORK    = 24                     ; u64 PNG / WebP work bytes
PB_JWORK   = 32                     ; u64[4] JPEG shared work bytes per scale
PB_JPART   = 64                     ; u32[4] JPEG participant work bytes
PB_INFO    = 80                     ; codec info record (JI_SIZE bytes max)
PB_SIZE    = 144

; Object load record (imgc_load).
LD_BASE    = 0
LD_PAGES   = 8
LD_LEN     = 16
LD_SIZE    = 24

; media_task job frame (imgc_media_step, rbp-based).
JF_OBJ      = 0
JF_REV      = 8
JF_SRC      = 16                    ; LD record: file bytes
JF_SURF     = 40                    ; surface base, pages
JF_SURFPAGES = 48
JF_TMP      = 56                    ; full-size / stored-orientation buffer
JF_TMPPAGES = 64
JF_WORK     = 72                    ; codec work
JF_WORKPAGES = 80
JF_AUX      = 88                    ; GIF decoder + save buffer
JF_AUXPAGES = 96
JF_RESERVED = 104                   ; u64 budget bytes reserved
JF_FREE     = 112                   ; evicted pages to free: base, pages
JF_FREEPAGES = 120
JF_DST      = 128                   ; decode target
JF_SCALE    = 136                   ; u32
JF_DECW     = 140                   ; u32 decode buffer size
JF_DECH     = 144
JF_OW       = 148                   ; u32 surface size (display orientation)
JF_OH       = 152
JF_FMT      = 156
JF_NWAKE    = 160                   ; u32 WAITs to complete
JF_PHASE    = 164                   ; u32 IMGC_PH_* graph in flight
JF_KEY      = 168                   ; 16-byte key scratch
JF_WAKE     = 184                   ; IMGC_WAITERS u64
JF_PB       = 248                   ; PROBE record
JF_WD       = JF_PB + PB_SIZE       ; WEBP_DEC
JF_WF       = JF_WD + WEBPD_SIZE    ; WEBP_FRAME / GIF_FRAME
JF_PARTS    = (JF_WF + GIFF_SIZE + 7) and not 7 ; u64 codec participant work
JF_PSTRIDE  = JF_PARTS + 8          ; u64 bytes per participant
JF_SIZE     = (JF_PSTRIDE + 8 + 15) and not 15

; Graphs of one decode (JF_PHASE): the imgc_node prologue (imgc_decode),
; then the codec's own graphs (JPEG: jpeg_node, each emitted by the last;
; WebP: the frame's webp_frame_node graph, restarted with more work memory
; when a node reports WEBP_E_BUDGET), then the imgc_node epilogue
; (imgc_finish).
IMGC_PH_DECODE = 0
IMGC_PH_CODEC  = 1
IMGC_PH_FINISH = 2
IMGC_PH_RESTART = 3                 ; imgc_node: the WebP frame again with the
                                    ;   larger WEBPD_NEED (imgc_webp_start)
IMGC_CODEC_NEXT = -1                ; imgc_decode: the codec graphs follow

if WEBPF_SIZE > GIFF_SIZE | JI_SIZE > PB_SIZE - PB_INFO | GIFI_SIZE > PB_SIZE - PB_INFO
    err "probe/frame scratch too small"
end if
if WEBPI_SIZE > PB_SIZE - PB_INFO | PNGI_SIZE > PB_SIZE - PB_INFO
    err "probe scratch too small"
end if
if IE_IMG + IMG_SIZE > IE_OBJ
    err "entry layout"
end if
if WEBPD_SIZE > IA_FRAME - IA_WDEC | GIFF_SIZE > IA_CANVAS2 - IA_FRAME | WEBPF_SIZE > IA_CANVAS2 - IA_FRAME | IA_WAIT + W_SIZE > IA_GRAPH | IA_GRAPH + EXG_SIZE > IA_DAG | IA_DAG + DAG_NODE_SIZE > IA_REM
    err "IMGA layout"
end if

s3_storage_bytes IMGC_S3_BYTES, IMGC_CAPACITY

section '.text' executable

; ------------------------------------------------------------- helpers ----
; reg64/reg32 = the same register, slot32 = the slot (any 32-bit operand).
macro IMGC_ENTRY reg64, reg32, slot32 {
    mov reg32, slot32
    imul reg64, reg64, IE_SIZE
    add reg64, imgc_entries
}

; rdi = bytes, rsi = {base, pages} record -> rax base or 0.  At least one
; page.  Clobbers caller-saved registers.
imgc_alloc:
    push rbx
    mov rbx, rsi
    lea rax, [rdi + 4095]
    shr rax, 12
    jnz .some
    mov eax, 1
.some:
    mov [rbx + 8], rax
    mov rdi, rax
    call vmap_alloc
    mov [rbx], rax
    test rax, rax
    jnz .out
    mov qword [rbx + 8], 0
.out:
    pop rbx
    ret

; rdi = {base, pages} record: free and clear it when set.
imgc_free:
    push rbx
    mov rbx, rdi
    mov rdi, [rbx]
    test rdi, rdi
    jz .out
    mov rsi, [rbx + 8]
    call vmap_free
    mov qword [rbx], 0
    mov qword [rbx + 8], 0
.out:
    pop rbx
    ret

; edi = w, esi = h, edx = dw, ecx = dh -> eax k.
imgc_select_scale:
    xor eax, eax
    test edx, edx
    jz .out
    test ecx, ecx
    jz .out
    mov r10d, edx
    mov r11d, ecx
    mov r8d, IMGC_MAX_SCALE
.try:
    mov ecx, r8d
    mov r9d, 1
    shl r9d, cl
    dec r9d                         ; 2^k - 1
    mov eax, edi
    add rax, r9
    shr rax, cl                     ; ceil(w / 2^k)
    cmp rax, r10
    jb .smaller
    mov eax, esi
    add rax, r9
    shr rax, cl
    cmp rax, r11
    jb .smaller
    mov eax, r8d
    ret
.smaller:
    dec r8d
    jnz .try
    xor eax, eax
.out:
    ret

; ---------------------------------------------------- lock-held helpers ----
; rdi = WAIT or 0 -> eax 0 registered (or none), 1 the set is full.
imgc_waiter_add:
    xor eax, eax
    test rdi, rdi
    jz .out
    xor ecx, ecx
    mov edx, -1                     ; first free index
.scan:
    mov r8, [imgc_waiters + rcx * 8]
    cmp r8, rdi
    je .out
    test r8, r8
    jnz .next
    cmp edx, -1
    jne .next
    mov edx, ecx
.next:
    inc ecx
    cmp ecx, IMGC_WAITERS
    jb .scan
    cmp edx, -1
    je .full
    mov [imgc_waiters + rdx * 8], rdi
    ret
.full:
    mov eax, 1
.out:
    ret

; rdi = out[IMGC_WAITERS] -> eax count; the set is emptied.
imgc_waiters_take:
    xor eax, eax
    xor ecx, ecx
.loop:
    mov rdx, [imgc_waiters + rcx * 8]
    test rdx, rdx
    jz .next
    mov [rdi + rax * 8], rdx
    inc eax
    mov qword [imgc_waiters + rcx * 8], 0
.next:
    inc ecx
    cmp ecx, IMGC_WAITERS
    jb .loop
    ret

; rdi = WAIT array, esi = count: complete each (lock released).
imgc_wake:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12d, esi
    xor r13d, r13d
.loop:
    cmp r13d, r12d
    jae .out
    mov rdi, [rbx + r13 * 8]
    xor esi, esi
    call wait_complete
    inc r13d
    jmp .loop
.out:
    pop r13
    pop r12
    pop rbx
    ret

; Detach slot esi's payload: account its bytes and clear the entry.
; rdi = {base, pages} out record (receives the pages to free).  Clobbers
; rax, rcx, rdx.
imgc_detach:
    IMGC_ENTRY rax, eax, esi
    mov rcx, [rax + IE_BASE]
    mov [rdi], rcx
    mov rdx, [rax + IE_PAGES]
    mov [rdi + 8], rdx
    shl rdx, 12
    sub [imgc_bytes_used], rdx
    push rdi
    mov rdi, rax
    xor eax, eax
    mov ecx, IE_SIZE / 8
    rep stosq
    pop rdi
    ret

; rsi = key lo, rdx = key hi, rdi = {base, pages} record for an evicted
; payload -> eax slot (entry cleared, IE_OBJ/IE_REV set from the key) or
; S3_NONE when every entry is pinned.
imgc_insert:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 24
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    lea rdi, [imgc_ctx]
    call s3_insert
    cmp eax, S3_NONE
    jne .have
    lea rdi, [imgc_ctx]
    mov rsi, rsp
    call s3_evict
    cmp eax, S3_NONE
    je .out
    mov rdi, rbx
    mov esi, eax
    call imgc_detach
    lea rdi, [imgc_ctx]
    mov rsi, r12
    mov rdx, r13
    call s3_insert
.have:
    mov r14d, eax
    IMGC_ENTRY rdi, edi, eax
    mov rdx, rdi
    xor eax, eax
    mov ecx, IE_SIZE / 8
    rep stosq
    mov rax, r12
    shl rax, 8
    shr rax, 8
    mov [rdx + IE_OBJ], rax
    mov [rdx + IE_REV], r13
    mov eax, r14d
.out:
    add rsp, 24
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; esi = slot, edx = S3 pin mode.
imgc_pin:
    lea rdi, [imgc_ctx]
    jmp s3_pin

; esi = slot: append to the decode queue.
imgc_enqueue:
    mov eax, [imgc_qtail]
    mov [imgc_queue + rax * 4], esi
    inc eax
    cmp eax, IMGC_CAPACITY
    jb .nowrap
    xor eax, eax
.nowrap:
    mov [imgc_qtail], eax
    inc dword [imgc_qcount]
    ret

; ------------------------------------------------------------ requests ----
; rdi = budget bytes -> eax 0 / 1.
imgc_init:
    mov [imgc_budget], rdi
    mov dword [imgc_job + MJ_KIND], MEDIA_JOB_IMAGE
    lea rdi, [imgc_ctx]
    lea rsi, [imgc_s3buf]
    mov edx, IMGC_CAPACITY
    jmp s3_init

; -> rax bytes.
imgc_used:
    mov rax, [imgc_bytes_used]
    ret

imgc_frame_end:
    sub rsp, 8
    ticket_lock imgc_lock
    lea rdi, [imgc_ctx]
    call s3_epoch_advance
    ticket_unlock imgc_lock
    add rsp, 8
    ret

; edi = hold token -> eax 0 / 1.
imgc_release:
    push rbx
    ticket_lock imgc_lock
    mov ebx, 1
    cmp edi, IMGC_CAPACITY
    jae .out
    IMGC_ENTRY rax, eax, edi
    cmp byte [rax + IE_STATE], IES_READY
    jne .out
    cmp dword [rax + IE_HOLDS], 0
    je .out
    xor ebx, ebx
    dec dword [rax + IE_HOLDS]
    jnz .out
    mov esi, edi
    mov edx, S3_PIN_EPOCH           ; still in use by the current frame
    call imgc_pin
.out:
    ticket_unlock imgc_lock
    mov eax, ebx
    pop rbx
    ret

; Request frame (rsp-based).
RQ_FREE0   = 0                      ; {base, pages} x 2 evicted payloads
RQ_FREE1   = 16
RQ_SUBMIT  = 32                     ; u32 1: submit imgc_job
RQ_STATUS  = 36
RQ_K       = 40                     ; u32 selected scale
RQ_SIZE    = 56

; rdi = IMGC_REQ -> eax status.
imgc_request:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, RQ_SIZE
    mov rbx, rdi
    xor eax, eax
    mov [rsp + RQ_FREE0], rax
    mov [rsp + RQ_FREE0 + 8], rax
    mov [rsp + RQ_FREE1], rax
    mov [rsp + RQ_FREE1 + 8], rax
    mov [rsp + RQ_SUBMIT], eax
    mov [rbx + IR_KIND], eax
    mov [rbx + IR_IMAGE], rax
    mov [rbx + IR_WIDTH], rax
    mov [rbx + IR_FRAMES], rax
    mov dword [rbx + IR_HOLD], -1
    mov r14, [rbx + IR_OBJECT]
    mov r15, [rbx + IR_REV]
    mov rax, r14
    shr rax, 56
    jnz .bad_arg
    ticket_lock imgc_lock
    ; header entry
    mov rsi, IMGC_INFO
    shl rsi, 56
    or rsi, r14
    mov rdx, r15
    lea rdi, [imgc_ctx]
    call s3_get
    cmp eax, S3_NONE
    jne .have_info
    call .rebuild_info              ; from a resident surface, if any
    cmp eax, S3_NONE
    jne .have_info
    mov rsi, IMGC_INFO
    shl rsi, 56
    or rsi, r14
    mov rdx, r15
    lea rdi, [rsp + RQ_FREE0]
    call imgc_insert
    cmp eax, S3_NONE
    je .busy
    mov r12d, eax
    IMGC_ENTRY r13, r13d, eax
    mov byte [r13 + IE_STATE], IES_QUEUED
    mov byte [r13 + IE_SCALE], IMGC_INFO
    mov dword [r13 + IE_DW], IMGC_NO_SURFACE
    test dword [rbx + IR_FLAGS], IMGC_SIZE_ONLY
    jnz .header_queued
    mov eax, [rbx + IR_DISP_W]
    mov [r13 + IE_DW], eax
    mov eax, [rbx + IR_DISP_H]
    mov [r13 + IE_DH], eax
.header_queued:
    mov esi, r12d
    mov edx, S3_PIN_HOLD
    call imgc_pin
    mov esi, r12d
    call imgc_enqueue
    mov dword [rsp + RQ_SUBMIT], 1
    jmp .pending
.have_info:
    mov r12d, eax
    IMGC_ENTRY r13, r13d, eax
    movzx eax, byte [r13 + IE_STATE]
    cmp eax, IES_READY
    je .info_ready
    cmp eax, IES_ERROR
    je .error
    test dword [rbx + IR_FLAGS], IMGC_SIZE_ONLY
    jnz .pending
    mov eax, [rbx + IR_DISP_W]      ; the decode after the probe uses the
    mov [r13 + IE_DW], eax          ; latest display size
    mov eax, [rbx + IR_DISP_H]
    mov [r13 + IE_DH], eax
    jmp .pending
.info_ready:
    movzx eax, byte [r13 + IE_KIND]
    mov [rbx + IR_KIND], eax
    mov eax, [r13 + IE_IW]
    mov [rbx + IR_WIDTH], eax
    mov eax, [r13 + IE_IH]
    mov [rbx + IR_HEIGHT], eax
    mov eax, [r13 + IE_FRAMES]
    mov [rbx + IR_FRAMES], eax
    test dword [rbx + IR_FLAGS], IMGC_SIZE_ONLY
    jnz .ready_out
    mov edi, [r13 + IE_IW]
    mov esi, [r13 + IE_IH]
    mov edx, [rbx + IR_DISP_W]
    mov ecx, [rbx + IR_DISP_H]
    call imgc_select_scale
    mov [rsp + RQ_K], eax
    mov rbp, r13                    ; header entry
    ; surface entry at the selected scale
    mov esi, eax
    shl rsi, 56
    or rsi, r14
    mov rdx, r15
    lea rdi, [imgc_ctx]
    call s3_get
    cmp eax, S3_NONE
    je .no_surface
    mov r12d, eax
    IMGC_ENTRY r13, r13d, eax
    movzx eax, byte [r13 + IE_STATE]
    cmp eax, IES_READY
    je .ready
    cmp eax, IES_ERROR
    je .error
    jmp .pending
.no_surface:
    ; a resident finer scale covers the display too
    mov ecx, [rsp + RQ_K]
.finer:
    test ecx, ecx
    jz .new_surface
    dec ecx
    mov [rsp + RQ_K + 4], ecx
    mov esi, ecx
    shl rsi, 56
    or rsi, r14
    mov rdx, r15
    lea rdi, [imgc_ctx]
    call s3_peek
    mov ecx, [rsp + RQ_K + 4]
    cmp eax, S3_NONE
    je .finer
    IMGC_ENTRY rdx, edx, eax
    cmp byte [rdx + IE_STATE], IES_READY
    jne .finer
    mov esi, ecx
    shl rsi, 56
    or rsi, r14
    mov rdx, r15
    lea rdi, [imgc_ctx]
    call s3_get                     ; count the hit
    mov r12d, eax
    IMGC_ENTRY r13, r13d, eax
    jmp .ready
.new_surface:
    mov esi, [rsp + RQ_K]
    shl rsi, 56
    or rsi, r14
    mov rdx, r15
    lea rdi, [rsp + RQ_FREE1]
    call imgc_insert
    cmp eax, S3_NONE
    je .busy
    mov r12d, eax
    IMGC_ENTRY r13, r13d, eax
    mov byte [r13 + IE_STATE], IES_QUEUED
    mov eax, [rsp + RQ_K]
    mov [r13 + IE_SCALE], al
    mov al, [rbp + IE_KIND]
    mov [r13 + IE_KIND], al
    mov al, [rbp + IE_ORIENT]
    mov [r13 + IE_ORIENT], al
    mov rax, [rbp + IE_IW]          ; IW, IH
    mov [r13 + IE_IW], rax
    mov eax, [rbp + IE_FRAMES]
    mov [r13 + IE_FRAMES], eax
    mov esi, r12d
    mov edx, S3_PIN_HOLD
    call imgc_pin
    mov esi, r12d
    call imgc_enqueue
    mov dword [rsp + RQ_SUBMIT], 1
    jmp .pending
.ready:
    lea rax, [r13 + IE_IMG]
    mov [rbx + IR_IMAGE], rax
    movzx eax, byte [r13 + IE_SCALE]
    mov [rbx + IR_SCALE], eax
    test dword [rbx + IR_FLAGS], IMGC_HOLD
    jz .frame_pin
    inc dword [r13 + IE_HOLDS]
    mov [rbx + IR_HOLD], r12d
    mov esi, r12d
    mov edx, S3_PIN_HOLD
    call imgc_pin
    jmp .ready_out
.frame_pin:
    cmp dword [r13 + IE_HOLDS], 0
    jne .ready_out
    mov esi, r12d
    mov edx, S3_PIN_EPOCH
    call imgc_pin
.ready_out:
    mov dword [rsp + RQ_STATUS], IMGC_READY
    jmp .unlock
.error:
    mov eax, [r13 + IE_ERROR]
    mov [rsp + RQ_STATUS], eax
    cmp eax, IMGC_E_NOMEM
    je .forget
    cmp eax, IMGC_E_BUSY
    jne .unlock
.forget:
    ; transient: reported once, then retried by the next request
    mov rsi, [r13 + IE_OBJ]
    movzx eax, byte [r13 + IE_SCALE]
    shl rax, 56
    or rsi, rax
    mov rdx, [r13 + IE_REV]
    lea rdi, [imgc_ctx]
    call s3_remove
    mov rdi, r13
    xor eax, eax
    mov ecx, IE_SIZE / 8
    rep stosq
    jmp .unlock
.pending:
    mov rdi, [rbx + IR_WAIT]
    call imgc_waiter_add
    test eax, eax
    jnz .busy
    mov dword [rsp + RQ_STATUS], IMGC_PENDING
    jmp .unlock
.busy:
    mov dword [rsp + RQ_STATUS], IMGC_E_BUSY
.unlock:
    ticket_unlock imgc_lock
    lea rdi, [rsp + RQ_FREE0]
    call imgc_free
    lea rdi, [rsp + RQ_FREE1]
    call imgc_free
    cmp dword [rsp + RQ_SUBMIT], 0
    je .done
    lea rdi, [imgc_job]
    call media_submit
.done:
    mov eax, [rsp + RQ_STATUS]
    jmp .out
.bad_arg:
    mov eax, IMGC_E_ARG
.out:
    add rsp, RQ_SIZE
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
; Lock held, r14/r15 = object/revision: if a READY surface of any scale is
; resident, insert a READY header entry from its fields -> eax slot, else
; S3_NONE.  (Frame offsets +8 for the return address.)
.rebuild_info:
    xor ecx, ecx
.rb_scan:
    mov [rsp + 8 + RQ_K + 4], ecx
    mov esi, ecx
    shl rsi, 56
    or rsi, r14
    mov rdx, r15
    lea rdi, [imgc_ctx]
    call s3_peek
    mov ecx, [rsp + 8 + RQ_K + 4]
    cmp eax, S3_NONE
    je .rb_next
    IMGC_ENTRY rbp, ebp, eax
    cmp byte [rbp + IE_STATE], IES_READY
    je .rb_found
.rb_next:
    inc ecx
    cmp ecx, IMGC_MAX_SCALE
    jbe .rb_scan
    mov eax, S3_NONE
    ret
.rb_found:
    mov rsi, IMGC_INFO
    shl rsi, 56
    or rsi, r14
    mov rdx, r15
    lea rdi, [rsp + 8 + RQ_FREE0]
    call imgc_insert
    cmp eax, S3_NONE
    je .rb_out
    IMGC_ENTRY rdx, edx, eax
    mov byte [rdx + IE_STATE], IES_READY
    mov byte [rdx + IE_SCALE], IMGC_INFO
    mov cl, [rbp + IE_KIND]
    mov [rdx + IE_KIND], cl
    mov cl, [rbp + IE_ORIENT]
    mov [rdx + IE_ORIENT], cl
    mov rcx, [rbp + IE_IW]
    mov [rdx + IE_IW], rcx
    mov ecx, [rbp + IE_FRAMES]
    mov [rdx + IE_FRAMES], ecx
.rb_out:
    ret

; ------------------------------------------------------- object access ----
; rdi = object, rsi = revision, rdx = LD record (cleared by the caller),
; r9 = FS_OP of the calling task
; -> eax IMGC_READY or IMGC_E_*.  On failure LD may hold pages to free.
imgc_load:
    push rbx
    push r12
    push r13
    sub rsp, 16
    mov [rsp + 8], r9               ; FS_OP across fs_stat and imgc_alloc
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov rdi, rbx
    lea rsi, [r13 + LD_LEN]
    xor edx, edx
    mov rcx, rsp
    call fs_stat
    test eax, eax
    jnz .io
    cmp [rsp], r12
    jne .stale
    mov rax, [r13 + LD_LEN]
    test rax, rax
    jz .format
    cmp rax, IMGC_MAX_FILE
    ja .size
    mov rdi, rax
    mov rsi, r13
    call imgc_alloc
    test rax, rax
    jz .nomem
    mov rdi, rbx
    xor esi, esi
    mov rdx, rax
    mov ecx, [r13 + LD_LEN]
    mov r9, [rsp + 8]
    call fs_read
    cmp eax, [r13 + LD_LEN]
    jne .io
    mov rdi, rbx
    xor esi, esi
    xor edx, edx
    mov rcx, rsp
    call fs_stat
    test eax, eax
    jnz .io
    cmp [rsp], r12
    jne .stale                      ; rewritten while it was read
    xor eax, eax
    jmp .out
.io:
    mov eax, IMGC_E_IO
    jmp .out
.stale:
    mov eax, IMGC_E_STALE
    jmp .out
.format:
    mov eax, IMGC_E_FORMAT
    jmp .out
.size:
    mov eax, IMGC_E_SIZE
    jmp .out
.nomem:
    mov eax, IMGC_E_NOMEM
.out:
    add rsp, 16
    pop r13
    pop r12
    pop rbx
    ret

; rdi = bytes, rsi = length, rdx = PB record -> eax IMGC_READY / IMGC_E_*.
imgc_probe:
    push rbx
    push r12
    push r13
    mov r12, rdi
    mov r13, rsi
    mov rbx, rdx
    mov rdi, rbx
    xor eax, eax
    mov ecx, PB_SIZE / 8
    rep stosq
    mov dword [rbx + PB_ORIENT], 1
    mov dword [rbx + PB_FRAMES], 1
    mov rdi, r12
    mov rsi, r13
    xor edx, edx
    call media_sniff
    mov [rbx + PB_KIND], eax
    cmp eax, MEDIA_KIND_PNG
    je .png
    cmp eax, MEDIA_KIND_JPEG
    je .jpeg
    cmp eax, MEDIA_KIND_GIF
    je .gif
    cmp eax, MEDIA_KIND_WEBP
    je .webp
    mov eax, IMGC_E_FORMAT
    jmp .out
.png:
    ; query call: CODEC_EBUDGET with the geometry and work filled
    mov rdi, r12
    mov rsi, r13
    xor edx, edx
    xor ecx, ecx
    lea r8, [rbx + PB_INFO]
    xor r9d, r9d
    push 0
    push 0
    call png_decode
    add rsp, 16
    cmp eax, CODEC_EBUDGET
    jne .decode
    mov eax, [rbx + PB_INFO + PNGI_WIDTH]
    mov [rbx + PB_W], eax
    mov eax, [rbx + PB_INFO + PNGI_HEIGHT]
    mov [rbx + PB_H], eax
    mov rax, [rbx + PB_INFO + PNGI_WORK]
    mov [rbx + PB_WORK], rax
    jmp .dims
.jpeg:
    mov rdi, r12
    mov rsi, r13
    lea rdx, [rbx + PB_INFO]
    call jpeg_info
    test eax, eax
    jnz .decode
    mov eax, [rbx + PB_INFO + JI_WIDTH]
    mov [rbx + PB_W], eax
    mov eax, [rbx + PB_INFO + JI_HEIGHT]
    mov [rbx + PB_H], eax
    movzx eax, byte [rbx + PB_INFO + JI_ORIENTATION]
    mov [rbx + PB_ORIENT], eax
    xor ecx, ecx
.jwork:
    mov rax, [rbx + PB_INFO + JI_WORK + rcx * 8]
    mov [rbx + PB_JWORK + rcx * 8], rax
    mov eax, [rbx + PB_INFO + JI_PART + rcx * 4]
    mov [rbx + PB_JPART + rcx * 4], eax
    inc ecx
    cmp ecx, 4
    jb .jwork
    jmp .dims
.gif:
    mov rdi, r12
    mov rsi, r13
    lea rdx, [rbx + PB_INFO]
    call gif_info
    test eax, eax
    jnz .decode
    mov eax, [rbx + PB_INFO + GIFI_WIDTH]
    mov [rbx + PB_W], eax
    mov eax, [rbx + PB_INFO + GIFI_HEIGHT]
    mov [rbx + PB_H], eax
    mov eax, [rbx + PB_INFO + GIFI_FRAMES]
    mov [rbx + PB_FRAMES], eax
    mov eax, [rbx + PB_INFO + GIFI_LOOP]
    mov [rbx + PB_LOOP], eax
    jmp .dims
.webp:
    mov rdi, r12
    mov rsi, r13
    lea rdx, [rbx + PB_INFO]
    call webp_info
    test eax, eax
    jnz .decode
    mov eax, [rbx + PB_INFO + WEBPI_WIDTH]
    mov [rbx + PB_W], eax
    mov eax, [rbx + PB_INFO + WEBPI_HEIGHT]
    mov [rbx + PB_H], eax
    mov eax, [rbx + PB_INFO + WEBPI_FRAMES]
    mov [rbx + PB_FRAMES], eax
    mov eax, [rbx + PB_INFO + WEBPI_LOOP]
    mov [rbx + PB_LOOP], eax
    mov rax, [rbx + PB_INFO + WEBPI_WORK]
    mov [rbx + PB_WORK], rax
.dims:
    mov eax, [rbx + PB_W]
    dec eax
    cmp eax, IMGC_MAX_DIM
    jae .size
    mov eax, [rbx + PB_H]
    dec eax
    cmp eax, IMGC_MAX_DIM
    jae .size
    mov eax, [rbx + PB_ORIENT]
    dec eax
    cmp eax, 8
    jb .ok
    mov dword [rbx + PB_ORIENT], 1
.ok:
    xor eax, eax
    jmp .out
.size:
    mov eax, IMGC_E_SIZE
    jmp .out
.decode:
    mov eax, IMGC_E_DECODE
.out:
    pop r13
    pop r12
    pop rbx
    ret

; ------------------------------------------------------- pixel kernels ----
; rdi = RGBA pixels, rsi = count: swap R and B in place (-> BGRA).
imgc_swap_rb:
    test rsi, rsi
    jz .out
.loop:
    mov eax, [rdi]
    mov edx, eax
    shr edx, 16
    xor edx, eax
    and edx, 0xFF                   ; t = (R ^ B)
    xor eax, edx
    shl edx, 16
    xor eax, edx
    mov [rdi], eax
    add rdi, 4
    dec rsi
    jnz .loop
.out:
    ret

; rdi = pixels, rsi = count -> eax 1 when every alpha byte is 255.
imgc_opaque:
    mov eax, 0xFFFFFFFF
    test rsi, rsi
    jz .done
.loop:
    and eax, [rdi]
    add rdi, 4
    dec rsi
    jnz .loop
.done:
    shr eax, 24
    cmp eax, 0xFF
    sete al
    movzx eax, al
    ret

; rdi = source (w x h, pitch 4w), esi = w, edx = h, rcx = destination
; (pitch 4 * ceil(w / 2^k)), r8d = k >= 1: the alpha-weighted linear-light
; box reduction of the header.
imgc_reduce:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 88
    mov [rsp + 0], rdi              ; source
    mov [rsp + 8], esi              ; w
    mov [rsp + 12], edx             ; h
    mov [rsp + 16], rcx             ; destination cursor
    mov [rsp + 24], r8d             ; k
    mov dword [rsp + 28], 0         ; y0
.row:
    mov eax, [rsp + 28]
    cmp eax, [rsp + 12]
    jae .done
    mov ecx, [rsp + 24]
    mov edx, 1
    shl edx, cl
    add edx, eax
    cmp edx, [rsp + 12]
    jbe .y1
    mov edx, [rsp + 12]
.y1:
    mov [rsp + 32], edx             ; y1
    mov dword [rsp + 36], 0         ; x0
.col:
    mov eax, [rsp + 36]
    cmp eax, [rsp + 8]
    jae .row_done
    mov ecx, [rsp + 24]
    mov edx, 1
    shl edx, cl
    add edx, eax
    cmp edx, [rsp + 8]
    jbe .x1
    mov edx, [rsp + 8]
.x1:
    mov [rsp + 40], edx             ; x1
    xor r12d, r12d                  ; n
    xor r13d, r13d                  ; sum a
    xor r14d, r14d                  ; sum B * a
    xor r15d, r15d                  ; sum G * a
    xor ebp, ebp                    ; sum R * a
    mov r9d, [rsp + 28]             ; y
.by:
    mov eax, r9d
    mov r10d, [rsp + 8]
    imul rax, r10
    mov r10d, [rsp + 36]
    add rax, r10
    shl rax, 2
    add rax, [rsp + 0]              ; &src[y][x0]
    mov r11d, [rsp + 40]
    sub r11d, [rsp + 36]            ; block width
.bx:
    mov ebx, [rax]
    inc r12d
    mov edx, ebx
    shr edx, 24                     ; a
    add r13d, edx
    test edx, edx
    jz .bnext
    movzx ecx, bl
    movzx ecx, word [color_srgb_decode_u16 + rcx * 2]
    imul ecx, edx
    add r14, rcx
    movzx ecx, bh
    movzx ecx, word [color_srgb_decode_u16 + rcx * 2]
    imul ecx, edx
    add r15, rcx
    shr ebx, 16
    movzx ecx, bl
    movzx ecx, word [color_srgb_decode_u16 + rcx * 2]
    imul ecx, edx
    add rbp, rcx
.bnext:
    add rax, 4
    dec r11d
    jnz .bx
    inc r9d
    cmp r9d, [rsp + 32]
    jb .by
    ; output pixel
    xor ebx, ebx
    test r13d, r13d
    jz .store
    mov eax, r12d
    shr eax, 1
    add eax, r13d
    xor edx, edx
    div r12d
    shl eax, 24
    mov ebx, eax                    ; out alpha
    mov rcx, r13
    shr rcx, 1                      ; sum a / 2
    mov rax, rbp
    add rax, rcx
    xor edx, edx
    div r13
    movzx eax, byte [color_srgb_encode_u8 + rax]
    shl eax, 16
    or ebx, eax
    mov rax, r15
    add rax, rcx
    xor edx, edx
    div r13
    movzx eax, byte [color_srgb_encode_u8 + rax]
    shl eax, 8
    or ebx, eax
    mov rax, r14
    add rax, rcx
    xor edx, edx
    div r13
    movzx eax, byte [color_srgb_encode_u8 + rax]
    or ebx, eax
.store:
    mov rax, [rsp + 16]
    mov [rax], ebx
    add qword [rsp + 16], 4
    mov eax, [rsp + 40]
    mov [rsp + 36], eax
    jmp .col
.row_done:
    mov eax, [rsp + 32]
    mov [rsp + 28], eax
    jmp .row
.done:
    add rsp, 88
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rdi = source (stored order, w x h, pitch 4w), esi = w, edx = h,
; rcx = destination (pitch 4 * display width), r8d = orientation 1..8.
imgc_orient:
    push rbx
    push r12
    push r13
    push r14
    push r15
    lea r9, [imgc_orient_table + r8 * 8 - 8]
    mov r10d, esi                   ; w
    ; x step = 4 (ax + w bx), y step = 4 (ay + w by)
    movsx rax, byte [r9 + 0]        ; ax
    movsx r11, byte [r9 + 2]        ; bx
    imul r11, r10
    add rax, r11
    shl rax, 2
    mov r12, rax                    ; x step
    movsx rax, byte [r9 + 1]        ; ay
    movsx r11, byte [r9 + 3]        ; by
    imul r11, r10
    add rax, r11
    shl rax, 2
    mov r13, rax                    ; y step
    ; start = 4 (a0 (w - 1) + w b0 (h - 1))
    xor eax, eax
    cmp byte [r9 + 4], 0
    je .a0
    lea eax, [r10 - 1]
.a0:
    cmp byte [r9 + 5], 0
    je .b0
    lea r11d, [rdx - 1]
    imul r11, r10
    add rax, r11
.b0:
    lea rdi, [rdi + rax * 4]
    ; display size
    mov r14d, esi                   ; width
    mov r15d, edx                   ; height
    cmp r8d, 5
    jb .loop_rows
    xchg r14d, r15d
.loop_rows:
    test r15d, r15d
    jz .out
    mov rbx, rdi
    mov r11d, r14d
.px:
    mov eax, [rbx]
    mov [rcx], eax
    add rcx, 4
    add rbx, r12
    dec r11d
    jnz .px
    add rdi, r13
    dec r15d
    jmp .loop_rows
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ------------------------------------------------------------ media job ----
; rdi = MEDIA_JOB (imgc_job), r9 = media_task's FS_OP -> eax MJ_AGAIN while
; entries stay queued, else MJ_DONE.  media_task only.  One entry at a time:
; the step loads and probes it (file I/O stays on media_task), then submits
; the decode's graphs one after another on imgc_graph (JF_PHASE): the
; imgc_node prologue (imgc_decode: allocation, and for PNG/GIF the whole
; decode), for JPEG and WebP the codec's graphs (jpeg_node /
; webp_frame_node on every exec worker), then the imgc_node epilogue (imgc_finish: reduction or
; orientation, Image record).  Each graph's completion resubmits the job;
; the next step submits the following graph or publishes the surface or
; the failure.  The job frame (imgc_jf) and imgc_cur_* persist across those
; steps; while imgc_busy is set the graph's nodes own them.
imgc_media_step:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov [rsp], r9                   ; FS_OP for imgc_load
    lea rbp, [imgc_jf]
    cmp dword [imgc_busy], 0
    je .take
    cmp dword [imgc_graph + EXG_DONE], 0
    je .wait                        ; out: its completion resubmits the job
    call imgc_graph_done
    test eax, eax
    jz .take
    call imgc_submit
    test eax, eax
    jnz .wait                       ; the next graph is out
.take:
    lea rdi, [imgc_jf]
    xor eax, eax
    mov ecx, JF_SIZE / 8
    rep stosq
    ticket_lock imgc_lock
    cmp dword [imgc_qcount], 0
    je .empty
    mov eax, [imgc_qhead]
    mov r12d, [imgc_queue + rax * 4]
    inc eax
    cmp eax, IMGC_CAPACITY
    jb .nowrap
    xor eax, eax
.nowrap:
    mov [imgc_qhead], eax
    dec dword [imgc_qcount]
    IMGC_ENTRY r13, r13d, r12d
    mov byte [r13 + IE_STATE], IES_DECODING
    mov rax, [r13 + IE_OBJ]
    mov [rbp + JF_OBJ], rax
    mov rax, [r13 + IE_REV]
    mov [rbp + JF_REV], rax
    movzx eax, byte [r13 + IE_SCALE]
    mov [rbp + JF_SCALE], eax
    ticket_unlock imgc_lock
    mov r9, [rsp]
    call imgc_job_run
    test eax, eax
    jnz .wait                       ; the decode graph is out
    call imgc_job_free
    ticket_lock imgc_lock
    mov ebx, MJ_AGAIN
    cmp dword [imgc_qcount], 0
    jne .unlock
.empty:
    mov ebx, MJ_DONE
.unlock:
    ticket_unlock imgc_lock
    mov eax, ebx
    jmp .out
.wait:
    mov eax, MJ_DONE
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; The job's transient buffers (a published surface was taken out of JF_SURF).
imgc_job_free:
    sub rsp, 8
    lea rdi, [rbp + JF_SRC]
    call imgc_free
    lea rdi, [rbp + JF_TMP]
    call imgc_free
    lea rdi, [rbp + JF_WORK]
    call imgc_free
    lea rdi, [rbp + JF_AUX]
    call imgc_free
    lea rdi, [rbp + JF_SURF]
    call imgc_free
    lea rdi, [rbp + JF_FREE]
    call imgc_free
    add rsp, 8
    ret

; rbp = job frame, r12d = slot, r13 = entry (IES_DECODING), r9 = media_task's
; FS_OP -> eax 1 when the decode graph was submitted (imgc_busy), 0 when the
; job finished here.
imgc_job_run:
    sub rsp, 8
    mov rdi, [rbp + JF_OBJ]
    mov rsi, [rbp + JF_REV]
    lea rdx, [rbp + JF_SRC]
    call imgc_load
    test eax, eax
    jnz .fail
    mov rdi, [rbp + JF_SRC + LD_BASE]
    mov rsi, [rbp + JF_SRC + LD_LEN]
    lea rdx, [rbp + JF_PB]
    call imgc_probe
    test eax, eax
    jnz .fail
    cmp dword [rbp + JF_SCALE], IMGC_INFO
    jne .decode
    call imgc_publish_info
    test eax, eax
    jz .done                        ; no new surface to decode
.decode:
    mov [imgc_cur_slot], r12d
    mov [imgc_cur_entry], r13
    mov dword [rbp + JF_PHASE], IMGC_PH_DECODE
    add rsp, 8
    jmp imgc_submit
.fail:
    call imgc_publish_error
.done:
    xor eax, eax
    add rsp, 8
    ret

; rbp = job frame: submit imgc_graph for JF_PHASE (one imgc_node, or the
; codec's current graph) -> eax 1 when it is out (its completion resubmits
; the job), 0 when the job finished here: with every executor slot out the
; graphs run on media_task (exec_run_serial) and the result is published.
imgc_submit:
    sub rsp, 8
.again:
    lea rdi, [imgc_graph]
    cmp dword [rbp + JF_PHASE], IMGC_PH_CODEC
    je .codec
    lea rax, [imgc_dag]
    mov [rdi + EXG_NODES], rax
    mov [rdi + EXG_SUCC], rax       ; no successors are read
    lea rax, [imgc_dag_remaining]
    mov [rdi + EXG_REMAINING], rax
    mov dword [rdi + EXG_NNODES], 1
    mov qword [rdi + EXG_SCRATCH], 0
    mov qword [rdi + EXG_STRIDE], 0
    lea rax, [imgc_node]
    jmp .run
.codec:
    mov rcx, [rbp + JF_WORK]        ; the codec context: JG header first
    mov rax, [rcx + JG_NODES]
    mov [rdi + EXG_NODES], rax
    mov rax, [rcx + JG_SUCC]
    mov [rdi + EXG_SUCC], rax
    mov rax, [rcx + JG_REMAIN]
    mov [rdi + EXG_REMAINING], rax
    mov eax, [rcx + JG_NNODES]
    mov [rdi + EXG_NNODES], eax
    mov rax, [rbp + JF_PARTS]
    mov [rdi + EXG_SCRATCH], rax
    mov rax, [rbp + JF_PSTRIDE]
    mov [rdi + EXG_STRIDE], rax
    lea rax, [imgc_jpeg_node]
    cmp dword [rbp + JF_PB + PB_KIND], MEDIA_KIND_JPEG
    je .run
    lea rax, [imgc_webp_node]
.run:
    mov [rdi + EXG_RUN], rax
    mov dword [rdi + EXG_OWNER_KIND], EXO_MEDIA
    lea rax, [imgc_job]
    mov [rdi + EXG_OWNER_REF], rax
    mov qword [rdi + EXG_CONT], 0
    mov dword [rdi + EXG_NCELLS], 0
    mov dword [imgc_busy], 1
    call exec_submit
    test eax, eax
    jz .out
    lea rdi, [imgc_graph]           ; every executor slot is out: run it here
    call exec_run_serial
    call imgc_graph_done
    test eax, eax
    jnz .again
    add rsp, 8
    ret
.out:
    mov eax, 1
    add rsp, 8
    ret

; rbp = job frame: imgc_graph finished.  -> eax 1 when another graph of the
; decode follows (JF_PHASE set for imgc_submit), 0 when the surface or the
; failure was published and the job's buffers freed.
imgc_graph_done:
    sub rsp, 8
    mov dword [imgc_busy], 0
    mov r12d, [imgc_cur_slot]
    mov r13, [imgc_cur_entry]
    cmp dword [rbp + JF_PHASE], IMGC_PH_CODEC
    je .codec
    mov eax, [imgc_decode_status]
    cmp eax, IMGC_CODEC_NEXT
    jne .result
    mov dword [rbp + JF_PHASE], IMGC_PH_CODEC
    jmp .next
.codec:
    mov rax, [imgc_graph + EXG_ERR]
    cmp rax, EXEC_OK
    jne .codec_failed
    cmp dword [rbp + JF_PB + PB_KIND], MEDIA_KIND_JPEG
    jne .finish                     ; one WebP frame graph
    mov rax, [rbp + JF_WORK]
    cmp dword [rax + JG_NNODES], 0
    jne .next                       ; the codec emitted its next graph
.finish:
    mov dword [rbp + JF_PHASE], IMGC_PH_FINISH
    jmp .next
.codec_failed:
    ; a WebP node outgrew the work memory: the canvas is untouched, run the
    ; frame again with WEBPD_NEED bytes
    cmp eax, WEBP_E_BUDGET
    jne .decode_failed
    cmp dword [rbp + JF_PB + PB_KIND], MEDIA_KIND_WEBP
    jne .decode_failed
    mov rax, [rbp + JF_WORKPAGES]
    shl rax, 12
    cmp [rbp + JF_WD + WEBPD_NEED], rax
    jbe .decode_failed
    mov dword [rbp + JF_PHASE], IMGC_PH_RESTART
.next:
    mov eax, 1
    add rsp, 8
    ret
.decode_failed:
    mov eax, IMGC_E_DECODE
.result:
    test eax, eax
    jnz .fail
    call imgc_publish_surface
    jmp .free
.fail:
    call imgc_publish_error
.free:
    call imgc_job_free
    xor eax, eax
    add rsp, 8
    ret

; Node runner of imgc_graph's single node (EXG_RUN): the prologue
; (imgc_decode) or the epilogue (imgc_finish) of imgc_jf's entry; the status
; goes to imgc_decode_status for the step (a failed decode is a published
; result, not an executor failure) -> eax 0.
imgc_node:
    push rbp
    push r13
    sub rsp, 8
    lea rbp, [imgc_jf]
    mov r13, [imgc_cur_entry]
    cmp dword [rbp + JF_PHASE], IMGC_PH_FINISH
    je .finish
    cmp dword [rbp + JF_PHASE], IMGC_PH_RESTART
    je .restart
    call imgc_decode
    jmp .status
.restart:
    mov rdi, [rbp + JF_WD + WEBPD_NEED]
    call imgc_webp_start
    jmp .status
.finish:
    call imgc_finish
.status:
    mov [imgc_decode_status], eax
    xor eax, eax
    add rsp, 8
    pop r13
    pop rbp
    ret

; Node runners of the codec graphs: jpeg_node / webp_frame_node on the
; job's codec context (both at the page-aligned JF_WORK).
imgc_jpeg_node:
    mov rdi, [imgc_jf + JF_WORK]
    jmp jpeg_node

imgc_webp_node:
    mov rdi, [imgc_jf + JF_WORK]
    jmp webp_frame_node

; Fill the entry's header fields from JF_PB (r13).  Clobbers rax.
imgc_fill_header:
    mov eax, [rbp + JF_PB + PB_KIND]
    mov [r13 + IE_KIND], al
    mov eax, [rbp + JF_PB + PB_ORIENT]
    mov [r13 + IE_ORIENT], al
    mov eax, [rbp + JF_PB + PB_FRAMES]
    mov [r13 + IE_FRAMES], eax
    mov eax, [rbp + JF_PB + PB_W]
    mov [r13 + IE_IW], eax
    mov eax, [rbp + JF_PB + PB_H]
    mov [r13 + IE_IH], eax
    cmp dword [rbp + JF_PB + PB_ORIENT], 5
    jb .out
    mov [r13 + IE_IW], eax
    mov eax, [rbp + JF_PB + PB_W]
    mov [r13 + IE_IH], eax
.out:
    ret

; Header entry r13 probed: publish it and, unless a surface at the scale of
; the latest request exists, insert that surface entry (IES_DECODING) and
; make it the job's entry -> eax 1 (r12d/r13/JF_SCALE updated), else 0.
imgc_publish_info:
    push rbx
    push r14
    sub rsp, 8
    xor ebx, ebx
    ticket_lock imgc_lock
    call imgc_fill_header
    mov byte [r13 + IE_STATE], IES_READY
    mov esi, r12d
    mov edx, S3_PIN_EPOCH
    call imgc_pin
    lea rdi, [rbp + JF_WAKE]
    call imgc_waiters_take
    mov [rbp + JF_NWAKE], eax
    cmp dword [r13 + IE_DW], IMGC_NO_SURFACE
    je .unlock                      ; only the size was asked for
    mov edi, [r13 + IE_IW]
    mov esi, [r13 + IE_IH]
    mov edx, [r13 + IE_DW]
    mov ecx, [r13 + IE_DH]
    call imgc_select_scale
    mov r14d, eax
    mov rsi, r14
    shl rsi, 56
    or rsi, [rbp + JF_OBJ]
    mov rdx, [rbp + JF_REV]
    lea rdi, [imgc_ctx]
    call s3_peek
    cmp eax, S3_NONE
    jne .unlock
    mov rsi, r14
    shl rsi, 56
    or rsi, [rbp + JF_OBJ]
    mov rdx, [rbp + JF_REV]
    lea rdi, [rbp + JF_FREE]
    call imgc_insert
    cmp eax, S3_NONE
    je .unlock                      ; all pinned: the next request retries
    mov r12d, eax
    IMGC_ENTRY r13, r13d, eax
    call imgc_fill_header
    mov [r13 + IE_SCALE], r14b
    mov byte [r13 + IE_STATE], IES_DECODING
    mov [rbp + JF_SCALE], r14d
    mov esi, r12d
    mov edx, S3_PIN_HOLD
    call imgc_pin
    mov ebx, 1
.unlock:
    ticket_unlock imgc_lock
    lea rdi, [rbp + JF_WAKE]
    mov esi, [rbp + JF_NWAKE]
    call imgc_wake
    lea rdi, [rbp + JF_FREE]
    call imgc_free
    mov eax, ebx
    add rsp, 8
    pop r14
    pop rbx
    ret

; Surface decoded into JF_SURF: publish entry r13 READY.
imgc_publish_surface:
    sub rsp, 8
    ticket_lock imgc_lock
    mov rax, [rbp + JF_SURF]
    mov [r13 + IE_BASE], rax
    mov rax, [rbp + JF_SURFPAGES]
    mov [r13 + IE_PAGES], rax
    mov qword [rbp + JF_SURF], 0
    mov qword [rbp + JF_SURFPAGES], 0
    mov qword [rbp + JF_RESERVED], 0 ; the reservation is now the surface
    mov byte [r13 + IE_STATE], IES_READY
    mov esi, r12d
    mov edx, S3_PIN_EPOCH
    call imgc_pin
    lea rdi, [rbp + JF_WAKE]
    call imgc_waiters_take
    mov [rbp + JF_NWAKE], eax
    ticket_unlock imgc_lock
    lea rdi, [rbp + JF_WAKE]
    mov esi, [rbp + JF_NWAKE]
    call imgc_wake
    add rsp, 8
    ret

; eax = IMGC_E_*: entry r13 fails; its reservation is returned.
imgc_publish_error:
    push rbx
    mov ebx, eax
    ticket_lock imgc_lock
    mov rax, [rbp + JF_RESERVED]
    sub [imgc_bytes_used], rax
    mov qword [rbp + JF_RESERVED], 0
    mov byte [r13 + IE_STATE], IES_ERROR
    mov [r13 + IE_ERROR], ebx
    mov esi, r12d
    mov edx, S3_PIN_EPOCH
    call imgc_pin
    lea rdi, [rbp + JF_WAKE]
    call imgc_waiters_take
    mov [rbp + JF_NWAKE], eax
    ticket_unlock imgc_lock
    lea rdi, [rbp + JF_WAKE]
    mov esi, [rbp + JF_NWAKE]
    call imgc_wake
    pop rbx
    ret

; rdi = bytes -> eax IMGC_READY (JF_RESERVED set) / IMGC_E_SIZE /
; IMGC_E_BUSY.  Evicts through the S3-FIFO policy until the bytes fit.
imgc_reserve:
    push rbx
    sub rsp, 16
    mov rbx, rdi
    cmp rbx, [imgc_budget]
    ja .size
.again:
    ticket_lock imgc_lock
    mov rax, [imgc_bytes_used]
    add rax, rbx
    cmp rax, [imgc_budget]
    jbe .fits
    lea rdi, [imgc_ctx]
    mov rsi, rsp
    call s3_evict
    cmp eax, S3_NONE
    je .busy
    lea rdi, [rbp + JF_FREE]
    mov esi, eax
    call imgc_detach
    ticket_unlock imgc_lock
    lea rdi, [rbp + JF_FREE]
    call imgc_free
    jmp .again
.fits:
    mov [imgc_bytes_used], rax
    mov [rbp + JF_RESERVED], rbx
    ticket_unlock imgc_lock
    xor eax, eax
    jmp .out
.busy:
    ticket_unlock imgc_lock
    mov eax, IMGC_E_BUSY
    jmp .out
.size:
    mov eax, IMGC_E_SIZE
.out:
    add rsp, 16
    pop rbx
    ret

; Prologue of entry r13's decode at JF_SCALE: reserve and allocate a fresh
; surface (JF_SURF) and the decode buffers; PNG and GIF then decode and
; finish here, JPEG and WebP bind their codec context and leave its graphs
; to the step -> eax IMGC_READY, IMGC_CODEC_NEXT (JPEG, WebP) or IMGC_E_*.
imgc_decode:
    push rbx
    push r14
    push r15
    mov ecx, [rbp + JF_SCALE]
    mov eax, 1
    shl eax, cl
    dec eax
    mov edx, [rbp + JF_PB + PB_W]
    add edx, eax
    shr edx, cl                     ; stored scaled width
    mov r14d, edx
    mov edx, [rbp + JF_PB + PB_H]
    add edx, eax
    shr edx, cl
    mov r15d, edx                   ; stored scaled height
    mov [rbp + JF_OW], r14d
    mov [rbp + JF_OH], r15d
    cmp dword [rbp + JF_PB + PB_ORIENT], 5
    jb .oriented
    mov [rbp + JF_OW], r15d
    mov [rbp + JF_OH], r14d
.oriented:
    ; decode buffer: JPEG decodes at the scale, the others at full size
    mov [rbp + JF_DECW], r14d
    mov [rbp + JF_DECH], r15d
    cmp dword [rbp + JF_PB + PB_KIND], MEDIA_KIND_JPEG
    je .decsize
    mov eax, [rbp + JF_PB + PB_W]
    mov [rbp + JF_DECW], eax
    mov eax, [rbp + JF_PB + PB_H]
    mov [rbp + JF_DECH], eax
.decsize:
    mov eax, [rbp + JF_DECW]
    mov ecx, [rbp + JF_DECH]
    imul rax, rcx
    cmp rax, IMGC_MAX_PIXELS
    ja .size
    ; surface pages, reserved against the budget
    mov eax, [rbp + JF_OW]
    mov ecx, [rbp + JF_OH]
    imul rax, rcx
    shl rax, 2
    add rax, 4095
    shr rax, 12
    mov rbx, rax                    ; pages
    shl rax, 12
    mov rdi, rax
    call imgc_reserve
    test eax, eax
    jnz .out
    mov rdi, rbx
    shl rdi, 12
    lea rsi, [rbp + JF_SURF]
    call imgc_alloc
    test rax, rax
    jz .nomem
    ; direct decode into the surface, or through JF_TMP
    mov [rbp + JF_DST], rax
    mov eax, [rbp + JF_PB + PB_KIND]
    cmp eax, MEDIA_KIND_JPEG
    jne .not_jpeg_direct
    cmp dword [rbp + JF_PB + PB_ORIENT], 1
    je .target_ready
    jmp .use_tmp
.not_jpeg_direct:
    cmp dword [rbp + JF_SCALE], 0
    je .target_ready
.use_tmp:
    mov eax, [rbp + JF_DECW]
    mov ecx, [rbp + JF_DECH]
    imul rax, rcx
    lea rdi, [rax * 4]
    lea rsi, [rbp + JF_TMP]
    call imgc_alloc
    test rax, rax
    jz .nomem
    mov [rbp + JF_DST], rax
.target_ready:
    mov eax, [rbp + JF_PB + PB_KIND]
    cmp eax, MEDIA_KIND_JPEG
    je .jpeg
    cmp eax, MEDIA_KIND_PNG
    je .png
    cmp eax, MEDIA_KIND_GIF
    je .gif
    ; ---- WebP
    lea rdi, [rbp + JF_WD]
    mov rsi, [rbp + JF_SRC + LD_BASE]
    mov rdx, [rbp + JF_SRC + LD_LEN]
    mov rcx, [rbp + JF_DST]
    mov r8d, [rbp + JF_DECW]
    shl r8, 2
    call webp_begin
    test eax, eax
    jnz .decode_err
    mov rdi, [rbp + JF_PB + PB_WORK]
    call imgc_webp_start
    jmp .out
.gif:
    mov eax, [rbp + JF_DECW]
    mov ecx, [rbp + JF_DECH]
    imul rax, rcx
    lea rdi, [rax * 4 + GIF_DEC_SIZE]
    lea rsi, [rbp + JF_AUX]
    call imgc_alloc
    test rax, rax
    jz .nomem
    mov rdi, rax
    mov rsi, [rbp + JF_SRC + LD_BASE]
    mov rdx, [rbp + JF_SRC + LD_LEN]
    mov rcx, [rbp + JF_DST]
    mov r8d, [rbp + JF_DECW]
    shl r8, 2
    lea r9, [rax + GIF_DEC_SIZE]
    call gif_begin
    test eax, eax
    jnz .decode_err
    mov rdi, [rbp + JF_AUX]
    lea rsi, [rbp + JF_WF]
    call gif_frame_next
    test eax, eax
    jnz .decode_err
    jmp .finish
.png:
    mov rdi, [rbp + JF_PB + PB_WORK]
    lea rsi, [rbp + JF_WORK]
    call imgc_alloc
    test rax, rax
    jz .nomem
    mov rdi, [rbp + JF_SRC + LD_BASE]
    mov rsi, [rbp + JF_SRC + LD_LEN]
    mov rdx, [rbp + JF_DST]
    mov eax, [rbp + JF_DECW]
    mov ecx, [rbp + JF_DECH]
    imul rcx, rax
    shl rcx, 2
    lea r8, [rbp + JF_PB + PB_INFO]
    mov r9, [rbp + JF_WORK]
    push 0
    push qword [rbp + JF_PB + PB_WORK]
    call png_decode
    add rsp, 16
    test eax, eax
    jnz .decode_err
    mov rdi, [rbp + JF_DST]
    mov eax, [rbp + JF_DECW]
    mov esi, [rbp + JF_DECH]
    imul rsi, rax
    call imgc_swap_rb
.finish:
    call imgc_finish
    jmp .out
.jpeg:
    ; shared work, then one participant block per exec worker
    mov eax, [rbp + JF_SCALE]
    mov ecx, [rbp + JF_PB + PB_JPART + rax * 4]
    add rcx, 63
    and rcx, -64
    mov [rbp + JF_PSTRIDE], rcx
    mov edx, [cpu_count]
    imul rcx, rdx
    mov rbx, [rbp + JF_PB + PB_JWORK + rax * 8]
    add rbx, 63
    and rbx, -64
    lea rdi, [rbx + rcx]
    lea rsi, [rbp + JF_WORK]
    call imgc_alloc
    test rax, rax
    jz .nomem
    add rbx, rax
    mov [rbp + JF_PARTS], rbx
    mov rdi, rax
    mov ecx, [rbp + JF_SCALE]
    mov rsi, [rbp + JF_PB + PB_JWORK + rcx * 8]
    mov rdx, [rbp + JF_SRC + LD_BASE]
    mov rcx, [rbp + JF_SRC + LD_LEN]
    mov r8, [rbp + JF_DST]
    mov r9d, [rbp + JF_DECW]
    shl r9, 2
    mov eax, [cpu_caps]
    and eax, CAP_AVX2               ; JPEG_SIMD_AVX2 = 1
    push rax
    mov eax, [rbp + JF_SCALE]
    push rax
    call jpeg_start
    add rsp, 16
    test eax, eax
    jnz .decode_err
    mov eax, IMGC_CODEC_NEXT
    jmp .out
.size:
    mov eax, IMGC_E_SIZE
    jmp .out
.nomem:
    mov eax, IMGC_E_NOMEM
    jmp .out
.decode_err:
    mov eax, IMGC_E_DECODE
.out:
    pop r15
    pop r14
    pop rbx
    ret

; Epilogue of entry r13's decode (pixels in JF_DST): JPEG output is opaque
; and only reoriented, the others are box-reduced to JF_SCALE and checked
; for alpha; then the surface's Image record -> eax IMGC_READY or
; IMGC_E_DECODE.
imgc_finish:
    sub rsp, 8
    cmp dword [rbp + JF_PB + PB_KIND], MEDIA_KIND_JPEG
    jne .reduce
    mov dword [rbp + JF_FMT], IMG_FMT_BGRX
    mov rax, [rbp + JF_DST]
    cmp rax, [rbp + JF_SURF]
    je .image
    mov rdi, rax
    mov esi, [rbp + JF_DECW]
    mov edx, [rbp + JF_DECH]
    mov rcx, [rbp + JF_SURF]
    mov r8d, [rbp + JF_PB + PB_ORIENT]
    call imgc_orient
    jmp .image
.reduce:
    mov rax, [rbp + JF_DST]
    cmp rax, [rbp + JF_SURF]
    je .alpha
    mov rdi, rax
    mov esi, [rbp + JF_DECW]
    mov edx, [rbp + JF_DECH]
    mov rcx, [rbp + JF_SURF]
    mov r8d, [rbp + JF_SCALE]
    call imgc_reduce
.alpha:
    mov rdi, [rbp + JF_SURF]
    mov eax, [rbp + JF_OW]
    mov esi, [rbp + JF_OH]
    imul rsi, rax
    call imgc_opaque
    mov ecx, IMG_FMT_BGRA
    mov edx, IMG_FMT_BGRX
    test eax, eax
    cmovnz ecx, edx
    mov [rbp + JF_FMT], ecx
.image:
    lea rdi, [r13 + IE_IMG]
    mov rsi, [rbp + JF_SURF]
    mov edx, [rbp + JF_OW]
    mov ecx, [rbp + JF_OH]
    mov r8d, [rbp + JF_FMT]
    mov r9, [rbp + JF_SURFPAGES]
    shl r9, 12
    call image_init_packed
    mov ecx, eax
    xor eax, eax
    test ecx, ecx
    jnz .out
    mov eax, IMGC_E_DECODE
.out:
    add rsp, 8
    ret

; rdi = work bytes: bind the next WebP frame of the job's decoder (JF_WD) to
; fresh work memory (webp_frame_start), growing it while the codec reports
; WEBP_E_BUDGET, and allocate one WG_PART block per exec worker (JF_AUX)
; -> eax IMGC_CODEC_NEXT (the frame graph follows) or IMGC_E_*.
imgc_webp_start:
    push rbx
    mov rbx, rdi
.try:
    lea rdi, [rbp + JF_WORK]
    call imgc_free
    mov rdi, rbx
    lea rsi, [rbp + JF_WORK]
    call imgc_alloc
    test rax, rax
    jz .nomem
    lea rdi, [rbp + JF_WD]
    lea rsi, [rbp + JF_WF]
    mov rdx, rax
    mov rcx, [rbp + JF_WORKPAGES]
    shl rcx, 12
    call webp_frame_start
    test eax, eax
    jz .parts
    cmp eax, WEBP_E_BUDGET
    jne .bad
    mov rax, [rbp + JF_WD + WEBPD_NEED]
    mov rcx, [rbp + JF_WORKPAGES]
    shl rcx, 12
    cmp rax, rcx
    jbe .bad                        ; the codec asked for no more: invalid
    mov rbx, rax
    jmp .try
.parts:
    mov rax, [rbp + JF_WORK]        ; page aligned: the frame context
    mov rbx, [rax + WG_PART]
    add rbx, 63
    and rbx, -64
    mov [rbp + JF_PSTRIDE], rbx
    lea rdi, [rbp + JF_AUX]
    call imgc_free
    mov edi, [cpu_count]
    imul rdi, rbx
    lea rsi, [rbp + JF_AUX]
    call imgc_alloc
    test rax, rax
    jz .nomem
    mov [rbp + JF_PARTS], rax
    mov eax, IMGC_CODEC_NEXT
    jmp .out
.nomem:
    mov eax, IMGC_E_NOMEM
    jmp .out
.bad:
    mov eax, IMGC_E_DECODE
.out:
    pop rbx
    ret

; ---------------------------------------------------- animation iterator ----
; rdi = IMGA, rsi = object, rdx = revision, r9 = FS_OP of the calling task
; -> eax IMGC_READY / IMGC_E_*.
imga_open:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, PB_SIZE + 8
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov rdi, rbx
    xor eax, eax
    mov ecx, IA_SIZE / 8
    rep stosq
    mov rdi, r12
    mov rsi, r13
    lea rdx, [rbx + IA_SRC]         ; IA_SRC, IA_SRC_PAGES, IA_LEN = LD
    call imgc_load
    test eax, eax
    jnz .fail
    mov rdi, [rbx + IA_SRC]
    mov rsi, [rbx + IA_LEN]
    mov rdx, rsp
    call imgc_probe
    test eax, eax
    jnz .fail
    mov eax, [rsp + PB_KIND]
    mov [rbx + IA_KIND], eax
    cmp eax, MEDIA_KIND_GIF
    je .kind_ok
    cmp eax, MEDIA_KIND_WEBP
    je .kind_ok
    mov eax, IMGC_E_FORMAT
    jmp .fail
.kind_ok:
    mov eax, [rsp + PB_W]
    mov [rbx + IA_WIDTH], eax
    mov ecx, [rsp + PB_H]
    mov [rbx + IA_HEIGHT], ecx
    imul rax, rcx
    cmp rax, IMGC_MAX_PIXELS
    ja .size
    mov eax, [rsp + PB_FRAMES]
    mov [rbx + IA_FRAMES], eax
    mov eax, [rsp + PB_LOOP]
    mov [rbx + IA_LOOP], eax
    mov r14, [rsp + PB_WORK]
    mov eax, [rbx + IA_WIDTH]
    mov ecx, [rbx + IA_HEIGHT]
    imul rax, rcx
    lea rdi, [rax * 4]
    lea rsi, [rbx + IA_CANVAS]
    call imgc_alloc
    test rax, rax
    jz .nomem
    lea rdi, [rbx + IA_IMAGE]
    mov rsi, rax
    mov edx, [rbx + IA_WIDTH]
    mov ecx, [rbx + IA_HEIGHT]
    mov r8d, IMG_FMT_BGRA
    mov r9, [rbx + IA_CANVAS_PAGES]
    shl r9, 12
    call image_init_packed
    test eax, eax
    jz .decode
    mov rdi, [rbx + IA_CANVAS_PAGES]
    shl rdi, 12
    lea rsi, [rbx + IA_CANVAS2]
    call imgc_alloc
    test rax, rax
    jz .nomem
    mov rdi, r14                    ; WebP work
    cmp dword [rbx + IA_KIND], MEDIA_KIND_GIF
    jne .aux
    mov eax, [rbx + IA_WIDTH]
    mov ecx, [rbx + IA_HEIGHT]
    imul rax, rcx
    lea rdi, [rax * 4 + GIF_DEC_SIZE]
.aux:
    lea rsi, [rbx + IA_AUX]
    call imgc_alloc
    test rax, rax
    jz .nomem
    mov rdi, rbx
    call imga_rewind
    test eax, eax
    jnz .fail
    jmp .out
.size:
    mov eax, IMGC_E_SIZE
    jmp .fail
.decode:
    mov eax, IMGC_E_DECODE
    jmp .fail
.nomem:
    mov eax, IMGC_E_NOMEM
.fail:
    mov r14d, eax
    mov rdi, rbx
    call imga_close
    mov eax, r14d
.out:
    add rsp, PB_SIZE + 8
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; rdi = IMGA -> eax IMGC_READY / IMGC_E_DECODE.
imga_rewind:
    push rbx
    mov rbx, rdi
    call imga_settle
    mov dword [rbx + IA_PF], 0
    mov dword [rbx + IA_INDEX], 0
    mov dword [rbx + IA_DELAY_MS], 0
    mov rsi, [rbx + IA_SRC]
    mov rdx, [rbx + IA_LEN]
    mov rcx, [rbx + IA_CANVAS]
    mov r8d, [rbx + IA_WIDTH]
    shl r8, 2
    cmp dword [rbx + IA_KIND], MEDIA_KIND_GIF
    jne .webp
    mov rdi, [rbx + IA_AUX]
    lea r9, [rdi + GIF_DEC_SIZE]
    call gif_begin
    jmp .done
.webp:
    lea rdi, [rbx + IA_WDEC]
    call webp_begin
.done:
    test eax, eax
    jz .ok
    mov eax, IMGC_E_DECODE
    jmp .out
.ok:
    inc dword [rbx + IA_IMAGE + IMG_REVISION]
    xor eax, eax
.out:
    pop rbx
    ret

; rdi = IMGA -> eax IMGC_READY / IMGC_END / IMGC_E_DECODE / IMGC_E_NOMEM.
imga_next:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rdi
    cmp dword [rbx + IA_PF], 0
    je .sync
    call imga_settle
    mov dword [rbx + IA_PF], 0
.prefetched:
    mov eax, [rbx + IA_PF_STATUS]
    cmp dword [rbx + IA_KIND], MEDIA_KIND_GIF
    jne .pf_webp
    cmp eax, GIF_END
    je .end
    test eax, eax
    jnz .bad
    jmp .swap
.pf_webp:
    cmp eax, WEBP_END
    je .end
    cmp eax, WEBP_E_BUDGET
    je .pf_grow
    test eax, eax
    jnz .bad
.swap:
    ; the second canvas holds the new frame: show it
    mov rax, [rbx + IA_CANVAS]
    xchg rax, [rbx + IA_CANVAS2]
    mov [rbx + IA_CANVAS], rax
    mov rax, [rbx + IA_CANVAS_PAGES]
    xchg rax, [rbx + IA_CANVAS2_PAGES]
    mov [rbx + IA_CANVAS_PAGES], rax
    mov r12d, [rbx + IA_IMAGE + IMG_REVISION]
    lea rdi, [rbx + IA_IMAGE]
    mov rsi, [rbx + IA_CANVAS]
    mov edx, [rbx + IA_WIDTH]
    mov ecx, [rbx + IA_HEIGHT]
    mov r8d, IMG_FMT_BGRA
    mov r9, [rbx + IA_CANVAS_PAGES]
    shl r9, 12
    call image_init_packed
    mov [rbx + IA_IMAGE + IMG_REVISION], r12d
    jmp .frame
.pf_grow:
    call imga_grow
    test eax, eax
    jnz .out
    lea rdi, [rbx + IA_GRAPH]       ; compose the frame here, on the copy
    call imga_node
    jmp .prefetched
.sync:
    cmp dword [rbx + IA_KIND], MEDIA_KIND_GIF
    jne .webp
    mov rdi, [rbx + IA_AUX]
    lea rsi, [rbx + IA_FRAME]
    call gif_frame_next
    cmp eax, GIF_END
    je .end
    test eax, eax
    jnz .bad
    jmp .frame
.webp:
    lea rdi, [rbx + IA_WDEC]
    lea rsi, [rbx + IA_FRAME]
    mov rdx, [rbx + IA_AUX]
    mov rcx, [rbx + IA_AUX_PAGES]
    shl rcx, 12
    call webp_frame_next
    cmp eax, WEBP_END
    je .end
    cmp eax, WEBP_E_BUDGET
    je .grow
    test eax, eax
    jnz .bad
.frame:
    cmp dword [rbx + IA_KIND], MEDIA_KIND_GIF
    jne .webp_frame
    mov eax, [rbx + IA_FRAME + GIFF_INDEX]
    mov [rbx + IA_INDEX], eax
    mov eax, [rbx + IA_FRAME + GIFF_DELAY]
    imul eax, eax, 10
    mov [rbx + IA_DELAY_MS], eax
    jmp .ok
.webp_frame:
    mov eax, [rbx + IA_FRAME + WEBPF_INDEX]
    mov [rbx + IA_INDEX], eax
    mov eax, [rbx + IA_FRAME + WEBPF_DURATION]
    mov [rbx + IA_DELAY_MS], eax
.ok:
    inc dword [rbx + IA_IMAGE + IMG_REVISION]
    call imga_prefetch
    xor eax, eax
    jmp .out
.grow:
    ; the frame needs more work memory: the iterator is unchanged
    call imga_grow
    test eax, eax
    jnz .out
    jmp .webp
.end:
    mov eax, IMGC_END
    jmp .out
.bad:
    mov eax, IMGC_E_DECODE
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

; rbx = IMGA whose WebP frame reported WEBP_E_BUDGET: grow its work to
; WEBPD_NEED -> eax 0, IMGC_E_DECODE (no growth asked) or IMGC_E_NOMEM.
imga_grow:
    push r12
    mov r12, [rbx + IA_WDEC + WEBPD_NEED]
    mov rax, [rbx + IA_AUX_PAGES]
    shl rax, 12
    cmp r12, rax
    jbe .bad
    lea rdi, [rbx + IA_AUX]
    call imgc_free
    mov rdi, r12
    lea rsi, [rbx + IA_AUX]
    call imgc_alloc
    test rax, rax
    jz .nomem
    xor eax, eax
    pop r12
    ret
.bad:
    mov eax, IMGC_E_DECODE
    pop r12
    ret
.nomem:
    mov eax, IMGC_E_NOMEM
    pop r12
    ret

; rbx = IMGA showing a frame: submit the next one's composition on the
; second canvas (imga_node).  With the executor's table full nothing is
; submitted and the next imga_next decodes synchronously.
imga_prefetch:
    sub rsp, 8
    lea rdi, [rbx + IA_GRAPH]
    lea rax, [rbx + IA_DAG]
    mov qword [rax], 0              ; kind 0, flags 0
    mov qword [rax + 8], 0          ; npred 0, no successors
    mov [rdi + EXG_NODES], rax
    mov [rdi + EXG_SUCC], rax
    lea rax, [rbx + IA_REM]
    mov [rdi + EXG_REMAINING], rax
    mov dword [rdi + EXG_NNODES], 1
    mov qword [rdi + EXG_SCRATCH], 0
    mov qword [rdi + EXG_STRIDE], 0
    lea rax, [imga_node]
    mov [rdi + EXG_RUN], rax
    mov dword [rdi + EXG_OWNER_KIND], EXO_WAIT
    lea rax, [rbx + IA_WAIT]
    mov [rdi + EXG_OWNER_REF], rax
    mov qword [rdi + EXG_CONT], 0
    mov dword [rdi + EXG_NCELLS], 0
    mov dword [rbx + IA_PF], 1
    call exec_submit
    test eax, eax
    jz .out
    mov dword [rbx + IA_PF], 0      ; every executor slot is out
.out:
    add rsp, 8
    ret

; rbx = IMGA: wait until a submitted prefetch has finished (IA_PF stays).
; A task parks on IA_WAIT; boot context (no scheduler on this CPU yet: the
; boot self-test) polls EXG_DONE, as virtio_await polls there.
imga_settle:
    cmp dword [rbx + IA_PF], 0
    je .out
    sub rsp, 8
    call sched_started
    test eax, eax
    jnz .park
.poll:
    cmp dword [rbx + IA_GRAPH + EXG_DONE], 0
    jne .done
    pause
    jmp .poll
.park:
    lea rdi, [rbx + IA_WAIT]
    call wait_prepare               ; before the check: no lost completion
    cmp dword [rbx + IA_GRAPH + EXG_DONE], 0
    jne .done
    lea rdi, [rbx + IA_WAIT]
    mov rsi, WAIT_FOREVER
    call wait_park
.done:
    add rsp, 8
.out:
    ret

; Node runner of the prefetch graph (EXG_RUN): rdi = IA_GRAPH.  Copy the
; shown canvas to the second one, move the decoder there and compose the
; next frame -> eax 0 (the codec status goes to IA_PF_STATUS).
imga_node:
    push rbx
    lea rbx, [rdi - IA_GRAPH]
    mov rsi, [rbx + IA_CANVAS]
    mov rdi, [rbx + IA_CANVAS2]
    mov eax, [rbx + IA_WIDTH]
    mov ecx, [rbx + IA_HEIGHT]
    imul rcx, rax
    shl rcx, 2
    rep movsb
    cmp dword [rbx + IA_KIND], MEDIA_KIND_GIF
    jne .webp
    mov rdi, [rbx + IA_AUX]
    mov rsi, [rbx + IA_CANVAS2]
    call gif_rebind
    mov rdi, [rbx + IA_AUX]
    lea rsi, [rbx + IA_FRAME]
    call gif_frame_next
    jmp .status
.webp:
    lea rdi, [rbx + IA_WDEC]
    mov rsi, [rbx + IA_CANVAS2]
    call webp_rebind
    lea rdi, [rbx + IA_WDEC]
    lea rsi, [rbx + IA_FRAME]
    mov rdx, [rbx + IA_AUX]
    mov rcx, [rbx + IA_AUX_PAGES]
    shl rcx, 12
    call webp_frame_next
.status:
    mov [rbx + IA_PF_STATUS], eax
    xor eax, eax
    pop rbx
    ret

; rdi = IMGA.
imga_close:
    push rbx
    mov rbx, rdi
    call imga_settle
    lea rdi, [rbx + IA_SRC]
    call imgc_free
    lea rdi, [rbx + IA_CANVAS]
    call imgc_free
    lea rdi, [rbx + IA_CANVAS2]
    call imgc_free
    lea rdi, [rbx + IA_AUX]
    call imgc_free
    mov rdi, rbx
    xor eax, eax
    mov ecx, IA_SIZE / 8
    rep stosq
    pop rbx
    ret

; ------------------------------------------------------------ boot check ----
if defined BOOT_DIAGNOSTICS
; Fixture case record.
SC_DATA   = 0                       ; u64
SC_LEN    = 8                       ; u64
SC_DW     = 16                      ; u32 request display size
SC_DH     = 20
SC_IW     = 24                      ; u32 expected intrinsic (oriented) size
SC_IH     = 28
SC_SCALE  = 32                      ; u32 expected decode scale
SC_FMT    = 36                      ; u32 expected IMG_FMT_*
SC_HASH   = 40                      ; u64 FNV-1a 64 of the surface
SC_SIZE   = 48

ST_REQ    = 0
ST_IDS    = IR_SIZE                 ; u64 per case
ST_IMGA   = ST_IDS + 8 * 8
ST_FRAME  = ST_IMGA + IA_SIZE
ST_FSOP   = ST_FRAME + 8              ; the caller's FS_OP
ST_SIZE   = (ST_FSOP + 8 + 15) and not 15

; rdi = Image -> rax FNV-1a 64 over u32 width, height, format, then every
; row's 4 * width bytes.  The host test computes the same digest from
; reference decoders (tests/image_cache_test.c).
imgc_st_hash:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov rax, 0xCBF29CE484222325
    mov r8, 0x100000001B3
    lea rsi, [rbx + IMG_W]          ; W, H, FORMAT are consecutive u32s
    mov ecx, 12
    call .bytes
    mov r12d, [rbx + IMG_H]
    mov rsi, [rbx + IMG_PLANES]
    mov r13, [rsi + PLN_BASE]
.row:
    test r12d, r12d
    jz .done
    mov rsi, r13
    mov ecx, [rbx + IMG_W]
    shl ecx, 2
    call .bytes
    mov edx, [rbx + IMG_PITCH]
    add r13, rdx
    dec r12d
    jmp .row
.done:
    pop r13
    pop r12
    pop rbx
    ret
.bytes:
    test ecx, ecx
    jz .bytes_done
    movzx edx, byte [rsi]
    xor rax, rdx
    imul rax, r8
    inc rsi
    dec ecx
    jmp .bytes
.bytes_done:
    ret

; r9 = FS_OP of the calling context -> eax 0, BOOT_ONE_CPU (decodes run
; on tasks, and the only CPU's run queue starts after the boot checks), or
; the failing step (case * 16 + step).
image_cache_self_test:
    mov eax, BOOT_ONE_CPU
    cmp dword [cpu_count], 2
    jb .one_cpu
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, ST_SIZE + 8
    mov rbp, rsp
    mov [rbp + ST_FSOP], r9
    lea rdi, [rbp + ST_IDS]
    xor eax, eax
    mov ecx, 8
    rep stosq
    ; store every fixture as an object
    xor ebx, ebx
.store:
    cmp ebx, IMGC_ST_CASES
    jae .stored
    mov [imgc_st_name + IMGC_ST_NAME_DIGIT], bl
    add byte [imgc_st_name + IMGC_ST_NAME_DIGIT], '0'
    mov edi, 1
    lea rsi, [imgc_st_name]
    mov edx, IMGC_ST_NAME_LEN
    call fs_find
    test rax, rax
    jz .create
    mov edi, 1
    lea rsi, [imgc_st_name]
    mov edx, IMGC_ST_NAME_LEN
    mov r9, [rbp + ST_FSOP]
    call fs_delete_name
.create:
    mov edi, 1
    lea rsi, [imgc_st_name]
    mov edx, IMGC_ST_NAME_LEN
    mov ecx, 1
    lea r8, [rbp + ST_IDS + rbx * 8]
    mov r9, [rbp + ST_FSOP]
    call fs_create
    mov r15d, 1
    test eax, eax
    jnz .fail_case
    imul r12, rbx, SC_SIZE
    add r12, imgc_selftest_cases
    mov rdi, [rbp + ST_IDS + rbx * 8]
    xor esi, esi
    mov rdx, [r12 + SC_DATA]
    mov ecx, [r12 + SC_LEN]
    mov r9, [rbp + ST_FSOP]
    call fs_write
    mov r15d, 2
    cmp eax, [r12 + SC_LEN]
    jne .fail_case
    inc ebx
    jmp .store
.stored:
    ; request each through the media task and verify the surface
    xor ebx, ebx
.case:
    cmp ebx, IMGC_ST_CASES
    jae .anim
    imul r12, rbx, SC_SIZE
    add r12, imgc_selftest_cases
    lea rdi, [rbp + ST_REQ]
    xor eax, eax
    mov ecx, IR_SIZE / 8
    rep stosq
    mov rdi, [rbp + ST_IDS + rbx * 8]
    mov [rbp + ST_REQ + IR_OBJECT], rdi
    xor esi, esi
    xor edx, edx
    lea rcx, [rbp + ST_REQ + IR_REV]
    call fs_stat
    mov r15d, 3
    test eax, eax
    jnz .fail_case
    mov eax, [r12 + SC_DW]
    mov [rbp + ST_REQ + IR_DISP_W], eax
    mov eax, [r12 + SC_DH]
    mov [rbp + ST_REQ + IR_DISP_H], eax
    mov dword [rbp + ST_REQ + IR_FLAGS], IMGC_HOLD
    call time_now_ns
    mov r14, 10000000000            ; 10 s
    add r14, rax
.poll:
    lea rdi, [rbp + ST_REQ]
    call imgc_request
    cmp eax, IMGC_PENDING
    jne .answered
    call time_now_ns
    mov r15d, 4
    cmp rax, r14
    jae .fail_case
    mov edi, 1000000
    call time_sleep_ns
    jmp .poll
.answered:
    mov r15d, 5
    test eax, eax
    jnz .fail_case
    mov r15d, 6
    mov eax, [rbp + ST_REQ + IR_WIDTH]
    cmp eax, [r12 + SC_IW]
    jne .fail_release
    mov eax, [rbp + ST_REQ + IR_HEIGHT]
    cmp eax, [r12 + SC_IH]
    jne .fail_release
    mov r15d, 7
    mov eax, [rbp + ST_REQ + IR_SCALE]
    cmp eax, [r12 + SC_SCALE]
    jne .fail_release
    mov r15d, 8
    mov rdi, [rbp + ST_REQ + IR_IMAGE]
    mov eax, [rdi + IMG_FORMAT]
    cmp eax, [r12 + SC_FMT]
    jne .fail_release
    mov r15d, 9
    call imgc_st_hash
    cmp rax, [r12 + SC_HASH]
    jne .fail_release
    mov edi, [rbp + ST_REQ + IR_HOLD]
    call imgc_release
    mov r15d, 10
    test eax, eax
    jnz .fail_case
    inc ebx
    jmp .case
.anim:
    ; the animated fixture: two frames, then the end
    mov ebx, IMGC_ST_ANIM_CASE
    mov rdi, [rbp + ST_IDS + rbx * 8]
    xor esi, esi
    xor edx, edx
    lea rcx, [rbp + ST_FRAME]
    call fs_stat
    mov r15d, 11
    test eax, eax
    jnz .fail_case
    lea rdi, [rbp + ST_IMGA]
    mov rsi, [rbp + ST_IDS + rbx * 8]
    mov rdx, [rbp + ST_FRAME]
    mov r9, [rbp + ST_FSOP]
    call imga_open
    test eax, eax
    jnz .fail_case
    mov r15d, 12
    lea rdi, [rbp + ST_IMGA]
    call imga_next
    test eax, eax
    jnz .fail_anim
    cmp dword [rbp + ST_IMGA + IA_INDEX], 0
    jne .fail_anim
    mov r15d, 13
    lea rdi, [rbp + ST_IMGA]
    call imga_next
    test eax, eax
    jnz .fail_anim
    cmp dword [rbp + ST_IMGA + IA_INDEX], 1
    jne .fail_anim
    lea rdi, [rbp + ST_IMGA + IA_IMAGE]
    call imgc_st_hash
    cmp rax, [imgc_selftest_anim_hash]
    jne .fail_anim
    mov r15d, 14
    lea rdi, [rbp + ST_IMGA]
    call imga_next
    cmp eax, IMGC_END
    jne .fail_anim
    lea rdi, [rbp + ST_IMGA]
    call imga_close
    xor r15d, r15d
    xor ebx, ebx
    jmp .cleanup
.fail_anim:
    lea rdi, [rbp + ST_IMGA]
    call imga_close
    jmp .fail_case
.fail_release:
    mov edi, [rbp + ST_REQ + IR_HOLD]
    call imgc_release
.fail_case:
    shl ebx, 4
    or r15d, ebx
.cleanup:
    xor ebx, ebx
.delete:
    cmp ebx, IMGC_ST_CASES
    jae .out
    cmp qword [rbp + ST_IDS + rbx * 8], 0
    je .next_delete
    mov [imgc_st_name + IMGC_ST_NAME_DIGIT], bl
    add byte [imgc_st_name + IMGC_ST_NAME_DIGIT], '0'
    mov edi, 1
    lea rsi, [imgc_st_name]
    mov edx, IMGC_ST_NAME_LEN
    mov r9, [rbp + ST_FSOP]
    call fs_delete_name
.next_delete:
    inc ebx
    jmp .delete
.out:
    mov eax, r15d
    add rsp, ST_SIZE + 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
.one_cpu:
    ret
end if

section '.rodata' align 8
; EXIF orientation 1..8: ax, ay, bx, by (source x/y per display x/y),
; a0, b0 (source starts at x = w-1 / y = h-1), 2 pad bytes.
imgc_orient_table:
    db  1,  0,  0,  1, 0, 0, 0, 0   ; 1 (x, y)
    db -1,  0,  0,  1, 1, 0, 0, 0   ; 2 (w-1-x, y)
    db -1,  0,  0, -1, 1, 1, 0, 0   ; 3 (w-1-x, h-1-y)
    db  1,  0,  0, -1, 0, 1, 0, 0   ; 4 (x, h-1-y)
    db  0,  1,  1,  0, 0, 0, 0, 0   ; 5 (y, x)
    db  0,  1, -1,  0, 0, 1, 0, 0   ; 6 (y, h-1-x)
    db  0, -1, -1,  0, 1, 1, 0, 0   ; 7 (w-1-y, h-1-x)
    db  0, -1,  1,  0, 1, 0, 0, 0   ; 8 (w-1-y, x)

if defined BOOT_DIAGNOSTICS
; Fixtures (assets/spec/image/SOURCE): stills through imgc_request, the
; animated GIF also through imga_*.  Expected values are checked against
; libpng/libjpeg-turbo/giflib/libwebp decodes by tests/image_cache_test.c.
IMGC_ST_CASES = 5
IMGC_ST_ANIM_CASE = 2
imgc_selftest_count: dd IMGC_ST_CASES
align 8
imgc_selftest_cases:
    ; PNG 21x13 RGBA, display 10x6 -> scale 1/2, 11x7 BGRA
    dq imgc_fx_png, imgc_fx_png_end - imgc_fx_png
    dd 10, 6, 21, 13, 1, IMG_FMT_BGRA
    dq 0x5030ADE6E5E15907
    ; JPEG 33x17, EXIF orientation 6, display 9x17 -> 1/2, 9x17 BGRX
    dq imgc_fx_jpg, imgc_fx_jpg_end - imgc_fx_jpg
    dd 9, 17, 17, 33, 1, IMG_FMT_BGRX
    dq 0x0664C9999075FF80
    ; GIF 12x10, 2 frames with transparency: first frame, BGRA
    dq imgc_fx_gif, imgc_fx_gif_end - imgc_fx_gif
    dd 0, 0, 12, 10, 0, IMG_FMT_BGRA
    dq 0xA1A37B9AE25FE906
    ; WebP lossless 16x16 with alpha, BGRA
    dq imgc_fx_webpl, imgc_fx_webpl_end - imgc_fx_webpl
    dd 0, 0, 16, 16, 0, IMG_FMT_BGRA
    dq 0x994D9491773CED60
    ; WebP lossy 24x20 opaque, display 12x10 -> 1/2, 12x10 BGRX
    dq imgc_fx_webp, imgc_fx_webp_end - imgc_fx_webp
    dd 12, 10, 24, 20, 1, IMG_FMT_BGRX
    dq 0xDC1A3523D5E4B450
imgc_selftest_anim_hash:
    dq 0xD93078F588235F78
imgc_fx_png:   file 'assets/spec/image/imgc-rgba-21x13.png'
imgc_fx_png_end:
imgc_fx_jpg:   file 'assets/spec/image/imgc-orient6-33x17.jpg'
imgc_fx_jpg_end:
imgc_fx_gif:   file 'assets/spec/image/imgc-anim-12x10.gif'
imgc_fx_gif_end:
imgc_fx_webpl: file 'assets/spec/image/imgc-alpha-16x16.webp'
imgc_fx_webpl_end:
imgc_fx_webp:  file 'assets/spec/image/imgc-lossy-24x20.webp'
imgc_fx_webp_end:

section '.data' writeable
imgc_st_name: db "imgc-check-0"
IMGC_ST_NAME_LEN = $ - imgc_st_name
IMGC_ST_NAME_DIGIT = IMGC_ST_NAME_LEN - 1
end if

section '.bss' writeable align 64
; imgc_lock guards everything below except imgc_budget (set once at init)
; and imgc_job's MJ_* fields (media_task.inc).
imgc_entries:   rb IMGC_CAPACITY * IE_SIZE
imgc_s3buf:     rb IMGC_S3_BYTES
imgc_ctx:       rb S3_SIZE
align 8
imgc_lock:      rq 1
imgc_bytes_used: rq 1               ; resident + reserved surface bytes
imgc_budget:    rq 1
imgc_waiters:   rq IMGC_WAITERS
imgc_job:       rb MJ_SIZE
imgc_queue:     rd IMGC_CAPACITY    ; decode queue of entry slots
imgc_qhead:     rd 1
imgc_qtail:     rd 1
imgc_qcount:    rd 1
; the decode in flight (imgc_media_step)
align 16
imgc_jf:        rb JF_SIZE
imgc_graph:     rb EXG_SIZE
imgc_dag:       rb DAG_NODE_SIZE    ; zeroed: kind 0, no predecessors
imgc_dag_remaining: rd 1
imgc_cur_slot:  rd 1
imgc_busy:      rd 1                ; imgc_graph is out (media_task)
imgc_decode_status: rd 1
imgc_cur_entry: rq 1

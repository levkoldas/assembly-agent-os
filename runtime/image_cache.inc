; image_cache.inc - decoded still-image surfaces and animation iterators
; (runtime/image_cache.asm).  Design, ownership and complexity: the header
; of image_cache.asm.
;
; Surfaces are the renderer's packed image source format (graphics.inc
; Image record, plane 0): IMG_FMT_BGRX when every pixel is opaque, else
; IMG_FMT_BGRA with 8-bit sRGB colour and straight alpha - the sampler
; (lib/graphics/image.inc TEXEL_PREMUL) decodes and premultiplies in linear
; UNORM16, so 8-bit premultiplication here would lose precision and be
; applied twice.  Pitch is 4 * width.
;
; Entry points (SysV):
;   imgc_init(rdi = byte budget) -> eax 0, 1 when the S3-FIFO context cannot
;       be built.  Once, before media_task runs.
;   imgc_request(rdi = IMGC_REQ) -> eax IMGC_READY, IMGC_PENDING or
;       IMGC_E_*.  Fills the IR_* outputs.  Never blocks on decoding.
;       READY: IR_IMAGE is valid until the end of the current frame
;       (imgc_frame_end), or until imgc_release when IMGC_HOLD was set
;       (IR_HOLD is the token).  PENDING: decoding is queued; IR_WIDTH and
;       IR_HEIGHT are the display-oriented intrinsic size once the header has
;       been parsed (0 before), and IR_WAIT, when nonzero, is completed when
;       the header or the pixels become available (or the decode fails); the
;       caller then requests again.
;       With IMGC_SIZE_ONLY (layout passes) only the header is asked for:
;       READY with IR_KIND/IR_WIDTH/IR_HEIGHT/IR_FRAMES and IR_IMAGE = 0, or
;       PENDING while it is probed.
;   imgc_release(edi = IR_HOLD token) -> eax 0, 1 when the slot holds no
;       hold.
;   imgc_frame_end(): the render owner finished every use of the surfaces
;       returned since the previous call; their frame pins are released.
;   imgc_used() -> rax surface bytes resident or reserved for decoding.
;   imgc_select_scale(edi = width, esi = height, edx = display width,
;       ecx = display height) -> eax k: the largest k in 0..IMGC_MAX_SCALE
;       with ceil(width / 2^k) >= display width and ceil(height / 2^k) >=
;       display height; 0 when either display dimension is 0.
;   imgc_media_step(rdi = MEDIA_JOB, r9 = media_task's FS_OP) -> eax
;       MJ_DONE / MJ_AGAIN: media_task's image step (system/work_dispatch.asm
;       passes media_fs_op); one queued decode per call.  The FS_OP
;       (runtime/fs.inc) is the record the step reads objects with.
;
; Animation iterator (caller-owned IMGA record, driven by one caller
; task; the canvas is outside the cache budget, owned by the iterator):
;   imga_open(rdi = IMGA, rsi = object id, rdx = revision, r9 = FS_OP of
;       the calling task, runtime/fs.inc) -> eax IMGC_READY or IMGC_E_*.  GIF and WebP only (IMGC_E_FORMAT otherwise).  The
;       canvas (IA_IMAGE, IMG_FMT_BGRA straight alpha, IA_WIDTH x IA_HEIGHT)
;       starts transparent; IA_FRAMES and IA_LOOP are the container's.
;   Prefetch: after each frame imga_next submits the next one as a task
;   graph node (runtime/exec.inc) composing on the second canvas (a copy of
;   the shown one, codec rebind); the next imga_next swaps the canvases,
;   waiting only if that node has not finished.  imga_next, imga_rewind
;   and imga_close run on one task (they may park on IA_WAIT).
;   imga_next(rdi = IMGA) -> eax IMGC_READY (the next frame is composed on
;       the canvas, IA_INDEX / IA_DELAY_MS describe it, IMG_REVISION of the
;       canvas advanced), IMGC_END (all frames shown; the canvas keeps the
;       last; imga_rewind loops) or IMGC_E_DECODE / IMGC_E_NOMEM.
;       IA_DELAY_MS is the container's raw delay (GIF: 10 x the 1/100 s
;       field); the player applies its minimum frame delay.
;   imga_rewind(rdi = IMGA) -> eax IMGC_READY or IMGC_E_DECODE.
;   imga_close(rdi = IMGA): releases every buffer; the record may be reused.

IMGC_BUDGET_BYTES = 128 shl 20      ; production surface budget
IMGC_CAPACITY     = 512             ; entries: header records and surfaces
IMGC_MAX_SCALE    = 3               ; decode scales 1, 1/2, 1/4, 1/8
IMGC_MAX_DIM      = 16384           ; per axis
IMGC_MAX_PIXELS   = 1 shl 26        ; largest decode buffer (256 MiB)
IMGC_MAX_FILE     = 64 shl 20       ; largest encoded object
IMGC_WAITERS      = 8               ; distinct WAITs with pending requests

; Status codes (also IE_ERROR values)
IMGC_READY    = 0
IMGC_PENDING  = 1
IMGC_END      = 2                   ; imga_next: no further frame
IMGC_E_ARG    = 3                   ; object id >= 2^56
IMGC_E_IO     = 4                   ; object missing or read failed
IMGC_E_STALE  = 5                   ; the object no longer has that revision
IMGC_E_FORMAT = 6                   ; not PNG, JPEG, GIF or WebP
IMGC_E_DECODE = 7                   ; the codec rejected the stream
IMGC_E_SIZE   = 8                   ; above IMGC_MAX_* or the whole budget
IMGC_E_NOMEM  = 9                   ; transient: page allocation failed
IMGC_E_BUSY   = 10                  ; transient: every entry/byte is pinned,
                                    ; or IMGC_WAITERS other WAITs pending

; Request flags
IMGC_HOLD      = 1                  ; READY: pin until imgc_release
IMGC_SIZE_ONLY = 2                  ; header only: READY once the intrinsic
                                    ; size is known (IR_IMAGE = 0); no surface
                                    ; decode is queued

; IMGC_REQ record
IR_OBJECT  = 0                      ; u64 in: fs object id (< 2^56)
IR_REV     = 8                      ; u64 in: the object's revision (fs_stat)
IR_DISP_W  = 16                     ; u32 in: display size in pixels, 0 x 0
IR_DISP_H  = 20                     ;   for the intrinsic size
IR_WAIT    = 24                     ; u64 in: WAIT to complete, or 0
IR_FLAGS   = 32                     ; u32 in: IMGC_HOLD
IR_KIND    = 36                     ; u32 out: MEDIA_KIND_*, 0 until probed
IR_IMAGE   = 40                     ; u64 out: Image record when READY
IR_WIDTH   = 48                     ; u32 out: intrinsic size, display
IR_HEIGHT  = 52                     ;   orientation (EXIF applied)
IR_FRAMES  = 56                     ; u32 out: 1 still, > 1 animated
IR_SCALE   = 60                     ; u32 out: decode scale k of IR_IMAGE
IR_HOLD    = 64                     ; u32 out: hold token or 0xFFFFFFFF
IR_SIZE    = 72

; IMGA record (animation iterator)
IA_IMAGE    = 0                     ; Image record of the canvas (IMG_SIZE)
IA_SRC      = 96                    ; u64 encoded bytes (vmap)
IA_SRC_PAGES = 104
IA_LEN      = 112
IA_CANVAS   = 120                   ; u64 canvas pixels (vmap)
IA_CANVAS_PAGES = 128
IA_AUX      = 136                   ; u64 GIF decoder + save buffer, or WebP
IA_AUX_PAGES = 144                  ;   work (vmap)
IA_KIND     = 152                   ; u32 MEDIA_KIND_GIF / MEDIA_KIND_WEBP
IA_WIDTH    = 156
IA_HEIGHT   = 160
IA_FRAMES   = 164
IA_LOOP     = 168                   ; GIF: raw loop or GIF_LOOP_NONE; WebP: ANIM
IA_INDEX    = 172                   ; u32 frame on the canvas
IA_DELAY_MS = 176                   ; u32 its duration
IA_WDEC     = 184                   ; WEBP_DEC (96 bytes)
IA_FRAME    = 280                   ; GIF_FRAME / WEBP_FRAME (40 bytes)
IA_CANVAS2  = 320                   ; u64 second canvas (vmap): the next frame
IA_CANVAS2_PAGES = 328              ;   is composed here while IA_IMAGE shows
IA_PF       = 336                   ; u32 1: a prefetch graph ran or is out
IA_PF_STATUS = 340                  ; u32 its codec status
IA_WAIT     = 384                   ; WAIT (W_SIZE): the prefetch's owner
IA_GRAPH    = 448                   ; EXGRAPH (128 bytes)
IA_DAG      = 576                   ; one DAG_NODE
IA_REM      = 608                   ; u32 its countdown
IA_SIZE     = 640

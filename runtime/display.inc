; display.inc - presentation operation-request protocol.
;
; display_present(rdi = DRR record) is one step of the display coordinator.
; It returns DISPLAY_NEED_RENDER after filling the record with the image the
; caller must render, or DISPLAY_IDLE when no render work remains for this
; step.  The caller renders the request and reports the result with
; display_render_done(edi = status, 0 ok) before stepping again.  Frame,
; resize, and recovery renders all travel through this one request.

DISPLAY_IDLE            = 0
DISPLAY_NEED_RENDER     = 1

; Render request record, filled by display_present.
DRR_IMAGE               = 0     ; qword Image record to render into
DRR_MAP                 = 8     ; qword tile damage bitmap (64-bit row words)
DRR_TILES_X             = 16    ; u32 32-pixel tile columns
DRR_TILES_Y             = 20    ; u32 32-pixel tile rows
DRR_SIZE                = 24

; display_resize_workspace_status while the queued resize has not finished.
DISPLAY_RESIZE_PENDING  = -1

; pointer_map.inc - pure pointer coordinate mapping.
;
; Caller-owned 48-byte pointer snapshot produced by input_pointer_snapshot:
;   +0  u32 x            absolute axis value or raw device position
;   +4  u32 y
;   +8  u32 buttons      bit0 left, bit1 right, bit2 middle
;   +12 i32 wheel        detents since the previous snapshot
;   +16 u32 ready
;   +20 u32 minx
;   +24 u32 maxx
;   +28 u32 miny
;   +32 u32 maxy
;   +36 u32 kind         0 none, 1 keyboard, 2 tablet, 3 touch, 4 mouse
;   +40 i32 dx           relative motion since the previous snapshot
;   +44 i32 dy
;
; The mapping routines are pure: they read the snapshot and write only the
; caller's two-u32 output record.  They never allocate, retain pointers, or
; import drivers or display code.  All arithmetic is 64-bit with explicit
; clamping; each call is O(1) time and O(1) space.

POINTER_SNAPSHOT_SIZE = 48
PS_X        = 0
PS_Y        = 4
PS_BUTTONS  = 8
PS_WHEEL    = 12
PS_READY    = 16
PS_MINX     = 20
PS_MAXX     = 24
PS_MINY     = 28
PS_MAXY     = 32
PS_KIND     = 36
PS_DX       = 40
PS_DY       = 44

POINTER_KIND_NONE    = 0
POINTER_KIND_KEYBOARD = 1
POINTER_KIND_TABLET  = 2
POINTER_KIND_TOUCH   = 3
POINTER_KIND_MOUSE   = 4

assert POINTER_SNAPSHOT_SIZE = 48

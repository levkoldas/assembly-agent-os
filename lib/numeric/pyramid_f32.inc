; pyramid_f32.inc - packed half-resolution image pyramid.
;
; Context (72 bytes, caller-owned):
;   +0  base           const f32* base image
;   +8  width          u64, > 0
;   +16 height         u64, > 0
;   +24 level_ptrs     f32*[capacity] output; level 0 is base
;   +32 level_capacity u64, >= 1
;   +40 scratch        f32* caller scratch
;   +48 arena          f32* caller storage for levels 1..n-1
;   +56 level_count    u64 output
;   +64 size           u64
;
;   pyramid_build_f32(rdi=context) -> EAX
;
; Level 0 is `base`. Reduced levels are packed in `arena`: level 1 starts at
; arena, and each later level begins immediately after the previous reduced
; level's width*height floats. `level_ptrs[i]` is written for each built level.
; The scratch array must hold ceil(width/2)*height f32 values for the base
; reduction; every later level is smaller. The caller supplies all storage and
; the kernel performs no allocation. `arena` may be null only when no reduction
; is required (width == height == 1).
;
; The builder stops when both dimensions are 1 or when level_capacity levels
; have been produced. Thus a bounded capacity can return a valid prefix of the
; pyramid; `level_count` reports exactly how many levels were written.
;
; Each reduction is the separable [1,4,6,4,1]/16 kernel from
; downsample2_f32.inc with edge clamping. An uncompressed full pyramid needs
; less than 4/3 of the base image (plus level pointer storage); dimensions are
; explicit so the caller can account exact bytes.
;
; Status: 0 success, 1 invalid argument.

PY_BASE         = 0
PY_WIDTH        = 8
PY_HEIGHT       = 16
PY_LEVEL_PTRS   = 24
PY_LEVEL_CAP    = 32
PY_SCRATCH      = 40
PY_ARENA        = 48
PY_LEVEL_COUNT  = 56
PY_SIZE_FIELD   = 64
PY_SIZE         = 72

PY_OK           = 0
PY_EINVAL       = 1

assert PY_SIZE = 72

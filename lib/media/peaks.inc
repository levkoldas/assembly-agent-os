; peaks.inc - streaming min/max peak pyramid for waveform display
; (lib/media/peaks.asm).
;
; Level 0 holds one {f32 min, f32 max} entry per PK_WIDTH input frames (all
; channels of the frame); level k + 1 entry i is the union of level k
; entries 2i and 2i + 1, so a view of any zoom reads the level whose bucket
; is closest to one pixel.  Built incrementally as frames are decoded:
; O(1) amortized per sample, storage fixed at init.  PK_WIDTH starts at
; PEAKS_BASE_WIDTH (256 frames); when level 0 is full, every level moves
; down one (level k <- level k + 1, an O(stored entries) copy) and PK_WIDTH
; doubles, so a stream of any length fits the caller's storage with the
; finest resolution that storage allows.  Pure library; caller-owned state.
;
;   peaks_init(rdi=PEAKS*, rsi=storage, rdx=storage bytes, ecx=channels
;              1..8) -> eax 0, or 1 (null pointers, bad channel count or
;              storage below PEAKS_MIN_BYTES).  Level 0 capacity is the
;              largest power of two C with 16 * C <= bytes; level k holds
;              C >> k entries; levels continue down to one entry.
;   peaks_add(rdi=PEAKS*, rsi=f32 interleaved frames, rdx=frames)
;              NaN samples are ignored by the min/max (SSE minps/maxps keep
;              the running value).
;   peaks_level(rdi=PEAKS*, esi=level) -> rax entries (f32 min, f32 max
;              pairs), edx completed entries (0 for a level >= PK_LEVELS).
;              The frames of an incomplete trailing bucket are in PK_OPEN_*.
;
; State (PK_SIZE bytes, caller owned).  Written by the one producer that
; calls peaks_add; readers on other tasks need their own synchronisation.

PEAKS_BASE_WIDTH = 256
PEAKS_MAX_LEVELS = 32
PEAKS_MIN_BYTES  = 32                    ; level 0 capacity >= 2

PK_STORE    = 0                         ; u64 storage
PK_CAP0     = 8                         ; u32 level 0 capacity (power of two)
PK_LEVELS   = 12                        ; u32 levels
PK_WIDTH    = 16                        ; u32 frames per level 0 entry
PK_CH       = 20                        ; u32 channels
PK_OPEN_N   = 24                        ; u32 frames in the open bucket
PK_OPEN_MIN = 28                        ; f32
PK_OPEN_MAX = 32                        ; f32
PK_FRAMES   = 40                        ; u64 frames added
PK_COUNT    = 48                        ; u32[PEAKS_MAX_LEVELS] entries per level
PK_SIZE     = PK_COUNT + PEAKS_MAX_LEVELS * 4

; biquad_cascade_f32.inc - cascaded biquads in Direct Form II transposed.
;
; Section record (20 bytes): b0,b1,b2,a1,a2 as binary32 bit patterns.
; Context (32 bytes), caller-owned:
;   +0  sections pointer
;   +8  section count
;   +16 state pointer (2*channels*count f32: z1,z2 per section/channel)
;   +24 channel count
;
;   biquad_cascade_init(rdi=ctx, rsi=sections, edx=count, ecx=channels,
;                       r8=state) -> eax 0/1
;   biquad_cascade_f32(rdi=ctx, rsi=input, rdx=output, rcx=frames)
;       -> eax 0/1
;
; Samples are interleaved by channel.  input and output may alias.  All
; arithmetic is scalar binary32; the caller owns section coefficients and the
; state array, so independent contexts can run concurrently.  Each section is
; evaluated as:
;   y  = b0*x + z1
;   z1 = b1*x - a1*y + z2
;   z2 = b2*x - a2*y
; which is the Direct Form II transposed state recurrence.

BQC_SECTIONS    = 0
BQC_COUNT       = 8
BQC_STATE       = 16
BQC_CHANNELS    = 24
BQC_SIZE        = 32

BQC_SECTION_BYTES = 20

BQC_OK          = 0
BQC_EINVAL      = 1

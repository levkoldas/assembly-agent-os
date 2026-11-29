; resample_poly_f32.inc - rational polyphase FIR sample-rate conversion.
;
; Plan (24 bytes):
;   +0 u32 L        interpolation factor
;   +4 u32 M        decimation factor
;   +8 u32 taps     prototype filter length
;   +16 f32* h      prototype taps
;
;   resample_poly_init(rdi=plan, rsi=L, rdx=M, rcx=taps, r8=h) -> eax 0/1
;   resample_poly_f32(rdi=input, rsi=in_frames, rdx=output,
;                     rcx=out_frames, r8d=channels, r9=plan) -> eax 0/1
;
; Performs zero stuffing by L, FIR filtering with the prototype h, and
; decimation by M. Each output frame k uses phase p=(k*M) mod L, input frame
; n=floor(k*M/L), and taps h[p + q*L] against x[n-q]; this evaluates only the
; non-zero polyphase terms. The caller chooses out_frames, the prototype is
; not normalized here, and input/output are distinct interleaved f32 frames.
; L, M and taps are nonzero. The routine is allocation-free, uses no global
; state and reports 1 for invalid arguments or an overflowing frame span.
;
; Streaming conversion is performed by the caller over a retained history
; window; this function converts one caller-provided span.

RP_L = 0
RP_M = 4
RP_TAPS = 8
RP_H = 16
RP_SIZE = 24

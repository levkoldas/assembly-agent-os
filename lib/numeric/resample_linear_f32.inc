; Linear f32 sample-rate conversion.
;
;   resample_linear_f32(rdi=input, rsi=input_frames, rdx=output,
;                       rcx=output_frames, r8d=channels) -> eax 0/1
;
; Input and output are interleaved f32 frames with the same channel count.
; Output positions span the input's first through last frame; one output frame
; takes the first input frame. Input and output buffers must be distinct.
; The routine is pure and allocation-free.

RESAMPLE_MIN_CHANNELS = 1

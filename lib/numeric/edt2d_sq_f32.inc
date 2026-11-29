; edt2d_sq_f32.inc - separable 2D squared-distance transform.
;
;   edt2d_work_size(rdi=width, rsi=height) -> rax required bytes, or 0
;   edt2d_sq_f32(rdi=grid, rsi=width, rdx=height, rcx=out, r8=work)
;       -> eax 0/1
;
; grid and out are row-major f32[width*height] arrays with finite nonnegative
; samples. out may equal grid; neither may overlap work. Work has the exact
; size reported by edt2d_work_size: one f32 temporary plane, two f32 line
; buffers, one u32 envelope array and one f32 intersection array.
;
; Each row is transformed in place into the temporary plane, then each column
; is gathered, transformed by edt1d_sq_f32 and scattered to out. This is
; O(width*height) time and the reported caller-owned scratch. Zero dimensions,
; integer-size overflow and null pointers are rejected. The scratch layout is:
;
;   temp   f32[width*height]
;   in     f32[max(width,height)]
;   out    f32[max(width,height)]
;   v      u32[max(width,height)]
;   z      f32[max(width,height)+1]

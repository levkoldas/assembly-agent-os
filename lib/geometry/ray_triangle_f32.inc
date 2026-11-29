; ray_triangle_f32.inc - watertight-style ray/triangle intersection.
;
; Context (120 bytes, caller-owned):
;   +0  origin f32[4] (x,y,z,pad)
;   +16 direction f32[4]
;   +32 a f32[4]
;   +48 b f32[4]
;   +64 c f32[4]
;   +80 t_min f64
;   +88 t_max f64
;   +96 out_t f64
;   +104 out_u f64
;   +112 out_v f64
;
;   ray_triangle_f32(rdi=context) -> EAX
;       1 hit, 0 miss/degenerate, 2 invalid argument.
;
; The ray is origin + t*direction with t in [t_min, t_max]. Computation uses
; double precision after loading the f32 inputs, and the permutation/shear
; watertight ray/triangle formulation:
;   * the largest-magnitude direction component becomes the projected axis;
;   * the two remaining axes are sheared into 2D edge functions;
;   * all three edge functions must have the same sign (zero allowed).
;
; Shared edges deliberately use the same edge-function values for adjacent
; triangles, so adjacent tests do not crack. A point exactly on an edge can be
; reported by both adjacent triangles; the caller's triangle ownership or
; tie-order rule resolves the double hit. Barycentrics are written as
; u and v for vertices b and c; w = 1-u-v belongs to a. Values are approximate
; in the f64 roundoff sense, not exact rational coordinates.
;
; Finite inputs are required. A zero direction, degenerate triangle, or
; non-overlapping t interval returns 0. The function allocates nothing and has
; no mutable global state.

RT_ORIGIN = 0
RT_DIR = 16
RT_A = 32
RT_B = 48
RT_C = 64
RT_TMIN = 80
RT_TMAX = 88
RT_OUT_T = 96
RT_OUT_U = 104
RT_OUT_V = 112
RT_SIZE = 120

assert RT_SIZE = 120

; f64.inc - scalar double-precision transcendental helpers.

; f64_ln(xmm0) -> xmm0 natural logarithm for x > 0.
; f64_exp(xmm0) -> xmm0 e^x for a moderate finite exponent.
; f64_sin(xmm0) -> xmm0 sine; f64_cos(xmm0) -> xmm0 cosine;
; f64_atan(xmm0) -> xmm0 arctangent. atan is accurate over finite
;   arguments; |x| > 1 uses pi/2 - atan(1/x) and [tan(pi/8),1] uses
;   pi/4 + atan((x-1)/(x+1)).
;   |x| <= 1e4 has absolute error below roughly 2e-12; larger finite
;   arguments lose accuracy in the double-precision range reduction.

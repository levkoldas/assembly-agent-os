; adam_f32.inc - in-place Adam update for f32 parameter vectors.
;
; adam_step_f32(params, grads, first_moment, second_moment, count,
;               learning_rate, beta1, beta2, epsilon, step) -> eax 0/1
; Arrays are caller-owned and distinct; step is the 1-based update count.

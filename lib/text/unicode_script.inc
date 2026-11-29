; unicode_script.inc - Unicode 18.0.0 Script and Script_Extensions lookup.
;
include 'unicode_script_ids.inc'

; unicode_script(edi=code point) -> eax Script id (SCRIPT_*).
;
; unicode_script_extensions(edi=code point, rsi=u32* output, edx=capacity)
;   -> rax=number of script ids, or -1 when capacity is insufficient.
;   If the code point has no Script_Extensions entry, the single Script
;   property value is returned.  Output order is the pinned data-file order.
;
; Tables are emitted in unicode_script_data.inc; SCRIPT_* ids are in
; unicode_script_ids.inc and are included by this header.

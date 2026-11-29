; stroke.inc - stroke expansion into a nonzero-fill line outline.
;
;   stroke_expand(rdi=STROKE_WORK*, rsi=PATHREC*, rdx=STROKE_STYLE*) -> eax
;       0                 the outline is in work.lines[0 .. work.count)
;       STROKE_E_BUDGET   the outline needs more than work.capacity lines;
;                         work.count = capacity and the lines are a prefix
;       STROKE_E_INVALID  invalid style or path; work.count = 0, nothing
;                         written
;
; Records (graphics.inc): PATHREC/PSEG path segments in, LINE_SIZE f32
; lines out (strip_build's input), STROKE_STYLE in, STROKE_WORK in/out.
;
; Style contract:
;   STK_WIDTH        f32 >= 0, finite; 0 strokes nothing
;   STK_JOIN         STROKE_JOIN_MITER | _ROUND | _BEVEL
;   STK_CAP          STROKE_CAP_BUTT | _ROUND | _SQUARE
;   STK_MITER        f32 >= 1 when the join is MITER: miter when
;                   1/cos(turn/2) <= limit, bevel otherwise
;   STK_TOLERANCE   f32 > 0, finite: the outline stays within this distance
;                   of the exact stroke outline, in path units (a renderer
;                   stroking in user space passes 0.25 px / transform scale)
;   STK_DASH_COUNT  u32 entries at STK_DASH (f32 >= 0, finite); 0 = solid;
;                   all-zero entries = solid; an odd count repeats the array
;   STK_DASH_OFFSET f32 finite phase into the pattern; negative wraps
;
; Path contract: every drawing verb follows a MOVE (a segment after CLOSE
; starts at the closed subpath's start); points are finite f32.
;
; Semantics: every subpath is stroked on its own; the dash pattern restarts
; at every subpath.  Zero-length segments are ignored for joins.  A
; subpath that draws but has zero length, or a zero-length dash, gets the
; cap pair at its point (round: a disc, square: a square along the
; tangent, the x axis when there is none; butt: nothing).  A zero-length
; dash gap joins its neighbouring dashes.  A closed subpath whose dashing
; is on at both its start and its end joins the last dash to the first.
; Cusps inside a curve sweep the normal through the turn (a round fan).
;
; Work memory: none besides the output lines and a fixed stack frame.

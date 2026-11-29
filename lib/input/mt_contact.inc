; mt_contact.inc - bounded multitouch contact frame and gesture state.
;
; This is a pure, caller-owned state machine.  It does not allocate, print or
; touch device registers, so the driver and host tests execute the same code.
;
; Wire event model (Linux evdev subset used by QEMU virtio-multitouch):
;   EV_ABS ABS_MT_SLOT            select the current contact slot
;   EV_ABS ABS_MT_TRACKING_ID     >=0 starts/continues, <0 ends the slot
;   EV_ABS ABS_MT_POSITION_X/Y    pending position for the current slot
;   EV_KEY BTN_TOUCH              contact session pressed
;   EV_KEY BTN_TOOL_PEN           pen pressed
;   EV_SYN SYN_REPORT             commit the frame; driver calls mt_contact_sync
;   EV_SYN SYN_DROPPED            loss; driver calls mt_contact_lost
;
; Positions are frame-pending: events update only the pending fields and a
; commit applies all of them together.  A slot keeps its array index while a
; tracking id changes: the old contact ends and a new one begins in that slot,
; and an in-flight gesture on that slot is cancelled instead of teleported.
;
; Sampling budget: gesture frames are the commit boundaries.  Drag histories
; keep at most MT_HISTORY samples, record no more often than MT_SAMPLE_MIN_NS,
; and emit a drag sample only after MT_DRAG_STEP device units.  Pinch updates
; use the same time floor and MT_PINCH_STEP in Q16.16.  Work per frame is
; O(MT_SLOTS) plus an 8-entry ring, independent of event rate.
;
; Ownership: the caller owns one state block and serialises access.  There is
; no library lock and no writable library storage.

MT_SLOTS         = 16
MT_HISTORY       = 8
MT_SAMPLE_MIN_NS = 8000000
MT_TAP_MAX_NS    = 250000000
MT_DRAG_SLOP     = 192
MT_DRAG_STEP     = 64
MT_PINCH_STEP    = 512
MT_PINCH_START   = 65536

; configuration (preserved by mt_contact_reset)
MT_SLOT_MIN   = 0
MT_SLOT_MAX   = 4
MT_MIN_X      = 8
MT_MAX_X      = 12
MT_MIN_Y      = 16
MT_MAX_Y      = 20
MT_MIN_TID    = 24
MT_MAX_TID    = 28
MT_EVENT_SEQ  = 32                  ; u64, monotonic across resets
MT_DYN        = 40                  ; reset clears [MT_DYN, MT_SIZE)

; dynamic frame state
MT_CUR_SLOT   = 40
MT_COUNT      = 44
MT_FRAME      = 48
MT_FLAGS      = 52
MT_OVERFLOW   = 56
MT_DROPPED    = 60
MT_BTN        = 64                  ; bit0 BTN_TOUCH, bit1 BTN_TOOL_PEN

; gesture state
MT_G_STATE    = 68
MT_G_SLOT0    = 72
MT_G_SLOT1    = 76
MT_G_TID0     = 80
MT_G_TID1     = 84
MT_G_START_NS = 88
MT_G_LAST_NS  = 96
MT_G_X0       = 104
MT_G_Y0       = 108
MT_G_X1       = 112
MT_G_Y1       = 116
MT_G_LASTX    = 120                 ; last emitted drag point / pinch centre
MT_G_LASTY    = 124
MT_G_DIST0    = 128                 ; squared starting distance
MT_G_RATIO    = 136                 ; last emitted Q16.16 ratio
MT_G_SAMPLES  = 140
MT_G_HEAD     = 144
MT_G_SAMPLE_NS = 152
MT_G_REASON   = 160
MT_G_POS      = 164                 ; bit0 slot0 position valid, bit1 slot1

; latest gesture event (one record, overwritten by the next event)
MT_EVENT      = 168
MT_EV_KIND    = 0
MT_EV_SLOT    = 4
MT_EV_TID     = 8
MT_EV_X       = 12
MT_EV_Y       = 16
MT_EV_X2      = 20
MT_EV_Y2      = 24
MT_EV_RATIO   = 28
MT_EV_TIME    = 32
MT_EV_SEQ     = 40
MT_EVENT_SIZE = 48

; bounded drag motion history, oldest=((head-samples) mod MT_HISTORY)
MT_HIST       = 216
MT_H_SLOT     = 0
MT_H_X        = 4
MT_H_Y        = 8
MT_H_T        = 16
MT_H_SIZE     = 24

; contacts, indexed by (slot - MT_SLOT_MIN)
MT_CONTACTS   = 408
MT_C_TID      = 0                   ; committed tracking id
MT_C_X        = 4                   ; committed position
MT_C_Y        = 8
MT_C_PX       = 12                  ; pending position
MT_C_PY       = 16
MT_C_PTID     = 20                  ; pending tracking id
MT_C_PRESSED  = 24
MT_C_PEND     = 25
MT_C_ACTIVE   = 26
MT_C_POSVALID = 27
MT_C_SEEN     = 28                  ; bit0 x seen since start, bit1 y
MT_CONTACT_SIZE = 32
MT_SIZE       = MT_CONTACTS + MT_SLOTS * MT_CONTACT_SIZE

; pending flags
MT_PEND_X       = 1
MT_PEND_Y       = 2
MT_PEND_START   = 4
MT_PEND_END     = 8
MT_PEND_REPLACE = 16

; state flags
MT_F_LOST       = 1
MT_F_OVERFLOW   = 2
MT_F_DEGENERATE = 4

; gesture states
MT_G_NONE      = 0
MT_G_CANDIDATE = 1
MT_G_DRAG      = 2
MT_G_PINCH     = 3
MT_G_BLOCKED   = 4

; gesture event kinds
MT_GESTURE_NONE         = 0
MT_GESTURE_TAP          = 1
MT_GESTURE_DRAG_BEGIN   = 2
MT_GESTURE_DRAG_MOVE    = 3
MT_GESTURE_DRAG_END     = 4
MT_GESTURE_PINCH_BEGIN  = 5
MT_GESTURE_PINCH_UPDATE = 6
MT_GESTURE_PINCH_END    = 7
MT_GESTURE_CANCEL       = 8

; cancel reasons
MT_CANCEL_CONTACT    = 1
MT_CANCEL_IDENTITY   = 2
MT_CANCEL_LOST       = 3
MT_CANCEL_DEGENERATE = 4
MT_CANCEL_HOLD       = 5

; mt_contact_event result
MT_EVENT_IGNORED  = 0
MT_EVENT_ACCEPTED = 1
MT_EVENT_OVERFLOW = 2

; evdev constants used by the decoder
MT_EV_SYN                = 0
MT_EV_KEY                = 1
MT_EV_ABS                = 3
MT_SYN_REPORT            = 0
MT_SYN_DROPPED           = 3
MT_ABS_MT_SLOT           = 0x2F
MT_ABS_MT_POSITION_X     = 0x35
MT_ABS_MT_POSITION_Y     = 0x36
MT_ABS_MT_TRACKING_ID    = 0x39
MT_BTN_TOOL_PEN          = 0x140
MT_BTN_TOUCH             = 0x14A
MT_BTN_TOUCH_BIT         = 1
MT_BTN_PEN_BIT           = 2

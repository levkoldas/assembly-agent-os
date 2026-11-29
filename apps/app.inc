; app.inc - workspace application constants shared by apps/ui.asm and
; apps/app.asm (shell line editor and command palette).

; app_execute and pending-command step results (apps/app.asm).
APP_DONE    = 0
APP_PENDING = 1
APP_TYPEAHEAD_MAX = 256           ; keys buffered while a command is pending

; Console glyph grid geometry (cells are graphics.inc TEXT_CELL_W x
; TEXT_CELL_H pixels).
UI_MAX_COLS = 240
UI_MAX_ROWS = 80
UI_PALETTE_ROWS = 11

; Console row faces (ui_console_set_face): the face of the rows that later
; console output writes.  Prose rows hold document text (browser entries,
; read-document output) and are set proportionally in IBM Plex Serif on the
; cell row; every other row is the Victor Mono cell grid.
UI_FACE_MONO  = 0
UI_FACE_SERIF = 1

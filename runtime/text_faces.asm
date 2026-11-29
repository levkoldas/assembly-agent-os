; text_faces.asm - the embedded OpenType faces and their fallback chain.
;
; Single owner of the twelve built-in faces: three families (SANS Inter 4.1,
; SERIF IBM Plex Serif 1.1.0, MONO Victor Mono 1.5.6) in four static styles
; (regular, bold, italic, bold italic), addressed by FACE_ID = family * 4 +
; style (lib/text/paragraph.inc FACE_*).  Bold and italic are the families'
; own static instances, never synthesized.  Sources, licences and the subset
; recipe are in Makefile font-fixtures / font-assets-verify.
;
; Ownership: text_faces_init parses every face once (composition root,
; before the first frame); afterwards the FONT records and the font bytes
; are read-only, so any context may read them without a lock.
;
; Fallback (text_fallback): own face -> the other two families' faces of the
; same style in SANS, SERIF, MONO order -> the Cozette bitmap strike
; (FACE_COZETTE).  The chain walk is paragraph.asm's para_fallback, the same
; routine the paragraph layout engine itemizes with.  Arabic and Hebrew come
; from the faces' own coverage; no further fallback face is embedded.
;
; Entry points
;   text_faces_init() -> eax 0 or the first font_init error (faces parsed
;       before the failure stay usable; the failing slot and later ones
;       read 0).
;   text_face(edi=FACE_ID) -> rax FONT record, 0 for FACE_COZETTE or any id
;       >= FACE_SLOTS.
;   text_face_table() -> rax FACE_SLOTS qword FONT records, the layout of
;       PARA_IN_FACES.
;   text_fallback(edi=FACE_ID, esi=scalar) -> eax FACE_ID or FACE_COZETTE.

format ELF64
use64

include 'lib/graphics/font.inc'
include 'lib/text/paragraph.inc'

extrn font_init
extrn para_fallback

public text_faces_init
public text_face
public text_face_table
public text_fallback

section '.text' executable

text_faces_init:
    push rbx
    xor ebx, ebx
.face:
    mov rdi, [text_face_blobs + rbx * 8]
    mov esi, [text_face_sizes + rbx * 4]
    imul rdx, rbx, FONT_RECSIZE
    lea rdx, [text_face_records + rdx]
    mov qword [text_face_slots + rbx * 8], 0
    call font_init
    test eax, eax
    jnz .fail
    imul rdx, rbx, FONT_RECSIZE
    lea rdx, [text_face_records + rdx]
    mov [text_face_slots + rbx * 8], rdx
    inc ebx
    cmp ebx, FACE_SLOTS
    jb .face
    xor eax, eax
    pop rbx
    ret
.fail:
    ; later slots read 0 until a successful init
.clear:
    inc ebx
    cmp ebx, FACE_SLOTS
    jae .out
    mov qword [text_face_slots + rbx * 8], 0
    jmp .clear
.out:
    pop rbx
    ret

text_face:
    xor eax, eax
    cmp edi, FACE_SLOTS
    jae .out
    mov rax, [text_face_slots + rdi * 8]
.out:
    ret

text_face_table:
    lea rax, [text_face_slots]
    ret

text_fallback:
    mov edx, esi
    mov esi, edi
    lea rdi, [text_face_slots]
    jmp para_fallback

section '.rodata' align 16

; FACE_ID order: SANS, SERIF, MONO x REGULAR, BOLD, ITALIC, BOLD_ITALIC.
; Inter 4.1 UI subsets (assets/fonts/Inter-OFL.txt); IBM Plex Serif 1.1.0,
; the unmodified upstream files (Reserved Font Name "Plex";
; assets/fonts/IBMPlexSerif-OFL.txt); Victor Mono 1.5.6 console subsets
; (assets/fonts/VictorMono-OFL.txt).
macro face_blob name, path {
    align 16
    name: file path
    name#_size = $ - name
}
face_blob tf_sans_regular,  'assets/fonts/inter-ui.otf'
face_blob tf_sans_bold,     'assets/fonts/inter-ui-bold.otf'
face_blob tf_sans_italic,   'assets/fonts/inter-ui-italic.otf'
face_blob tf_sans_bi,       'assets/fonts/inter-ui-bold-italic.otf'
face_blob tf_serif_regular, 'assets/fonts/ibm-plex-serif-regular.otf'
face_blob tf_serif_bold,    'assets/fonts/ibm-plex-serif-bold.otf'
face_blob tf_serif_italic,  'assets/fonts/ibm-plex-serif-italic.otf'
face_blob tf_serif_bi,      'assets/fonts/ibm-plex-serif-bold-italic.otf'
face_blob tf_mono_regular,  'assets/fonts/victor-mono-console.otf'
face_blob tf_mono_bold,     'assets/fonts/victor-mono-console-bold.otf'
face_blob tf_mono_italic,   'assets/fonts/victor-mono-console-italic.otf'
face_blob tf_mono_bi,       'assets/fonts/victor-mono-console-bold-italic.otf'

align 8
text_face_blobs:
    dq tf_sans_regular, tf_sans_bold, tf_sans_italic, tf_sans_bi
    dq tf_serif_regular, tf_serif_bold, tf_serif_italic, tf_serif_bi
    dq tf_mono_regular, tf_mono_bold, tf_mono_italic, tf_mono_bi
text_face_sizes:
    dd tf_sans_regular_size, tf_sans_bold_size, tf_sans_italic_size, tf_sans_bi_size
    dd tf_serif_regular_size, tf_serif_bold_size, tf_serif_italic_size, tf_serif_bi_size
    dd tf_mono_regular_size, tf_mono_bold_size, tf_mono_italic_size, tf_mono_bi_size

assert FACE_SLOTS = 12

section '.bss' writeable align 16
text_face_records: rb FACE_SLOTS * FONT_RECSIZE
text_face_slots:   rq FACE_SLOTS

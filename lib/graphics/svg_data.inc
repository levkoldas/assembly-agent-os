; svg_data.inc - name tables of lib/graphics/svg.asm (generated once from the
; SVG 2 element/attribute/property names it implements and the CSS Color 4
; named colour table, https://www.w3.org/TR/css-color-4/#named-colors).
; Name records: db length, name bytes, dw id; a zero length ends a table.

; ---- element ids (XE_KIND) ----
EL_UNKNOWN = 0                      ; SVG-namespace element we do not know
EL_SVG = 1
EL_G = 2
EL_DEFS = 3
EL_USE = 4
EL_SYMBOL = 5
EL_PATH = 6
EL_RECT = 7
EL_CIRCLE = 8
EL_ELLIPSE = 9
EL_LINE = 10
EL_POLYLINE = 11
EL_POLYGON = 12
EL_TEXT = 13
EL_TSPAN = 14
EL_LINEARGRADIENT = 15
EL_RADIALGRADIENT = 16
EL_STOP = 17
EL_CLIPPATH = 18
EL_A = 19
EL_SWITCH = 20
EL_TITLE = 21
EL_DESC = 22
EL_METADATA = 23
EL_UNSUPPORTED = 64                ; first counted unsupported element id
EL_U_FILTER = 64
EL_U_MASK = 65
EL_U_PATTERN = 66
EL_U_MARKER = 67
EL_U_IMAGE = 68
EL_U_FOREIGNOBJECT = 69
EL_U_SCRIPT = 70
EL_U_STYLE = 71
EL_U_ANIMATE = 72
EL_U_ANIMATEMOTION = 73
EL_U_ANIMATETRANSFORM = 74
EL_U_SET = 75
EL_U_TEXTPATH = 76
EL_U_TREF = 77
EL_U_FEIMAGE = 78
EL_FOREIGN = 0xFFFE                 ; element outside the SVG namespace
EL_CHARS = 0xFFFF                   ; character data node (text content)

; ---- property ids (presentation attributes and style declarations) ----
P_FILL = 1
P_FILL_OPACITY = 2
P_FILL_RULE = 3
P_STROKE = 4
P_STROKE_WIDTH = 5
P_STROKE_OPACITY = 6
P_STROKE_LINECAP = 7
P_STROKE_LINEJOIN = 8
P_STROKE_MITERLIMIT = 9
P_STROKE_DASHARRAY = 10
P_STROKE_DASHOFFSET = 11
P_OPACITY = 12
P_COLOR = 13
P_CLIP_PATH = 14
P_CLIP_RULE = 15
P_VISIBILITY = 16
P_DISPLAY = 17
P_FONT_FAMILY = 18
P_FONT_SIZE = 19
P_FONT_WEIGHT = 20
P_FONT_STYLE = 21
P_TEXT_ANCHOR = 22
P_STOP_COLOR = 23
P_STOP_OPACITY = 24
P_OVERFLOW = 25
P_COUNT = 26
; ---- other attribute ids ----
A_ID = 64
A_HREF = 65
A_X = 66
A_Y = 67
A_WIDTH = 68
A_HEIGHT = 69
A_RX = 70
A_RY = 71
A_CX = 72
A_CY = 73
A_R = 74
A_FX = 75
A_FY = 76
A_FR = 77
A_X1 = 78
A_Y1 = 79
A_X2 = 80
A_Y2 = 81
A_D = 82
A_POINTS = 83
A_TRANSFORM = 84
A_VIEWBOX = 85
A_PRESERVEASPECTRATIO = 86
A_STYLE = 87
A_GRADIENTUNITS = 88
A_GRADIENTTRANSFORM = 89
A_SPREADMETHOD = 90
A_CLIPPATHUNITS = 91
A_OFFSET = 92
A_DX = 93
A_DY = 94
A_REQUIREDEXTENSIONS = 95
A_SYSTEMLANGUAGE = 96
A_REQUIREDFEATURES = 97
A_XML_SPACE = 127                   ; xml:space
A_XLINK_HREF = 126                  ; href in the XLink namespace

section '.rodata' align 16
svg_element_names:
    db 3, 'svg'
    dw EL_SVG
    db 1, 'g'
    dw EL_G
    db 4, 'defs'
    dw EL_DEFS
    db 3, 'use'
    dw EL_USE
    db 6, 'symbol'
    dw EL_SYMBOL
    db 4, 'path'
    dw EL_PATH
    db 4, 'rect'
    dw EL_RECT
    db 6, 'circle'
    dw EL_CIRCLE
    db 7, 'ellipse'
    dw EL_ELLIPSE
    db 4, 'line'
    dw EL_LINE
    db 8, 'polyline'
    dw EL_POLYLINE
    db 7, 'polygon'
    dw EL_POLYGON
    db 4, 'text'
    dw EL_TEXT
    db 5, 'tspan'
    dw EL_TSPAN
    db 14, 'linearGradient'
    dw EL_LINEARGRADIENT
    db 14, 'radialGradient'
    dw EL_RADIALGRADIENT
    db 4, 'stop'
    dw EL_STOP
    db 8, 'clipPath'
    dw EL_CLIPPATH
    db 1, 'a'
    dw EL_A
    db 6, 'switch'
    dw EL_SWITCH
    db 5, 'title'
    dw EL_TITLE
    db 4, 'desc'
    dw EL_DESC
    db 8, 'metadata'
    dw EL_METADATA
    db 6, 'filter'
    dw EL_U_FILTER
    db 4, 'mask'
    dw EL_U_MASK
    db 7, 'pattern'
    dw EL_U_PATTERN
    db 6, 'marker'
    dw EL_U_MARKER
    db 5, 'image'
    dw EL_U_IMAGE
    db 13, 'foreignObject'
    dw EL_U_FOREIGNOBJECT
    db 6, 'script'
    dw EL_U_SCRIPT
    db 5, 'style'
    dw EL_U_STYLE
    db 7, 'animate'
    dw EL_U_ANIMATE
    db 13, 'animateMotion'
    dw EL_U_ANIMATEMOTION
    db 16, 'animateTransform'
    dw EL_U_ANIMATETRANSFORM
    db 3, 'set'
    dw EL_U_SET
    db 8, 'textPath'
    dw EL_U_TEXTPATH
    db 4, 'tref'
    dw EL_U_TREF
    db 7, 'feImage'
    dw EL_U_FEIMAGE
    db 0
svg_attr_names:
    db 4, 'fill'
    dw P_FILL
    db 12, 'fill-opacity'
    dw P_FILL_OPACITY
    db 9, 'fill-rule'
    dw P_FILL_RULE
    db 6, 'stroke'
    dw P_STROKE
    db 12, 'stroke-width'
    dw P_STROKE_WIDTH
    db 14, 'stroke-opacity'
    dw P_STROKE_OPACITY
    db 14, 'stroke-linecap'
    dw P_STROKE_LINECAP
    db 15, 'stroke-linejoin'
    dw P_STROKE_LINEJOIN
    db 17, 'stroke-miterlimit'
    dw P_STROKE_MITERLIMIT
    db 16, 'stroke-dasharray'
    dw P_STROKE_DASHARRAY
    db 17, 'stroke-dashoffset'
    dw P_STROKE_DASHOFFSET
    db 7, 'opacity'
    dw P_OPACITY
    db 5, 'color'
    dw P_COLOR
    db 9, 'clip-path'
    dw P_CLIP_PATH
    db 9, 'clip-rule'
    dw P_CLIP_RULE
    db 10, 'visibility'
    dw P_VISIBILITY
    db 7, 'display'
    dw P_DISPLAY
    db 11, 'font-family'
    dw P_FONT_FAMILY
    db 9, 'font-size'
    dw P_FONT_SIZE
    db 11, 'font-weight'
    dw P_FONT_WEIGHT
    db 10, 'font-style'
    dw P_FONT_STYLE
    db 11, 'text-anchor'
    dw P_TEXT_ANCHOR
    db 10, 'stop-color'
    dw P_STOP_COLOR
    db 12, 'stop-opacity'
    dw P_STOP_OPACITY
    db 8, 'overflow'
    dw P_OVERFLOW
    db 2, 'id'
    dw A_ID
    db 4, 'href'
    dw A_HREF
    db 1, 'x'
    dw A_X
    db 1, 'y'
    dw A_Y
    db 5, 'width'
    dw A_WIDTH
    db 6, 'height'
    dw A_HEIGHT
    db 2, 'rx'
    dw A_RX
    db 2, 'ry'
    dw A_RY
    db 2, 'cx'
    dw A_CX
    db 2, 'cy'
    dw A_CY
    db 1, 'r'
    dw A_R
    db 2, 'fx'
    dw A_FX
    db 2, 'fy'
    dw A_FY
    db 2, 'fr'
    dw A_FR
    db 2, 'x1'
    dw A_X1
    db 2, 'y1'
    dw A_Y1
    db 2, 'x2'
    dw A_X2
    db 2, 'y2'
    dw A_Y2
    db 1, 'd'
    dw A_D
    db 6, 'points'
    dw A_POINTS
    db 9, 'transform'
    dw A_TRANSFORM
    db 7, 'viewBox'
    dw A_VIEWBOX
    db 19, 'preserveAspectRatio'
    dw A_PRESERVEASPECTRATIO
    db 5, 'style'
    dw A_STYLE
    db 13, 'gradientUnits'
    dw A_GRADIENTUNITS
    db 17, 'gradientTransform'
    dw A_GRADIENTTRANSFORM
    db 12, 'spreadMethod'
    dw A_SPREADMETHOD
    db 13, 'clipPathUnits'
    dw A_CLIPPATHUNITS
    db 6, 'offset'
    dw A_OFFSET
    db 2, 'dx'
    dw A_DX
    db 2, 'dy'
    dw A_DY
    db 18, 'requiredExtensions'
    dw A_REQUIREDEXTENSIONS
    db 14, 'systemLanguage'
    dw A_SYSTEMLANGUAGE
    db 16, 'requiredFeatures'
    dw A_REQUIREDFEATURES
    db 0
; CSS Color 4 named colours (ASCII case-insensitive): db length, name, then
; dd 0xRRGGBB.
svg_color_names:
    db 9, 'aliceblue'
    dd 0xF0F8FF
    db 12, 'antiquewhite'
    dd 0xFAEBD7
    db 4, 'aqua'
    dd 0x00FFFF
    db 10, 'aquamarine'
    dd 0x7FFFD4
    db 5, 'azure'
    dd 0xF0FFFF
    db 5, 'beige'
    dd 0xF5F5DC
    db 6, 'bisque'
    dd 0xFFE4C4
    db 5, 'black'
    dd 0x000000
    db 14, 'blanchedalmond'
    dd 0xFFEBCD
    db 4, 'blue'
    dd 0x0000FF
    db 10, 'blueviolet'
    dd 0x8A2BE2
    db 5, 'brown'
    dd 0xA52A2A
    db 9, 'burlywood'
    dd 0xDEB887
    db 9, 'cadetblue'
    dd 0x5F9EA0
    db 10, 'chartreuse'
    dd 0x7FFF00
    db 9, 'chocolate'
    dd 0xD2691E
    db 5, 'coral'
    dd 0xFF7F50
    db 14, 'cornflowerblue'
    dd 0x6495ED
    db 8, 'cornsilk'
    dd 0xFFF8DC
    db 7, 'crimson'
    dd 0xDC143C
    db 4, 'cyan'
    dd 0x00FFFF
    db 8, 'darkblue'
    dd 0x00008B
    db 8, 'darkcyan'
    dd 0x008B8B
    db 13, 'darkgoldenrod'
    dd 0xB8860B
    db 8, 'darkgray'
    dd 0xA9A9A9
    db 9, 'darkgreen'
    dd 0x006400
    db 8, 'darkgrey'
    dd 0xA9A9A9
    db 9, 'darkkhaki'
    dd 0xBDB76B
    db 11, 'darkmagenta'
    dd 0x8B008B
    db 14, 'darkolivegreen'
    dd 0x556B2F
    db 10, 'darkorange'
    dd 0xFF8C00
    db 10, 'darkorchid'
    dd 0x9932CC
    db 7, 'darkred'
    dd 0x8B0000
    db 10, 'darksalmon'
    dd 0xE9967A
    db 12, 'darkseagreen'
    dd 0x8FBC8F
    db 13, 'darkslateblue'
    dd 0x483D8B
    db 13, 'darkslategray'
    dd 0x2F4F4F
    db 13, 'darkslategrey'
    dd 0x2F4F4F
    db 13, 'darkturquoise'
    dd 0x00CED1
    db 10, 'darkviolet'
    dd 0x9400D3
    db 8, 'deeppink'
    dd 0xFF1493
    db 11, 'deepskyblue'
    dd 0x00BFFF
    db 7, 'dimgray'
    dd 0x696969
    db 7, 'dimgrey'
    dd 0x696969
    db 10, 'dodgerblue'
    dd 0x1E90FF
    db 9, 'firebrick'
    dd 0xB22222
    db 11, 'floralwhite'
    dd 0xFFFAF0
    db 11, 'forestgreen'
    dd 0x228B22
    db 7, 'fuchsia'
    dd 0xFF00FF
    db 9, 'gainsboro'
    dd 0xDCDCDC
    db 10, 'ghostwhite'
    dd 0xF8F8FF
    db 4, 'gold'
    dd 0xFFD700
    db 9, 'goldenrod'
    dd 0xDAA520
    db 4, 'gray'
    dd 0x808080
    db 5, 'green'
    dd 0x008000
    db 11, 'greenyellow'
    dd 0xADFF2F
    db 4, 'grey'
    dd 0x808080
    db 8, 'honeydew'
    dd 0xF0FFF0
    db 7, 'hotpink'
    dd 0xFF69B4
    db 9, 'indianred'
    dd 0xCD5C5C
    db 6, 'indigo'
    dd 0x4B0082
    db 5, 'ivory'
    dd 0xFFFFF0
    db 5, 'khaki'
    dd 0xF0E68C
    db 8, 'lavender'
    dd 0xE6E6FA
    db 13, 'lavenderblush'
    dd 0xFFF0F5
    db 9, 'lawngreen'
    dd 0x7CFC00
    db 12, 'lemonchiffon'
    dd 0xFFFACD
    db 9, 'lightblue'
    dd 0xADD8E6
    db 10, 'lightcoral'
    dd 0xF08080
    db 9, 'lightcyan'
    dd 0xE0FFFF
    db 20, 'lightgoldenrodyellow'
    dd 0xFAFAD2
    db 9, 'lightgray'
    dd 0xD3D3D3
    db 10, 'lightgreen'
    dd 0x90EE90
    db 9, 'lightgrey'
    dd 0xD3D3D3
    db 9, 'lightpink'
    dd 0xFFB6C1
    db 11, 'lightsalmon'
    dd 0xFFA07A
    db 13, 'lightseagreen'
    dd 0x20B2AA
    db 12, 'lightskyblue'
    dd 0x87CEFA
    db 14, 'lightslategray'
    dd 0x778899
    db 14, 'lightslategrey'
    dd 0x778899
    db 14, 'lightsteelblue'
    dd 0xB0C4DE
    db 11, 'lightyellow'
    dd 0xFFFFE0
    db 4, 'lime'
    dd 0x00FF00
    db 9, 'limegreen'
    dd 0x32CD32
    db 5, 'linen'
    dd 0xFAF0E6
    db 7, 'magenta'
    dd 0xFF00FF
    db 6, 'maroon'
    dd 0x800000
    db 16, 'mediumaquamarine'
    dd 0x66CDAA
    db 10, 'mediumblue'
    dd 0x0000CD
    db 12, 'mediumorchid'
    dd 0xBA55D3
    db 12, 'mediumpurple'
    dd 0x9370DB
    db 14, 'mediumseagreen'
    dd 0x3CB371
    db 15, 'mediumslateblue'
    dd 0x7B68EE
    db 17, 'mediumspringgreen'
    dd 0x00FA9A
    db 15, 'mediumturquoise'
    dd 0x48D1CC
    db 15, 'mediumvioletred'
    dd 0xC71585
    db 12, 'midnightblue'
    dd 0x191970
    db 9, 'mintcream'
    dd 0xF5FFFA
    db 9, 'mistyrose'
    dd 0xFFE4E1
    db 8, 'moccasin'
    dd 0xFFE4B5
    db 11, 'navajowhite'
    dd 0xFFDEAD
    db 4, 'navy'
    dd 0x000080
    db 7, 'oldlace'
    dd 0xFDF5E6
    db 5, 'olive'
    dd 0x808000
    db 9, 'olivedrab'
    dd 0x6B8E23
    db 6, 'orange'
    dd 0xFFA500
    db 9, 'orangered'
    dd 0xFF4500
    db 6, 'orchid'
    dd 0xDA70D6
    db 13, 'palegoldenrod'
    dd 0xEEE8AA
    db 9, 'palegreen'
    dd 0x98FB98
    db 13, 'paleturquoise'
    dd 0xAFEEEE
    db 13, 'palevioletred'
    dd 0xDB7093
    db 10, 'papayawhip'
    dd 0xFFEFD5
    db 9, 'peachpuff'
    dd 0xFFDAB9
    db 4, 'peru'
    dd 0xCD853F
    db 4, 'pink'
    dd 0xFFC0CB
    db 4, 'plum'
    dd 0xDDA0DD
    db 10, 'powderblue'
    dd 0xB0E0E6
    db 6, 'purple'
    dd 0x800080
    db 13, 'rebeccapurple'
    dd 0x663399
    db 3, 'red'
    dd 0xFF0000
    db 9, 'rosybrown'
    dd 0xBC8F8F
    db 9, 'royalblue'
    dd 0x4169E1
    db 11, 'saddlebrown'
    dd 0x8B4513
    db 6, 'salmon'
    dd 0xFA8072
    db 10, 'sandybrown'
    dd 0xF4A460
    db 8, 'seagreen'
    dd 0x2E8B57
    db 8, 'seashell'
    dd 0xFFF5EE
    db 6, 'sienna'
    dd 0xA0522D
    db 6, 'silver'
    dd 0xC0C0C0
    db 7, 'skyblue'
    dd 0x87CEEB
    db 9, 'slateblue'
    dd 0x6A5ACD
    db 9, 'slategray'
    dd 0x708090
    db 9, 'slategrey'
    dd 0x708090
    db 4, 'snow'
    dd 0xFFFAFA
    db 11, 'springgreen'
    dd 0x00FF7F
    db 9, 'steelblue'
    dd 0x4682B4
    db 3, 'tan'
    dd 0xD2B48C
    db 4, 'teal'
    dd 0x008080
    db 7, 'thistle'
    dd 0xD8BFD8
    db 6, 'tomato'
    dd 0xFF6347
    db 9, 'turquoise'
    dd 0x40E0D0
    db 6, 'violet'
    dd 0xEE82EE
    db 5, 'wheat'
    dd 0xF5DEB3
    db 5, 'white'
    dd 0xFFFFFF
    db 10, 'whitesmoke'
    dd 0xF5F5F5
    db 6, 'yellow'
    dd 0xFFFF00
    db 11, 'yellowgreen'
    dd 0x9ACD32
    db 0

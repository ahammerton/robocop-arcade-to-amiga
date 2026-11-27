"""The Workbench icons for the WHDLoad install.

Usage:
    python tools/icon.py OUT.info [--drawer DRAWER.info] [--png preview.png]

OUT.info is the game's icon (beside RoboCop.slave): a project icon whose
default tool is WHDLoad, with the tooltypes SLAVE=RoboCop.slave and
PRELOAD. DRAWER.info is the RoboCop drawer's own icon (beside the drawer).

Each is a classic icon (a DiskObject, readable by every Workbench from 1.3):
a 2-bitplane image in the standard Workbench colours, highlighted by
complement when selected. After it comes an OS 3.5 colour icon (FORM ICON:
a FACE chunk and two IMAG chunks, normal and selected, run-length coded,
with their own palettes and a transparent background), which Workbench 3.5
and later show instead.

The pictures are our own pixel art (a shield with a visor band and a star;
a drawer with a small shield on its front), drawn below as text. In the
classic image each letter is one of the four Workbench pens; in the colour
image it's a material, shaded from top to bottom.
"""
import argparse
import struct
import sys
from pathlib import Path

# Letters: '.' background, 'k' outline, 'w' highlight/border, 'b' shield,
# 'v' visor, 'g' visor glint, 's' star, 'd' drawer body, 'f' drawer front,
# 'h' handle.
SHIELD = """
........................................
...kkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkk...
...kwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwk...
...kwbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbwk...
...kwbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbwk...
...kwbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbwk...
...kwbbbvvvvvvvvvvvvvvvvvvvvvvvvbbbwk...
...kwbbvvvvvvvvvvvvvvvvvvvvvvvvvvbbwk...
...kwbbvvgggggggvvvvvvvvvvvvvvvvvbbwk...
...kwbbvvvvvvvvvvvvvvvvvvvvvvvvvvbbwk...
...kwbbbvvvvvvvvvvvvvvvvvvvvvvvvbbbwk...
...kwbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbwk...
...kwbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbwk...
...kwbbbbbbbbbbbbbbssbbbbbbbbbbbbbbwk...
...kwbbbbbbbbbbbbbssssbbbbbbbbbbbbbwk...
...kwbbbbbbbbbbbbbssssbbbbbbbbbbbbbwk...
...kwbbbbbbbsssssssssssssssbbbbbbbbwk...
...kwbbbbbbbbssssssssssssssbbbbbbbbwk...
...kwbbbbbbbbbbssssssssssbbbbbbbbbbwk...
...kwbbbbbbbbbbbssssssssbbbbbbbbbbbwk...
....kwbbbbbbbbbbssssssssbbbbbbbbbbwk....
....kwbbbbbbbbbssssbbssssbbbbbbbbbwk....
.....kwbbbbbbbbsssbbbbsssbbbbbbbbwk.....
.....kwbbbbbbbbssbbbbbbssbbbbbbbbwk.....
......kwbbbbbbbbbbbbbbbbbbbbbbbbwk......
.......kwbbbbbbbbbbbbbbbbbbbbbbwk.......
........kwbbbbbbbbbbbbbbbbbbbbwk........
.........kwbbbbbbbbbbbbbbbbbbwk.........
..........kwbbbbbbbbbbbbbbbbwk..........
...........kwwbbbbbbbbbbbbwwk...........
.............kwwbbbbbbbbwwk.............
...............kwwbbbbwwk...............
.................kwwwwk.................
..................kkkk..................
........................................
"""
EMBLEM = """
kkkkkkkkkk
kbbbbbbbbk
kvvvvvvvvk
kvgggvvvvk
kbbbbbbbbk
kbbbssbbbk
kbbssssbbk
.kbbssbbk.
..kbbbbk..
...kbbk...
....kk....
"""
CLASSIC_PEN = {'.': 0, 'k': 1, 'w': 2, 'b': 3, 'v': 1, 'g': 2, 's': 2, 'd': 0, 'f': 0, 'h': 1}
WB_COLOURS = [(0xaa, 0xaa, 0xaa), (0, 0, 0), (0xff, 0xff, 0xff), (0x66, 0x88, 0xbb)]
# Colour image: each material shades from its top colour to its bottom one.
MATERIALS = {
    'k': ((24, 24, 32), (8, 8, 12)),
    'w': ((250, 250, 255), (150, 160, 175)),
    'b': ((120, 170, 240), (25, 55, 135)),
    'v': ((70, 75, 85), (20, 22, 28)),
    'g': ((190, 250, 255), (120, 220, 240)),
    's': ((255, 245, 170), (225, 165, 40)),
    'd': ((205, 200, 190), (140, 135, 125)),
    'f': ((175, 170, 160), (115, 110, 100)),
    'h': ((60, 60, 66), (30, 30, 34)),
}
SHADES = 8                       # steps from top to bottom
SELECT_LIGHTER = 1.25            # the selected image
DEFAULT_TOOL = 'WHDLoad'
TOOLTYPES = ['SLAVE=RoboCop.slave', 'PRELOAD']
STACK = 10240
NO_ICON_POSITION = 0x80000000
WBDRAWER, WBPROJECT = 2, 4
DRAWER_WINDOW = (60, 40, 320, 120)   # the drawer's window: left, top, width, height


def grid(text):
    rows = text.strip('\n').split('\n')
    w = max(len(r) for r in rows)
    return [list(r.ljust(w, '.')) for r in rows]


def shield_art():
    return grid(SHIELD)


def drawer_art(w=44, h=32):
    """A drawer seen from the front, the shield on its front panel."""
    g = [['.'] * w for _ in range(h)]

    def box(x0, y0, x1, y1, c):
        for y in range(y0, y1 + 1):
            for x in range(x0, x1 + 1):
                g[y][x] = c
    box(2, 2, w - 3, h - 3, 'd')                     # the cabinet
    box(2, 2, w - 3, 2, 'w')                         # lit from top left
    box(2, 2, 2, h - 3, 'w')
    box(3, h - 3, w - 3, h - 3, 'k')
    box(w - 3, 3, w - 3, h - 3, 'k')
    box(6, 6, w - 7, h - 7, 'f')                     # the drawer front, set in
    box(6, 6, w - 7, 6, 'k')
    box(6, 6, 6, h - 7, 'k')
    box(7, h - 7, w - 7, h - 7, 'w')
    box(w - 7, 7, w - 7, h - 7, 'w')
    box(w // 2 - 6, 9, w // 2 + 5, 10, 'h')          # the handle
    box(w // 2 - 6, 11, w // 2 + 5, 11, 'w')
    em = grid(EMBLEM)
    ex, ey = w // 2 - len(em[0]) // 2, 13
    for y, row in enumerate(em):
        for x, c in enumerate(row):
            if c != '.':
                g[ey + y][ex + x] = c
    for x in range(1, w - 1):                        # outline
        g[1][x] = g[h - 2][x] = 'k'
    for y in range(1, h - 1):
        g[y][1] = g[y][w - 2] = 'k'
    return g


# --- the classic image ------------------------------------------------------

def planes(art, depth=2):
    h, w = len(art), len(art[0])
    words = (w + 15) // 16
    out = bytearray()
    for p in range(depth):
        for row in art:
            bits = [(CLASSIC_PEN[row[x]] >> p) & 1 if x < w else 0 for x in range(words * 16)]
            for i in range(0, len(bits), 8):
                out.append(int(''.join(map(str, bits[i:i + 8])), 2))
    return bytes(out)


def string(s):
    b = s.encode('latin-1') + b'\0'
    return struct.pack('>I', len(b)) + b


def classic(art, kind):
    h, w = len(art), len(art[0])
    tool = kind == WBPROJECT
    gadget = struct.pack('>IhhhhHHHIIIiIHI',
                         0,               # NextGadget
                         0, 0, w, h,      # LeftEdge, TopEdge, Width, Height
                         0x0004,          # Flags: GADGIMAGE, GADGHCOMP
                         0x0003,          # Activation: RELVERIFY, GADGIMMEDIATE
                         0x0001,          # GadgetType: BOOLGADGET
                         1,               # GadgetRender (present)
                         0,               # SelectRender (none)
                         0, 0, 0, 0,      # GadgetText, MutualExclude, SpecialInfo, GadgetID
                         1)               # UserData: revision 1 (OS 2+ icon)
    out = struct.pack('>HH', 0xe310, 1) + gadget + struct.pack(
        '>BBIIIIIIi',
        kind, 0,                          # do_Type, pad
        int(tool), int(tool),             # DefaultTool, ToolTypes (present)
        NO_ICON_POSITION, NO_ICON_POSITION,
        int(not tool), 0,                 # DrawerData (drawers), ToolWindow
        STACK if tool else 0)
    assert len(out) == 78
    if not tool:                          # OldDrawerData: the NewWindow, then
        x, y, ww, wh = DRAWER_WINDOW      # CurrentX/Y
        out += struct.pack('>hhhhBBIIIIIIIhhHHH', x, y, ww, wh, 255, 255, 0, 0, 0, 0, 0, 0, 0,
                           90, 40, 65535, 65535, 1) + struct.pack('>ii', 0, 0)
    out += struct.pack('>hhhhhIBBI', 0, 0, w, h, 2, 1, 3, 0, 0) + planes(art)
    if tool:
        out += string(DEFAULT_TOOL)
        out += struct.pack('>I', 4 * (len(TOOLTYPES) + 1)) + b''.join(string(t) for t in TOOLTYPES)
    else:                                 # OS 2 drawer data: flags (show
        out += struct.pack('>IH', 1, 1)   # icons), view by icon
    return out


# --- the colour image -------------------------------------------------------

def shaded(art, lighter=1.0):
    """Chunky pixels and palette: index 0 the transparent background."""
    h = len(art)
    palette, index, pixels = [(0, 0, 0)], {}, []
    for y, row in enumerate(art):
        t = round(y / (h - 1) * (SHADES - 1)) / (SHADES - 1)
        for c in row:
            if c == '.':
                pixels.append(0)
                continue
            top, bottom = MATERIALS[c]
            rgb = tuple(min(255, round((a + (b - a) * t) * lighter)) for a, b in zip(top, bottom))
            if rgb not in index:
                index[rgb] = len(palette)
                palette.append(rgb)
            pixels.append(index[rgb])
    return pixels, palette


def runs(values, depth):
    """Run-length code values (ByteRun1 on a bit stream: 8-bit counts,
    depth-bit values), as the OS 3.5 icon format has it."""
    bits = []

    def put(v, n):
        bits.extend((v >> (n - 1 - i)) & 1 for i in range(n))
    i = 0
    while i < len(values):
        n = 1
        while i + n < len(values) and values[i + n] == values[i] and n < 128:
            n += 1
        if n >= 2:
            put(257 - n, 8)
            put(values[i], depth)
            i += n
            continue
        j = i
        while j < len(values) and j - i < 128 and not (j + 1 < len(values) and values[j + 1] == values[j]):
            j += 1
        j = max(j, i + 1)
        put(j - i - 1, 8)
        for v in values[i:j]:
            put(v, depth)
        i = j
    bits.extend([0] * (-len(bits) % 8))
    return bytes(int(''.join(map(str, bits[k:k + 8])), 2) for k in range(0, len(bits), 8))


def unruns(data, count, depth):
    """Decode runs() (for the self-check)."""
    bits = ''.join(f'{b:08b}' for b in data)
    pos, out = 0, []

    def get(n):
        nonlocal pos
        v = int(bits[pos:pos + n], 2)
        pos += n
        return v
    while len(out) < count:
        c = get(8)
        if c < 128:
            out.extend(get(depth) for _ in range(c + 1))
        elif c > 128:
            v = get(depth)
            out.extend([v] * (257 - c))
    return out[:count]


def chunk(name, data):
    return name + struct.pack('>I', len(data)) + data + b'\0' * (len(data) & 1)


def imag(pixels, palette):
    depth = max(1, (len(palette) - 1).bit_length())
    data = runs(pixels, depth)
    assert unruns(data, len(pixels), depth) == pixels
    pal = b''.join(bytes(c) for c in palette)
    head = struct.pack('>BBBBBBHH',
                       0,                   # transparent colour
                       len(palette) - 1,    # colours - 1
                       3,                   # flags: transparent, palette
                       1,                   # image: run-length coded
                       0,                   # palette: plain RGB
                       depth,
                       len(data) - 1, len(pal) - 1)
    return chunk(b'IMAG', head + data + pal), len(pal)


def colour(art):
    h, w = len(art), len(art[0])
    normal, pal1 = imag(*shaded(art))
    selected, pal2 = imag(*shaded(art, SELECT_LIGHTER))
    face = struct.pack('>BBBBH', w - 1, h - 1, 1, 0x11, max(pal1, pal2) - 1)   # frameless, 1:1
    body = b'ICON' + chunk(b'FACE', face) + normal + selected
    return b'FORM' + struct.pack('>I', len(body)) + body


def diskobject(art=None, kind=WBPROJECT):
    art = art or shield_art()
    return classic(art, kind) + colour(art)


def drawer_icon():
    return diskobject(drawer_art(), WBDRAWER)


def preview(path, scale=4):
    """Classic and colour, normal and selected, side by side."""
    from PIL import Image
    arts = [shield_art(), drawer_art()]
    tiles = []
    for art in arts:
        h, w = len(art), len(art[0])
        cl = Image.new('RGB', (w, h))
        cl.putdata([WB_COLOURS[CLASSIC_PEN[c]] for row in art for c in row])
        tiles.append(cl)
        for lighter in (1.0, SELECT_LIGHTER):
            px, pal = shaded(art, lighter)
            im = Image.new('RGB', (w, h))
            im.putdata([WB_COLOURS[0] if p == 0 else pal[p] for p in px])
            tiles.append(im)
    W = sum(t.width for t in tiles) + 4 * (len(tiles) - 1)
    H = max(t.height for t in tiles)
    out = Image.new('RGB', (W, H), WB_COLOURS[0])
    x = 0
    for t in tiles:
        out.paste(t, (x, 0))
        x += t.width + 4
    out.resize((W * scale, H * scale), Image.NEAREST).save(path)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('out', type=Path, help="the game's icon")
    ap.add_argument('--drawer', type=Path, help="the drawer's icon")
    ap.add_argument('--png', type=Path, help='also save a preview, 4x')
    args = ap.parse_args()
    args.out.write_bytes(diskobject())
    if args.drawer:
        args.drawer.write_bytes(drawer_icon())
    if args.png:
        preview(args.png)
    return 0


if __name__ == '__main__':
    sys.exit(main())

"""Convert decoded graphics to Amiga bitplane formats.

Usage:
    python tools/planar.py build [--out work/build/gfx]
        every char / tile / sprite cell as interleaved 4-plane data
        (+ 1-plane masks for sprites), the form the blitter reads
    python tools/planar.py frame work/frames/f001500.bin OUTDIR
        one captured arcade frame as a 320x256, 8-bitplane AGA screen with
        its palette (tests/planar/view.s displays it)

Conventions (Amiga): bitplane 0 holds bit 0 of each pixel; within a byte the
leftmost pixel is bit 7; words are big-endian. "Interleaved" means each row
holds every plane in turn (row 0 plane 0, row 0 plane 1, ...), so one blit
with a modulo covers all planes of a cell.

Output is ROM-derived: it goes under work/ or build/, never into git.
"""
import argparse
import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
import gfx  # noqa: E402

REPO = Path(__file__).resolve().parent.parent


def planes(pixels, depth):
    """(..., h, w) pens -> (..., depth, h, w // 8) bitplane bytes."""
    bits = [np.packbits((pixels >> d) & 1, axis=-1) for d in range(depth)]
    return np.stack(bits, axis=-3)


def chunky(planar):
    """Inverse of planes(): (..., depth, h, wb) bytes -> (..., h, wb * 8) pens."""
    depth = planar.shape[-3]
    out = 0
    for d in range(depth):
        out = out | (np.unpackbits(planar[..., d, :, :], axis=-1).astype(np.uint16) << d)
    return out


def interleaved(cells, depth=4):
    """Cells (n, h, w) -> bytes: per cell, per row, each plane's row in turn."""
    return np.ascontiguousarray(planes(cells, depth).swapaxes(-3, -2)).tobytes()


def masks(cells):
    """1-plane masks: a bit is set wherever the pen is not 0 (transparent)."""
    return np.packbits(cells != 0, axis=-1).tobytes()


def screen(pixels, depth):
    """A full picture (h, w) -> bytes: plane 0 whole, then plane 1, ..."""
    return planes(pixels, depth).tobytes()


def aga_colours(rgb):
    """(n, 3) 8-bit RGB -> two lists of 12-bit colour words: the high nibbles,
    and the low nibbles (written with BPLCON3 LOCT set)."""
    rgb = np.asarray(rgb, np.uint16)
    hi = (rgb[:, 0] >> 4) << 8 | (rgb[:, 1] >> 4) << 4 | rgb[:, 2] >> 4
    lo = (rgb[:, 0] & 15) << 8 | (rgb[:, 1] & 15) << 4 | rgb[:, 2] & 15
    return hi, lo


def build(out):
    out.mkdir(parents=True, exist_ok=True)
    for region, cells in gfx.load().items():
        data = interleaved(cells)
        (out / f'{region}.bpl').write_bytes(data)
        line = f'{region:8} {len(cells):5} cells  {len(data) // 1024:4} KB'
        if region == 'sprites':
            m = masks(cells)
            (out / f'{region}.msk').write_bytes(m)
            line += f' + {len(m) // 1024} KB masks'
        print(line)


def frame(path, out):
    """Captured frame -> 320x256x8 screen.raw (planes in order) + palette.bin
    (256 high-nibble words, then 256 low-nibble words)."""
    import render
    state = render.load_state(path)
    idx = render.render_indices(state, gfx.load())
    rgb = state['palette'][idx].reshape(-1, 3)
    colours, pens = np.unique(np.vstack([[0, 0, 0], rgb]), axis=0, return_inverse=True)
    if len(colours) > 256:
        raise SystemExit(f'{len(colours)} colours: too many for one AGA screen')
    canvas = np.full((256, 320), pens[0], np.uint16)             # black border
    canvas[8:248, 32:288] = pens.reshape(-1)[1:].reshape(240, 256)
    out.mkdir(parents=True, exist_ok=True)
    (out / 'screen.raw').write_bytes(screen(canvas, 8))
    table = np.zeros((256, 3), np.uint16)
    table[:len(colours)] = colours
    hi, lo = aga_colours(table)
    (out / 'palette.bin').write_bytes(np.concatenate([hi, lo]).astype('>u2').tobytes())
    print(f'{path.stem}: {len(colours)} colours -> {out}')
    return canvas, table


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest='command', required=True)
    b = sub.add_parser('build')
    b.add_argument('--out', type=Path, default=REPO / 'work' / 'build' / 'gfx')
    f = sub.add_parser('frame')
    f.add_argument('frame', type=Path)
    f.add_argument('out', type=Path)
    args = ap.parse_args()
    if args.command == 'build':
        build(args.out)
    else:
        frame(args.frame, args.out)


if __name__ == '__main__':
    main()

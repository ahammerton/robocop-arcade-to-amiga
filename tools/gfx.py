"""Decode the RoboCop graphics ROM regions into 4-bit pixels.

Usage:
    python tools/gfx.py sheet [--out work/gfx]   # PNG contact sheets to look at

Library use (tools/render.py, tools/planar.py):
    gfx.load()  ->  {'char': (4096, 8, 8), 'tiles1': (2048, 16, 16),
                     'tiles2': (1024, 16, 16), 'sprites': (4096, 16, 16)}
    uint8 arrays of pens 0-15 (pen 0 is transparent except on the back layer).

Layouts (docs/MEMORYMAP.md, from MAME's dec0.cpp): every region holds its
four bitplanes in four equal quarters. Characters are 8 bytes per plane, one
byte per row, leftmost pixel in bit 7. 16x16 cells are 32 bytes per plane: the
first 16 bytes are the right-hand 8 pixels of rows 0-15, the next 16 the left.

The regions and everything decoded from them are ROM data: they stay under
work/ (ignored by git). See docs/LEGAL.md.
"""
import argparse
from pathlib import Path

import numpy as np

REPO = Path(__file__).resolve().parent.parent
EXTRACTED = REPO / 'work' / 'extracted' / 'robocop'

# Which quarter of the region holds each bitplane, most significant first.
PLANES = {
    'char':    (0, 2, 1, 3),
    'tiles1':  (1, 3, 0, 2),
    'tiles2':  (1, 3, 0, 2),
    'sprites': (1, 3, 0, 2),
}
SIZE = {'char': 8, 'tiles1': 16, 'tiles2': 16, 'sprites': 16}


def decode(region, data):
    """Region bytes -> (count, size, size) array of pens."""
    size = SIZE[region]
    quarter = len(data) // 4
    step = size * size // 8                       # bytes per cell per plane
    count = quarter // step
    pens = np.zeros((count, size, size), np.uint8)
    for bit, q in zip((8, 4, 2, 1), PLANES[region]):
        plane = np.frombuffer(data, np.uint8, quarter, q * quarter).reshape(count, step)
        if size == 8:
            bits = np.unpackbits(plane.reshape(count, 8, 1), axis=2)
        else:
            right = np.unpackbits(plane[:, :16].reshape(count, 16, 1), axis=2)
            left = np.unpackbits(plane[:, 16:].reshape(count, 16, 1), axis=2)
            bits = np.concatenate([left, right], axis=2)
        pens |= bits * np.uint8(bit)
    return pens


def load(src=EXTRACTED):
    return {r: decode(r, (src / f'{r}.bin').read_bytes()) for r in PLANES}


def sheet(cells, cols=32):
    """Lay cells out in a grid, grey levels, for looking at."""
    n, h, w = cells.shape
    rows = -(-n // cols)
    out = np.zeros((rows * h, cols * w), np.uint8)
    for i in range(n):
        r, c = divmod(i, cols)
        out[r * h:(r + 1) * h, c * w:(c + 1) * w] = cells[i] * 17
    return out


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('command', choices=['sheet'])
    ap.add_argument('--out', type=Path, default=REPO / 'work' / 'gfx')
    args = ap.parse_args()

    from PIL import Image
    args.out.mkdir(parents=True, exist_ok=True)
    for region, cells in load().items():
        path = args.out / f'{region}.png'
        Image.fromarray(sheet(cells, 64 if SIZE[region] == 8 else 32)).save(path)
        print(f'{region:8} {len(cells):5} cells -> {path}')


if __name__ == '__main__':
    main()

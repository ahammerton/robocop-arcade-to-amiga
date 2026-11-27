"""Verify the user's MAME RoboCop ROM sets and rebuild MAME's memory regions.

Usage:
    python tools/roms.py verify  [--romdir roms]
    python tools/roms.py extract [--romdir roms] [--out work/extracted]

ROMs are matched by CRC32 + SHA1, not by file name, so renamed files and
merged / split / non-merged MAME sets all work. A clone set (robocopb) may
take files it shares with its parent from the parent's zip. Older overdumps
(the right data followed by junk, e.g. 1 KB mb7116e.12c for a 512-byte PROM)
are accepted; `extract` writes trimmed copies to work/mame/roms for MAME.

The extracted regions are ROM data: they go under work/ (ignored by git)
and must never be committed. See docs/LEGAL.md.
"""
import argparse
import hashlib
import json
import sys
import zipfile
import zlib
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
SETS = json.loads((REPO / 'tools' / 'romsets.json').read_text())

# Region sizes and load methods, from MAME's dec0.cpp ROM_START blocks.
# 'interleave' = ROM_LOAD16_BYTE: each file supplies every other byte.
REGIONS = {
    'maincpu':  {'size': 0x40000,  'interleave': True},   # MAME maps 0x60000; 0x40000 is populated
    'audiocpu': {'size': 0x10000},
    'sub':      {'size': 0x2000},                          # PROM sits at 0x1e00 (top of HuC6280 page 0)
    'char':     {'size': 0x20000},
    'tiles1':   {'size': 0x40000},
    'tiles2':   {'size': 0x20000},
    'sprites':  {'size': 0x80000},
    'oki':      {'size': 0x40000},
    'proms':    {'size': 0x600},
}


def scan(romdir):
    """Index every file in every zip (and loose file) under romdir by (crc, size)."""
    index = {}
    for path in sorted(romdir.iterdir()):
        if path.suffix.lower() == '.zip':
            with zipfile.ZipFile(path) as z:
                for info in z.infolist():
                    if not info.is_dir():
                        index.setdefault((info.CRC, info.file_size), (path, info.filename))
        elif path.is_file() and path.name != 'README.md':
            data = path.read_bytes()
            index.setdefault((zlib.crc32(data), len(data)), (path, None))
    return index


def read(src):
    path, member = src
    if member is None:
        return path.read_bytes()
    with zipfile.ZipFile(path) as z:
        return z.read(member)


def find_overdump(rom, index):
    """Some older dumps are larger than MAME's: the right data, then junk.
    Return (data, source) when a larger file starts with the expected data."""
    crc = int(rom['crc'], 16)
    for (_, size), src in index.items():
        if size > rom['size']:
            data = read(src)[:rom['size']]
            if zlib.crc32(data) == crc:
                return data, src
    return None, None


def find_set(name, index, overdumps=None):
    """Return {rom name: bytes} for a set, or a list of what is missing / bad.
    ROMs recovered from overdumps are also added to `overdumps`."""
    found, problems = {}, []
    for rom in SETS[name]['roms']:
        src = index.get((int(rom['crc'], 16), rom['size']))
        if src is None:
            data, src = find_overdump(rom, index)
            if data is None:
                problems.append(f"missing {rom['name']} (crc {rom['crc']})")
                continue
            print(f"    {rom['name']}: using the first {rom['size']} bytes of overdump "
                  f"{src[1] or src[0].name} ({src[0].name})")
            if overdumps is not None:
                overdumps[rom['name']] = data
        else:
            data = read(src)
        if hashlib.sha1(data).hexdigest() != rom['sha1']:
            problems.append(f"bad SHA1 for {rom['name']} in {src[0].name}")
            continue
        found[rom['name']] = data
    return found, problems


def build_regions(name, found):
    regions = {r: bytearray(REGIONS[r]['size']) for r in REGIONS}
    for rom in SETS[name]['roms']:
        region, data = rom['region'], found[rom['name']]
        buf, off = regions[region], rom['offset']
        if REGIONS[region].get('interleave'):
            buf[off:off + 2 * len(data):2] = data
        else:
            buf[off:off + len(data)] = data
    return {r: bytes(b) for r, b in regions.items()
            if any(rom['region'] == r for rom in SETS[name]['roms'])}


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('command', choices=['verify', 'extract'])
    ap.add_argument('--romdir', type=Path, default=REPO / 'roms')
    ap.add_argument('--out', type=Path, default=REPO / 'work' / 'extracted')
    args = ap.parse_args()

    index = scan(args.romdir)
    ok, overdumps = {}, {}
    for name in SETS:
        found, problems = find_set(name, index, overdumps)
        status = 'ok' if not problems else f'{len(problems)} problem(s)'
        print(f"{name:9} {SETS[name]['description']}: {status}")
        for p in problems:
            print('    ' + p)
        if not problems:
            ok[name] = found

    if 'robocop' not in ok:
        print('\nThe parent set (robocop) is required.')
        return 1
    if args.command == 'extract':
        for name, found in ok.items():
            out = args.out / name
            out.mkdir(parents=True, exist_ok=True)
            for region, data in build_regions(name, found).items():
                (out / f'{region}.bin').write_bytes(data)
            print(f'extracted {name} -> {out}')
        if overdumps:
            # MAME rejects wrong-sized files; give it trimmed copies on a second
            # ROM path (scripts/mame.sh adds work/mame/roms after roms/).
            fixed = REPO / 'work' / 'mame' / 'roms' / 'robocop'
            fixed.mkdir(parents=True, exist_ok=True)
            for rom_name, data in overdumps.items():
                (fixed / rom_name).write_bytes(data)
            print(f'wrote {len(overdumps)} trimmed overdump(s) for MAME -> {fixed}')
    return 0


if __name__ == '__main__':
    sys.exit(main())

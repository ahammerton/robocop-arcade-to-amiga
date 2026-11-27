"""Apply src/patches.s to the user's 68000 program.

Usage:
    python tools/patch.py [--out work/build/maincpu.bin]

Assembles src/patches.s with vasm to Motorola S-records (without vasm, it
uses the prebuilt release/patches.s28, tools/release.py), checks that the
extracted ROM image is exactly the one the patches were written for (SHA1 of
the robocop set's 256 KB program), and writes the patched image: the original
256 KB with the ORG blocks laid over it, followed by the new code from $40000.

It also writes the relocation table for the patched program (maincpu.rel):
src/reloc.txt (tools/reloc.py) for the original program, minus fields the patches
overwrite, plus the address fields in the patch code itself (found with
Capstone). Format, all big-endian longs: for each region in reloc.REGIONS
order (rom, dem01, bac06, io, ram), a count followed by that many offsets of
32-bit fields holding an arcade address in that region.

Every patched range inside the original ROM is listed so the patches stay
easy to review. Output is ROM-derived: it stays under work/.
"""
import argparse
import hashlib
import os
import struct
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import m68k  # noqa: E402
import reloc  # noqa: E402

REPO = Path(__file__).resolve().parent.parent
ROM = REPO / 'work' / 'extracted' / 'robocop' / 'maincpu.bin'
ROM_SIZE = 0x40000
ROM_SHA1 = '50c9360f2bc663f69bea822140440e23c1da8f47'   # robocop (World, rev 4)


RELEASE = REPO / 'release' / 'patches.s28'


def vasm():
    if os.environ.get('VASM'):
        return Path(os.environ['VASM'])
    tools = Path(os.environ.get('AMIGA_TOOLS', Path.home() / 'amiga' / 'tools'))
    return tools / 'amiga-debug' / 'extension' / 'bin' / 'win32' / 'vasmm68k_mot.exe'


def assemble(src, out, assembler=None):
    """S-record text of src (written to out too); without vasm, the
    prebuilt release copy."""
    assembler = assembler or vasm()
    out.parent.mkdir(parents=True, exist_ok=True)
    if not assembler.exists():
        print(f'(vasm not found: using the prebuilt {RELEASE.relative_to(REPO)})')
        out.write_bytes(RELEASE.read_bytes())
        return out.read_text()
    subprocess.run([str(assembler), '-quiet', '-m68000', '-Fsrec', '-s28', '-I', str(src.parent),
                    '-o', str(out), str(src)], check=True)
    return out.read_text()


def srecords(text):
    """S-record text -> list of (address, bytes), merging adjacent records."""
    blocks = []
    for line in text.split():
        kind = line[1]
        if kind not in '123':
            continue
        raw = bytes.fromhex(line[2:])
        if sum(raw) & 0xff != 0xff:
            raise ValueError(f'bad S-record checksum: {line}')
        alen = {'1': 2, '2': 3, '3': 4}[kind]
        addr = int.from_bytes(raw[1:1 + alen], 'big')
        data = raw[1 + alen:-1]
        if blocks and blocks[-1][0] + len(blocks[-1][1]) == addr:
            blocks[-1] = (blocks[-1][0], blocks[-1][1] + data)
        else:
            blocks.append((addr, data))
    return blocks


def apply(rom, blocks):
    if hashlib.sha1(rom).hexdigest() != ROM_SHA1:
        raise SystemExit('The 68000 ROM image is not the robocop set these patches are for '
                         '(run tools/roms.py verify).')
    end = max(a + len(d) for a, d in blocks)
    image = bytearray(rom) + bytes(max(0, end - len(rom)))
    for addr, data in blocks:
        image[addr:addr + len(data)] = data
    return bytes(image)


def relocations(image, blocks, table):
    """Relocations for the patched image: {offset: region}."""
    patched = set()
    for addr, data in blocks:
        patched.update(range(addr, addr + len(data)))
    out = {a: r for a, r in table.items() if not patched.intersection(range(a, a + 4))}
    for addr, data in blocks:
        for at, value, mode in m68k.fields(data, addr):
            if mode == 'absw':
                raise SystemExit(f'patch at ${at:06x}: absolute short ${value:04x}.w cannot be '
                                 'relocated; write it as (${value:x}).l')
            reg = reloc.region(value)
            if reg and (mode == 'abs' or reg != 'rom' or value >= reloc.ROM_END):
                out[at] = reg
            elif reg:
                raise SystemExit(f'patch at ${at:06x}: is #${value:x} an address? '
                                 'Use an absolute operand for ROM addresses in patches.')
    return out


def write_relocs(path, relocs):
    names = [r[0] for r in reloc.REGIONS]
    out = b''
    for name in names:
        offs = sorted(a for a, r in relocs.items() if r == name)
        out += struct.pack(f'>I{len(offs)}I', len(offs), *offs)
    path.write_bytes(out)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('--src', type=Path, default=REPO / 'src' / 'patches.s')
    ap.add_argument('--out', type=Path, default=REPO / 'work' / 'build' / 'maincpu.bin')
    ap.add_argument('--relocs', type=Path, default=REPO / 'src' / 'reloc.txt')
    args = ap.parse_args()

    blocks = srecords(assemble(args.src, REPO / 'build' / 'patch' / 'patches.s28'))
    image = apply(ROM.read_bytes(), blocks)
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_bytes(image)
    for addr, data in blocks:
        where = 'ROM' if addr < ROM_SIZE else 'new'
        print(f'  ${addr:06x}  {len(data):5} bytes  {where}')
    print(f'patched image ({len(image) // 1024} KB) -> {args.out}')
    table = {int(a, 16): r for a, r in (line.split() for line in args.relocs.read_text().splitlines()
                                        if line and not line.startswith('#'))}
    relocs = relocations(image, blocks, table)
    rel = args.out.with_suffix('.rel')
    write_relocs(rel, relocs)
    print(f'{len(relocs)} relocations -> {rel}')
    return 0


if __name__ == '__main__':
    sys.exit(main())

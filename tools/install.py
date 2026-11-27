"""Build the port's game data from the user's own ROM set.

Usage:
    python tools/install.py [--romdir roms] [--out work/build] [--mame PATH] [--whdload work]

Runs every step in order and stops at the first failure:

  1. roms.py      check the ROM set (CRC32 + SHA1) and rebuild MAME's regions
  2. gfx/planar   decode graphics, write Amiga bitplane data      -> gfx/
  3. sfx capture  record the FM sound effects and the music in MAME, about
                  4 minutes (skipped, with a warning, if MAME can't be
                  found: speech only then)
  4. sfx build    speech, effects and music as Paula samples      -> sfx/*.bin
  5. patch        apply src/patches.s to the 68000 program        -> maincpu.bin
  6. package      the WHDLoad drawer                         -> WHDLOAD/RoboCop
                  (tools/package.py)

Steps 5 and 6 assemble our code with vasm if it's installed, else they use
the prebuilt copies in release/ (tools/release.py).

The output is built from the user's ROMs and is theirs alone: never
distribute or commit it.
"""
import argparse
import subprocess
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
TOOLS = REPO / 'tools'
sys.path.insert(0, str(TOOLS))
import sfx  # noqa: E402


def step(title, *args):
    print(f'\n== {title}', flush=True)
    r = subprocess.run([sys.executable, *map(str, args)], cwd=REPO)
    if r.returncode:
        raise SystemExit(f'install stopped: {title} failed')


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('--romdir', type=Path, default=REPO / 'roms')
    ap.add_argument('--out', type=Path, default=REPO / 'work' / 'build')
    ap.add_argument('--mame', help='MAME executable, to record the sound effects and music (default: $MAME, the PATH)')
    ap.add_argument('--whdload', type=Path, default=REPO / 'work', help='where the WHDLoad drawer goes')
    args = ap.parse_args()

    step('ROM set', TOOLS / 'roms.py', 'extract', '--romdir', args.romdir)
    step('graphics', TOOLS / 'planar.py', 'build', '--out', args.out / 'gfx')
    mame = sfx.find_mame(args.mame)
    if mame:
        step('sound effects and music (recorded in MAME, about 4 minutes)', TOOLS / 'sfx.py', 'capture', '--mame', mame,
             '--romdir', args.romdir)
    else:
        print('\n== sound effects and music: MAME not found (give --mame), so speech only')
    step('sounds', TOOLS / 'sfx.py', 'build', '--out', args.out / 'sfx')
    step('68000 program', TOOLS / 'patch.py', '--out', args.out / 'maincpu.bin')
    step('WHDLoad drawer', TOOLS / 'package.py', '--build', args.out, '--out', args.whdload)
    print(f'\ninstall done -> {args.out}')
    return 0


if __name__ == '__main__':
    sys.exit(main())

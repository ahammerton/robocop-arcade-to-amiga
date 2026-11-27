"""Package the port for WHDLoad: a RoboCop drawer ready to copy to the Amiga.

Usage:
    python tools/package.py [--build work/build] [--out work] [-D NAME[=VALUE] ...]

Assembles the slave (src/slave.s) and the main program (src/whdload.s) with
vasm, and lays out:

    OUT/RoboCop/RoboCop.slave
    OUT/RoboCop.info                                 (the drawer's icon, tools/icon.py)
    OUT/RoboCop/RoboCop.info                         (the game's icon)
    OUT/RoboCop/ReadMe.txt
    OUT/RoboCop/data/robocop.main
    OUT/RoboCop/data/maincpu.bin, maincpu.rel, *.bpl   (from BUILD)
    OUT/RoboCop/data/sfx.bin, musNN.bin                (if BUILD has them)

The data files are built from the user's own ROMs (tools/install.py): the
drawer is theirs alone, never to be distributed. A saved high-score file
already in the drawer is kept. -D passes symbols to the main program's
assembly (test builds: scripts/whdload.sh).

The tools come from the same places as env.sh: $VASM, $WHDLOAD_DEV and
$AMIGA_BIN, else under $AMIGA_TOOLS (default ~/amiga/tools). Without vasm
the prebuilt slave and main program in release/ are used
(tools/release.py); test builds (-D) need vasm.
"""
import argparse
import os
import shutil
import subprocess
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO / 'tools'))
import icon  # noqa: E402
DATA = ['maincpu.bin', 'maincpu.rel', 'gfx/tiles1.bpl', 'gfx/tiles2.bpl', 'gfx/sprites.bpl', 'gfx/char.bpl']
README = """RoboCop (Data East, 1988) for WHDLoad, built from your own ROMs.

Needs: an AGA Amiga with a 68020 or better, 2 MB of chip RAM and about
3.5 MB of free fast RAM in one block, and WHDLoad 17 or newer.

Double-click the RoboCop icon (WHDLoad must be in C:), or run it from a
shell in this drawer:  WHDLoad RoboCop.slave

Controls: joystick or CD32 pad in port 2. Keys: cursor keys, Ctrl
(attack), Alt (jump), Space (start), 5 (coin), P (pause), F10 (quit).
Custom1=1 turns off jumping with Up for one-button sticks.

High scores are saved in data/highscores. The files in data/ are made
from your ROMs: they are yours alone, don't share them.
"""


def tool_paths():
    tools = Path(os.environ.get('AMIGA_TOOLS', Path.home() / 'amiga' / 'tools'))
    amiga_bin = Path(os.environ.get('AMIGA_BIN', tools / 'amiga-debug' / 'extension' / 'bin' / 'win32'))
    vasm = Path(os.environ.get('VASM', amiga_bin / 'vasmm68k_mot.exe'))
    whd = Path(os.environ.get('WHDLOAD_DEV', tools / 'whdload-dev' / 'WHDLoad'))
    return vasm, [REPO / 'src', whd / 'Include', amiga_bin / 'opt' / 'm68k-amiga-elf' / 'sys-include']


def assemble(vasm, incs, src, out, extra=()):
    cmd = [str(vasm), '-quiet', '-m68020', '-Fhunkexe', '-nosym', *extra]
    for i in incs:
        cmd += ['-I', str(i)]
    r = subprocess.run(cmd + ['-o', str(out), str(src)], cwd=REPO)
    if r.returncode:
        raise SystemExit(f'package: assembling {src.name} failed')


def package(build, out, defs=(), slave_defs=()):
    vasm, incs = tool_paths()
    if not vasm.exists() and (defs or slave_defs):
        raise SystemExit(f'package: vasm not found ({vasm}): set $VASM (test builds need it)')
    missing = [f for f in DATA if not (build / f).exists()]
    if missing:
        raise SystemExit(f'package: run tools/install.py first (missing {", ".join(missing)})')
    drawer = out / 'RoboCop'
    data = drawer / 'data'
    saved = data / 'highscores'
    scores = saved.read_bytes() if saved.exists() else None
    if drawer.exists():
        shutil.rmtree(drawer)
    data.mkdir(parents=True)
    if vasm.exists():
        assemble(vasm, incs, REPO / 'src' / 'slave.s', drawer / 'RoboCop.slave', [f'-D{d}' for d in slave_defs])
        # (resload_Relocate takes only Kickstart 1.x hunk types)
        assemble(vasm, incs, REPO / 'src' / 'whdload.s', data / 'robocop.main',
                 ['-kick1hunks'] + [f'-D{d}' for d in defs])
    else:
        print('(vasm not found: using the prebuilt release/RoboCop.slave and robocop.main)')
        shutil.copy2(REPO / 'release' / 'RoboCop.slave', drawer)
        shutil.copy2(REPO / 'release' / 'robocop.main', data)
    for f in DATA:
        shutil.copy2(build / f, data)
    for f in sorted((build / 'sfx').glob('*.bin')):
        shutil.copy2(f, data)
    if scores is not None:
        saved.write_bytes(scores)
    (drawer / 'RoboCop.info').write_bytes(icon.diskobject())
    (out / 'RoboCop.info').write_bytes(icon.drawer_icon())
    (drawer / 'ReadMe.txt').write_text(README, newline='\n')
    return drawer


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('--build', type=Path, default=REPO / 'work' / 'build', help="tools/install.py's output")
    ap.add_argument('--out', type=Path, default=REPO / 'work', help='where the RoboCop drawer goes')
    ap.add_argument('-D', dest='defs', action='append', default=[], help='a symbol for the main program')
    ap.add_argument('--slave-D', dest='slave_defs', action='append', default=[], help='a symbol for the slave')
    args = ap.parse_args()
    drawer = package(args.build, args.out, args.defs, args.slave_defs)
    print(f'WHDLoad drawer -> {drawer}')
    return 0


if __name__ == '__main__':
    sys.exit(main())

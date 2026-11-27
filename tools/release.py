"""Build the prebuilt files in release/, so installing needs no assembler.

Usage:
    python tools/release.py            # rebuild release/ with vasm
    python tools/release.py --check    # fail if release/ differs from a fresh build

release/ holds our own code, assembled: the WHDLoad slave (RoboCop.slave),
the main program (robocop.main) and the patches for the arcade program
(patches.s28, Motorola S-records of src/patches.s). No ROM data is in them
(docs/LEGAL.md), so they ship with the project. tools/patch.py and
tools/package.py use them when vasm isn't installed; with vasm they
assemble the sources themselves. Run this after changing src/ (vasm's
output is the same byte for byte every time, so --check works as a test).
"""
import argparse
import filecmp
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import package  # noqa: E402
import patch  # noqa: E402

REPO = Path(__file__).resolve().parent.parent
RELEASE = REPO / 'release'
FILES = ['RoboCop.slave', 'robocop.main', 'patches.s28']


def build(out):
    vasm, incs = package.tool_paths()
    if not vasm.exists():
        raise SystemExit(f'release: vasm not found ({vasm}): set $VASM')
    out.mkdir(parents=True, exist_ok=True)
    package.assemble(vasm, incs, REPO / 'src' / 'slave.s', out / 'RoboCop.slave')
    package.assemble(vasm, incs, REPO / 'src' / 'whdload.s', out / 'robocop.main', ['-kick1hunks'])
    patch.assemble(REPO / 'src' / 'patches.s', out / 'patches.s28', vasm)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('--check', action='store_true')
    args = ap.parse_args()
    if not args.check:
        build(RELEASE)
        print(f'release -> {RELEASE}: ' + ', '.join(FILES))
        return 0
    with tempfile.TemporaryDirectory() as tmp:
        build(Path(tmp))
        stale = [f for f in FILES if not (RELEASE / f).exists() or not filecmp.cmp(Path(tmp) / f, RELEASE / f, False)]
    if stale:
        print('release/ is out of date (run tools/release.py): ' + ', '.join(stale))
        return 1
    print('release/ matches the sources')
    return 0


if __name__ == '__main__':
    sys.exit(main())

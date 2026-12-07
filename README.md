# A conversion of the RoboCop Arcade game for the Amiga 1200

**Legal notice.** This is an unofficial, non-commercial fan project. It is not
affiliated with, authorised or endorsed by Data East, its successors, MGM,
Orion Pictures or any other rights holder. The *RoboCop* arcade game (its
program code, graphics, sound and music) is copyrighted, and *RoboCop* is a
trademark of its owner; the name is used here only to say which game this
project works with. 

**This repository contains none of the game:** no ROM
images, nothing extracted, decoded or converted from them, and no disassembly
of the game's code. It holds only original code, tools and documentation
written for this project, and the prebuilt files in `release/` are that same
code assembled, with no byte from the ROMs in them. 

To use it you must supply
your own copy of the arcade ROMs, legally obtained (for example, dumped from a
circuit board you own). The ROMs are not provided, linked to or shared here,
so please don't ask for them. 

The installer builds the Amiga game from your
ROMs on your own computer, and everything it makes (the graphics, sounds,
music, patched program and WHDLoad drawer) comes from them: it is for your
own use only and must not be shared or uploaded. 

Laws differ between
countries, and nothing here is legal advice; whether you may use your ROMs
this way where you live is your own responsibility. If you are a rights
holder and have a concern, please open an issue and it will be dealt with
promptly. The rules this project follows are in [docs/LEGAL.md](docs/LEGAL.md).

Builds Data East's 1988 arcade game *RoboCop* for the AGA Amiga, installed
and run through WHDLoad, from your own copy of the arcade ROMs. The arcade's
68000 program runs on the Amiga's processor, patched where the arcade
hardware differs; new code draws the arcade's picture with the AGA chipset
and plays its sound on Paula.

## What you need

On your computer:

- Python 3 with the packages in `tools-requirements.txt`
  (`pip install -r tools-requirements.txt`)
- Your own MAME `robocop` ROM set (`robocop.zip`), placed in `roms/`
  (see [roms/README.md](roms/README.md))
- MAME, for the sound effects and music: the installer records them by
  running your ROMs in MAME. Without MAME the game has speech only.

On the Amiga:

- An AGA Amiga with a 68020 or better, 2 MB of chip RAM and about 3.5 MB of
  free fast RAM in one block (a PAL A1200 with fast RAM is the target)
- WHDLoad 17 or newer, installed in `C:`

## Building

```sh
pip install -r tools-requirements.txt
python tools/install.py --mame path/to/mame
```

The installer checks your ROM set against its known hashes, then builds
everything in `work/`, which git ignores:

1. checks the ROMs and unpacks them (`tools/roms.py`)
2. converts the graphics to Amiga bitplanes (`tools/planar.py`)
3. records the sound effects and music in MAME, about 4 minutes
   (`tools/sfx.py capture`), then codes them for Paula (`tools/sfx.py build`)
4. patches the arcade's 68000 program and writes its relocation table
   (`tools/patch.py`)
5. lays out the WHDLoad drawer (`tools/package.py`)

The result is `work/RoboCop` and its icon `work/RoboCop.info`. Copy both to
your Amiga's hard disk and double-click the RoboCop icon. The drawer's
`ReadMe.txt` lists the controls. High scores are saved in the drawer.

## Rebuilding the Amiga code

An assembler isn't needed: the WHDLoad slave, the main program and the
patches are prebuilt in `release/` from the sources in `src/`, and the
installer uses those. To assemble them yourself, install vasm (`vasmm68k_mot`)
and the WHDLoad developer includes, and set `VASM` and `WHDLOAD_DEV` (and
`AMIGA_BIN` for the AmigaOS includes); the installer then assembles `src/`
instead. `python tools/release.py --check` confirms that `release/` matches
the sources. See [release/README.md](release/README.md).

## Licence

The project's own code, tools and documentation are under the MIT licence
([LICENSE](LICENSE)). It grants no rights in the arcade game or anything
built from its ROMs.

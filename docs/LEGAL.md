# Legal approach: bring your own ROMs

Not legal advice. This is the policy the project follows to reduce risk.

The arcade ROMs are copyrighted (the game code and art by Data East's successor
rights holder; the RoboCop name and character by MGM/Orion). Using the original
ROMs does not make copying them legal. This project avoids distributing anything it
does not own.

## Never commit

- ROM files or ROM sets (`*.zip`, `*.bin`, etc.)
- Anything extracted or decoded from the ROMs: graphics, palettes, samples, maps
- Disassembly listings or reassembled game source derived from the ROMs
- MAME trace logs or memory dumps containing game code or data
- AmigaOS files (Kickstart ROMs, Workbench disks or anything taken from them):
  the test scripts read the user's own copies and write only to `build/`
- Music transcribed note for note from the arcade without a separate arrangement

## May commit

- Original code: engine, renderer, input, audio player glue, WHDLoad slave
  and main program (the drawer `tools/package.py` makes also holds the
  user's data files, so the drawer itself is never distributed)
- Our own code assembled (`release/`: the slave, the main program and the
  patches as S-records), so installing needs no assembler
- Installer and conversion tools
- Patch descriptions (addresses and replacement code written for this project)
- ROM file names, sizes and hashes (`tools/romsets.json`, as published by MAME),
  used to verify the user's ROMs
- Documentation and hardware notes
- Labels and comments that describe the game without reproducing its code
- Third-party code only under its own licence, with its notice kept

## How users get a playable game

1. Supply their own MAME `robocop` set, ideally dumped from a PCB they own.
2. Run the installer, which checks the ROM hashes and builds the game files locally.
   With MAME installed, it also records the arcade's FM sound effects and
   music by running the user's own ROMs in MAME (`tools/sfx.py capture`).
   The recordings are made and kept on the user's machine, like the decoded
   graphics, and never ship. Nothing transcribed or arranged from the music
   is in the project: only the tool that records it.

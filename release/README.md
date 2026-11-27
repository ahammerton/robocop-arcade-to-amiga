# Prebuilt files

Our own code, assembled, so installing needs no assembler:

| File | From | Used by |
| --- | --- | --- |
| `RoboCop.slave` | `src/slave.s` | `tools/package.py`: the WHDLoad slave |
| `robocop.main` | `src/whdload.s` (with the game, renderer, sound and input) | `tools/package.py`: the main program |
| `patches.s28` | `src/patches.s` (with `src/prot.s`), Motorola S-records | `tools/patch.py`: the patches for the arcade program |

None of them holds ROM data (docs/LEGAL.md). With vasm installed the tools
assemble the sources instead. After changing `src/`, rebuild these with
`python tools/release.py`; `python tools/release.py --check` fails if they
no longer match the sources.

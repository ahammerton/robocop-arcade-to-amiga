"""Convert the OKI M6295 ADPCM samples (speech and effects) to 8-bit PCM.

Usage:
    python tools/oki.py list                       # the phrase table
    python tools/oki.py build [--out work/build/sfx] [--wav work/sfx]

`build` writes oki.bin for the Amiga (layout below) and, with --wav, one
16-bit WAV per phrase to listen to.

The M6295 (1 MHz, pin 7 high in RoboCop) plays at 1,000,000 / 132 = 7,576 Hz,
close enough to a Paula period of 468 on a PAL machine (7,579 Hz) that the
samples need no resampling. The start of the ROM holds a table of 8-byte
entries, one per phrase 0-127: an 18-bit start and end address, then two
unused bytes. The 6502 plays phrase n for sound command $3E + n. Phrase data is 4-bit ADPCM, high nibble first, decoded with
the standard OKI / Dialogic algorithm: a 12-bit signal, a 49-entry step
table (16 growing by 10% a step) and step-index changes of -1, -1, -1, -1,
+2, +4, +6, +8. The chip resets the decoder at the start of each phrase.

oki.bin (big-endian): word count, then per phrase a long offset from the
start of the file and a long length in bytes (0 for an unused phrase), then
the signed 8-bit samples, each phrase padded to an even length for Paula.

Output is ROM-derived: it goes under work/, never into git.
"""
import argparse
import struct
import wave
from pathlib import Path

import numpy as np

REPO = Path(__file__).resolve().parent.parent
ROM = REPO / 'work' / 'extracted' / 'robocop' / 'oki.bin'
RATE = 1_000_000 // 132
PHRASES = 128

STEPS = [int(16 * 1.1 ** i) for i in range(49)]
INDEX_SHIFT = [-1, -1, -1, -1, 2, 4, 6, 8]


def table(rom):
    """{phrase: (start, end)}. RoboCop's table is shorter than the chip's 128
    entries: it ends at the first empty entry, and the bytes after it are
    sample data that only looks like more entries."""
    out = {}
    for n in range(PHRASES):
        e = rom[n * 8:n * 8 + 8]
        start = int.from_bytes(e[0:3], 'big') & 0x3ffff
        end = int.from_bytes(e[3:6], 'big') & 0x3ffff
        if not any(e):
            break
        if e[6:8] != bytes(2) or not start < end < len(rom):
            raise ValueError(f'phrase {n}: unexpected table entry {e.hex()}')
        out[n] = (start, end)
    if min(s for s, _ in out.values()) < (len(out) + 1) * 8:
        raise ValueError('phrase data overlaps the table')
    return out


def decode(data):
    """ADPCM bytes -> 12-bit signed samples (int16, range -2048..2047)."""
    signal, index = 0, 0
    out = np.empty(len(data) * 2, np.int16)
    for i, byte in enumerate(data):
        for j, nibble in enumerate((byte >> 4, byte & 15)):
            step = STEPS[index]
            diff = ((2 * (nibble & 7) + 1) * step) // 8
            signal += -diff if nibble & 8 else diff
            signal = max(-2048, min(2047, signal))
            index = max(0, min(48, index + INDEX_SHIFT[nibble & 7]))
            out[2 * i + j] = signal
    return out


def phrases(rom):
    return {n: decode(rom[s:e + 1]) for n, (s, e) in table(rom).items()}


def to_paula(samples):
    """12-bit signal -> signed 8-bit bytes, padded to an even length."""
    b = (samples >> 4).astype(np.int8).tobytes()
    return b + b'\0' * (len(b) & 1)


def build(rom, out, wav_dir):
    pcm = phrases(rom)
    head = struct.pack('>H', PHRASES)
    body = b''
    entries = []
    base = 2 + PHRASES * 8
    for n in range(PHRASES):
        if n in pcm:
            b = to_paula(pcm[n])
            entries.append(struct.pack('>II', base + len(body), len(b)))
            body += b
        else:
            entries.append(struct.pack('>II', 0, 0))
    out.mkdir(parents=True, exist_ok=True)
    (out / 'oki.bin').write_bytes(head + b''.join(entries) + body)
    print(f'{len(pcm)} phrases, {len(body) // 1024} KB of 8-bit PCM -> {out / "oki.bin"}')
    if wav_dir:
        wav_dir.mkdir(parents=True, exist_ok=True)
        for n, s in pcm.items():
            with wave.open(str(wav_dir / f'{n:03d}.wav'), 'wb') as w:
                w.setnchannels(1)
                w.setsampwidth(2)
                w.setframerate(RATE)
                w.writeframes((s.astype('<i2') << 4).tobytes())
        print(f'WAVs -> {wav_dir}')


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('command', choices=['list', 'build'])
    ap.add_argument('--out', type=Path, default=REPO / 'work' / 'build' / 'sfx')
    ap.add_argument('--wav', type=Path)
    args = ap.parse_args()
    rom = ROM.read_bytes()
    if args.command == 'list':
        for n, (s, e) in table(rom).items():
            print(f'{n:3}  ${s:05x}-${e:05x}  {(e - s + 1) * 2 / RATE:5.2f} s')
    else:
        build(rom, args.out, args.wav)


if __name__ == '__main__':
    main()

"""Sound effects, speech and music for Paula, from the user's ROMs.

Usage:
    python tools/sfx.py capture [--mame PATH] [--romdir roms]
    python tools/sfx.py build [--max-rate 11025] [--music-rate 8287] [--out work/build/sfx] [--wav DIR]
    python tools/sfx.py list

The 68000 asks for a sound by writing a command byte to the 6502 sound CPU
(docs/SOUND.md). The 6502's program says what each command plays:

  $01-$03       stop: everything, the effects, the music
  $04-$30       effects, played on the YM2203 (FM channels 0-2, SSG 12-14)
  $31-$3D       music (the YM3812 and YM2203 FM channel 1)
  $3E + n       OKI phrase n (speech and a few effects)

Speech comes straight from the OKI ROM (tools/oki.py). The FM effects and
the music are recorded: `capture` runs the user's MAME twice with
mame/sfxcapture.lua, which holds the 68000 and plays each command alone,
saving a WAV and a log of when each command was sent: the effects for 5
seconds each (work/sfx/), the music for 4 minutes each (work/music/), with
a log of the 6502's sequence pointers. A piece of music loops where every
channel's pointers start repeating; the loop's start and length come from
that log, exact to the 6502's tick, and the loop is cut from the second
time round, so its start has the first time's echoes in it, with a 10 ms
crossfade at its end. Without a capture, sfx.bin has the speech only.

Each effect gets the lowest Paula rate (periods 468, 322, 214, 161: 7.6,
11, 16.6 and 22 kHz) that keeps 97% of its energy, up to --max-rate; the
music plays at --music-rate. Every sound is normalised to the full 8 bits,
with a Paula volume that restores the arcade's mix (the loudest sound in
the recordings plays at 64), and coded in 4 bits a sample (tools/dpcm.py).

Each command also lists what it takes, as group bits: 0-2 the YM2203's FM
channels, 3-5 its SSG channels, 6-7 the OKI voices, 8 the music. A new
command stops whatever plays on its groups, as on the arcade, so the stop
commands and the few silent effects (which only take a channel) stop
sounds too.

Banks (big-endian): "RSB1", long count, the 16 x 16 delta tables (signed
bytes), then 20 bytes per entry: long offset from the start of the file
(0: no sound), long samples (a multiple of 4), long loop start (a sample,
a multiple of 64; -1: no loop), word Paula period, byte volume (0-64),
byte 0, word groups, word 0; then the coded blocks. sfx.bin has an entry
per command ($00-$4F; the music's have only their groups); each piece of
music is a bank of its own, musNN.bin (NN = its command), with one entry.

Output is ROM-derived: it goes under work/, never into git.
"""
import argparse
import collections
import csv
import os
import shutil
import struct
import subprocess
import sys
import wave
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
import dpcm  # noqa: E402
import oki  # noqa: E402

REPO = Path(__file__).resolve().parent.parent
EXTRACTED = REPO / 'work' / 'extracted' / 'robocop'
EFFECTS_DIR = REPO / 'work' / 'sfx'
MUSIC_DIR = REPO / 'work' / 'music'
COMMANDS = 0x50
PAL = 3546895
PERIODS = [468, 322, 214, 161]
OKI_PERIOD = 468			# the OKI's own 7,576 Hz
FIRST_MUSIC = 0x31
FIRST_OKI = 0x3e
EFFECTS = list(range(0x02, FIRST_MUSIC)) + list(range(FIRST_OKI, COMMANDS))
MUSIC = list(range(FIRST_MUSIC, FIRST_OKI))
EFFECT_SECONDS = 5			# time each command gets in the capture
MUSIC_SECONDS = 240
MUSIC_GROUP = 0x100
ALL_GROUPS = 0x1ff
NO_LOOP = 0xffffffff
CROSSFADE = 0.010

# 6502 program: the sequence table for commands below $3E (a header per
# command: two bytes of channel bits, channel 0 = bit 7 of the first) and
# the OKI table (4 bytes per command from $3E: phrase + 1, volume, voice,
# time).
SEQ_TABLE = 0x90fe
OKI_TABLE = 0x8fc1
# Arcade channel -> group bit: YM2203 FM 0-2 and SSG 12-14; the YM3812's
# channels 3-11 are the music's.
CHANNEL_GROUP = {0: 0, 1: 1, 2: 2, 12: 3, 13: 4, 14: 5}
MUSIC_CHANNELS = range(3, 12)


def command_table(audio):
    """{command: (groups, oki phrase or None)} from the 6502 program."""
    out = {}
    for c in range(1, COMMANDS):
        if c >= FIRST_OKI:
            e = audio[OKI_TABLE + (c - FIRST_OKI) * 4:][:4]
            out[c] = (1 << (6 + (e[2] - 1 & 1)), e[0] - 1)
            continue
        if c >= FIRST_MUSIC:
            out[c] = (MUSIC_GROUP, None)	# (music doesn't cut the effects)
            continue
        p = audio[SEQ_TABLE + 2 * c] | audio[SEQ_TABLE + 2 * c + 1] << 8
        bits = audio[p] << 8 | audio[p + 1]	# channel 0 = bit 15
        groups = 0
        for ch, g in CHANNEL_GROUP.items():
            if bits & 0x8000 >> ch:
                groups |= 1 << g
        if any(bits & 0x8000 >> ch for ch in MUSIC_CHANNELS):
            groups |= MUSIC_GROUP
        out[c] = (ALL_GROUPS if c == 1 else groups, None)
    return out


def find_mame(given):
    for m in (given, os.environ.get('MAME'), shutil.which('mame'), shutil.which('mame64')):
        if m and os.name == 'nt' and len(m) > 2 and m[0] == '/' and m[2] == '/':
            m = f'{m[1]}:{m[2:]}'			# a Git Bash path, /c/...
        if m and Path(m).is_file():
            return Path(m)
    return None


def run_capture(mame, romdir, out, commands, seconds, seqlog):
    out.mkdir(parents=True, exist_ok=True)
    for d in ('cfg', 'nvram'):
        (out / 'mame' / d).mkdir(parents=True, exist_ok=True)
    env = dict(os.environ,
               ROBOCOP_SFX_DIR=str(out),
               ROBOCOP_SFX_COMMANDS=','.join(f'{c:02x}' for c in commands),
               ROBOCOP_SFX_SECONDS=str(seconds),
               ROBOCOP_SFX_SEQLOG='1' if seqlog else '0')
    rompath = ';'.join(str(p) for p in (romdir, REPO / 'work' / 'mame' / 'roms'))
    cmd = [str(mame), 'robocop', '-rompath', rompath,
           '-cfg_directory', str(out / 'mame' / 'cfg'), '-nvram_directory', str(out / 'mame' / 'nvram'),
           '-skip_gameinfo', '-window', '-nothrottle', '-video', 'none',
           '-seconds_to_run', str(len(commands) * seconds + 60),
           '-wavwrite', str(out / 'capture.wav'),
           '-autoboot_script', str(REPO / 'mame' / 'sfxcapture.lua')]
    print(f'recording {len(commands)} sound commands in MAME ({len(commands) * seconds} s of emulated time)',
          flush=True)
    r = subprocess.run(cmd, env=env, capture_output=True, text=True)
    log = out / 'sfxcapture.log'
    if r.returncode or not log.is_file() or len(log.read_text().splitlines()) != len(commands) + 1:
        print(r.stdout[-2000:], r.stderr[-2000:])
        raise SystemExit('MAME capture failed')
    print(f'-> {out / "capture.wav"}')


def capture(mame, romdir):
    run_capture(mame, romdir, EFFECTS_DIR, EFFECTS, EFFECT_SECONDS, False)
    run_capture(mame, romdir, MUSIC_DIR, MUSIC, MUSIC_SECONDS, True)


def load_capture(d, seconds):
    """{command: (float samples at the capture rate, time sent)}, the rate."""
    wav, log = d / 'capture.wav', d / 'sfxcapture.log'
    if not (wav.is_file() and log.is_file()):
        return {}, None
    with wave.open(str(wav)) as w:
        rate, ch = w.getframerate(), w.getnchannels()
        a = np.frombuffer(w.readframes(w.getnframes()), '<i2').reshape(-1, ch).mean(axis=1)
    out = {}
    for row in csv.DictReader(log.open()):
        sent = float(row['sent'])
        s = int(sent * rate)
        out[int(row['command'], 16)] = (a[s:s + int((seconds - 0.2) * rate)], sent)
    return out, rate


def periodic_suffix(ps):
    """(q, i0): the period q whose repetition starts earliest (ps[i] ==
    ps[i + q] for all i >= i0) and covers two periods at least; or None."""
    n, best = len(ps), None
    for q in range(1, n // 2 + 1):
        i0 = n - q
        while i0 > 0 and ps[i0 - 1] == ps[i0 - 1 + q]:
            i0 -= 1
        if n - i0 >= 2 * q and (best is None or i0 < best[1]):
            best = (q, i0)
    return best


def music_loops(seconds):
    """{command: (loop start, loop length) in seconds from when it was sent,
    or None for music that ends}, from the sequence-pointer log."""
    log, seq = MUSIC_DIR / 'sfxcapture.log', MUSIC_DIR / 'sequence.log'
    if not (log.is_file() and seq.is_file()):
        return {}
    sent = {int(r['command'], 16): float(r['sent']) for r in csv.DictReader(log.open())}
    events = collections.defaultdict(lambda: collections.defaultdict(list))
    for r in csv.DictReader(seq.open()):
        t = float(r['time'])
        for c, s in sent.items():
            if s <= t < s + seconds - 1:
                events[c][int(r['channel'])].append((t - s, int(r['pointer'], 16)))
    out = {}
    for c in sent:
        starts, lengths = [], []
        for lst in events[c].values():
            found = periodic_suffix([p for _, p in lst])
            if found:
                q, i0 = found
                starts.append(lst[i0][0])
                lengths.append(lst[i0 + q][0] - lst[i0][0])
            else:
                starts.append(None)
        # the piece repeats when its slowest channel does; the others repeat
        # a whole number of times in that
        length = max(lengths) if lengths else 0
        loops = (lengths and None not in starts
                 and all(abs(length / x - round(length / x)) < 0.002 * length / x for x in lengths)
                 and max(starts) + 2 * length < seconds - 2)
        out[c] = (max(starts), length) if loops else None
    return out


def trim(x, rate):
    """The sound from its start to where it falls 45 dB below its peak,
    with a 5 ms fade at the end; None if silent."""
    peak = np.abs(x).max()
    if peak < 64:
        return None
    loud = np.nonzero(np.abs(x) > peak * 10 ** (-45 / 20))[0]
    s = max(0, loud[0] - rate // 1000)
    y = x[s:loud[-1] + 1].copy()
    n = min(len(y), rate // 200)
    y[-n:] *= np.linspace(1, 0, n)
    return y


def pick_period(x, rate, max_rate):
    allowed = [p for p in PERIODS if PAL / p <= max_rate * 1.01] or PERIODS[:1]
    spec = np.abs(np.fft.rfft(x)) ** 2
    freq = np.fft.rfftfreq(len(x), 1 / rate)
    for p in allowed:
        if spec[freq > PAL / p / 2 * 0.9].sum() < 0.03 * spec.sum():
            return p
    return allowed[-1]


def resample(x, rate, out_rate):
    """Band-limited resampling through the FFT (zero padded both ends)."""
    pad = len(x) // 8 + 64
    y = np.concatenate([np.zeros(pad), x, np.zeros(pad)])
    n = len(y)
    m = max(1, round(n * out_rate / rate))
    spec = np.fft.rfft(y)[:m // 2 + 1]
    z = np.fft.irfft(spec, m) * (m / n)
    p = round(pad * out_rate / rate)
    return z[p:p + round(len(x) * out_rate / rate)]


def normalise(x):
    """On the signed 8-bit scale, padded with silence to a multiple of 4."""
    peak = np.abs(x).max()
    y = x * (127 / peak) if peak else x
    return np.concatenate([y, np.zeros(-len(y) % 4)])


def cut_loop(x, rate, start, length, out_rate):
    """Intro and loop of a piece of music at out_rate: (samples, loop
    start). The loop starts on a block and is taken from the second time
    round, its last CROSSFADE seconds blended into what led into its start."""
    y = resample(x, rate, out_rate)
    n0 = -(-int(start * out_rate) // dpcm.BLOCK) * dpcm.BLOCK
    nl = round(length * out_rate) // 4 * 4
    loop = y[n0 + nl:n0 + 2 * nl].copy()
    f = int(CROSSFADE * out_rate)
    w = np.linspace(0, 1, f)
    loop[-f:] = loop[-f:] * (1 - w) + y[n0 + nl - f:n0 + nl] * w
    return np.concatenate([y[:n0], loop]), n0


def build_sounds(max_rate, music_rate):
    """{command: (groups, 8-bit samples or None, loop or None, period, peak)}."""
    audio = (EXTRACTED / 'audiocpu.bin').read_bytes()
    pcm = oki.phrases((EXTRACTED / 'oki.bin').read_bytes())
    effects, rate = load_capture(EFFECTS_DIR, EFFECT_SECONDS)
    music, mrate = load_capture(MUSIC_DIR, MUSIC_SECONDS)
    loops = music_loops(MUSIC_SECONDS)
    music_period = round(PAL / music_rate)
    out = {}
    for c, (groups, phrase) in command_table(audio).items():
        if phrase is not None:
            if phrase in pcm:
                x, _ = effects.get(c, (None, 0))
                peak = float(np.abs(x).max()) if x is not None else float(np.abs(pcm[phrase]).max())
                out[c] = (groups, normalise(pcm[phrase].astype(float)), None, OKI_PERIOD, peak)
            continue
        if c >= FIRST_MUSIC:
            if c not in music:
                continue
            x, _ = music[c]
            peak = float(np.abs(x).max())
            if loops.get(c):
                y, n0 = cut_loop(x, mrate, *loops[c], PAL / music_period)
                out[c] = (groups, normalise(y), n0, music_period, peak)
            else:
                y = trim(x, mrate)
                if y is not None:
                    out[c] = (groups, normalise(resample(y, mrate, PAL / music_period)), None, music_period, peak)
            continue
        x, _ = effects.get(c, (None, 0))
        y = trim(x, rate) if x is not None else None
        if y is None:
            out[c] = (groups, None, None, 0, None)	# stops its channels only
            continue
        p = pick_period(y, rate, max_rate)
        out[c] = (groups, normalise(resample(y, rate, PAL / p)), None, p, float(np.abs(x).max()))
    return out, rate is not None, mrate is not None


def bank(entries):
    """A bank file from [(groups, samples or None, loop, period, volume)]."""
    head = bytearray(b'RSB1' + struct.pack('>I', len(entries)) + dpcm.tables_bytes())
    base = len(head) + 20 * len(entries)
    body = bytearray()
    for groups, x, loop, period, vol in entries:
        if x is None or not len(x):
            head += struct.pack('>IIIHBBHH', 0, 0, NO_LOOP, 0, 0, 0, groups, 0)
            continue
        head += struct.pack('>IIIHBBHH', base + len(body), len(x), NO_LOOP if loop is None else loop,
                            period, vol, 0, groups, 0)
        body += dpcm.encode(x)
    return bytes(head + body)


def read_bank(data):
    """[(offset, samples, loop or None, period, volume, groups)] of a bank."""
    assert data[:4] == b'RSB1', 'not a sound bank'
    n = struct.unpack_from('>I', data, 4)[0]
    out = []
    for i in range(n):
        off, count, loop, period, vol, _, groups, _ = struct.unpack_from('>IIIHBBHH', data, 8 + 256 + 20 * i)
        out.append((off, count, None if loop == NO_LOOP else loop, period, vol, groups))
    return out


def build(out_dir, max_rate, music_rate, wav_dir):
    sounds, have_effects, have_music = build_sounds(max_rate, music_rate)
    top = max(s[4] for s in sounds.values() if s[4])
    vol = lambda s: max(1, min(64, round(64 * s[4] / top))) if s[1] is not None else 0
    out_dir.mkdir(parents=True, exist_ok=True)
    entries = []
    for c in range(COMMANDS):
        s = sounds.get(c, (0, None, None, 0, None))
        if c in MUSIC:
            entries.append((s[0], None, None, 0, 0))
        else:
            entries.append((s[0], s[1], s[2], s[3], vol(s)))
    data = bank(entries)
    (out_dir / 'sfx.bin').write_bytes(data)
    n = sum(1 for e in entries if e[1] is not None)
    print(f'{n} sounds, {len(data) // 1024} KB -> {out_dir / "sfx.bin"}'
          + ('' if have_effects else ' (speech only: no MAME capture, see `sfx.py capture`)'))
    for old in out_dir.glob('mus*.bin'):
        old.unlink()
    total = 0
    for c in MUSIC:
        if c in sounds and sounds[c][1] is not None:
            s = sounds[c]
            data = bank([(s[0], s[1], s[2], s[3], vol(s))])
            (out_dir / f'mus{c:02x}.bin').write_bytes(data)
            total += len(data)
    if have_music:
        print(f'{sum(1 for c in MUSIC if (out_dir / f"mus{c:02x}.bin").is_file())} pieces of music, '
              f'{total // 1024} KB -> {out_dir / "mus*.bin"}')
    if wav_dir:
        wav_dir.mkdir(parents=True, exist_ok=True)
        for c, s in sounds.items():
            if s[1] is None:
                continue
            x = dpcm.decode(dpcm.encode(s[1]), len(s[1]) if s[2] is None else s[2] + 2 * (len(s[1]) - s[2]),
                            s[2], len(s[1]))
            with wave.open(str(wav_dir / f'{c:02x}.wav'), 'wb') as w:
                w.setnchannels(1)
                w.setsampwidth(1)
                w.setframerate(round(PAL / s[3]))
                w.writeframes((x.astype(np.int16) + 128).astype(np.uint8).tobytes())
        print(f'WAVs (as the Amiga plays them; music with its loop twice) -> {wav_dir}')


def list_sounds(max_rate, music_rate):
    sounds, _, _ = build_sounds(max_rate, music_rate)
    for c, (groups, x, loop, period, peak) in sorted(sounds.items()):
        if x is None:
            what = 'silent'
        else:
            rate = PAL / period
            what = f'{len(x) / rate:6.2f} s  {rate:6.0f} Hz  peak {peak:7.0f}'
            if loop is not None:
                what += f'  loop from {loop / rate:.2f} s ({(len(x) - loop) / rate:.2f} s)'
        print(f'${c:02x}  groups {groups:09b}  {what}')


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('command', choices=['capture', 'build', 'list'])
    ap.add_argument('--mame', help='MAME executable (default: $MAME, mame on the PATH)')
    ap.add_argument('--romdir', type=Path, default=REPO / 'roms')
    ap.add_argument('--max-rate', type=float, default=11025, help='highest effect sample rate (Hz)')
    ap.add_argument('--music-rate', type=float, default=8287, help='music sample rate (Hz)')
    ap.add_argument('--out', type=Path, default=REPO / 'work' / 'build' / 'sfx')
    ap.add_argument('--wav', type=Path)
    args = ap.parse_args()
    if args.command == 'capture':
        mame = find_mame(args.mame)
        if not mame:
            raise SystemExit('MAME not found: give --mame or set $MAME')
        capture(mame, args.romdir.resolve())
    elif args.command == 'build':
        build(args.out, args.max_rate, args.music_rate, args.wav)
    else:
        list_sounds(args.max_rate, args.music_rate)


if __name__ == '__main__':
    main()

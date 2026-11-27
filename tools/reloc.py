"""Build the relocation table for the arcade 68000 program.

Usage:
    python tools/reloc.py [--review]

On the Amiga the program, its RAM and the arcade hardware it talks to all
live at different addresses from the arcade, so every field holding one of
those addresses must be adjusted at load time.

First the code is mapped by recursive-descent disassembly (tools/m68k.py),
starting from every address MAME executed (work/trace/code_addrs.txt), the
vector table and Ghidra's instructions (scripts/reloc-export.sh), following
branches and calls, and adding the targets of jump tables as they are
found. Bytes MAME saw read as data and the tables found are never decoded.
Then the fields:

  abs.l operands      $xxxxxxxx.l in the mapped code: always addresses
  32-bit immediates   addresses when they point at RAM / hardware; ROM-range
                      immediates when loaded into an address register
                      (movea.l), or compared to one and landing on known code
                      or a known label (tables end with markers like
                      cmpa.l #$ffff); and cmpa.l #$40000 (a pointer checked
                      against the ROM end). Not move.l #$18000 to memory:
                      those are speeds
  vector table        the 64 longs at address 0 (stack pointer, handlers)
  indexed tables      the game's table idiom, lea table(pc),An (or
                      lea table.l,An or movea.l #table,An) then (ROM values
                      only when loaded into an address register; move.l
                      copies speeds like $30000 out of such tables too)
                      move(a).l (An,Dn),x: longs from the table address on,
                      while each is a RAM / hardware address or an even ROM
                      address, all in one region, before the first address
                      the table points at and before anything the code
                      refers to directly; when the loaded pointer
                      is then read with movea.l (An)+, each target is a text
                      block (address, words, $FFFE + address ..., $FFFF)
  unreached code      absolute RAM / hardware operands of instructions that
                      decode exactly in place, in code nothing reaches
  data pointers       references from pointer tables, as Ghidra found them
                      (scripts/reloc-export.sh), plus longs the game was seen
                      reading as longs (MAME coverage, data_reads.csv) whose
                      value is RAM / hardware, or known code or data loaded
                      into an address register

Writes src/reloc.txt: one line per field, "offset region", sorted. The
table holds only offsets into the user's ROM, no ROM data, so it ships with
the project (docs/LEGAL.md: patch descriptions) and the installer needs
neither MAME nor Ghidra. --review lists the judgement calls; --why OFFSET
says which rule produced a relocation.
"""
import argparse
import csv
import struct
import sys
from collections import Counter
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import m68k  # noqa: E402

REPO = Path(__file__).resolve().parent.parent
ROM = REPO / 'work' / 'extracted' / 'robocop' / 'maincpu.bin'
ROM_END = 0x40000
CODE_START = 0x100                   # after the vector table

# Arcade regions the program addresses: name, start, end (exclusive).
REGIONS = [
    ('rom',   0x000000, 0x060000),   # program ROM (+ the patch area MAME maps)
    ('dem01', 0x180000, 0x181000),   # protection shared RAM
    ('bac06', 0x240000, 0x250000),   # tilemap chips
    ('io',    0x300000, 0x320000),   # inputs, control, palette
    ('ram',   0xff8000, 0x1000000),  # work RAM and sprite RAM
]


def region(v):
    for name, lo, hi in REGIONS:
        if lo <= v < hi:
            return name
    return None


def long_at(rom, a):
    return struct.unpack_from('>I', rom, a)[0] if a + 4 <= len(rom) else None


def code_refs(rom, code):
    """ROM addresses the code refers to directly: absolute operands, movea.l
    immediates and PC-relative lea targets (other immediates are often just
    numbers, like #$5000). Each starts some table or data."""
    refs = {v for a, v, mode, insn in m68k.fields(rom, 0, code, with_insn=True) if region(v) == 'rom'
            and (mode == 'abs' or insn.mnemonic == 'movea.l')}      # not plain numbers
    for a in code:
        i = next(m68k.disasm(rom, a, 1), None)
        if i and i.mnemonic == 'lea.l' and '(pc)' in i.op_str:
            refs.add(int(i.op_str.split('(')[0].lstrip('$'), 16))
    return refs


def walk_table(rom, table, stops=(), jump=False, rom_ok=True):
    """Longs from `table` on while each is a RAM / hardware address, an even
    ROM address or zero (an empty slot; with `jump`, odd ROM values are unused
    slots too), all in one region, stopping where the first ROM target
    starts or at an address the code refers to directly (`stops`: the start
    of something else). Returns {offset: region} and the values."""
    found, values = {}, []
    t, kind, first_target = table, None, ROM_END
    while t + 4 <= min(ROM_END, first_target) and (t == table or t not in stops):
        v = long_at(rom, t)
        if v == 0 or (jump and v % 2 and v < ROM_END):  # an empty slot: null (the code
            t += 4                                      # tests for it), or in a jump
            continue                                    # table an odd, unused filler
        reg = region(v)
        ok = (reg not in (None, 'rom')) or (rom_ok and CODE_START <= v < ROM_END and v % 2 == 0)
        if not ok or (kind and reg != kind):
            break
        if reg == 'rom' and v > table:
            first_target = min(first_target, v)
        kind = reg
        found[t] = reg
        values.append(v)
        t += 4
    return found, values


def string_block(rom, a):
    """The text format: a screen address (long), then words, where $FFFE is
    followed by another address and $FFFF ends the block. Returns
    {offset: region} for the addresses, or {} unless the whole block parses
    within 1 KB with every address in one RAM / hardware region."""
    found, kind, end = {}, None, a + 0x400
    while a + 4 <= min(end, ROM_END):
        reg = region(long_at(rom, a))
        if reg in (None, 'rom') or (kind and reg != kind):
            return {}
        kind, found[a] = reg, reg
        a += 4
        while a + 2 <= min(end, ROM_END):
            w = struct.unpack_from('>H', rom, a)[0]
            a += 2
            if w == 0xffff:
                return found
            if w == 0xfffe:
                break
        else:
            return {}
    return {}


FLOW = ('jsr', 'jmp', 'bsr', 'rts', 'rte')     # branches and loops may come between


def indexed_load(insns, areg):
    """Index of the first 'move(a).l (areg,Dn),x' in insns, or None if the
    flow changes or areg is overwritten first."""
    for k, i in enumerate(insns):
        if i.mnemonic in ('movea.l', 'move.l') and i.op_str.startswith(f'({areg},'):
            return k
        if i.mnemonic.split('.')[0] in FLOW or i.op_str.endswith(', ' + areg):
            return None
    return None


def pc_tables(rom, code):
    """Find the indexed tables twice: the second time every table also stops
    at any address a table entry points to (a new object starts there)."""
    stops = code_refs(rom, code)
    found, targets = _pc_tables(rom, code, stops)
    pointed = {long_at(rom, a) for a, r in found.items() if r == 'rom'}
    return _pc_tables(rom, code, stops | pointed)


def pointer_variables(rom, code):
    """RAM variables the code loads into an address register
    (movea.l $xxxxxxxx.l,An): what is stored in them is a pointer."""
    out = set()
    for a in code:
        i = next(m68k.disasm(rom, a, 1), None)
        if i and i.mnemonic == 'movea.l' and i.op_str.split(',')[0].endswith('.l'):
            v = int(i.op_str.split(',')[0][1:-2], 16)
            if region(v) == 'ram':
                out.add(v)
    return out


def _pc_tables(rom, code, stops):
    """Tables from 'lea table(pc),An / lea table.l,An / movea.l #table,An ...
    move(a).l (An,Dn),x'. When the loaded pointer is indexed the same way
    again (a table of tables), its targets are walked as tables too.
    Returns ({offset: region}, targets of tables that are jumped through)."""
    found, jump_targets = {}, set()
    pointer_vars = pointer_variables(rom, code)
    pc_tables.origin = {}                    # table entry -> instruction that led to it
    for a in sorted(code):
        insns = list(m68k.disasm(rom, a, 40))
        if not insns or insns[0].mnemonic not in ('lea.l', 'movea.l'):
            continue
        src = insns[0].op_str.split(',')[0]
        if insns[0].mnemonic == 'movea.l' and src.startswith('#$'):
            table = int(src[2:], 16)
        elif insns[0].mnemonic == 'lea.l' and (src.endswith('(pc)') or src.endswith('.l')):
            table = int(src.split('(')[0].split('.')[0].lstrip('$'), 16)
        else:
            continue
        if not CODE_START <= table < ROM_END:
            continue
        top = {table}
        tables, areg, rest = [table], insns[0].op_str.split(',')[-1].strip(), insns[1:]
        while tables:
            load = indexed_load(rest, areg)
            if load is None:
                break
            dest = rest[load].op_str.split(',')[-1].strip()
            # ROM values only as pointers: loaded into an address register, or
            # stored in a RAM variable that is itself loaded into one.
            into_areg = rest[load].mnemonic == 'movea.l'
            if not into_areg and dest.endswith('.l') and dest.startswith('$'):
                into_areg = int(dest[1:-2], 16) in pointer_vars
            rest = rest[load + 1:]
            jumps = any(i.mnemonic in ('jsr', 'jmp') and i.op_str == f'({dest})' for i in rest[:3])
            nested = indexed_load(rest, dest) is not None
            strings = any(i.mnemonic == 'movea.l' and i.op_str.startswith(f'({dest})+') for i in rest)
            next_tables = []
            for t in tables:
                entries, values = walk_table(rom, t, stops, jumps, into_areg)
                if t not in top and len(entries) < 2 and not (values and 0 < values[0] - t <= 0x400):
                    continue                # a nested "table" of one pointing far away:
                                            # likely a count word then data ($0003xxxx);
                                            # one pointing just past itself is real
                found.update(entries)
                pc_tables.origin.update({e: (a, t) for e in entries})
                if strings:
                    for v in values:
                        if region(v) == 'rom':
                            found.update(string_block(rom, v))
                if jumps:
                    jump_targets.update(v for v in values if region(v) == 'rom')
                if nested:
                    next_tables.extend(v for v in values if region(v) == 'rom')
            tables, areg = (next_tables, dest) if nested else ([], None)
    return found, jump_targets


def map_code(rom, seeds, speculative=(), data=()):
    """Explore from the seeds (code known to run), then from the speculative
    seeds (Ghidra's guesses), adding jump-table targets, until nothing new.
    The tables found are never code; nor, for the speculative seeds, are the
    bytes in `data` (seen read as data)."""
    seeds, speculative, data = set(seeds), set(speculative), set(data)
    table_bytes = set()
    while True:
        code = m68k.explore(rom, 0, seeds, table_bytes)
        extra = m68k.explore(rom, 0, speculative - set(code), table_bytes | data | set(code))
        code.update(extra)
        tables, targets = pc_tables(rom, code)
        new_bytes = {t + i for t in tables for i in range(4)}
        if targets <= seeds and new_bytes <= table_bytes:
            return code, tables
        seeds |= targets
        table_bytes |= new_bytes


def instruction_fields(rom, code, known):
    relocs, review = {}, []
    for at, v, mode, insn in m68k.fields(rom, 0, code, with_insn=True):
        reg = region(v)
        text = f'${insn.address:06x} {insn.mnemonic} {insn.op_str}'
        if mode == 'absw':
            raise SystemExit(f'{text}: absolute short address, cannot be relocated')
        if reg is None:
            if mode == 'abs':
                review.append(('abs.l outside known regions', text))
            continue
        if mode == 'abs' or reg != 'rom':
            relocs[at] = reg
            continue
        dest = insn.op_str.split(',')[-1].strip()
        to_areg = dest.startswith('a')
        if insn.mnemonic == 'cmpa.l' and v == ROM_END:          # "pointer past the ROM?"
            relocs[at] = reg
            review.append(('end-of-ROM compare', text))
        elif insn.mnemonic == 'movea.l' and to_areg and CODE_START <= v < ROM_END:
            relocs[at] = reg                         # an address register: a pointer
            review.append(('ROM pointer immediate', text))
        elif v % 2 == 0 and v in known and v >= CODE_START and insn.mnemonic == 'cmpa.l' and to_areg:
            relocs[at] = reg
            review.append(('ROM pointer immediate', text))
        elif v >= CODE_START:
            review.append(('number, not relocated', text))
    return relocs, review


def long_reads(path, code, rom):
    """Addresses the game read as longs. The 68000's 16-bit bus splits a long
    into two word reads, so a long shows up in mame/coverage.lua's log as
    reads at a and a+2 by the same instruction, and that instruction must be
    a long operation (a word loop also reads a and a+2 from one place). The
    logged PC is the address after the reading instruction.
    Returns {address: loaded into an address register}."""
    ends = {a + n: a for a, n in code.items()}
    first = {}
    with path.open() as f:
        for r in csv.DictReader(f):
            first[int(r['address'], 16)] = int(r['first_pc'], 16)
    out = {}
    for a, pc in first.items():
        if (a & 1) or first.get(a + 2) != pc or pc not in ends:
            continue
        insn = next(m68k.disasm(rom, ends[pc], 1), None)
        if insn and insn.mnemonic.endswith('.l'):
            out[a] = insn.mnemonic == 'movea.l'
    return out


# Runs of ROM pointers (first, last field) the harness faulted on: tables
# of tables leading to sprite lists, read with movea.l, whose targets are
# data, so no rule above takes them.
HARNESS_RUNS = [
    (0x16eba, 0x1704a),     # bonus stages: objects' tables ($130C2)
    (0x173c6, 0x173fa),     # bonus stages: targets' tables ($1397C)
    (0x1794c, 0x17a8c),     # bonus stages: more objects' tables ($130C2)
    (0x1428a, 0x14296),     # bonus stages: the targets' tables ($14328)
    (0x1443e, 0x1444a),     # ... another
    (0x14558, 0x14564),     # ... another
    (0x1c9b0, 0x1c9b0),     # the ending: move.l #text,(abs).l, not a speed ($1C9E4)
]


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('--executed', type=Path, default=REPO / 'work' / 'trace' / 'code_addrs.txt')
    ap.add_argument('--fields', type=Path, default=REPO / 'work' / 'reloc' / 'fields.csv')
    ap.add_argument('--labels', type=Path, default=REPO / 'work' / 'reloc' / 'code.txt')
    ap.add_argument('--reads', type=Path, default=REPO / 'work' / 'trace' / 'data_reads.csv')
    ap.add_argument('--out', type=Path, default=REPO / 'src' / 'reloc.txt')
    ap.add_argument('--review', action='store_true')
    ap.add_argument('--why', type=lambda x: int(x, 16), help='explain the relocation at this offset')
    ap.add_argument('--ghidra-tables', action='store_true',
                    help="also use Ghidra's pointer tables (off: they relocate data, e.g. spawn records)")
    args = ap.parse_args()

    rom = ROM.read_bytes()[:ROM_END]
    executed = [int(x, 16) for x in args.executed.read_text().split()]
    vectors = [long_at(rom, a) for a in range(4, 0x100, 4)]
    labels, ghidra_code = set(), set()
    for line in args.labels.read_text().splitlines():
        a, n = (int(x, 16) for x in line.split(',')[:2])
        (ghidra_code if n else labels).add(a)
    data_bytes = set()
    with args.reads.open() as f:
        for r in csv.DictReader(f):
            a = int(r['address'], 16)
            data_bytes.update(range(a, a + int(r['size'])))
    seeds = executed + [v for v in vectors if CODE_START <= v < ROM_END]
    code, tables = map_code(rom, seeds, ghidra_code, data_bytes)
    code_bytes = {a + i for a, n in code.items() for i in range(n)}
    known = set(code) | labels

    relocs, review = instruction_fields(rom, code, known)
    for a in range(0, 0x100, 4):                     # the 68000 vector table
        relocs[a] = region(long_at(rom, a))
    sources = Counter({'instructions': len(relocs) - 64, 'vector table': 64})

    def add(a, reg, source):
        if a not in relocs and not any(b in code_bytes for b in range(a, a + 4)):
            relocs[a] = reg
            sources[source] += 1
            if a == args.why:
                extra = pc_tables.origin.get(a) if source == 'indexed tables' else None
                print(f'${a:06x}: {source}' + (f' (table ${extra[1]:06x} from code at ${extra[0]:06x})'
                                                 if extra else ''))

    for a, reg in tables.items():
        add(a, reg, 'indexed tables')
    # Ghidra's pointer tables can run on past their end. Where the code itself
    # points at a spot inside one (lea / movea.l #) and that spot is not a
    # table the idiom found, it is something else (e.g. a sprite definition
    # whose count word makes $0001xxxx look like a pointer): leave it.
    # Likewise a run of pointers ends where any known pointer points (a new
    # object starts there; a run may start at such a place, a table of tables).
    # A lone ROM "pointer" with no neighbours is more likely a count word and
    # data (0003 3000); if it is real, the test harness faults on it.
    pointed_at = code_refs(rom, code)
    ghidra = {}
    with args.fields.open() as f:
        for r in csv.DictReader(f):
            a, v = int(r['field'], 16), int(r['value'], 16)
            if r['kind'] == 'data' and long_at(rom, a) == v and region(v):
                ghidra[a] = v
    targets = set(ghidra.values()) | {long_at(rom, a) for a, r in relocs.items() if r == 'rom'}
    prev = None
    for a in sorted(ghidra):
        continues = (prev is not None and a == prev + 4) or relocs.get(a - 4) == 'rom'
        prev = a
        if (a in pointed_at and a not in tables) or (continues and a in targets):
            sources['Ghidra pointers dropped (start of something else)'] += 1
            prev = None                              # the run ends here
            continue
        alone = not continues and (a + 4) not in ghidra and (a + 4) not in relocs
        if alone and region(ghidra[a]) == 'rom':
            sources['Ghidra pointers dropped (isolated)'] += 1
            continue
        if args.ghidra_tables:
            add(a, region(ghidra[a]), 'Ghidra pointer tables')
    for a, into_areg in long_reads(args.reads, code, rom).items():
        v = long_at(rom, a)
        reg = region(v) if v is not None else None
        if reg and (reg != 'rom' or (into_areg and v >= CODE_START and v in known)):
            add(a, reg, 'data read as longs')

    # Orphan code: absolute RAM / hardware operands in instructions nothing
    # reaches (dead code, or reached in ways not modelled). Only exact
    # matches: an instruction just before the long, decoding with an absolute
    # operand at that spot holding that value, none of it read as data.
    for a in range(CODE_START, ROM_END - 3, 2):
        reg = region(long_at(rom, a))
        if not reg or reg == 'rom' or a in relocs or any(b in code_bytes for b in range(a, a + 4)):
            continue
        for back in (2, 4, 6):
            hit = [f for f in m68k.fields(rom, 0, [a - back]) if f[0] == a and f[2] == 'abs']
            insn = next(m68k.disasm(rom, a - back, 1), None)
            if hit and insn and not any(b in data_bytes for b in range(a - back, a - back + m68k.size(insn))):
                add(a, reg, 'unreached code')
                break

    # Found by the harness: tools/run68k.py, relocated, playing every stage
    # (finishing each in turn) faulted on these. ROM pointers to data that
    # no rule above can tell from data: loaded into address registers, but
    # pointing at sprite lists, not code or a label.
    for lo, hi in HARNESS_RUNS:                  # (in code too: an immediate)
        for a in range(lo, hi + 4, 4):
            if a not in relocs:
                relocs[a] = 'rom'
                sources['found by the harness'] += 1

    args.out.parent.mkdir(parents=True, exist_ok=True)
    header = ('# Relocations for the robocop (World, rev 4) 68000 program: offsets of\n'
              '# 32-bit fields holding an arcade address, and its region. Generated by\n'
              '# tools/reloc.py; addresses only, no ROM data. See docs/RELOCATION.md.\n')
    args.out.write_text(header + ''.join(f'{a:06x} {r}\n' for a, r in sorted(relocs.items())),
                        newline='\n')
    print(f'code map: {len(code)} instructions ({len(code_bytes) // 1024} KB)')
    print(f'{len(relocs)} relocations -> {args.out}')
    print('  by region: ' + ', '.join(f'{r} {n}' for r, n in sorted(Counter(relocs.values()).items())))
    print('  by source: ' + ', '.join(f'{s} {n}' for s, n in sources.items()))
    if args.review:
        for why, text in review:
            print(f'{why:30} {text}')
    return 0


if __name__ == '__main__':
    sys.exit(main())

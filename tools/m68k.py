"""Find the 32-bit address fields in 68000 code, with Capstone.

Library use (tools/reloc.py, tools/patch.py):
    fields(code, base, starts=None, with_insn=False)
        -> [(field address, value, mode[, instruction])]
    explore(code, base, seeds, avoid=()) -> {address: size}
    disasm(code, address, count) -> Capstone instructions (code from address 0)

`mode` is 'abs' for an absolute long operand ($xxxxxxxx.l), 'imm' for a
32-bit immediate (#$xxxxxxxx on a long-sized instruction) and 'absw' for an
absolute short operand ($xxxx.w), which cannot be relocated; its field
address is that of the 16-bit word. Extension words
follow the opcode word in operand order, so each field is found by looking
for its value after the previous one. With `starts`, only instructions at
those addresses are decoded (Ghidra's code map); without, the code is
decoded linearly (the port's own patch code).
"""
import struct

import capstone
from capstone import m68k as M

_md = capstone.Cs(capstone.CS_ARCH_M68K, capstone.CS_MODE_BIG_ENDIAN | capstone.CS_MODE_M68K_000)
_md.detail = True


def _insn_fields(insn):
    raw = bytes(insn.bytes)
    pos, out = 2, []
    try:
        operands = insn.operands
    except capstone.CsError:                       # not a valid instruction
        return out
    for op in operands:
        if op.address_mode == M.M68K_AM_ABSOLUTE_DATA_LONG:
            mode = 'abs'
        elif op.address_mode == M.M68K_AM_ABSOLUTE_DATA_SHORT:
            value = op.imm & 0xffff
            at = raw.find(struct.pack('>H', value), pos)
            out.append((insn.address + at, value, 'absw'))
            pos = at + 2
            continue
        elif op.address_mode == M.M68K_AM_IMMEDIATE and insn.mnemonic.endswith('.l'):
            mode = 'imm'
        else:
            continue
        value = op.imm & 0xffffffff
        at = raw.find(struct.pack('>I', value), pos)
        if at < 0 and mode == 'imm':
            continue                    # quick immediate inside the opcode (addq, shifts)
        if at < 0:
            raise ValueError(f'${insn.address:06x} {insn.mnemonic} {insn.op_str}: field not found')
        out.append((insn.address + at, value, mode))
        pos = at + 4
    return out


def size(insn):
    """Instruction length, working around a Capstone 5 bug: it decodes
    sbcd / abcd -(Ay),-(Ax) as four bytes with a spurious operand."""
    if insn.mnemonic in ('sbcd', 'abcd') and insn.size == 4:
        return 2
    return insn.size


def disasm(code, address, count):
    """Up to `count` instructions from `address` (code starts at address 0)."""
    for _ in range(count):
        insn = next(_md.disasm(code[address:address + 10], address, 1), None)
        if insn is None:
            return
        yield insn
        address += size(insn)


def fields(code, base, starts=None, with_insn=False):
    out = []
    if starts is None:
        insns = _md.disasm(code, base)
    else:
        insns = (next(_md.disasm(code[a - base:a - base + 10], a, 1), None)
                 for a in sorted(starts) if 0 <= a - base < len(code))
    for insn in insns:
        if insn is not None:
            out.extend(f + (insn,) if with_insn else f for f in _insn_fields(insn))
    return out


_STOP = {'rts', 'rte', 'rtr', 'jmp', 'bra', 'bra.b', 'bra.w', 'bra.s', 'illegal'}


def _targets(insn):
    """Direct branch / call targets of an instruction (not register-indirect)."""
    out = []
    try:
        groups = set(insn.groups)
    except capstone.CsError:                       # not a valid instruction
        return out
    if groups & {capstone.CS_GRP_JUMP, capstone.CS_GRP_CALL}:
        for op in insn.operands:
            if op.type == M.M68K_OP_BR_DISP:
                out.append(insn.address + 2 + op.br_disp.disp)
            elif op.address_mode == M.M68K_AM_ABSOLUTE_DATA_LONG:
                out.append(op.imm & 0xffffffff)
            elif op.address_mode == M.M68K_AM_PCI_DISP:
                out.append(insn.address + 2 + op.mem.disp)
    return out


def explore(code, base, seeds, avoid=()):
    """Recursive-descent disassembly from `seeds`, following branches and
    calls, stopping at returns and unconditional jumps. Addresses in `avoid`
    (known data, e.g. jump tables) are never decoded. Returns {address: size}."""
    seen, todo = {}, [s for s in seeds]
    avoid = set(avoid)
    while todo:
        a = todo.pop()
        while base <= a < base + len(code) and a not in seen and a % 2 == 0:
            insn = next(_md.disasm(code[a - base:a - base + 10], a, 1), None)
            if insn is None or insn.mnemonic == '.dc.w' or insn.mnemonic.startswith('dc.'):
                break
            n = size(insn)
            if any(b in avoid for b in range(a, a + n)):
                break
            seen[a] = n
            todo.extend(t for t in _targets(insn) if t not in seen)
            if insn.mnemonic in _STOP:
                break
            a += n
    return seen

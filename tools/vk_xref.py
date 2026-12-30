#!/usr/bin/env python3
"""Which engine function calls which Vulkan command, for finding the renderer's entry points.

    tools/vk_xref.py orig.exe [--calls NAME] [--func ADDR] [--min N]

The exe's exception directory (.pdata) gives every function's exact start and end, so each call site can be
charged to the function that contains it. Two kinds of call are found:

  * imports    `call [rip+X]` where X is a vulkan-1.dll slot in the import address table (62 commands).
  * dispatch   id Tech loads the rest through vkGetDeviceProcAddr/vkGetInstanceProcAddr and keeps them in a
               dispatch table. The loader is found by the "vkFoo" string passed next to each call, which gives
               the table slot each command lands in; calls through that slot are then charged to their caller.

Output: one line per function, `address  n_calls  command, command, ...`, most calls first. With --calls, only
functions that call that command (the way to find, say, the present function: --calls vkQueuePresentKHR).
"""
import sys, struct, collections
import lief, capstone


def sections(d, pe):
    nsec = struct.unpack_from('<H', d, pe + 6)[0]
    optsz = struct.unpack_from('<H', d, pe + 20)[0]
    off = pe + 24 + optsz
    out = []
    for i in range(nsec):
        b = d[off + i * 40: off + i * 40 + 40]
        name = b[:8].rstrip(b'\0').decode('latin1')
        vsz, va, rsz, ra = struct.unpack_from('<IIII', b, 8)
        out.append((name, va, vsz, ra, rsz))
    return out


class Image:
    def __init__(self, path):
        self.d = open(path, 'rb').read()
        pe = struct.unpack_from('<I', self.d, 0x3c)[0]
        self.base = struct.unpack_from('<Q', self.d, pe + 24 + 24)[0]
        self.sec = sections(self.d, pe)
        self.pe = pe

    def off(self, va):
        """file offset of a virtual address, or None"""
        rva = va - self.base
        for name, sva, vsz, ra, rsz in self.sec:
            if sva <= rva < sva + max(vsz, rsz):
                o = ra + (rva - sva)
                return o if o < len(self.d) else None
        return None

    def read(self, va, n):
        o = self.off(va)
        return self.d[o:o + n] if o is not None else b''


def functions(img):
    """(start_va, end_va) from the exception directory, sorted"""
    pe = img.pe
    optsz = struct.unpack_from('<H', img.d, pe + 20)[0]
    # data directory 3 = exception
    dd = pe + 24 + (112 if optsz >= 112 else 96)
    rva, size = struct.unpack_from('<II', img.d, dd + 3 * 8)
    o = img.off(img.base + rva)
    out = []
    for i in range(size // 12):
        s, e, _ = struct.unpack_from('<III', img.d, o + i * 12)
        if e > s:
            out.append((img.base + s, img.base + e))
    out.sort()
    return out


def vulkan_iat(path):
    """IAT virtual address -> vulkan command name"""
    b = lief.parse(path)
    out = {}
    for lib in b.imports:
        if lib.name.lower() != 'vulkan-1.dll':
            continue
        for e in lib.entries:
            out[e.iat_address + b.optional_header.imagebase] = e.name
    return out


def owner(funcs, va):
    """the function containing va"""
    lo, hi = 0, len(funcs) - 1
    while lo <= hi:
        m = (lo + hi) // 2
        s, e = funcs[m]
        if va < s:
            hi = m - 1
        elif va >= e:
            lo = m + 1
        else:
            return s
    return None


def vk_strings(img):
    """virtual address -> "vkFoo" name, for every Vulkan command name in the image"""
    out = {}
    for name, sva, vsz, ra, rsz in img.sec:
        if name not in ('.rdata', '.data'):
            continue
        blob = img.d[ra:ra + rsz]
        start = 0
        while True:
            i = blob.find(b'vk', start)
            if i < 0:
                break
            start = i + 1
            if i and blob[i - 1] != 0:
                continue
            j = blob.find(b'\0', i)
            if j < 0 or j - i > 48:
                continue
            s = blob[i:j]
            if len(s) > 4 and s[2:3].isupper() and all(0x30 <= c < 0x7b for c in s):
                try:
                    out[img.base + sva + i] = s.decode()
                except UnicodeDecodeError:
                    pass
    return out


def report_refs(img, funcs, md, targets):
    """Every instruction whose rip-relative or immediate operand resolves to one of `targets`.

    A function the engine reaches only through a dispatch table built at run time is never the
    destination of a call, so looking for callers finds nothing. The static trace it does leave is the
    instruction that takes its address -- usually `lea reg, [rip+disp]` in whatever fills the table in.
    Decoding each .pdata function and resolving the operand finds exactly those, unlike a scan for the
    displacement's bytes, which matches any four bytes of that shape and is almost all noise.
    """
    hits = 0
    for s, e in funcs:
        code = img.read(s, e - s)
        if not code:
            continue
        for ins in md.disasm(code, s):
            for o in ins.operands:
                t = None
                if o.type == capstone.x86.X86_OP_MEM and o.mem.base == capstone.x86.X86_REG_RIP:
                    t = ins.address + ins.size + o.mem.disp
                elif o.type == capstone.x86.X86_OP_IMM:
                    t = o.imm
                if t is not None and t in targets:
                    print("%x -> %x  in function %x: %s %s" % (ins.address, t, s, ins.mnemonic, ins.op_str))
                    hits += 1
    sys.stderr.write("%d reference(s) to %d address(es)\n" % (hits, len(targets)))


def main():
    args = sys.argv[1:]
    path = args[0]
    want = None
    one = None
    minimum = 1
    if '--calls' in args:
        want = args[args.index('--calls') + 1]
    if '--func' in args:
        one = int(args[args.index('--func') + 1], 16)
    if '--min' in args:
        minimum = int(args[args.index('--min') + 1])
    want_sites = None
    if '--sites' in args:
        # --sites [fn,fn,...|command,...]: print one line per Vulkan call site rather than per-function counts.
        # A patch in tools/patches.txt replaces one instruction, so writing one needs the call's own address, which
        # the per-function report cannot give. Filter by containing function or by command name; bare --sites prints
        # every site, which is large.
        i = args.index('--sites')
        want_sites = args[i + 1].split(',') if i + 1 < len(args) and not args[i + 1].startswith('-') else []
    refs = None
    if '--refs' in args:
        refs = {int(x, 16) for x in args[args.index('--refs') + 1].split(',')}

    img = Image(path)
    funcs = functions(img)
    iat = vulkan_iat(path)
    names = vk_strings(img)
    sys.stderr.write("%d functions, %d vulkan imports, %d command names in the image\n"
                     % (len(funcs), len(iat), len(names)))

    md = capstone.Cs(capstone.CS_ARCH_X86, capstone.CS_MODE_64)
    md.detail = True

    if refs:
        report_refs(img, funcs, md, refs)
        return

    # pass 0: import thunks. MSVC calls an imported function through a one-instruction `jmp [rip+IAT]` thunk, so the
    # call site is a direct `call thunk` and never names the slot. Map every such thunk to its command.
    thunk = {}
    for s, e in funcs:
        if e - s > 16:
            continue
        for ins in md.disasm(img.read(s, e - s), s):
            if ins.mnemonic == 'jmp' and ins.operands and ins.operands[0].type == capstone.x86.X86_OP_MEM \
                    and ins.operands[0].mem.base == capstone.x86.X86_REG_RIP:
                t = ins.address + ins.size + ins.operands[0].mem.disp
                if t in iat:
                    thunk[s] = iat[t]
            break
    # thunks are often outside .pdata: scan .text for the bare 6-byte `ff 25` form too
    for name, sva, vsz, ra, rsz in img.sec:
        if name != '.text':
            continue
        blob = img.d[ra:ra + rsz]
        start = 0
        while True:
            i = blob.find(b'\xff\x25', start)
            if i < 0:
                break
            start = i + 1
            va = img.base + sva + i
            disp = struct.unpack_from('<i', blob, i + 2)[0]
            t = va + 6 + disp
            if t in iat:
                thunk.setdefault(va, iat[t])
    sys.stderr.write("%d import thunks\n" % len(thunk))

    # pass 1: find the dispatch-table slot each dynamically loaded command is stored in.
    # id Tech's loader does: lea rdx,["vkFoo"]; call vkGetDeviceProcAddr; mov [table+N],rax
    slot = {}
    for s, e in funcs:
        code = img.read(s, min(e - s, 0x20000))
        if not code:
            continue
        pending = None
        for ins in md.disasm(code, s):
            m = ins.mnemonic
            if m == 'lea' and len(ins.operands) == 2 and ins.operands[1].type == capstone.x86.X86_OP_MEM:
                t = ins.address + ins.size + ins.operands[1].mem.disp
                if ins.operands[1].mem.base == capstone.x86.X86_REG_RIP and t in names:
                    pending = names[t]
            elif m == 'mov' and pending and len(ins.operands) == 2:
                o0, o1 = ins.operands
                if (o0.type == capstone.x86.X86_OP_MEM and o1.type == capstone.x86.X86_OP_REG
                        and ins.reg_name(o1.reg) == 'rax'):
                    if o0.mem.base == capstone.x86.X86_REG_RIP:
                        slot.setdefault(ins.address + ins.size + o0.mem.disp, pending)
                        pending = None
    sys.stderr.write("%d dispatch-table slots identified\n" % len(slot))

    # pass 2: charge every call to the function that contains it
    calls = collections.defaultdict(collections.Counter)
    sites = []   # (call address, command, containing function) -- what --sites reports; see its help
    for s, e in funcs:
        if one and s != one:
            continue
        if want_sites:
            keep = {int(x, 16) for x in want_sites if all(ch in '0123456789abcdefABCDEF' for ch in x)}
            if keep and s not in keep:
                continue
        code = img.read(s, min(e - s, 0x20000))
        if not code:
            continue
        held = {}   # register -> command, from `mov reg, [rip+slot]` (the engine calls its dispatch table that way)
        for ins in md.disasm(code, s):
            m = ins.mnemonic
            if m == 'mov' and len(ins.operands) == 2:
                o0, o1 = ins.operands
                if o0.type == capstone.x86.X86_OP_REG and o1.type == capstone.x86.X86_OP_MEM \
                        and o1.mem.base == capstone.x86.X86_REG_RIP:
                    t = ins.address + ins.size + o1.mem.disp
                    n = iat.get(t) or slot.get(t)
                    if n:
                        held[o0.reg] = n
                    else:
                        held.pop(o0.reg, None)
                elif o0.type == capstone.x86.X86_OP_REG:
                    held.pop(o0.reg, None)
                continue
            if m != 'call' or not ins.operands:
                continue
            o = ins.operands[0]
            name = None
            if o.type == capstone.x86.X86_OP_MEM and o.mem.base == capstone.x86.X86_REG_RIP:
                t = ins.address + ins.size + o.mem.disp
                name = iat.get(t) or slot.get(t)
            elif o.type == capstone.x86.X86_OP_IMM:
                name = thunk.get(o.imm)
            elif o.type == capstone.x86.X86_OP_REG:
                name = held.get(o.reg)
            if name:
                calls[s][name] += 1
                sites.append((ins.address, name, s))

    if want_sites is not None:
        # One line per call site: the address a patch line would use, the command, and the function it sits in.
        # Filters are matched loosely on purpose -- a hex address picks the containing function, a name picks the
        # command -- because that is how the Eternal patch set names its targets.
        fns = {int(x, 16) for x in want_sites if all(ch in '0123456789abcdefABCDEF' for ch in x)}
        cmds = {x for x in want_sites if x not in ('%x' % f for f in fns)} - {'%x' % f for f in fns}
        shown = 0
        for addr, name, fn in sorted(sites):
            if fns and fn not in fns:
                continue
            if cmds and not any(c.lower() in name.lower() for c in cmds):
                continue
            print("%x  %-44s in %x" % (addr, name, fn))
            shown += 1
        print("# %d call site(s)" % shown, file=sys.stderr)
        return

    rows = []
    for f, c in calls.items():
        if want and want not in c:
            continue
        if sum(c.values()) < minimum:
            continue
        rows.append((sum(c.values()), f, c))
    rows.sort(key=lambda r: (-r[0], r[1]))
    for n, f, c in rows:
        print("%x  %2d  %s" % (f, n, ', '.join("%s%s" % (k, '' if v == 1 else '*%d' % v)
                                               for k, v in c.most_common())))
    print("# %d functions" % len(rows), file=sys.stderr)


if __name__ == '__main__':
    main()

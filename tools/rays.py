#!/usr/bin/env python3
"""The ray tracing kernel in pieces a phone can compile: tools/rays.py SHADER_DIR

SHADER_DIR/rt.metal (tools/rt_glue.py: every raygen and every hit / miss shader in the one kernel rt_main, a minute and a
half of compiling on a Mac, and a phone's compiler gives up on it) -> SHADER_DIR/rays.metallib, with
  rt_piece  rt_main for one raygen and some hit / miss shaders, picked by function constants when the phone makes the
            pipeline (a few seconds): 0..2 the modules' bits, 3 the raygen's module. A ray that needs another one says so
            in want (0..2 the modules' bits; 3: 1 a hit, 2 nothing hit, 4 a hit whose record names no shader)
  rt_probe  reads the raygen from the shader binding table in GPU memory (rn_rt.m)"""
import os, re, subprocess, sys

PROBE = '''
// out: the raygen's module + 1, 4: written
kernel void rt_probe(constant RtCtx& ctx [[buffer(1)]], device const int4* groups [[buffer(2)]], device uint* out [[buffer(3)]],
                     uint tid [[thread_position_in_grid]]) {
    if (tid) return;
    RtIn in = {}; in.ctx = &ctx; in.groups = groups;
    out[0] = uint(rt_group(in, ctx.raygen).z + 1); out[4] = 1;
}
'''

WANT = '''static void rt_want(thread RtIn& in, int at, uint bit) {   // (read first: written once, not by every ray)
    if (!(atomic_load_explicit(&in.want[at], memory_order_relaxed) & bit)) atomic_fetch_or_explicit(&in.want[at], bit, memory_order_relaxed);
}
'''

def pieces(s):
    n = len(re.findall(r'^namespace m_[0-9a-f]{16} \{$', s, re.M))
    if n > 96: sys.exit('rays: %d modules, bits for 96' % n)
    one = lambda old, new, s: s.replace(old, new) if s.count(old) == 1 else sys.exit('rays: rt.metal is not as expected: ' + old)
    s = one('struct RtFnTab {};', 'constant uint rt_bits0 [[function_constant(0)]], rt_bits1 [[function_constant(1)]], rt_bits2 [[function_constant(2)]];\n'
            'constant int rt_raygen [[function_constant(3)]];\nstruct RtFnTab {};', s)
    s, k = re.subn(r'^    case (\d+): (rt_fn_\d+\(c, rec, sets\);) break;$',
                   lambda m: '    case %s: if (rt_bits%d & %du) %s break;' % (m[1], int(m[1]) >> 5, 1 << (int(m[1]) & 31), m[2]), s, flags=re.M)
    if not k: sys.exit('rays: no hit shaders in rt.metal')
    s = one('switch (rt_group(in, ctx.raygen).z) {', 'switch (rt_raygen) {', s)
    s = one('device const int4* groups; };', 'device const int4* groups; device atomic_uint* want; };', s)
    s = one('static bool rt_run(int module, thread RtIn& in, ulong rec, thread void* payload, uint size) {\n', WANT +
            'static bool rt_run(int module, thread RtIn& in, ulong rec, thread void* payload, uint size) {\n'
            '    if (!((module < 32 ? rt_bits0 : module < 64 ? rt_bits1 : rt_bits2) >> (module & 31) & 1u)) { rt_want(in, module >> 5, 1u << (module & 31)); return false; }\n', s)
    s = one('intersection_type::triangle) {   // nothing hit: the miss shader\n', 'intersection_type::triangle) {\n        rt_want(in, 3, 2u);\n', s)
    s = one('    if (closest < 0) return;\n', '    rt_want(in, 3, closest < 0 ? 5u : 1u);\n    if (closest < 0) return;\n', s)
    s = one('in.groups = groups;\n    in.gl', 'in.groups = groups; in.want = want;\n    in.gl', s)
    s, k = re.subn(r'(kernel void )rt_main(\(.*?device const int4\* groups \[\[buffer\(2\)\]\],)', r'\1rt_piece\2 device atomic_uint* want [[buffer(3)]],', s, flags=re.S)
    if k != 1: sys.exit('rays: rt_main is not as expected')
    return s + PROBE

if __name__ == '__main__':
    d = sys.argv[1]; src, dst = os.path.join(d, 'rt.metal'), os.path.join(d, 'rays.metallib')
    math = re.search(r"^MATH = os\.environ\.get\('RN_SHADER_MATH', (.*?)\)\.split", open(os.path.join(os.path.dirname(os.path.abspath(__file__)), 'shaders.py')).read(), re.M | re.S)
    flags = ''.join(re.findall(r"'([^']*)'", math[1])).split()   # (as shaders.py compiles rt.metal)
    open(os.path.join(d, 'rays.metal'), 'w').write(pieces(open(src).read()))
    r = subprocess.run(['xcrun', '-sdk', 'iphoneos', 'metal', '-std=metal3.1', '-mios-version-min=26.0', '-O2', *flags, '-w',
                        os.path.join(d, 'rays.metal'), '-o', dst + '.tmp.metallib'], capture_output=True, text=True)
    if r.returncode: sys.exit('rays: ' + r.stderr.strip()[:3000])
    os.replace(dst + '.tmp.metallib', dst)
    print('rays: %.1f MB' % (os.path.getsize(dst) / 1e6))

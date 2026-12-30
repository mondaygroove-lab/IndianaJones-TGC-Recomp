#!/usr/bin/env python3
"""Compiles shaders for the iPhone's GPU on the Mac: tools/archive.py SHADER_DIR

SHADER_DIR/doom.metallib (tools/shaders.py) -> SHADER_DIR/archive-g18p.metallib, a Metal binary archive with the ray
tracing kernel and every compute shader that takes no function constants. The phone's own compiler gives up on the ray
tracing kernel (one kernel with every ray generation, hit and miss shader), and it is the service every other
pipeline waits for too. The renderer falls back to compiling on the phone for whatever the archive doesn't hold or
another GPU needs. Apple's metal-tt knows the A19 Pro as applegpu_g18p; it has no newer phone's GPU yet.
"""
import json, os, re, subprocess, sys
out = os.path.abspath(sys.argv[1])
lib = os.path.join(out, 'doom.metallib')
names = []
for f in sorted(os.listdir(os.path.join(out, 'msl'))):
    text = open(os.path.join(out, 'msl', f)).read()
    m = re.search(r'^kernel void (\w+)', text, re.M)
    if m and 'function_constant' not in text: names.append(m.group(1))
if os.path.exists(os.path.join(out, 'rt.metal')): names.append('rt_main')
spec = os.path.join(out, 'archive.mtlp-json')
json.dump({'libraries': {'paths': [{'label': 'l', 'path': lib}]},
           'pipelines': {'compute_pipelines': [{'compute_function': 'alias:l#' + n} for n in names]}}, open(spec, 'w'))
arch = 'applegpu_g18p'
dst = os.path.join(out, 'archive-g18p.metallib'); tmp = dst + '.tmp'
r = subprocess.run(['xcrun', '-sdk', 'iphoneos', 'metal-tt', '-arch', arch, '-platform_version', 'ios', '26.0', '26.0', lib, spec, '-o', tmp],
                   capture_output=True, text=True)
if r.returncode: sys.exit('archive: ' + r.stderr.strip()[:3000])
# metal-tt writes a bare file for one architecture and a universal one for several. Metal's own archives are universal,
# and the phone crashed opening the bare one: wrapped, as a universal file of one.
fat = dst + '.fat'
r = subprocess.run(['xcrun', '-sdk', 'iphoneos', 'metal-lipo', '-create', tmp, '-output', fat], capture_output=True, text=True)
if r.returncode: sys.exit('archive: ' + r.stderr.strip()[:3000])
os.replace(fat, tmp)
os.replace(tmp, dst)
print('archive: %d compute pipelines for %s, %.1f MB' % (len(names), arch, os.path.getsize(dst) / 1e6))

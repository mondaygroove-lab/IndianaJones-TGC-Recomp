#!/usr/bin/env python3
"""The surface shaders without their ray queries: tools/norays.py SHADER_DIR

SHADER_DIR/msl (tools/shaders.py) -> SHADER_DIR/norays.metallib: every fragment shader with a ray query, under its own
name, with the query replaced by one that never hits anything. The game's surfaces trace rays for reflections and lamps
from inside their pixel shader; with RAYS off nothing is there to be hit (rn_rt.m hides every instance), but each pixel
still set the queries up and carried their code and memory. rn_pipeline.m takes these while RAYS is off: same picture.
"""
import concurrent.futures, os, re, subprocess, sys, tempfile
QUERY = 'raytracing::intersection_query<raytracing::instancing, raytracing::triangle_data>'
STUB = '''
struct rn_no_query {
    void reset(ray, raytracing::acceleration_structure<raytracing::instancing>, uint, raytracing::intersection_params) thread {}
    bool next() thread { return false; }
    void commit_triangle_intersection() thread {}
    raytracing::intersection_type get_candidate_intersection_type() const thread { return raytracing::intersection_type::none; }
    raytracing::intersection_type get_committed_intersection_type() const thread { return raytracing::intersection_type::none; }
    uint get_candidate_geometry_id() const thread { return 0; }
    uint get_committed_geometry_id() const thread { return 0; }
    uint get_candidate_instance_id() const thread { return 0; }
    uint get_committed_instance_id() const thread { return 0; }
    uint get_candidate_user_instance_id() const thread { return 0; }
    uint get_candidate_primitive_id() const thread { return 0; }
    uint get_committed_primitive_id() const thread { return 0; }
    float2 get_candidate_triangle_barycentric_coord() const thread { return 0; }
    float2 get_committed_triangle_barycentric_coord() const thread { return 0; }
    float get_committed_distance() const thread { return 0; }
};
'''
def without(src):   # None: not a surface with a ray query
    if QUERY not in src or not re.search(r'^(\[\[ early_fragment_tests \]\] )?fragment ', src, re.M): return None
    at = 'using namespace metal;\n'
    i = src.index(at) + len(at); out = src[:i] + STUB + src[i:].replace(QUERY, 'rn_no_query')
    if 'intersection_query' in out: sys.exit('norays: a ray query of another kind')
    return out
if __name__ == '__main__':
    d = sys.argv[1]; dst = os.path.join(d, 'norays.metallib')
    math = re.search(r"^MATH = os\.environ\.get\('RN_SHADER_MATH', (.*?)\)\.split", open(os.path.join(os.path.dirname(os.path.abspath(__file__)), 'shaders.py')).read(), re.M | re.S)
    flags = ''.join(re.findall(r"'([^']*)'", math[1])).split()   # (as shaders.py compiles them)
    with tempfile.TemporaryDirectory() as t:
        jobs = []
        for f in sorted(os.listdir(os.path.join(d, 'msl'))):
            out = without(open(os.path.join(d, 'msl', f)).read())
            if out: open(os.path.join(t, f), 'w').write(out); jobs.append(os.path.join(t, f))
        def one(m):
            r = subprocess.run(['xcrun', '-sdk', 'iphoneos', 'metal', '-std=metal3.1', '-mios-version-min=26.0', '-O2', *flags, '-w', '-c', m, '-o', m[:-6] + '.air'], capture_output=True, text=True)
            return r.stderr.strip()[:2000] if r.returncode else None
        with concurrent.futures.ThreadPoolExecutor(5) as ex: bad = [b for b in ex.map(one, jobs) if b]
        if bad: sys.exit('norays: ' + bad[0])
        if not jobs: sys.exit('norays: no surface has a ray query')
        r = subprocess.run(['xcrun', '-sdk', 'iphoneos', 'metallib', *[m[:-6] + '.air' for m in jobs], '-o', dst + '.tmp'], capture_output=True, text=True)
        if r.returncode: sys.exit('norays: ' + r.stderr.strip()[:2000])
    os.replace(dst + '.tmp', dst)
    print('norays: %d surface shaders without ray queries, %.1f MB' % (len(jobs), os.path.getsize(dst) / 1e6))

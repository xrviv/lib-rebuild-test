#!/usr/bin/env python3
"""compare.py OUT NDK_BIN REPO - compare OUT/rebuilt with OUT/committed (8 Android libraries).

Per file: sha256 and size. Where the bytes differ: which ELF sections differ, which folder paths the two
files hold, and a function-by-function comparison of the disassembly (addresses, symbol references and
symbol hash suffixes masked), so "same code at other addresses" and "other code" can be told apart.
Writes OUT/results.md, OUT/results.json and OUT/rebuilt.sha256.
"""
import collections, hashlib, json, os, re, subprocess, sys

out, ndk_bin, repo = sys.argv[1], sys.argv[2], sys.argv[3]
READELF, OBJDUMP = os.path.join(ndk_bin, 'llvm-readelf'), os.path.join(ndk_bin, 'llvm-objdump')
LIBS = [('action-proof-ffi', 'libactionproof.so'), ('bdk-ffi', 'libbdk.so')]
ABIS = ['arm64-v8a', 'armeabi-v7a', 'x86', 'x86_64']


def sha(b):
    return hashlib.sha256(b).hexdigest()


def sections(path, data):
    """name -> (size, sha256 of the section's bytes in the file)"""
    o = subprocess.run([READELF, '-SW', path], capture_output=True, text=True).stdout
    d = collections.OrderedDict()
    for l in o.splitlines():
        m = re.match(r'\s*\[\s*\d+\]\s+(\S+)\s+(\S+)\s+[0-9a-f]+\s+([0-9a-f]+)\s+([0-9a-f]+)', l)
        if m:
            off, size = int(m.group(3), 16), int(m.group(4), 16)
            d[m.group(1)] = (size, '' if m.group(2) == 'NOBITS' else sha(data[off:off + size]))
    return d


def path_families(data):
    """folder paths found in the file, cut to their first parts, with the count of each"""
    c = collections.Counter()
    for m in re.finditer(rb'(/Users/|/build/|/rustc/|/home/|/root/|/private/|/opt/|/Library/|/tmp/|/var/)[\x21-\x7e]{4,}', data):
        p = m.group(0).decode()
        p = re.sub(r'^/Users/[^/]+', '/Users/NAME', p)
        p = re.sub(r'(registry/src/[^/]+)/.*', r'\1/...', p)
        p = re.sub(r'(lib/rustlib/src/rust/library)/.*', r'\1/...', p)
        p = re.sub(r'^(/rustc/[0-9a-f]{8})[0-9a-f]*/.*', r'\1.../...', p)
        p = re.sub(r'(/wallet/(app/rust|core|app)/[^/]+)/.*', r'\1/...', p)
        c[p[:140]] += 1
    return c


def norm_name(n):
    n = re.sub(r'\.\d+$', '', n)
    n = re.sub(r'17h[0-9a-f]{16}E', 'E', n)
    n = re.sub(r'OUTLINED_FUNCTION_\d+', 'OUTLINED', n)
    return re.sub(r'GCC_except_table\d+', 'EXC', n)


BRANCH = re.compile(r'^(adrp|adr|add|ldr|str|b|bl|cbz|cbnz|tbz|tbnz|b\.\w+)\b')


def mask_arm(l):
    l = re.sub(r'<[^>]*>', '<S>', l)
    l = re.sub(r'0x[0-9a-f]+', 'N', l)
    return re.sub(r'#-?\d+', '#N', l) if BRANCH.match(l) else l


def mask_x86(l):
    l = re.sub(r'#.*$', '', l)
    l = re.sub(r'<[^>]*>', '<S>', l)
    l = re.sub(r'-?(0x[0-9a-f]+|\d+)\(%rip\)', 'N(%rip)', l)
    l = re.sub(r'0x[0-9a-f]+', 'N', l)
    return re.sub(r'^((j\w+|call\w*)\s+)\S+', r'\1T', l).strip()


def functions(path, abi):
    """Counter of (normalised function name, instruction count, hash of the masked instructions)"""
    mask = mask_x86 if abi.startswith('x86') else mask_arm
    p = subprocess.Popen([OBJDUMP, '-d', '--no-show-raw-insn', '--no-leading-addr', path],
                         stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, errors='replace')
    res, cur, body = collections.Counter(), None, []

    def flush():
        if cur is not None:
            res[(cur, len(body), hashlib.sha1('\n'.join(body).encode()).hexdigest()[:12])] += 1
    for l in p.stdout:
        l = l.strip()
        m = re.match(r'^[0-9a-f]* ?<(.+)>:$', l)
        if m:
            flush()
            cur, body = norm_name(m.group(1)), []
            continue
        if l and cur is not None:
            body.append(mask(l))
    flush()
    p.wait()
    return res


rows, details, shalines = [], [], []
for crate, lib in LIBS:
    for abi in ABIS:
        cp, rp = (os.path.join(out, k, crate, abi, lib) for k in ('committed', 'rebuilt'))
        if not os.path.isfile(rp):
            rows.append({'lib': lib, 'abi': abi, 'result': 'not rebuilt'})
            continue
        c, r = open(cp, 'rb').read(), open(rp, 'rb').read()
        row = {'lib': lib, 'abi': abi, 'committed_sha256': sha(c), 'rebuilt_sha256': sha(r),
               'committed_size': len(c), 'rebuilt_size': len(r), 'result': 'identical' if c == r else 'differs'}
        shalines.append(f"{sha(r)}  {crate}/{abi}/{lib}")
        n_app = r.count(b'/app/.hermit/rust/')
        n_root = r.count(b'/.hermit/rust/') - n_app
        row['rebuilt_cargo_folder'] = ' and '.join(k for k, n in (('<repo>/.hermit/rust', n_root), ('<repo>/app/.hermit/rust', n_app)) if n) or 'none seen'
        if c != r:
            sc, sr = sections(cp, c), sections(rp, r)
            row['sections_other_size'] = {k: sr.get(k, (0,))[0] - v[0] for k, v in sc.items() if sr.get(k, (None,))[0] != v[0]}
            row['sections_same_size_other_bytes'] = [k for k, v in sc.items() if k in sr and sr[k][0] == v[0] and sr[k][1] != v[1]]
            row['sections_only_in_one'] = sorted(set(sc) ^ set(sr))
            # The masks are checked for the two 64-bit ABIs only; the 32-bit files get no function count.
            fc, fr = (functions(cp, abi), functions(rp, abi)) if abi in ('arm64-v8a', 'x86_64') else (collections.Counter(), collections.Counter())
            if fc:
                row['functions'] = {'committed': sum(fc.values()), 'rebuilt': sum(fr.values()),
                                    'same_instructions': sum((fc & fr).values())}
            row['paths_committed'] = dict(path_families(c).most_common(12))
            row['paths_rebuilt'] = dict(path_families(r).most_common(12))
            differing = sorted({k[0] for k in (fc - fr)} | {k[0] for k in (fr - fc)})
            details.append((crate, abi, lib, row, differing))
        rows.append(row)

n_same = sum(1 for r in rows if r['result'] == 'identical')
md = [f"**{n_same} of {len(rows)} rebuilt files are byte-identical to the committed files.**", '',
      '| Library | ABI | Result | Committed sha256 | Rebuilt sha256 | Size committed / rebuilt | Functions with the same instructions | Cargo folder in rebuilt file |',
      '|---|---|---|---|---|---|---|---|']
for r in rows:
    if r['result'] == 'not rebuilt':
        md.append(f"| {r['lib']} | {r['abi']} | not rebuilt | | | | | |")
        continue
    f = r.get('functions')
    fn = (f"{f['same_instructions']} of {f['committed']} (rebuilt has {f['rebuilt']})" if f
          else 'all (same bytes)' if r['result'] == 'identical' else 'not counted (32-bit)')
    md.append(f"| {r['lib']} | {r['abi']} | {r['result']} | `{r['committed_sha256'][:16]}` | `{r['rebuilt_sha256'][:16]}` | "
              f"{r['committed_size']} / {r['rebuilt_size']} | {fn} | {r['rebuilt_cargo_folder']} |")
for crate, abi, lib, r, differing in details:
    md += ['', f"### {lib} {abi}: what differs",
           f"- Sections with another size (rebuilt minus committed, bytes): {r['sections_other_size'] or 'none'}",
           f"- Sections with the same size and other bytes: {', '.join(r['sections_same_size_other_bytes']) or 'none'}",
           f"- Sections in only one file: {', '.join(r['sections_only_in_one']) or 'none'}",
           f"- Paths in the committed file: {r['paths_committed']}",
           f"- Paths in the rebuilt file: {r['paths_rebuilt']}"]
    if 'functions' in r:
        with open(os.path.join(out, f"functions-differing-{lib}-{abi}.txt"), 'w') as fh:
            fh.write('\n'.join(differing) + ('\n' if differing else ''))
open(os.path.join(out, 'results.md'), 'w').write('\n'.join(md) + '\n')
json.dump(rows, open(os.path.join(out, 'results.json'), 'w'), indent=1)
open(os.path.join(out, 'rebuilt.sha256'), 'w').write('\n'.join(shalines) + '\n')

import json, struct, sys, os, fnmatch
# Minimal read-only asar lister/extractor: asar.py <archive> list <glob> | extract <path> <outdir>
arch = sys.argv[1]
with open(arch, 'rb') as f:
    data = f.read(16)
    _, header_buf_size, header_size, json_size = struct.unpack('<IIII', data)
    f.seek(16)
    header = json.loads(f.read(json_size))
    base = 8 + header_buf_size
    def walk(node, prefix=''):
        for name, child in node.get('files', {}).items():
            p = prefix + '/' + name
            if 'files' in child:
                yield from walk(child, p)
            else:
                yield p, child
    if sys.argv[2] == 'list':
        for p, c in walk(header):
            if fnmatch.fnmatch(p, sys.argv[3]): print(p, c.get('size'), 'unpacked' if c.get('unpacked') else '')
    else:
        want = sys.argv[3]; out = sys.argv[4]
        for p, c in walk(header):
            if p.startswith(want) and not c.get('unpacked') and 'offset' in c:
                f.seek(base + int(c['offset'])); b = f.read(c['size'])
                dest = os.path.join(out, p.lstrip('/'))
                os.makedirs(os.path.dirname(dest), exist_ok=True)
                open(dest, 'wb').write(b)

#!/usr/bin/env python3
"""Decode delivered extended-metadata responses of A/B runs and compare them per URI.
Usage: compare.py decode <run dir>  -> prints JSON {uri: view}
       compare.py diff <base dir> <other dir> [--json out]"""
import glob, json, os, sys


def read_varint(b, i):
    shift = n = 0
    while True:
        c = b[i]; i += 1
        n |= (c & 0x7f) << shift; shift += 7
        if not c & 0x80:
            return n, i


def fields(b):
    i = 0
    while i < len(b):
        tag, i = read_varint(b, i)
        f, wt = tag >> 3, tag & 7
        if wt == 0:
            v, i = read_varint(b, i)
        elif wt == 2:
            ln, i = read_varint(b, i); v = b[i:i + ln]; i += ln
        elif wt == 1:
            v = b[i:i + 8]; i += 8
        elif wt == 5:
            v = b[i:i + 4]; i += 4
        else:
            raise ValueError('wire type %d' % wt)
        yield f, v


def strs(b):
    out = []
    for _, v in fields(b):
        try:
            out.append(v.decode())
        except Exception:
            out.append(None)
    return out


def decode_run(d):
    view = {}
    for path in sorted(glob.glob(os.path.join(d, '*.bin'))):
        data = open(path, 'rb').read()
        for f, arr in fields(data):
            if f != 2:
                continue
            kind = next((v for ff, v in fields(arr) if ff == 2), None)
            for ff, entry in fields(arr):
                if ff != 3:
                    continue
                uri = next((v.decode() for f3, v in fields(entry) if f3 == 2), None)
                any_ = next((v for f3, v in fields(entry) if f3 == 3), b'')
                value = next((v for f4, v in fields(any_) if f4 == 2), b'')
                rec = view.setdefault(uri, {})
                if kind == 178:
                    d2 = {}
                    for f5, v in fields(value):
                        if f5 == 2: d2['name'] = v.decode()
                        elif f5 == 4: d2['parent'] = strs(v)
                        elif f5 == 5: d2.setdefault('artists', []).append(strs(v))
                    rec['identity'] = d2
                elif kind in (8, 9, 10):
                    d2 = {}
                    for f5, v in fields(value):
                        if f5 in (2, 18, 19, 27, 28) and isinstance(v, bytes):
                            try: d2['f%d' % f5] = v.decode()
                            except Exception: pass
                    rec['k%d' % kind] = d2
    return view


def flat(rec):
    i = rec.get('identity', {})
    out = {'name': i.get('name'), 'parent': (i.get('parent') or [None])[0], 'parentURI': (i.get('parent') or [None, None])[1] if len(i.get('parent') or []) > 1 else None,
           'artists': [a[0] for a in i.get('artists', [])]}
    for k in ('k8', 'k9', 'k10'):
        for f, v in rec.get(k, {}).items():
            out[k + f] = v
    return out


if __name__ == '__main__':
    if sys.argv[1] == 'decode':
        print(json.dumps({u: flat(r) for u, r in decode_run(sys.argv[2]).items()}, ensure_ascii=False, indent=1))
    else:
        a = {u: flat(r) for u, r in decode_run(sys.argv[2]).items()}
        b = {u: flat(r) for u, r in decode_run(sys.argv[3]).items()}
        diffs = {}
        for u in sorted(set(a) | set(b)):
            x, y = a.get(u, {}), b.get(u, {})
            ch = {k: [x.get(k), y.get(k)] for k in sorted(set(x) | set(y)) if x.get(k) != y.get(k)}
            if ch:
                diffs[u] = ch
        print('uris %d / %d, changed %d' % (len(a), len(b), len(diffs)))
        if '--json' in sys.argv:
            json.dump(diffs, open(sys.argv[sys.argv.index('--json') + 1], 'w'), ensure_ascii=False, indent=1)
        else:
            for u, ch in list(diffs.items())[:40]:
                print(u, json.dumps(ch, ensure_ascii=False))

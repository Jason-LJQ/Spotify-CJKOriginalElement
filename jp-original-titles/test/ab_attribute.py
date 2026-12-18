#!/usr/bin/env python3
"""Attribute every candidate-vs-v7.2 change to Apple evidence or the expected Spotify order change (plan 9.1 rules 1, 4, 5).
Usage: attribute.py <variant> <lang>   (needs out/diff-<variant>-<lang>.json, out/<variant>-<lang>/report.json)"""
import json, sys, unicodedata
var, lang = sys.argv[1], sys.argv[2]
diff = json.load(open(f'out/diff-{var}-{lang}.json'))
rep = json.load(open(f'out/{var}-{lang}/report.json'))
order = json.load(open(f'out/diff-off-{lang}.json')) if lang == 'en-US' and var == 'default' else {}
titles, tracks, songs, artists = rep['appleTitles'], rep['appleTracks'], rep['appleSongs'], rep['appleArtists']
fold = lambda s: ''.join(c for c in unicodedata.normalize('NFKD', s or '') if not unicodedata.combining(c) and c.isalnum()).casefold()
album_names = {v[1] for v in titles.values() if v[1]}
by_en = {}
for aid, a in artists.items(): by_en.setdefault(fold(a['en']), []).append(a)
rows, unattributed, counts = [], [], {}
def note(kind): counts[kind] = counts.get(kind, 0) + 1
for uri, ch in diff.items():
    for field, (old, new) in ch.items():
        if field == 'name' and uri.startswith('spotify:album:'):
            (note('apple album (album entity IdentityTrait)') if new in album_names else unattributed.append((uri, field, old, new)))
        elif field == 'name':
            ok = titles.get(uri, [None])[0] == new
            (note('apple title') if ok else unattributed.append((uri, field, old, new)))
            if ok:
                t = tracks.get(uri, {})
                ev = []
                for k, lst in songs.items():
                    if k.endswith('|' + t.get('isrc', '?')):
                        for s in lst:
                            if s['name'] == new: ev.append(f"{k.split('|')[0]} {s['locale'] or '-'} Δ{s['ms'] - t.get('ms', 0):+d}ms")
                rows.append((uri, old, new, titles[uri][1], t.get('isrc'), ','.join(t.get('f22', [])) or '-', '; '.join(sorted(set(ev)))))
        elif field == 'parent':
            (note('apple album (track parent)') if titles.get(uri, [None, None])[1] == new else unattributed.append((uri, field, old, new)))
        elif field == 'k9f2':
            (note('apple album (album entity)') if new in album_names else unattributed.append((uri, field, old, new)))
        elif field == 'artists':
            for i, (o, n) in enumerate(zip(old or [], new or [])):
                if o == n: continue
                if uri in order and order[uri].get('artists', [None, []])[1][i:i + 1] == [n]: note('spotify order (expected)'); continue
                cand = by_en.get(fold(o), [])
                if any(n in a['names'].values() or n.startswith(tuple(a['names'].values())) for a in cand): note('apple artist'); continue
                unattributed.append((uri, f'artist[{i}]', o, n))
            if len(old or []) != len(new or []): unattributed.append((uri, 'artist count', old, new))
        else:
            unattributed.append((uri, field, old, new))
print(f'## {var} / {lang}: {len(diff)} changed entries')
print('counts:', json.dumps(counts, ensure_ascii=False))
print('unattributed:', len(unattributed))
for u in unattributed: print('  UNATTRIBUTED', json.dumps(u, ensure_ascii=False))
if '--titles' in sys.argv:
    print('\n| URI | v7.2 | candidate | Apple album | ISRC | field 22 | evidence (store, audioLocale, duration diff) |\n|---|---|---|---|---|---|---|')
    for r in sorted(rows, key=lambda r: r[1]): print('| ' + ' | '.join(str(x) for x in r) + ' |')

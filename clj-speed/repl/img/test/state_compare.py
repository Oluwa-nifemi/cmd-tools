#!/usr/bin/env python3
"""state_compare.py OUT: compares OUT/source1.txt, source2.txt and image.txt (see state_compare.sh)."""
import collections, re, sys, os
out = sys.argv[1]

def read(n):
    d = {}; seen = collections.Counter()
    for l in open(os.path.join(out, n + '.txt'), encoding='utf-8', errors='replace'):
        k, h, v = (l.rstrip('\n').split('\t', 2) + ['', ''])[:3]
        seen[k] += 1
        if seen[k] > 1: k = '%s #%d' % (k, seen[k])
        d[k] = (h, v)
    return d

a, b, i = read('source1'), read('source2'), read('image')
h = lambda d, k: d[k][0] if k in d else None
noise = sorted(k for k in set(a) | set(b) if h(a, k) != h(b, k))
ns = set(noise)
def warnings(n):
    return sorted(l for l in open(os.path.join(out, n + '.log'), encoding='utf-8', errors='replace')
                  if re.match(r'(WARNING|Warning|Reflection warning|Boxed math|Exception)', l) and 'agent' not in l.lower()
                  and 'serviceability' not in l and 'Dynamic loading' not in l)
wa, wi = warnings('source1'), warnings('image')
if wa != wi:
    print('warnings differ:', collections.Counter(wa) - collections.Counter(wi), collections.Counter(wi) - collections.Counter(wa))
diff = sorted(k for k in set(a) | set(i) if h(a, k) != h(i, k) and k not in ns)
noisy_new = sorted(k for k in ns if h(i, k) not in (h(a, k), h(b, k)))
with open(os.path.join(out, 'noise.txt'), 'w') as f:
    for k in noise: f.write('%s\n  s1 %s\n  s2 %s\n  im %s\n' % (k, a.get(k), b.get(k), i.get(k)))
with open(os.path.join(out, 'diff.txt'), 'w') as f:
    for k in diff: f.write('%s\n  s1 %s\n  im %s\n' % (k, a.get(k), i.get(k)))
def kinds(keys):
    return dict(collections.Counter(k.split(' ')[0] + ' ' + (k.split(' ')[2] if k[0] == 'V' and len(k.split(' ')) > 2 else '') for k in keys))
print('records: source %d, source %d, image %d; cut at the node budget: %d'
      % (len(a), len(b), len(i), sum(1 for k in a if '!cut' in a[k][0])))
print('noise (source differs from source): %d %s' % (len(noise), kinds(noise)))
print('image differs from source, outside noise: %d %s' % (len(diff), kinds(diff)))
print('noisy records where the image matches neither source run: %d' % len(noisy_new))
for k in diff[:40]: print('  ' + k[:200])
sys.exit(1 if diff or wa != wi else 0)

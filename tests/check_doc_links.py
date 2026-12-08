#!/usr/bin/env python3
"""Check that every relative link in README.md and docs/*.md points at a file
that exists, and that every #anchor points at a heading in the target file.
Run from the repository root (tests/run.sh does)."""
import re, sys, os, glob
def slug(h):
    h = h.strip().lower()
    h = re.sub(r'[`*]', '', h)
    h = re.sub(r'[^\w\- ]', '', h)
    return h.replace(' ', '-')
files = ['README.md'] + sorted(glob.glob('docs/*.md'))
anchors = {}
for f in files:
    seen = {}; a = set()
    incode = False
    for ln in open(f).read().split('\n'):
        if ln.startswith('```'): incode = not incode
        if incode: continue
        m = re.match(r'^#{1,6}\s+(.*)$', ln)
        if m:
            s = slug(re.sub(r'\[(.*?)\]\(.*?\)', r'\1', m.group(1)))
            n = seen.get(s, 0); seen[s] = n + 1
            a.add(s if n == 0 else f"{s}-{n}")
    anchors[f] = a
bad = 0
for f in files:
    text = open(f).read()
    text = re.sub(r'```.*?```', '', text, flags=re.S)
    for m in re.finditer(r'\]\(([^)\s]+)\)', text):
        url = m.group(1)
        if re.match(r'^[a-z]+:', url): continue
        path, _, frag = url.partition('#')
        tgt = f if not path else os.path.normpath(os.path.join(os.path.dirname(f), path))
        if not os.path.exists(tgt): print(f"{f}: missing file {url}"); bad += 1; continue
        if frag and tgt.endswith('.md') and frag not in anchors.get(tgt, set()):
            print(f"{f}: bad anchor {url}"); bad += 1
print("documentation links: %s" % ("ok" if not bad else "%d broken" % bad))
sys.exit(1 if bad else 0)

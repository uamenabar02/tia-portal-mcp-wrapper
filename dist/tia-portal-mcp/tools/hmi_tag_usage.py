"""HMI tag-usage analyser.

Consolidates the evidence sources discovered while reducing a WinCC Unified HMI
tag tables:

  1. TIA cross-references (external JSONL, optional)
  2. Openness screen item dumps  (<cache>/hmi-screen-dumps/*.json)
  3. Tags(...) calls in every HMI .rdf  (<cache>/hmi-rdf-tag-calls.json)
  4. Verbatim tag names in screen RDFs (covers SetBitInTag etc.)
  5. Global script modules and cds.rdf
  6. Faceplate interface bindings   (<cache>/hmi-extra-chunks/*.json)

Usage:
  python hmi_tag_usage.py --table-name COUNTERS --cache-dir <dir> --project <ap21>
"""
import argparse
import collections
import glob
import json
import os
import re
import sys
import tempfile

CONST = re.compile(r'^(TRUE|FALSE|-?\d+(\.\d+)?|)$', re.I)
START = re.compile(r'Tags\s*\(')
QUOTE = re.compile(r'["\']([^"\'\r\n]{0,200})["\']')


def load_json(p, default=None):
    try:
        with open(p, encoding='utf-8-sig') as f:
            return json.load(f)
    except Exception:
        return default


def parse_calls(text):
    out = []
    for m in START.finditer(text):
        i = m.end()
        depth = 1
        j = i
        in_q = None
        while j < len(text) and j - i < 400:
            c = text[j]
            if in_q:
                if c == in_q:
                    in_q = None
            elif c in '"\'':
                in_q = c
            elif c == '(':
                depth += 1
            elif c == ')':
                depth -= 1
                if depth == 0:
                    break
            j += 1
        lits = QUOTE.findall(text[i:j])
        if lits:
            out.append(lits)
    return out


def norm(s):
    return s.replace('.', '_')


def base(s):
    return re.sub(r'[\[{][^\]}]*[\]}]', '', s)


def root(lit):
    return re.split(r'[\[{.]', lit)[0]


def build_rdf_calls(project, out):
    """Parse Tags(...) calls from all HMI .rdf files (only if cache missing)."""
    # project may be the .ap21 file or its containing folder
    proj_dir = project if os.path.isdir(project) else os.path.dirname(project)
    hmi = os.path.join(proj_dir, 'IM', 'HMI')
    calls = []
    for p in sorted(glob.glob(os.path.join(hmi, '**', '*.rdf'), recursive=True)):
        try:
            b = open(p, 'rb').read()
        except Exception:
            continue
        for m in START.finditer(b.decode('ascii', 'ignore')):
            tail = b[m.end():m.end() + 400].decode('ascii', 'ignore')
            lits = QUOTE.findall(tail[:tail.find(')') if ')' in tail else 400])
            if lits:
                calls.append({'file': os.path.basename(p), 'literals': lits})
    json.dump(calls, open(out, 'w', encoding='utf-8'), indent=0)
    return calls


def analyse(table_name, cache, project, crossref_file=None):
    tables = load_json(os.path.join(cache, 'hmi-all-tables.json'), {})
    root_doc = tables.get('result', tables)
    tbl = next((t for t in root_doc.get('tables', []) if t['name'] == table_name), None)
    if tbl is None:
        raise SystemExit('table not found in cache: %s' % table_name)
    tags = tbl['tags']
    tagset = set(tags)

    ev = collections.defaultdict(lambda: {'screens': set(), 'items': set(), 'kinds': set(), 'sample': set()})

    def add(tag, screen, item, kind, raw):
        e = ev[tag]
        e['screens'].add(screen)
        if item:
            e['items'].add(item)
        e['kinds'].add(kind)
        if len(e['sample']) < 4:
            e['sample'].add(raw)

    def apply_literals(lits, screen, item, kind):
        lits = [l.strip() for l in lits if l.strip()]
        if not lits:
            return
        for l in lits:
            for cand in {l, root(l)}:
                if cand in tagset:
                    add(cand, screen, item, kind, l)
        if len(lits) > 1:
            pat = re.compile('.*'.join(re.escape(norm(x)) for x in lits))
            for t in tags:
                if pat.fullmatch(norm(t)):
                    add(t, screen, item, kind + '_DYNAMIC', ' + '.join(lits))

    # 2. screen object dumps
    dumps = 0
    for p in sorted(glob.glob(os.path.join(cache, 'hmi-screen-dumps', '*.json'))):
        d = load_json(p)
        if not d or 'result' not in d:
            continue
        dumps += 1
        screen = os.path.basename(p)[:-5]
        for it in d['result'].get('items', []):
            for dy in it.get('dynamizations', []):
                a = dy.get('attributes', {}) or {}
                raw = (a.get('Tag') or '').strip()
                if raw and not CONST.match(raw):
                    for cand in {raw, root(raw)}:
                        if cand in tagset:
                            add(cand, screen, it.get('name'), a.get('DynamizationType', 'Tag'), raw)
                code = a.get('ScriptCode')
                if code:
                    for lits in parse_calls(code):
                        apply_literals(lits, screen, it.get('name'), 'ScriptCode')

    # 3. Tags(...) calls from all HMI rdf files
    calls_file = os.path.join(cache, 'hmi-rdf-tag-calls.json')
    calls = load_json(calls_file)
    if calls is None:
        calls = build_rdf_calls(project, calls_file)
    for c in calls:
        apply_literals(c['literals'], c['file'], '', 'EventScript')

    # 4. verbatim tag names in screen rdfs (SetBitInTag and other runtime APIs)
    # project may be the .ap21 file or its containing folder
    proj_dir = project if os.path.isdir(project) else os.path.dirname(project)
    hmi = os.path.join(proj_dir, 'IM', 'HMI')
    for p in glob.glob(os.path.join(hmi, '**', 'screen_*.rdf'), recursive=True):
        try:
            b = open(p, 'rb').read()
        except Exception:
            continue
        fn = os.path.basename(p)
        for t in tags:
            tb = t.encode('ascii', 'ignore')
            i = b.find(tb)
            while i >= 0:
                j = i + len(tb)
                if j >= len(b) or b[j:j + 1] not in b'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_':
                    add(t, fn, '', 'RdfLiteral', t)
                    break
                i = b.find(tb, i + 1)

    # 5. global scripts (cached literal counts) + faceplate interface bindings
    gs = load_json(os.path.join(cache, 'hmi-global-script-tags.json'), {})
    for nm in gs.get('counts', {}):
        for cand in {nm, root(nm)}:
            if cand in tagset:
                add(cand, 'global_script', '', 'GlobalScript', nm)

    fvalues = collections.Counter()
    for p in glob.glob(os.path.join(cache, 'hmi-extra-chunks', '*.json')):
        d = load_json(p) or {}
        for f in d.get('result', {}).get('faceplates', []):
            for pr in f.get('parameters', []):
                v = (pr.get('attributes', {}).get('Value') or '').strip()
                if v and not v.startswith('<?xml') and not v.startswith('~/'):
                    fvalues[v] += 1
    for v in fvalues:
        for t in tags:
            hit = v if (t == v or root(v) == t) else (v + ' (struct member)' if t.startswith(v) else None)
            if hit:
                add(t, 'faceplate', 'interface', 'FaceplateParam', hit)

    # optional TIA cross-reference results
    xref = {}
    SYSTEM_REFS = {'HMI_Connection_2', 'T100ms', 'T1s', 'T500ms', 'T2s'}
    if crossref_file and os.path.exists(crossref_file):
        for line in open(crossref_file, encoding='utf-8-sig'):
            try:
                r = json.loads(line)
                real = [n for n in r.get('refNames', []) if n not in SYSTEM_REFS]
                xref[r['name']] = bool(r.get('ok') and real)
            except Exception:
                pass

    used = set(ev)
    by_base = collections.defaultdict(set)
    for t in used:
        by_base[base(t)].add(t)

    rows = []
    for t in tags:
        if t in used:
            kinds = ev[t]['kinds']
            cls = 'USED_DYNAMIC' if any(k.endswith('_DYNAMIC') for k in kinds) else 'USED'
        elif base(t) in by_base:
            cls = 'USED_OTHER_INSTANCE'
        else:
            cls = 'UNUSED'
        if xref and t in xref and xref[t]:
            cls = 'USED_CROSSREF'
        rows.append({'tag': t, 'class': cls,
                     'screens': sorted(ev[t]['screens'])[:8] if t in ev else [],
                     'items': sorted(ev[t]['items'])[:8] if t in ev else [],
                     'kinds': sorted(ev[t]['kinds']) if t in ev else [],
                     'sample': sorted(ev[t]['sample'])[:3] if t in ev else []})

    counts = collections.Counter(r['class'] for r in rows)
    return {'table': table_name, 'tagCount': len(tags), 'screensDumped': dumps,
            'rdfCalls': len(calls), 'counts': dict(counts),
            'crossrefAvailable': bool(xref),
            'unused': [r['tag'] for r in rows if r['class'] == 'UNUSED'],
            'otherInstance': [r['tag'] for r in rows if r['class'] == 'USED_OTHER_INSTANCE'],
            'rows': rows}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--table-name', required=True)
    ap.add_argument('--cache-dir', default='')
    ap.add_argument('--project', default='')
    ap.add_argument('--crossref', default='')
    ap.add_argument('--out', default='')
    a = ap.parse_args()
    cache = a.cache_dir or os.path.join(tempfile.gettempdir(), 'tia-portal-mcp-cache')
    result = analyse(a.table_name, cache, a.project, a.crossref)
    text = json.dumps(result, indent=1)
    if a.out:
        open(a.out, 'w', encoding='utf-8').write(text)
    print(text)


if __name__ == '__main__':
    main()

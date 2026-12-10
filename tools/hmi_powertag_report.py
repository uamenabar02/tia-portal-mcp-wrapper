import json, os, sys, csv

SRC = sys.argv[1]
OUTMD = sys.argv[2]
OUTCSV = sys.argv[3]
LABEL = sys.argv[4] if len(sys.argv) > 4 else 'all HMI tag tables'

d = json.load(open(SRC, encoding='utf-8-sig'))['result']
total = sum(x['powerTags'] for x in d['tables'])

L = []
L.append('# HMI PowerTag diagnosis - %s\n' % LABEL)
L.append('Read-only Openness inventory. Each HMI tag element counts as one PowerTag.\n')
L.append('## Summary\n')
L.append('- Top-level HMI tags: **%d**' % d['topLevelTags'])
L.append('- Distinct tag datatypes: **%d**' % d['distinctTypes'])
L.append('- PowerTag elements: **%d**\n' % total)

L.append('## By tag table\n')
L.append('| Table | HMI tags | PowerTags | Share |')
L.append('| --- | --- | --- | --- |')
for t in sorted(d['tables'], key=lambda x: -x['powerTags']):
    L.append('| %s | %d | %d | %.1f%% |' % (t['table'], t['tags'], t['powerTags'], 100.0 * t['powerTags'] / max(1, total)))
L.append('')

L.append('## By tag family (top 40)\n')
L.append('| Family | Datatype | Tags | Elements/tag | PowerTags |')
L.append('| --- | --- | --- | --- | --- |')
for f in sorted(d['families'], key=lambda x: -x['powerTags'])[:40]:
    L.append('| %s | %s | %d | %d | %d |' % (f['family'], f['dataType'], f['tags'],
                                            max(1, f['powerTags'] // max(1, f['tags'])), f['powerTags']))
L.append('')

L.append('## By datatype (top 30)\n')
L.append('| Datatype | Tags | Elements/tag | PowerTags | Example tag |')
L.append('| --- | --- | --- | --- | --- |')
for t in sorted(d['dataTypes'], key=lambda x: -x['powerTags'])[:30]:
    L.append('| %s | %d | %d | %d | %s |' % (t['dataType'], t['tags'], t['perTag'], t['powerTags'], t.get('representative') or '-'))
L.append('')

L.append('## Notes\n')
L.append('- UDT members are expanded recursively; an array type is counted as one element unless its members are exposed individually. '
         'Treat the total as a structural estimate, not the exact runtime licence count shown by TIA.\n')

open(OUTMD, 'w', encoding='utf-8').write('\n'.join(L))
with open(OUTCSV, 'w', newline='', encoding='utf-8-sig') as f:
    w = csv.writer(f, delimiter=';')
    w.writerow(['family', 'dataType', 'tags', 'elementsPerTag', 'powerTags'])
    for x in d['families']:
        w.writerow([x['family'], x['dataType'], x['tags'], max(1, x['powerTags'] // max(1, x['tags'])), x['powerTags']])
print('wrote', OUTMD)
print('wrote', OUTCSV)
print('totalPowerTags', total)

"""Generate a SimaticML watch-table XML from s7_config variables.

Copy-safe element vocabulary harvested from a real TIA V21 export.
No project-specific names are stored here.
"""
import argparse
import json
import sys
from pathlib import Path

CONFIG = Path(__file__).resolve().parent / 's7_config.json'


def display_format(kind):
    kind = str(kind).lower()
    if kind == 'bool':
        return 'Bool'
    if kind in ('real', 'lreal'):
        return 'Float'
    if kind in ('int', 'dint', 'word', 'dword'):
        return 'DEC_signed'
    if kind in ('byte', 'char'):
        return 'HEX'
    return 'ASCII'


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('--table-name', required=True)
    ap.add_argument('--output', required=True)
    ap.add_argument('--config', default=str(CONFIG))
    ap.add_argument('names', nargs='*', help='s7_config variable names (full or short)')
    args = ap.parse_args()

    cfg = json.loads(Path(args.config).read_text(encoding='utf-8'))
    variables = cfg.get('variables') or {}
    resolved = []
    for wanted in args.names:
        hits = [k for k in variables if k == wanted or k.split('.')[-1] == wanted]
        if not hits:
            raise SystemExit(f'variable not found in s7_config.json: {wanted}')
        for key in hits:
            if key not in resolved:
                resolved.append(key)
    if not resolved:
        raise SystemExit('no variables selected')

    lines = [
        '<?xml version="1.0" encoding="utf-8"?>',
        '<Document>',
        '  <Engineering version="V21" />',
        '  <DocumentInfo>',
        '    <Created>2026-01-01T00:00:00Z</Created>',
        '    <ExportSetting>WithDefaults</ExportSetting>',
        '  </DocumentInfo>',
        '  <SW.WatchAndForceTables.PlcWatchTable ID="0">',
        '    <AttributeList>',
        f'      <Name>{args.table_name}</Name>',
        '    </AttributeList>',
        '    <ObjectList>',
    ]
    for i, key in enumerate(resolved, start=1):
        spec = variables[key]
        db = spec['db']
        member = key.split('.', 1)[1] if '.' in key else key
        lines += [
            f'      <SW.WatchAndForceTables.PlcWatchTableEntry ID="{i:X}" CompositionName="Entries">',
            '        <AttributeList>',
            f'          <DisplayFormat>{display_format(spec.get("type"))}</DisplayFormat>',
            '          <ModifyTrigger>Permanent</ModifyTrigger>',
            '          <ModifyValue />',
            '          <MonitorTrigger>Permanent</MonitorTrigger>',
            f'          <Name>"{db}".{member}</Name>',
            '        </AttributeList>',
            '      </SW.WatchAndForceTables.PlcWatchTableEntry>',
        ]
    lines += ['    </ObjectList>', '  </SW.WatchAndForceTables.PlcWatchTable>', '</Document>']
    out = Path(args.output)
    out.write_text('\r\n'.join(lines) + '\r\n', encoding='utf-8')
    print(json.dumps({'file': str(out), 'table': args.table_name, 'variables': resolved}))


if __name__ == '__main__':
    main()

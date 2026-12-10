"""Build s7_config.json from SIMATIC ML exports of DBs and UDTs.

Usage:
  python generate_config.py --exports <dir> --output s7_config.json [--max-array-elements 64]

The MCP tool tia_portal_s7_config exports every standard-layout DB and every UDT into a
temporary directory, then calls this helper. Flat DB members keep their old short paths;
structs/UDTs become dotted paths and arrays become indexed paths, e.g.
  DB_LayoutTest.Cfg.Speed, DB_LayoutTest.Values[2], DB_LayoutTest.Motor.Enable

S7 standard-layout alignment used here (derived from real TIA exports on S7-1500):
BOOL packs into bits; all other scalar types align to an even byte; LREAL to 8.
"""
import argparse
import datetime
import json
import re
import xml.etree.ElementTree as ET
from pathlib import Path

# type -> (byte size, byte alignment, decode kind)
SCALARS = {
    'Bool': (1, 1, 'bool'), 'Byte': (1, 1, 'byte'), 'Char': (1, 1, 'char'),
    'Int': (2, 2, 'int'), 'Word': (2, 2, 'int'), 'Date': (2, 2, 'int'),
    'Time': (4, 2, 'dint'), 'DInt': (4, 2, 'dint'), 'DWord': (4, 2, 'dword'),
    'Real': (4, 2, 'real'), 'LReal': (8, 8, 'lreal'),
}
ARRAY_RE = re.compile(r'^Array\[(-?\d+)\.\.(-?\d+)\]\s+of\s+(.+)$', re.I)


def lname(tag):
    return tag.split('}', 1)[-1]


def member_children(node):
    return [c for c in list(node) if lname(c.tag) == 'Member']


def parse_members(text):
    root = ET.fromstring(text)
    out = []
    for node in root.iter():
        if lname(node.tag) != 'Section':
            continue
        out.extend(member_children(node))
    return out


def scalar_info(datatype):
    return SCALARS.get(datatype)


class Builder:
    def __init__(self, udts, max_array):
        self.udts = udts
        self.max_array = max_array
        self.vars = {}
        self.warnings = []

    def place(self, path, datatype, db_alias, byte, bit):
        """Place one scalar member at byte/bit; return (new_byte, new_bit, spec)."""
        info = scalar_info(datatype)
        if datatype.lower().startswith('string'):
            m = re.search(r'(\d+)', datatype)
            n = int(m.group(1)) if m else 254
            info = (n + 2, 2, 'string')
        if not info:
            self.warnings.append(f'{path}: datatype {datatype!r} skipped')
            return byte, bit, None
        size, align, kind = info
        if kind == 'bool':
            spec = {'db': db_alias, 'byte': byte, 'bit': bit, 'type': 'bool'}
            bit += 1
            if bit >= 8:
                byte += 1
                bit = 0
            return byte, bit, spec
        if bit > 0:
            byte += 1
            bit = 0
        if byte % align:
            byte += align - (byte % align)
        spec = {'db': db_alias, 'byte': byte, 'bit': 0, 'type': kind, 'size': size}
        return byte + size, bit, spec

    def expand(self, members, prefix, db_alias, byte, bit, depth=0):
        if depth > 8:
            self.warnings.append(f'{prefix}: nesting depth limit reached')
            return byte, bit
        for m in members:
            name = m.get('Name', '')
            dt = (m.get('Datatype') or '').strip()
            path = f'{prefix}{name}'
            am = ARRAY_RE.match(dt)
            if am:
                lo, hi = int(am.group(1)), int(am.group(2))
                elem_dt = am.group(3).strip().strip('"')
                count = hi - lo + 1
                if count > self.max_array:
                    self.warnings.append(f'{path}: array of {count} elements truncated to {self.max_array}')
                    count = self.max_array
                children = member_children(m)
                for i in range(count):
                    ipath = f'{path}[{lo + i}]'
                    if elem_dt.lower() == 'struct' and children:
                        byte, bit = self.expand(children, ipath + '.', db_alias, byte, bit, depth + 1)
                    elif elem_dt in self.udts:
                        byte, bit = self.expand(self.udts[elem_dt], ipath + '.', db_alias, byte, bit, depth + 1)
                    else:
                        byte, bit, spec = self.place(ipath, elem_dt, db_alias, byte, bit)
                        if spec:
                            self.vars[ipath] = spec
                continue
            if dt.lower() == 'struct':
                byte, bit = self.expand(member_children(m), path + '.', db_alias, byte, bit, depth + 1)
                continue
            clean = dt.strip('"')
            if clean in self.udts:
                byte, bit = self.expand(self.udts[clean], path + '.', db_alias, byte, bit, depth + 1)
                continue
            byte, bit, spec = self.place(path, dt, db_alias, byte, bit)
            if spec:
                self.vars[path] = spec
        return byte, bit


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--exports', required=True)
    ap.add_argument('--output', required=True)
    ap.add_argument('--max-array-elements', type=int, default=64)
    ap.add_argument('--keep', help='existing config JSON to preserve IP/policy fields from')
    args = ap.parse_args()

    exp = Path(args.exports)
    udts = {}
    for f in sorted(exp.glob('UDT_*.xml')):
        try:
            name = f.stem[len('UDT_'):]
            udts[name] = parse_members(f.read_text(encoding='utf-8-sig'))
        except Exception as exc:
            print(f'warning: UDT {f.name}: {exc}')
    builder = Builder(udts, args.max_array_elements)
    db_numbers, sizes, skipped = {}, {}, {}
    for f in sorted(exp.glob('DB_*.xml')):
        alias = f.stem[len('DB_'):]
        try:
            text = f.read_text(encoding='utf-8-sig')
        except Exception as exc:
            skipped[alias] = str(exc)
            continue
        layout = re.search(r'<MemoryLayout[^>]*>([^<]+)</MemoryLayout>', text)
        number = re.search(r'<Number>(\d+)</Number>', text)
        if layout and 'standard' not in layout.group(1).lower():
            skipped[alias] = f'MemoryLayout={layout.group(1)} (optimized DBs are not S7-readable)'
            continue
        members = parse_members(text)
        byte, bit = builder.expand(members, alias + '.', alias, 0, 0)
        size = byte + (1 if bit else 0)
        db_numbers[alias] = int(number.group(1)) if number else 0
        sizes[alias] = max(size, 1)

    cfg = {}
    if args.keep and Path(args.keep).exists():
        cfg = json.loads(Path(args.keep).read_text(encoding='utf-8-sig'))
    for key, default in [('plc_ip', ''), ('rack', 0), ('slot', 1), ('allow_write', []),
                         ('allow_safety_write', False), ('require_reason', True)]:
        cfg.setdefault(key, default)
    cfg.update({'db_numbers': db_numbers, 'read_sizes': sizes,
                'variables': builder.vars, 'unsupported_dbs': skipped,
                'generated_at': datetime.datetime.now().isoformat(timespec='seconds'),
                'generator': 'generate_config.py', 'max_array_elements': args.max_array_elements})
    Path(args.output).write_text(json.dumps(cfg, indent=2), encoding='utf-8')
    print(json.dumps({'variables': len(builder.vars), 'dbs': len(db_numbers),
                      'udts': len(udts), 'skipped': skipped,
                      'warnings': builder.warnings[:20]}, indent=2))


if __name__ == '__main__':
    main()

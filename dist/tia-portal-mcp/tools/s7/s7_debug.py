"""Live PLC debugging over S7comm (snap7).

Connection details and variable offsets live in s7_config.json next to this file.
The config can be generated from the TIA project with the MCP tool
`tia_portal_s7_config`. Override the IP with --ip, S7_PLC_IP or `setip`.

No PLCSIM API, no TIA GUI and no screenshots: this talks to the PLC itself.

Examples (from the workspace root):
  python tools\\s7_debug.py read
  python tools\\s7_debug.py watch --interval 0.5 --count 20
  python tools\\s7_debug.py watch --delta --interval 0.5 --count 20
  python tools\\s7_debug.py snapshot
  python tools\\s7_debug.py write RawSetpoint 800
  python tools\\s7_debug.py write DB_AdvancedInput.RawSetpoint 800
  python tools\\s7_debug.py pulse Ack 0.5
  python tools\\s7_debug.py reset
  python tools\\s7_debug.py diag
  python tools\\s7_debug.py dump --group DB_AdvancedInput
"""
import argparse
import json
import os
import re
import struct
import sys
import time
from datetime import datetime
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE / 'py'))
sys.path.insert(0, str(HERE))
import snap7  # noqa: E402

CONFIG_PATH = HERE / 's7_config.json'
SNAPSHOT_PATH = HERE / 's7_snapshot.json'
RESTORE_PATH = HERE / 's7_restore.json'

DEFAULT_CONFIG = {
    # Writes are DENIED by default. Add exact variable names (full or short) to
    # allow_write before any real write. Dry runs need no allowlist.
    'allow_write': [],
    'allow_safety_write': False,
    'require_reason': True,
    'plc_ip': '',
    'rack': 0,
    'slot': 1,
    'db_numbers': {'DB_AdvancedInput': 3, 'DB_SafetyStandard': 4},
    'read_sizes': {'DB_AdvancedInput': 36, 'DB_SafetyStandard': 1},
    'variables': {
        'DB_AdvancedInput.Enable':        {'db': 'DB_AdvancedInput', 'byte': 0,  'bit': 0, 'type': 'bool'},
        'DB_AdvancedInput.RawSetpoint':   {'db': 'DB_AdvancedInput', 'byte': 2,  'bit': 0, 'type': 'real'},
        'DB_AdvancedInput.MinLimit':      {'db': 'DB_AdvancedInput', 'byte': 6,  'bit': 0, 'type': 'real'},
        'DB_AdvancedInput.MaxLimit':      {'db': 'DB_AdvancedInput', 'byte': 10, 'bit': 0, 'type': 'real'},
        'DB_AdvancedInput.MaxRate':       {'db': 'DB_AdvancedInput', 'byte': 14, 'bit': 0, 'type': 'real'},
        'DB_AdvancedInput.Ack':           {'db': 'DB_AdvancedInput', 'byte': 18, 'bit': 0, 'type': 'bool'},
        'DB_AdvancedInput.ValidSetpoint': {'db': 'DB_AdvancedInput', 'byte': 20, 'bit': 0, 'type': 'real'},
        'DB_AdvancedInput.Fault':         {'db': 'DB_AdvancedInput', 'byte': 24, 'bit': 0, 'type': 'bool'},
        'DB_AdvancedInput.FaultCode':     {'db': 'DB_AdvancedInput', 'byte': 26, 'bit': 0, 'type': 'int'},
        'DB_AdvancedInput.SafeStop':      {'db': 'DB_AdvancedInput', 'byte': 28, 'bit': 0, 'type': 'bool'},
        'DB_AdvancedInput.Ready':         {'db': 'DB_AdvancedInput', 'byte': 28, 'bit': 1, 'type': 'bool'},
        'DB_AdvancedInput.LastRaw':       {'db': 'DB_AdvancedInput', 'byte': 30, 'bit': 0, 'type': 'real'},
        'DB_AdvancedInput.FaultLatched':  {'db': 'DB_AdvancedInput', 'byte': 34, 'bit': 0, 'type': 'bool'},
        'DB_SafetyStandard.MotorEnable':  {'db': 'DB_SafetyStandard', 'byte': 0, 'bit': 0, 'type': 'bool'},
        'DB_SafetyStandard.SafetyStop':   {'db': 'DB_SafetyStandard', 'byte': 0, 'bit': 1, 'type': 'bool'},
        'DB_SafetyStandard.AdvFault':     {'db': 'DB_SafetyStandard', 'byte': 0, 'bit': 2, 'type': 'bool'},
        'DB_SafetyStandard.AdvSafeStop':  {'db': 'DB_SafetyStandard', 'byte': 0, 'bit': 3, 'type': 'bool'},
        'DB_SafetyStandard.AdvReady':     {'db': 'DB_SafetyStandard', 'byte': 0, 'bit': 4, 'type': 'bool'},
        'DB_SafetyStandard.StopLatched':  {'db': 'DB_SafetyStandard', 'byte': 0, 'bit': 5, 'type': 'bool'},
    },
    'unsupported_dbs': {},
}

TYPE_SIZE = {'bool': 1, 'byte': 1, 'char': 1, 'word': 2, 'int': 2,
             'dint': 4, 'dword': 4, 'real': 4, 'lreal': 8, 'time': 4,
             'date': 2, 'timer': 2, 'counter': 2}


def load_config():
    if CONFIG_PATH.exists():
        cfg = json.loads(CONFIG_PATH.read_text(encoding='utf-8-sig'))
        for key, value in DEFAULT_CONFIG.items():
            cfg.setdefault(key, value)
        return cfg
    CONFIG_PATH.write_text(json.dumps(DEFAULT_CONFIG, indent=2), encoding='utf-8')
    return dict(DEFAULT_CONFIG)


def save_config(cfg):
    CONFIG_PATH.write_text(json.dumps(cfg, indent=2), encoding='utf-8')


def resolve_name(cfg, name):
    if name in cfg['variables']:
        return name
    matches = [k for k in cfg['variables'] if k.split('.')[-1] == name]
    if len(matches) == 1:
        return matches[0]
    if not matches:
        raise SystemExit(f'unknown variable {name}; {len(cfg["variables"])} variables in config')
    raise SystemExit(f'ambiguous variable {name}: ' + ', '.join(matches))


def check_write_allowed(cfg, key, reason='', allow_safety=False):
    """Deny-by-default write guard. Call before any real db_write."""
    if cfg.get('require_reason') and not reason:
        raise SystemExit('REFUSED: a reason is required for real writes (pass --reason)')
    if (re.search(r'(?i)(safety|f_|fob|rtg1|emergency|estop)', key)
            and not (allow_safety or cfg.get('allow_safety_write'))):
        raise SystemExit('REFUSED: safety-related variable; pass --allow-safety (or set '
                         'allow_safety_write=true in config) and supply a reason before writing ' + key)
    allowed = cfg.get('allow_write') or []
    short = key.split('.')[-1]
    if key not in allowed and short not in allowed:
        raise SystemExit('REFUSED: ' + key + ' is not in allow_write; add the exact name to s7_config.json. '
                         'Dry runs are always allowed.')


def ensure_restore_snapshot(cfg, client):
    """Record current values once, before the first real write of a session."""
    if RESTORE_PATH.exists():
        return
    vals = read_all(client, cfg)
    RESTORE_PATH.write_text(json.dumps({
        'timestamp': time.strftime('%Y-%m-%dT%H:%M:%S'),
        'ip': cfg.get('plc_ip', ''), 'values': vals,
        'note': 'auto-created before the first real S7 write; use operation=restore'
    }, indent=2), encoding='utf-8')


def connect(cfg, cli_ip=None, attempts=3):
    ip = cli_ip or os.environ.get('S7_PLC_IP') or cfg['plc_ip']
    client = snap7.client.Client()
    last = None
    for i in range(attempts):
        try:
            client.connect(ip, int(cfg['rack']), int(cfg['slot']))
            if client.get_connected():
                return client, ip
        except Exception as exc:
            last = exc
        if i + 1 < attempts:
            time.sleep(1)
    if not ip:
        raise RuntimeError('No PLC IP configured. Run setip <ip> or tia_portal_s7_config.')
    raise RuntimeError(f'cannot connect to {ip}:102 after {attempts} attempts: {last}')


def read_db_chunked(client, db, size):
    data = bytearray()
    for off in range(0, size, 200):        # S7 read requests are limited to 200 bytes
        data.extend(client.db_read(int(db), off, min(200, size - off)))
    return bytes(data)


def group_sizes(cfg):
    sizes = dict(cfg.get('read_sizes', {}))
    for spec in cfg['variables'].values():
        group = spec['db']
        need = int(spec['byte']) + TYPE_SIZE.get(str(spec['type']).lower(), 1)
        sizes[group] = max(int(sizes.get(group, 0)), need)
    return sizes


def read_all(client, cfg, names=None):
    wanted = {resolve_name(cfg, n) for n in names} if names else None
    vals = {}
    sizes = group_sizes(cfg)
    for group, db in cfg['db_numbers'].items():
        if wanted and not any(k in wanted and cfg['variables'][k]['db'] == group for k in wanted):
            continue
        data = read_db_chunked(client, db, int(sizes.get(group, 1)))
        for key, spec in cfg['variables'].items():
            if spec['db'] != group or (wanted and key not in wanted):
                continue
            b, bit, kind = int(spec['byte']), int(spec['bit']), str(spec['type']).lower()
            if b >= len(data):
                continue
            if kind == 'bool':
                vals[key] = bool(data[b] & (1 << bit))
            elif kind == 'real' and b + 4 <= len(data):
                vals[key] = round(struct.unpack_from('>f', data, b)[0], 3)
            elif kind in ('int', 'word') and b + 2 <= len(data):
                vals[key] = struct.unpack_from('>h', data, b)[0]
            elif kind in ('dint', 'dword') and b + 4 <= len(data):
                vals[key] = struct.unpack_from('>i', data, b)[0]
            elif kind == 'byte':
                vals[key] = int(data[b])
            elif kind == 'char':
                vals[key] = chr(data[b])
            elif kind == 'lreal' and b + 8 <= len(data):
                vals[key] = round(struct.unpack_from('>d', data, b)[0], 4)
            elif kind == 'string' and b + 2 <= len(data):
                n = int(data[b + 1])
                vals[key] = data[b + 2:b + 2 + n].decode('ascii', 'replace')
    return vals


def show(tag, vals, cfg, only=None, force=False):
    if not vals and not force:
        return
    print(f'--- {tag} ---')
    by_group = {}
    for key, value in vals.items():
        if only and key not in only:
            continue
        by_group.setdefault(cfg['variables'][key]['db'], []).append(f'{key.split(".")[-1]}={value}')
    for group, items in by_group.items():
        print(f'  {group}: ' + ', '.join(items))


def _emit(tag, vals, cfg, only=None, force=False):
    if getattr(args_global, 'json', False):
        print(json.dumps(vals))
    else:
        show(tag, vals, cfg, only, force=force)


def cmd_read(args, cfg, client):
    only = {resolve_name(cfg, n) for n in args.names} if args.names else None
    vals = read_all(client, cfg, only)
    _emit('snapshot', vals, cfg, only, force=True)
    return vals


def _load_snapshot(path):
    if not path.exists():
        return None
    doc = json.loads(path.read_text(encoding='utf-8'))
    return doc.get('values', {})


def _write_snapshot(path, vals, ip):
    path.write_text(json.dumps({'timestamp': datetime.now().isoformat(timespec='seconds'),
                                'ip': ip, 'values': vals}, indent=2), encoding='utf-8')


def cmd_snapshot(args, cfg, client):
    vals = read_all(client, cfg, args.names)
    path = Path(args.file) if args.file else SNAPSHOT_PATH
    _write_snapshot(path, vals, cfg.get('plc_ip', ''))
    if getattr(args_global, 'json', False):
        print(json.dumps({'file': str(path), 'values': vals}))
    else:
        show(f'snapshot saved to {path}', vals, cfg, force=True)
    return vals


def cmd_watch(args, cfg, client):
    only = {resolve_name(cfg, n) for n in args.names} if args.names else None
    base_path = Path(args.baseline) if args.baseline else SNAPSHOT_PATH
    baseline = _load_snapshot(base_path) if args.delta else None
    if args.delta and baseline is None:
        baseline = read_all(client, cfg, only)
        _write_snapshot(base_path, baseline, cfg.get('plc_ip', ''))
        show(f'baseline captured -> {base_path}', baseline, cfg, only, force=True)
    seen = set()
    for i in range(args.count):
        time.sleep(args.interval)
        cur = read_all(client, cfg, only)
        if args.delta:
            changed = {k: (baseline.get(k), v) for k, v in cur.items() if baseline.get(k) != v}
            seen.update(changed)
            print(f'  t+{(i + 1) * args.interval:6.1f}s  '
                  + (', '.join(f'{k.split(".")[-1]}: {a}->{b}' for k, (a, b) in changed.items()) or '-'))
        elif getattr(args_global, 'json', False):
            print(json.dumps({'t': round((i + 1) * args.interval, 2), 'values': cur}))
        else:
            show(f't+{(i + 1) * args.interval:.1f}s', cur, cfg, only)
    if args.delta:
        print(f'--- cumulative changes vs baseline ({len(seen)}) ---')
        for key in sorted(seen):
            print(f'  {key}: {baseline.get(key)} -> {read_all(client, cfg, [key]).get(key)}')


def _write_one(args, cfg, client, key, value):
    """Single guarded write. Emits a machine-readable WRITE line for the audit journal."""
    dry = bool(getattr(args, 'dry_run', False))
    reason = getattr(args, 'reason', '') or ''
    spec = cfg['variables'][key]
    db = int(cfg['db_numbers'][spec['db']])
    kind = str(spec['type']).lower()
    before = read_all(client, cfg, [key]).get(key)
    if kind == 'bool':
        val = str(value).lower() in ('1', 'true', 'yes', 'on')
        data = bytearray(client.db_read(db, int(spec['byte']), 1))
        if val:
            data[0] |= 1 << int(spec['bit'])
        else:
            data[0] &= ~(1 << int(spec['bit']))
        payload = bytes(data)
    elif kind == 'real':
        payload = struct.pack('>f', float(value))
    elif kind == 'int':
        payload = struct.pack('>h', int(value))
    elif kind == 'dint':
        payload = struct.pack('>i', int(value))
    elif kind == 'byte':
        payload = bytes([int(value) & 0xFF])
    elif kind == 'lreal':
        payload = struct.pack('>d', float(value))
    elif kind == 'string':
        size = int(spec.get('size', 254))
        raw = str(value).encode('ascii', 'replace')[:size]
        payload = bytes([size, len(raw)]) + raw + bytes(size - len(raw))
    else:
        raise SystemExit(f'cannot write type {spec["type"]} for {key}')
    if dry:
        print(f'WRITE {key} dryRun=True old={before} proposed={value} reason={reason!r}')
        return
    if not getattr(args, 'restore', False):
        check_write_allowed(cfg, key, reason, bool(getattr(args, 'allow_safety', False)))
    ensure_restore_snapshot(cfg, client)
    client.db_write(db, int(spec['byte']), payload)
    after = read_all(client, cfg, [key]).get(key)
    print(f'WRITE {key} dryRun=False old={before} new={after} reason={reason!r}')


def cmd_write(args, cfg, client):
    key = resolve_name(cfg, args.name)
    _write_one(args, cfg, client, key, args.value)


def cmd_pulse(args, cfg, client):
    key = resolve_name(cfg, args.name)
    if cfg['variables'][key]['type'] != 'bool':
        raise SystemExit('pulse only works on a bool variable')
    _write_one(argparse.Namespace(name=key, value='true', dry_run=getattr(args, 'dry_run', False),
                                 reason=getattr(args, 'reason', ''), allow_safety=getattr(args, 'allow_safety', False)),
               cfg, client, key, 'true')
    time.sleep(args.seconds)
    _write_one(argparse.Namespace(name=key, value='false', dry_run=getattr(args, 'dry_run', False),
                                 reason=getattr(args, 'reason', ''), allow_safety=getattr(args, 'allow_safety', False)),
               cfg, client, key, 'false')


def cmd_reset(args, cfg, client):
    show('before reset', read_all(client, cfg), cfg, force=True)
    common = dict(dry_run=args.dry_run, reason=args.reason, allow_safety=getattr(args, 'allow_safety', False))
    cmd_pulse(argparse.Namespace(name='Ack', seconds=0.5, **common), cfg, client)
    cmd_write(argparse.Namespace(name='MotorEnable', value='true', **common), cfg, client)
    time.sleep(1)
    show('after reset', read_all(client, cfg), cfg, force=True)


def cmd_restore(args, cfg, client):
    path = Path(args.file) if args.file else RESTORE_PATH
    if not path.exists():
        raise SystemExit(f'no restore file at {path}; a real write creates one automatically')
    doc = json.loads(path.read_text(encoding='utf-8-sig'))
    vals = doc.get('values', {})
    restore_args = argparse.Namespace(dry_run=args.dry_run, reason=args.reason,
                                      allow_safety=True, restore=True)
    for key, value in vals.items():
        if key not in cfg['variables']:
            continue
        _write_one(restore_args, cfg, client, key, value)


def cmd_diag(args, cfg, client):
    print('connected:', client.get_connected())
    print('cpu state:', client.get_cpu_state())
    info = client.get_cpu_info()
    for key in ('ModuleTypeName', 'SerialNumber', 'ASName'):
        if hasattr(info, key):
            print(f'  {key}: {getattr(info, key)!r}')
    print('configured IP:', cfg['plc_ip'])
    print(f'watched variables: {len(cfg["variables"])} in {len(cfg["db_numbers"])} DBs')
    for group, db in cfg['db_numbers'].items():
        size = group_sizes(cfg).get(group, 1)
        try:
            data = read_db_chunked(client, db, int(size))
            print(f'  {group} (DB{db}) readable: {len(data)} bytes  {data[:32].hex()}')
        except Exception as exc:
            print(f'  {group} (DB{db}): {exc}')
    for db, reason in (cfg.get('unsupported_dbs') or {}).items():
        print(f'  skipped {db}: {reason}')


def cmd_dump(args, cfg, client):
    group = args.group
    db = int(args.db) if args.db else int(cfg['db_numbers'].get(group, group))
    size = args.size or int(group_sizes(cfg).get(group, 64))
    data = read_db_chunked(client, db, size)
    print(f'DB{db} ({len(data)} bytes): ' + ' '.join(f'{b:02x}' for b in data))
    for off in range(0, len(data) - 3, 2):
        v = struct.unpack_from('>f', data, off)[0]
        if 0 < abs(v) < 100000:
            print(f'  float at even offset {off:2d}: {v:10.3f}')


def paged_names(cfg, args):
    keys = list(cfg['variables'].keys())
    total = len(keys)
    if getattr(args, 'filter', ''):
        needle = args.filter.lower()
        keys = [k for k in keys if needle in k.lower()]
    filtered = len(keys)
    offset = max(0, int(getattr(args, 'offset', 0) or 0))
    keys = keys[offset:]
    limit = int(getattr(args, 'limit', 0) or 0)
    truncated = bool(limit and len(keys) > limit)
    if limit:
        keys = keys[:limit]
    return keys, {'total': total, 'filtered': filtered, 'offset': offset,
                  'limit': limit, 'returned': len(keys), 'truncated': truncated}


def cmd_config(args, cfg, client):
    if args.filter or args.limit or args.offset:
        keys, meta = paged_names(cfg, args)
        subset = {k: cfg['variables'][k] for k in keys}
        out = {k: v for k, v in cfg.items() if k != 'variables'}
        out.update({'variables': subset, 'page': meta})
        print(json.dumps(out, indent=2))
    else:
        print(json.dumps(cfg, indent=2))


def main():
    cfg = load_config()
    ap = argparse.ArgumentParser(description='Live S7 PLC debugger')
    ap.add_argument('--ip', help='override PLC IP from config/env')
    ap.add_argument('--dry-run', action='store_true', help='write/pulse/reset/restore: show old and proposed values without writing')
    ap.add_argument('--reason', default='', help='required for real writes; stored in the audit journal')
    ap.add_argument('--allow-safety', action='store_true', help='explicit opt-in for safety-related variables (also needs allow_write)')
    ap.add_argument('--filter', default='', help='only variables whose full name contains this text')
    ap.add_argument('--limit', type=int, default=0, help='maximum number of variables to return (0 = all)')
    ap.add_argument('--offset', type=int, default=0, help='skip this many variables after filtering')
    ap.add_argument('--json', action='store_true', help='machine-readable JSON for read/watch/snapshot')
    sub = ap.add_subparsers(dest='command', required=True)

    p = sub.add_parser('config', help='show configuration')
    p.set_defaults(func=cmd_config)

    p = sub.add_parser('setip', help='persist a new PLC IP in s7_config.json')
    p.add_argument('ip')
    def setip(a, c, cl):
        c['plc_ip'] = a.ip
        save_config(c)
        print(f'saved plc_ip={a.ip} in {CONFIG_PATH.name}')
    p.set_defaults(func=setip)

    p = sub.add_parser('read', help='read variables once')
    p.add_argument('names', nargs='*')
    p.set_defaults(func=cmd_read)

    p = sub.add_parser('watch', help='continuously read and report changes')
    p.add_argument('--interval', type=float, default=1.0)
    p.add_argument('--count', type=int, default=10)
    p.add_argument('--delta', action='store_true', help='report only changes vs a baseline snapshot')
    p.add_argument('--baseline', help='baseline snapshot file (default s7_snapshot.json)')
    p.add_argument('names', nargs='*')
    p.set_defaults(func=cmd_watch)

    p = sub.add_parser('snapshot', help='save all current values to a JSON baseline')
    p.add_argument('--file', help='output file (default s7_snapshot.json)')
    p.add_argument('names', nargs='*')
    p.set_defaults(func=cmd_snapshot)

    p = sub.add_parser('write', help='write a variable')
    p.add_argument('name')
    p.add_argument('value')
    p.set_defaults(func=cmd_write)

    p = sub.add_parser('pulse', help='set a bool true, then false')
    p.add_argument('name')
    p.add_argument('seconds', nargs='?', type=float, default=0.5)
    p.set_defaults(func=cmd_pulse)

    p = sub.add_parser('reset', help='acknowledge fault and re-enable motor')
    p.set_defaults(func=cmd_reset)

    p = sub.add_parser('restore', help='restore values from the auto-created pre-write snapshot')
    p.add_argument('--file', help='restore file (default s7_restore.json)')
    p.set_defaults(func=cmd_restore)

    p = sub.add_parser('diag', help='CPU identity, state and DB readability')
    p.set_defaults(func=cmd_diag)

    p = sub.add_parser('dump', help='hex dump a DB and find floats')
    p.add_argument('--group', default='DB_AdvancedInput')
    p.add_argument('--db', type=int)
    p.add_argument('--size', type=int)
    p.set_defaults(func=cmd_dump)

    args = ap.parse_args()
    global args_global
    args_global = args
    page_meta = None
    if args.command in ('config', 'setip'):
        return args.func(args, cfg, None)
    if args.filter or args.limit or args.offset:
        args.names, page_meta = paged_names(cfg, args)
    try:
        client, used_ip = connect(cfg, args.ip)
    except Exception as exc:
        raise SystemExit(f'Cannot connect to PLC at {args.ip or cfg.get("plc_ip", "<unset>")}:102 - {exc}')
    if not getattr(args_global, 'json', False):
        print(f'connected to {used_ip}:102')
    if page_meta:
        print('--- page: ' + json.dumps(page_meta) + ' ---')
        if not args.names:
            print('--- no variables matched the filter ---')
            return
    try:
        return args.func(args, cfg, client)
    finally:
        client.disconnect()


if __name__ == '__main__':
    main()

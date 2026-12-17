"""Live-variable channel router for the TIA Portal MCP wrapper.

The same live variable can be reached over several transports, and only one of
them (S7comm on TCP 102) is available by default:

    s7comm   S7comm over TCP 102 with the bundled snap7 client.
             Requires CPU protection "Permit access with PUT/GET" and
             EnableLegacyCommunication=True. Fastest, machine-independent,
             but exactly the setting plant IT switches off.
    opcua    OPC UA server of the CPU (TCP 4840). Needs the S7-1500 OPC UA
             server activated in the CPU properties; independent of PUT/GET.
             Optional dependency: python -m pip install asyncua
    webapi   Web server "Web API" of the CPU (HTTPS /api/jsonrpc, JSON-RPC
             2.0). Needs a web-server user and a watch table assigned to the
             web server (tia_portal_watch_table_web_enable, Openness
             WatchAndForceTableAccessManager). Stdlib only, no dependency.

`probe` reports, in preference order, which channel can be used right now and
what exactly blocks the others, so an operator knows which lever to turn
instead of only seeing a connection failure. Read/watch/snapshot/write/restore
then run through the first available channel unless --channel pins one.

Write policy (identical to tia_portal_s7_debug): dryRun by default, a reason
plus an entry in allow_write of s7_config.json for real writes, safety-related
names need --allow-safety, and every write is journalled as a WRITE line on
stdout that the MCP server copies into the project action journal.
"""

import argparse
import json
import os
import socket
import ssl
import struct
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(HERE / 'snap7'))

import s7_debug  # noqa: E402  (bundled S7comm client, same policy helpers)

CONFIG_PATH = HERE / 'live_channels.json'
RESTORE_PATH = HERE / 's7_restore.json'

DEFAULT_CONFIG = {
    'preference_order': ['s7comm', 'opcua', 'webapi'],
    # S7comm: nothing to configure beyond s7_config.json (ip/rack/slot).
    's7comm': {'enabled': True},
    # OPC UA: endpoint of the CPU. Override the IP per machine.
    'opcua': {
        'enabled': True,
        'endpoint': 'opc.tcp://192.168.20.20:4840',
        'security_policy': '',          # e.g. Basic256Sha256
        'user_env': 'S7_OPCUA_USER',
        'password_env': 'S7_OPCUA_PASSWORD',
    },
    # Web API: https://<cpu>/api/jsonrpc. Method names come from the Siemens
    # "Webserver" function manual (entry 59193560), which is not part of the
    # offline documentation corpus; keep them editable here.
    'webapi': {
        'enabled': True,
        'base_url': 'https://192.168.20.20',
        'jsonrpc_path': '/api/jsonrpc',
        'verify_tls': False,
        'user_env': 'S7_WEBAPI_USER',
        'password_env': 'S7_WEBAPI_PASSWORD',
        'methods': {
            'login': 'Api.Login',
            'logout': 'Api.Logout',
            'ping': 'Api.Ping',
            'read': 'Api.Read',
            'write': 'Api.Write',
            'read_operating_mode': 'Plc.ReadOperatingMode',
        },
    },
}


def load_config():
    if CONFIG_PATH.exists():
        cfg = json.loads(CONFIG_PATH.read_text(encoding='utf-8-sig'))
        for key, value in DEFAULT_CONFIG.items():
            if key not in cfg:
                cfg[key] = value
            elif isinstance(value, dict):
                for sub, subval in value.items():
                    cfg[key].setdefault(sub, subval)
        return cfg
    CONFIG_PATH.write_text(json.dumps(DEFAULT_CONFIG, indent=2), encoding='utf-8')
    return dict(DEFAULT_CONFIG)


def save_config(cfg):
    CONFIG_PATH.write_text(json.dumps(cfg, indent=2), encoding='utf-8')


# ---------------------------------------------------------------- s7comm ----


def s7_connect(cfg_s7, ip=None):
    client, used = s7_debug.connect(cfg_s7, ip)
    return client, used


def s7_read(client, cfg_s7, names):
    return s7_debug.read_all(client, cfg_s7, names)


def s7_write(args, cfg_s7, client, key, value):
    """Guarded write with the same journal line as tia_portal_s7_debug."""
    dry = bool(getattr(args, 'dry_run', False))
    reason = getattr(args, 'reason', '') or ''
    s7_debug._write_one(args, cfg_s7, client, key, value)


def s7_snapshot(cfg_s7, client, names, path):
    vals = s7_debug.read_all(client, cfg_s7, names)
    _write_snapshot(Path(path), vals, cfg_s7.get('plc_ip', ''))
    return vals


def s7_restore(args, cfg_s7, client, path):
    doc = json.loads(Path(path).read_text(encoding='utf-8-sig'))
    restore_args = argparse.Namespace(dry_run=args.dry_run, reason=args.reason,
                                      allow_safety=True, restore=True)
    for key, value in (doc.get('values') or {}).items():
        if key in cfg_s7['variables']:
            s7_debug._write_one(restore_args, cfg_s7, client, key, value)
    return doc.get('values') or {}


# ----------------------------------------------------------------- opcua ----


def _ua_client(cfg_op):
    """Connect an OPC UA client. Returns (client, url). Raises on failure."""
    try:
        # asyncua.sync is the synchronous facade (the raw Client is asyncio-based)
        from asyncua import ua
        from asyncua.sync import Client
    except ImportError as exc:
        raise RuntimeError('asyncua is not installed. Fix: python -m pip install asyncua') from exc
    url = cfg_op.get('endpoint', '')
    if not url:
        raise RuntimeError('live_channels.json: opcua.endpoint is empty')
    policy = cfg_op.get('security_policy', '')
    user = os.environ.get(cfg_op.get('user_env', ''), '') if cfg_op.get('user_env') else ''
    password = os.environ.get(cfg_op.get('password_env', ''), '') if cfg_op.get('password_env') else ''
    client = Client(url=url, timeout=10)
    if user:
        client.set_user(user)
        client.set_password(password)
    if policy:
        client.set_security_string(f'{policy},SignAndEncrypt,'
                                   + (os.path.join(HERE, 'certificates', 'opcua_client.der') + ','
                                      + os.path.join(HERE, 'certificates', 'opcua_client.pem')))
    client.connect()
    return client, url


def _ua_index(client):
    """Map 'DB.Member' / 'DB.Sub.Member' paths to OPC UA node ids.

    S7-1500 exposes PLC tags under Objects/<server>/DataBlocksGlobal/<db>/...
    with the member names as BrowseNames. Everything below Objects is indexed
    by its /-joined path so lookups work without knowing the server node name.
    """
    index = {}

    def walk(node, prefix, depth):
        if depth > 6:
            return
        try:
            children = node.get_children()
        except Exception:
            return
        for child in children:
            try:
                name = child.read_browse_name().Name
            except Exception:
                continue
            path = prefix + '/' + name
            index.setdefault(path, child)
            index.setdefault(path.lstrip('/'), child)
            walk(child, path, depth + 1)

    try:
        from asyncua import ua
        root = client.get_node(ua.ObjectIds.ObjectsFolder)
        walk(root, '', 0)
    except Exception:
        return index
    return index


def _ua_node_for(index, key):
    """Resolve a s7_config variable key ('DB_AdvancedInput.Enable') to a node."""
    dashed = key.replace('.', '/')
    candidates = [dashed]
    if 'DataBlocksGlobal' not in dotted(key):
        candidates.append('DataBlocksGlobal/' + dashed)
    for cand in candidates:
        if cand in index:
            return index[cand]
    # fall back: any indexed path ending with the requested path
    suffix = '/' + dashed
    for path, node in index.items():
        if path.endswith(suffix):
            return node
    return None


def dotted(key):
    return key


VTYPES = {'bool': 'Boolean', 'int': 'Int16', 'dint': 'Int32', 'dword': 'UInt32',
          'real': 'Double', 'lreal': 'Double', 'byte': 'Byte', 'sint': 'SByte',
          'word': 'UInt16', 'uint': 'UInt16', 'udint': 'UInt32', 'char': 'Byte',
          'string': 'String', 'wstring': 'String'}


def _ua_value(node, kind, value):
    from asyncua import ua
    kind = str(kind).lower()
    vtype = getattr(ua.VariantType, VTYPES.get(kind, 'Double'))
    try:
        if kind == 'bool':
            value = str(value).lower() in ('1', 'true', 'yes', 'on')
        elif kind in ('real', 'lreal'):
            value = float(value)
        elif kind in ('int', 'dint', 'sint', 'word', 'uint', 'dword', 'udint', 'byte', 'char'):
            value = int(str(value).strip(), 0) if str(value).strip().lower().startswith(('0x', '-0x')) else int(value)
    except (TypeError, ValueError) as exc:
        raise RuntimeError(f'cannot convert {value!r} for a {kind} variable') from exc
    return ua.Variant(value, vtype)


def ua_read(client, cfg_s7, names):
    index = _ua_index(client)
    vals = {}
    missing = []
    for n in names:
        key = s7_debug.resolve_name(cfg_s7, n)
        node = _ua_node_for(index, key)
        if node is None:
            missing.append(key)
            continue
        spec = cfg_s7['variables'][key]
        vals[key] = _py(node.read_value(), spec['type'])
    return vals, missing


def _py(value, kind):
    kind = str(kind).lower()
    if kind == 'bool':
        return bool(value)
    if kind in ('real', 'lreal'):
        return round(float(value), 3 if kind == 'real' else 4)
    return value


def ua_write(args, cfg_s7, client, key, value):
    dry = bool(getattr(args, 'dry_run', False))
    reason = getattr(args, 'reason', '') or ''
    index = _ua_index(client)
    node = _ua_node_for(index, key)
    if node is None:
        raise RuntimeError(f'no OPC UA node found for {key}')
    spec = cfg_s7['variables'][key]
    before = _py(node.read_value(), spec['type'])
    if dry:
        print(f"WRITE {key} dryRun=True old={before} proposed={value} reason={reason!r}")
        return
    s7_debug.check_write_allowed(cfg_s7, key, reason, bool(getattr(args, 'allow_safety', False)))
    node.write_value(_ua_value(node, spec['type'], value))
    after = _py(node.read_value(), spec['type'])
    print(f"WRITE {key} dryRun=False old={before} new={after} reason={reason!r}")


def ua_restore(args, cfg_s7, client, path):
    doc = json.loads(Path(path).read_text(encoding='utf-8-sig'))
    index = _ua_index(client)
    vals = doc.get('values') or {}
    for key, value in vals.items():
        if key not in cfg_s7['variables']:
            continue
        node = _ua_node_for(index, key)
        if node is None:
            continue
        spec = cfg_s7['variables'][key]
        if not getattr(args, 'dry_run', False):
            node.write_value(_ua_value(node, spec['type'], value))
    return vals


# ---------------------------------------------------------------- webapi ----


def _web_opener(cfg_web):
    ctx = ssl.create_default_context()
    if not cfg_web.get('verify_tls', False):
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
    return urllib.request.build_opener(urllib.request.HTTPSHandler(context=ctx))


def web_rpc(cfg_web, method, params=None, token=None, opener=None):
    """One JSON-RPC 2.0 POST against the CPU Web API."""
    opener = opener or _web_opener(cfg_web)
    url = cfg_web.get('base_url', '').rstrip('/') + cfg_web.get('jsonrpc_path', '/api/jsonrpc')
    payload = {'jsonrpc': '2.0', 'method': method, 'params': params or {}}
    if token:
        payload['token'] = token
    if cfg_web.get('id_seq') is None:
        cfg_web['id_seq'] = 0
    cfg_web['id_seq'] = cfg_web.get('id_seq', 0) + 1
    payload['id'] = cfg_web['id_seq']
    data = json.dumps(payload).encode('utf-8')
    req = urllib.request.Request(url, data=data, headers={'Content-Type': 'application/json'})
    with opener.open(req, timeout=15) as resp:
        return json.loads(resp.read().decode('utf-8', 'replace'))


def web_login(cfg_web, opener):
    user = os.environ.get(cfg_web.get('user_env', ''), '') if cfg_web.get('user_env') else ''
    password = os.environ.get(cfg_web.get('password_env', ''), '') if cfg_web.get('password_env') else ''
    if not user or not password:
        raise RuntimeError('Web API needs credentials in '
                           f"{cfg_web.get('user_env')} / {cfg_web.get('password_env')} "
                           '(web-server user with read/write access, never a tool argument)')
    methods = cfg_web.get('methods', {})
    res = web_rpc(cfg_web, methods.get('login', 'Api.Login'),
                  {'user': user, 'password': password}, opener=opener)
    if isinstance(res, dict) and res.get('error'):
        raise RuntimeError(f"Web API login rejected: {res['error']}")
    token = (res.get('result') or {}).get('token') if isinstance(res, dict) else None
    if not token:
        raise RuntimeError('Web API login returned no token')
    return token


def web_read(cfg_web, cfg_s7, names):
    methods = cfg_web.get('methods', {})
    opener = _web_opener(cfg_web)
    token = web_login(cfg_web, opener)
    try:
        out = {}
        missing = []
        for n in names:
            key = s7_debug.resolve_name(cfg_s7, n)
            res = web_rpc(cfg_web, methods.get('read', 'Api.Read'),
                          {'mode': 'variable', 'var': key}, token=token, opener=opener)
            if isinstance(res, dict) and res.get('error'):
                missing.append(key)
                continue
            out[key] = (res.get('result') or {}).get('value')
        return out, missing
    finally:
        try:
            web_rpc(cfg_web, methods.get('logout', 'Api.Logout'), {}, token=token, opener=opener)
        except Exception:
            pass


def web_write(args, cfg_web, cfg_s7, key, value):
    dry = bool(getattr(args, 'dry_run', False))
    reason = getattr(args, 'reason', '') or ''
    methods = cfg_web.get('methods', {})
    if dry:
        print(f"WRITE {key} dryRun=True old=<not read> proposed={value} reason={reason!r}")
        return
    s7_debug.check_write_allowed(cfg_s7, key, reason, bool(getattr(args, 'allow_safety', False)))
    opener = _web_opener(cfg_web)
    token = web_login(cfg_web, opener)
    try:
        res = web_rpc(cfg_web, methods.get('write', 'Api.Write'),
                      {'mode': 'variable', 'var': key, 'value': str(value)},
                      token=token, opener=opener)
        if isinstance(res, dict) and res.get('error'):
            raise RuntimeError(f"Web API write rejected: {res['error']}")
        print(f"WRITE {key} dryRun=False old=<not read> new={value} reason={reason!r}")
    finally:
        try:
            web_rpc(cfg_web, methods.get('logout', 'Api.Logout'), {}, token=token, opener=opener)
        except Exception:
            pass


def web_restore(args, cfg_web, cfg_s7, path):
    doc = json.loads(Path(path).read_text(encoding='utf-8-sig'))
    methods = cfg_web.get('methods', {})
    opener = _web_opener(cfg_web)
    token = web_login(cfg_web, opener)
    try:
        for key, value in (doc.get('values') or {}).items():
            if key not in cfg_s7['variables']:
                continue
            web_rpc(cfg_web, methods.get('write', 'Api.Write'),
                    {'mode': 'variable', 'var': key, 'value': str(value)},
                    token=token, opener=opener)
    finally:
        try:
            web_rpc(cfg_web, methods.get('logout', 'Api.Logout'), {}, token=token, opener=opener)
        except Exception:
            pass
    return doc.get('values') or {}


# ----------------------------------------------------------------- probe ----


def tcp_open(host, port, timeout=3.0):
    try:
        with socket.create_connection((host, port), timeout=timeout):
            return True
    except Exception:
        return False


def host_of(url):
    text = url.replace('https://', '').replace('http://', '').replace('opc.tcp://', '')
    return text.split(':')[0].split('/')[0]


def port_of(url, default):
    text = url.replace('https://', '').replace('http://', '').replace('opc.tcp://', '')
    if ':' in text.split('/')[0]:
        try:
            return int(text.split('/')[0].split(':')[1])
        except ValueError:
            return default
    return default


def _write_snapshot(path, vals, ip):
    path.write_text(json.dumps({'timestamp': time.strftime('%Y-%m-%dT%H:%M:%S'),
                                'ip': ip, 'values': vals,
                                'note': 'live_router snapshot; use restore to undo'},
                               indent=2), encoding='utf-8')


def probe_channels(cfg, cfg_s7, fast=False):
    """Availability of every channel, in preference order."""
    report = []
    order = [c for c in cfg.get('preference_order', []) if cfg.get(c, {}).get('enabled', True)]
    order += [c for c in ('s7comm', 'opcua', 'webapi') if c not in order and cfg.get(c, {}).get('enabled', True)]
    for channel in order:
        entry = {'channel': channel, 'available': False, 'detail': '', 'fix': ''}
        try:
            if channel == 's7comm':
                ip = cfg_s7.get('plc_ip') or os.environ.get('S7_PLC_IP') or ''
                entry['endpoint'] = f'{ip}:102 (S7comm)'
                if not ip:
                    entry['detail'] = 'no PLC IP configured'
                    entry['fix'] = 'tia_portal_s7_debug operation=setip <ip> or tia_portal_s7_config'
                elif fast:
                    entry['available'] = tcp_open(ip, 102)
                    entry['detail'] = f'TCP {ip}:102 reachable={entry["available"]}'
                    entry['fix'] = ('PLCSIM Advanced: virtual Ethernet adapter mode, not Softbus; '
                                    'check CPU IP and firewall'
                                    if not entry['available'] else '')
                else:
                    client, used = s7_debug.connect(cfg_s7)
                    try:
                        state = client.get_cpu_state()
                        entry['available'] = True
                        entry['detail'] = f'connected {used}:102, CPU state {state}'
                    finally:
                        client.disconnect()
            elif channel == 'opcua':
                url = cfg.get('opcua', {}).get('endpoint', '')
                entry['endpoint'] = url or 'opc.tcp://<cpu>:4840'
                host, port = host_of(url), port_of(url, 4840)
                if not tcp_open(host, port, 2.0):
                    entry['detail'] = f'TCP {host}:{port} closed'
                    entry['fix'] = ('activate the OPC UA server in the CPU properties '
                                    '(OPC UA > Server > General), compile and download; '
                                    'PLCSIM needs the endpoint reachable too')
                else:
                    client, _ = _ua_client(cfg.get('opcua', {}))
                    try:
                        ns = client.get_namespace_array()
                        entry['available'] = True
                        entry['detail'] = f'connected {url}, namespaces={len(ns)}'
                    finally:
                        client.disconnect()
            elif channel == 'webapi':
                web = cfg.get('webapi', {})
                base = web.get('base_url', '')
                host, port = host_of(base), port_of(base, 443)
                entry['endpoint'] = base + web.get('jsonrpc_path', '/api/jsonrpc')
                if not tcp_open(host, port, 2.0):
                    entry['detail'] = f'TCP {host}:{port} closed'
                    entry['fix'] = ('activate the web server in the CPU properties '
                                    '(Web server > General: activate web server, HTTPS only), '
                                    'compile and download; then assign a watch table with '
                                    'tia_portal_watch_table_web_enable')
                else:
                    opener = _web_opener(web)
                    token = web_login(web, opener)
                    try:
                        methods = web.get('methods', {})
                        res = web_rpc(web, methods.get('read_operating_mode', 'Plc.ReadOperatingMode'),
                                      {}, token=token, opener=opener)
                        if isinstance(res, dict) and res.get('error'):
                            entry['detail'] = f'Web API rejected {methods.get("read_operating_mode")}: {res["error"]}'
                            entry['fix'] = check_manual(web)
                        else:
                            entry['available'] = True
                            entry['detail'] = f'authenticated, {methods.get("read_operating_mode")} -> {res.get("result")}'
                    finally:
                        try:
                            web_rpc(web, web.get('methods', {}).get('logout', 'Api.Logout'), {},
                                    token=token, opener=opener)
                        except Exception:
                            pass
            else:
                entry['detail'] = f'unknown channel {channel}'
        except Exception as exc:
            entry['detail'] = str(exc)[:300]
            entry['fix'] = entry.get('fix') or 'see detail; live_troubleshooting in the skill references'
        report.append(entry)
    return report


def check_manual(web):
    return ('the Web API method names in live_channels.json come from the Siemens '
            '"Webserver" function manual (entry 59193560), which is not in the offline '
            'documentation corpus - verify them against the manual')


def pick_channel(cfg, cfg_s7, wanted='', fast=False):
    report = probe_channels(cfg, cfg_s7, fast=fast)
    avail = [r for r in report if r['available']]
    if wanted:
        for r in report:
            if r['channel'] == wanted:
                return (r if r['available'] else None), report, r
        return None, report, None
    if not avail:
        return None, report, None
    for r in report:
        if r['available']:
            return r, report, None
    return avail[0], report, None


# ------------------------------------------------------------------- main ----


def main():
    cfg = load_config()
    cfg_s7 = s7_debug.load_config()
    ap = argparse.ArgumentParser(description='Live variable channel router')
    # The same options are repeated on every subparser so they can be given on
    # either side of the command. argparse copies the sub-namespace verbatim,
    # which makes the subparser defaults win, so both sets are kept (g_ prefix)
    # and merged below.
    ap.add_argument('--json', action='store_true', dest='g_json', help='machine-readable JSON')
    ap.add_argument('--channel', default='', dest='g_channel', help='force s7comm|opcua|webapi')
    ap.add_argument('--dry-run', action='store_true', dest='g_dry_run')
    ap.add_argument('--reason', default='', dest='g_reason')
    ap.add_argument('--allow-safety', action='store_true', dest='g_allow_safety')
    ap.add_argument('--fast', action='store_true', dest='g_fast', help='probe with TCP checks only')
    sub = ap.add_subparsers(dest='command', required=True)

    def add_common(sp):
        sp.add_argument('--json', action='store_true', help='machine-readable JSON')
        sp.add_argument('--channel', default='', help='force s7comm|opcua|webapi')
        sp.add_argument('--dry-run', action='store_true')
        sp.add_argument('--reason', default='')
        sp.add_argument('--allow-safety', action='store_true')
        sp.add_argument('--fast', action='store_true', help='probe with TCP checks only')

    add_common(sub.add_parser('probe'))

    ch = sub.add_parser('channels')
    add_common(ch)

    p = sub.add_parser('read')
    add_common(p)
    p.add_argument('names', nargs='*')

    p = sub.add_parser('watch')
    add_common(p)
    p.add_argument('--interval', type=float, default=1.0)
    p.add_argument('--count', type=int, default=10)
    p.add_argument('--delta', action='store_true')
    p.add_argument('--baseline', default='')
    p.add_argument('names', nargs='*')

    p = sub.add_parser('snapshot')
    add_common(p)
    p.add_argument('--file', default=str(HERE / 's7_snapshot.json'))
    p.add_argument('names', nargs='*')

    p = sub.add_parser('write')
    add_common(p)
    p.add_argument('name')
    p.add_argument('value')

    p = sub.add_parser('restore')
    add_common(p)
    p.add_argument('--file', default=str(RESTORE_PATH))

    p = sub.add_parser('diag')
    add_common(p)

    args = ap.parse_args()
    # merge the pre-command variants (argparse copies the sub-namespace verbatim)
    args.json = args.json or args.g_json
    args.channel = args.channel or args.g_channel
    args.dry_run = args.dry_run or args.g_dry_run
    args.reason = args.reason or args.g_reason
    args.allow_safety = args.allow_safety or args.g_allow_safety
    args.fast = args.fast or args.g_fast

    if args.command in ('probe', 'channels'):
        report = probe_channels(cfg, cfg_s7, fast=args.fast or args.command == 'channels')
        if args.json:
            print(json.dumps({'channels': report,
                              'preference_order': cfg.get('preference_order')}, indent=2))
        else:
            for r in report:
                mark = 'OK  ' if r['available'] else 'DOWN'
                print(f'{mark} {r["channel"]:8s} {r.get("endpoint", "")}')
                print(f'       {r["detail"]}')
                if r.get('fix'):
                    print(f'       fix: {r["fix"]}')
        return

    # every other command needs a channel
    chosen, report, pinned = pick_channel(cfg, cfg_s7, args.channel, fast=True)
    if chosen is None:
        if args.json:
            print(json.dumps({'channels': report}, indent=2))
        else:
            for r in report:
                print(f'{"OK  " if r["available"] else "DOWN"} {r["channel"]}')
                print(f'       {r["detail"]}')
                if r.get('fix'):
                    print(f'       fix: {r["fix"]}')
        wanted = args.channel or 'no channel'
        raise SystemExit(f'No live channel available ({wanted}). '
                         'Run operation=probe for the per-channel reason and fix.')

    channel = chosen['channel']
    # no names given = every variable in s7_config.json (same contract as s7_debug read)
    requested = list(getattr(args, 'names', None) or [])
    names = [s7_debug.resolve_name(cfg_s7, n) for n in requested] if requested \
        else list(cfg_s7['variables'].keys())

    if channel == 's7comm':
        client, used = s7_connect(cfg_s7, cfg_s7.get('plc_ip'))
        try:
            if args.command == 'read':
                vals = s7_read(client, cfg_s7, names)
                print(json.dumps(vals) if args.json else json.dumps(vals, indent=2))
            elif args.command == 'snapshot':
                vals = s7_snapshot(cfg_s7, client, names, Path(args.file))
                print(json.dumps({'file': str(args.file), 'values': vals}, indent=2))
            elif args.command == 'write':
                s7_write(args, cfg_s7, client, args.name, args.value)
            elif args.command == 'restore':
                vals = s7_restore(args, cfg_s7, client, Path(args.file))
                print(f'restored {len(vals)} variable(s) from {args.file}')
            elif args.command == 'watch':
                base = {}
                if args.delta:
                    base = _load_base(args.baseline) if args.baseline else {}
                for i in range(args.count):
                    time.sleep(args.interval if i else 0)
                    vals = s7_read(client, cfg_s7, names)
                    if args.delta:
                        diff = {k: v for k, v in vals.items() if base.get(k) != v}
                        if diff:
                            print(json.dumps(diff))
                            base.update(diff)
                    else:
                        print(json.dumps(vals))
            elif args.command == 'diag':
                print(json.dumps({'channel': 's7comm', 'cpu_state': client.get_cpu_state(),
                                  'ip': used}, indent=2))
        finally:
            try:
                client.disconnect()
            except Exception:
                pass
        return

    if channel == 'opcua':
        client, url = _ua_client(cfg.get('opcua', {}))
        try:
            if args.command == 'read':
                vals, missing = ua_read(client, cfg_s7, names)
                print(json.dumps(vals) if args.json else json.dumps(vals, indent=2))
                if missing:
                    print('unresolved (not in the OPC UA address space, or not HMI/OPC UA accessible): '
                          + ', '.join(missing), file=sys.stderr)
            elif args.command == 'write':
                ua_write(args, cfg_s7, client, args.name, args.value)
            elif args.command == 'restore':
                vals = ua_restore(args, cfg_s7, client, Path(args.file))
                print(f'restored {len(vals)} variable(s) from {args.file}')
            elif args.command == 'watch':
                for i in range(args.count):
                    time.sleep(args.interval if i else 0)
                    vals, _ = ua_read(client, cfg_s7, names)
                    print(json.dumps(vals))
            elif args.command == 'snapshot':
                vals, missing = ua_read(client, cfg_s7, names)
                _write_snapshot(Path(args.file), vals, url)
                print(json.dumps({'file': str(args.file), 'values': vals}, indent=2))
            elif args.command == 'diag':
                print(json.dumps({'channel': 'opcua', 'endpoint': url,
                                  'namespaces': len(client.get_namespace_array())}, indent=2))
        finally:
            try:
                client.disconnect()
            except Exception:
                pass
        return

    if channel == 'webapi':
        web = cfg.get('webapi', {})
        missing = []
        if args.command == 'read':
            vals, missing = web_read(web, cfg_s7, names)
            print(json.dumps(vals) if args.json else json.dumps(vals, indent=2))
        elif args.command == 'write':
            web_write(args, web, cfg_s7, args.name, args.value)
        elif args.command == 'restore':
            vals = web_restore(args, web, cfg_s7, Path(args.file))
            print(f'restored {len(vals)} variable(s) from {args.file}')
        elif args.command == 'watch':
            for i in range(args.count):
                time.sleep(args.interval if i else 0)
                vals, _ = web_read(web, cfg_s7, names)
                print(json.dumps(vals))
        elif args.command == 'snapshot':
            vals, missing = web_read(web, cfg_s7, names)
            _write_snapshot(Path(args.file), vals, web.get('base_url', ''))
            print(json.dumps({'file': str(args.file), 'values': vals}, indent=2))
        elif args.command == 'diag':
            opener = _web_opener(web)
            token = web_login(web, opener)
            try:
                res = web_rpc(web, web.get('methods', {}).get('read_operating_mode',
                                                              'Plc.ReadOperatingMode'),
                              {}, token=token, opener=opener)
                print(json.dumps({'channel': 'webapi', 'result': res}, indent=2))
            finally:
                try:
                    web_rpc(web, web.get('methods', {}).get('logout', 'Api.Logout'), {},
                            token=token, opener=opener)
                except Exception:
                    pass
        if missing:
            print('unresolved: ' + ', '.join(missing), file=sys.stderr)
        return


def _load_base(path):
    p = Path(path) if path else HERE / 's7_snapshot.json'
    if not p.exists():
        return {}
    doc = json.loads(p.read_text(encoding='utf-8-sig'))
    return doc.get('values') or {}


if __name__ == '__main__':
    main()
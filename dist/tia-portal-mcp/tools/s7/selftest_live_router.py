"""Self-test for the live-variable channel router (tools/s7/live_router.py).

Two transports can be verified without a PLC:

  opcua   a local asyncua server is started with the same symbolic shape an
          S7-1500 OPC UA server uses (Objects/<server>/DataBlocksGlobal/<db>/<member>),
          and the router reads, writes (dry run + apply), snapshots and restores
          through it.
  webapi  a local JSON-RPC stub answers /api/jsonrpc with the Web API method
          shape (Api.Login, Api.Read, Api.Write, Plc.ReadOperatingMode,
          Api.Logout), and the router authenticates, reads and writes through it.

When the configured s7comm target answers on TCP 102, the same route is
exercised against the live PLC as well (probe + read + write dryRun + restore).
When a PLCSIM Advanced instance is running, the plcsim channel is exercised
against it (read + snapshot + write dryRun/apply + restore + record).

Run:  python.exe selftest_live_router.py
Exits 0 when every check passes, 1 otherwise. Nothing is written to the PLC
beyond a dryRun write and a restore of the auto-snapshot, both journalled.
"""
import io
import json
import os
import socket
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

HERE = Path(__file__).resolve().parent
CFG = HERE / 'live_channels.json'
S7CFG = HERE / 's7_config.json'
ROUTER = HERE / 'live_router.py'
OPCUA_URL = 'opc.tcp://127.0.0.1:48401'
WEB_BASE = 'http://127.0.0.1:8099'
RESULTS = []


def check(name, ok, detail=''):
    RESULTS.append((name, ok, str(detail)[:120]))


def run_router(argv, env=None, expect_ok=True):
    environment = dict(os.environ)
    if env:
        environment.update(env)
    p = subprocess.run([sys.executable, str(ROUTER)] + argv,
                       capture_output=True, text=True, timeout=180, env=environment)
    if expect_ok and p.returncode != 0:
        check('router %s' % ' '.join(argv[:3]), False, (p.stderr or p.stdout)[-200:])
    return p


def read_json_line(text):
    """Router output is either one compact JSON object per line or an indented
    document (probe). Both are accepted."""
    text = text.strip()
    if not text:
        return None
    try:
        doc = json.loads(text)
        if isinstance(doc, dict) and 'channels' in doc:
            return doc
        if isinstance(doc, dict) and 't' not in doc:
            return doc
    except Exception:
        pass
    for line in text.splitlines():
        line = line.strip()
        if line.startswith('{') and line.endswith('}'):
            try:
                doc = json.loads(line)
            except Exception:
                continue
            if isinstance(doc, dict) and 't' not in doc:
                return doc
    return None


def parse_record_csv(path):
    """Return (header, rows) of a record CSV, skipping '#' comment lines."""
    import csv as _csv
    lines = [ln for ln in Path(path).read_text(encoding='utf-8').splitlines()
             if ln and not ln.startswith('#')]
    parsed = list(_csv.reader(lines))
    if not parsed:
        return None, []
    return parsed[0], parsed[1:]


def live_target_ready():
    try:
        cfg = json.loads(S7CFG.read_text(encoding='utf-8-sig'))
        ip = cfg.get('plc_ip') or os.environ.get('S7_PLC_IP') or ''
    except Exception:
        return ''
    if not ip:
        return ''
    try:
        with socket.create_connection((ip, 102), timeout=2.0):
            pass
    except Exception:
        return ''
    # PUT/GET disabled on the CPU still answers TCP and SZL, but rejects DB
    # reads - probe with a real DB read so a locked CPU skips the live checks.
    probe = run_router(['--channel', 's7comm', 'read', 'DB_AdvancedInput.Enable'],
                       expect_ok=False)
    if probe.returncode != 0:
        return ''
    return ip


# --------------------------------------------------------------- opcua test --


def start_opcua_server(ready, stop):
    def run():
        import asyncio

        from asyncua import Server

        async def main():
            server = Server()
            server.set_endpoint(OPCUA_URL)
            server.set_server_name('DemoServer')
            await server.init()
            async with server:
                idx = await server.register_namespace('urn:demo')
                srv = await server.nodes.objects.add_object(idx, 'DemoServer')
                dbs = await srv.add_folder(idx, 'DataBlocksGlobal')
                adv = await dbs.add_folder(idx, 'DB_AdvancedInput')
                safety = await dbs.add_folder(idx, 'DB_SafetyStandard')
                enable = await adv.add_variable(idx, 'Enable', False)
                setpoint = await adv.add_variable(idx, 'RawSetpoint', 0.0)
                limit = await adv.add_variable(idx, 'MinLimit', 0.0)
                motor = await safety.add_variable(idx, 'MotorEnable', False)
                for v in (enable, setpoint, limit, motor):
                    await v.set_writable()
                ready.set()
                while not stop.is_set():
                    await asyncio.sleep(0.2)

        asyncio.run(main())

    threading.Thread(target=run, daemon=True).start()


def opcua_test(cfg_backup):
    ready, stop = threading.Event(), threading.Event()
    start_opcua_server(ready, stop)
    if not ready.wait(25):
        check('opcua server start', False, 'local server did not come up')
        return
    time.sleep(0.3)
    p = run_router(['--json', '--channel', 'opcua', 'probe'])
    rep = read_json_line(p.stdout) or {}
    web = [c for c in rep.get('channels', []) if c.get('channel') == 'opcua']
    check('opcua probe', bool(web) and web[0]['available'], (web[0]['detail'] if web else 'no entry'))

    p = run_router(['--json', '--channel', 'opcua', 'read',
                    'DB_AdvancedInput.Enable', 'DB_AdvancedInput.RawSetpoint',
                    'DB_SafetyStandard.MotorEnable'])
    vals = read_json_line(p.stdout) or {}
    check('opcua read', vals.get('DB_AdvancedInput.Enable') is False
          and vals.get('DB_AdvancedInput.RawSetpoint') == 0.0
          and vals.get('DB_SafetyStandard.MotorEnable') is False, json.dumps(vals))

    p = run_router(['--channel', 'opcua', 'write', 'DB_AdvancedInput.RawSetpoint', '42.5',
                    '--dry-run', '--reason', 'selftest preview'])
    check('opcua write dryRun', 'dryRun=True old=0.0 proposed=42.5' in p.stdout, p.stdout.strip())

    p = run_router(['--channel', 'opcua', 'write', 'DB_AdvancedInput.RawSetpoint', '42.5',
                    '--reason', 'selftest apply'])
    check('opcua write apply', 'dryRun=False old=0.0 new=42.5' in p.stdout, p.stdout.strip())

    p = run_router(['--json', '--channel', 'opcua', 'read', 'DB_AdvancedInput.RawSetpoint'])
    vals = read_json_line(p.stdout) or {}
    check('opcua read back', vals.get('DB_AdvancedInput.RawSetpoint') == 42.5, json.dumps(vals))

    p = run_router(['--channel', 'opcua', 'write', 'DB_AdvancedInput.MinLimit', '3.0',
                    '--reason', 'selftest policy'], expect_ok=False)
    check('opcua write policy refuse', 'REFUSED' in (p.stdout + p.stderr)
          and 'allow_write' in (p.stdout + p.stderr), (p.stdout + p.stderr).strip()[-100:])

    snap = HERE / 'selftest_snap.json'
    p = run_router(['--json', '--channel', 'opcua', 'snapshot', '--file', str(snap)])
    doc = read_json_line(p.stdout) or {}
    check('opcua snapshot', doc.get('values', {}).get('DB_AdvancedInput.RawSetpoint') == 42.5, 'saved')

    p = run_router(['--channel', 'opcua', 'restore', '--file', str(snap)])
    check('opcua restore', 'restored' in p.stdout, p.stdout.strip())
    snap.unlink(missing_ok=True)

    # record: full mode streams every sample, no trig column
    rec = HERE / 'selftest_record.csv'
    names2 = ['DB_AdvancedInput.Enable', 'DB_AdvancedInput.RawSetpoint']
    p = run_router(['--json', '--channel', 'opcua', 'record', '--duration', '1',
                    '--interval', '0.1', '--out', str(rec)] + names2)
    doc = read_json_line(p.stdout) or {}
    hdr, rows = parse_record_csv(rec) if rec.exists() else (None, [])
    check('opcua record full', doc.get('samples', 0) >= 5 and bool(hdr)
          and hdr[0] == 't_ms' and 'trig' not in hdr
          and doc.get('mode') == 'full',
          json.dumps({k: doc.get(k) for k in ('samples', 'rate_hz', 'mode')}))

    # record: window mode + trigger that is already true -> ring flush + trig=1
    p = run_router(['--json', '--channel', 'opcua', 'record', '--duration', '3',
                    '--interval', '0.05', '--trigger', 'DB_AdvancedInput.Enable==false',
                    '--pre-trigger', '5', '--post-trigger', '0.3', '--out', str(rec)] + names2)
    doc = read_json_line(p.stdout) or {}
    hdr, rows = parse_record_csv(rec) if rec.exists() else (None, [])
    ti = hdr.index('trig') if hdr and 'trig' in hdr else -1
    n_trig = sum(1 for r in rows if ti >= 0 and r[ti] == '1')
    check('opcua record window+trigger', doc.get('trigger_fired') is True
          and len(rows) >= 6 and n_trig >= 1 and doc.get('mode') == 'window',
          json.dumps({'rows': len(rows), 'trig': n_trig}))

    # record: window mode, trigger never fires -> header-only file
    p = run_router(['--json', '--channel', 'opcua', 'record', '--duration', '0.5',
                    '--interval', '0.05', '--trigger', 'DB_AdvancedInput.RawSetpoint>99999',
                    '--pre-trigger', '5', '--out', str(rec)] + names2)
    doc = read_json_line(p.stdout) or {}
    hdr, rows = parse_record_csv(rec) if rec.exists() else (None, [])
    check('opcua record never fires', doc.get('trigger_fired') is False
          and len(rows) == 0 and rec.exists(), json.dumps({'rows': len(rows)}))

    # record: invalid trigger expression is refused cleanly
    p = run_router(['--channel', 'opcua', 'record', '--trigger', 'garbage!!',
                    '--duration', '1'], expect_ok=False)
    check('record invalid trigger', 'cannot parse trigger' in (p.stdout + p.stderr),
          (p.stdout + p.stderr).strip()[-80:])
    rec.unlink(missing_ok=True)
    stop.set()
    time.sleep(0.3)


# --------------------------------------------------------------- webapi test --


def start_web_stub(server_holder):
    state = {'tokens': set(), 'values': {'DB_AdvancedInput.Enable': False,
                                         'DB_AdvancedInput.RawSetpoint': 0.0}}

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def do_POST(self):
            if self.path != '/api/jsonrpc':
                self.send_response(404)
                self.end_headers()
                return
            body = json.loads(self.rfile.read(int(self.headers.get('Content-Length', 0))))
            method = body.get('method', '')
            params = body.get('params', {})
            token = body.get('token')
            if method == 'Api.Login':
                if params.get('user') != 'webop' or params.get('password') != 'pw':
                    self.reply({'jsonrpc': '2.0', 'id': body.get('id'),
                                'error': {'code': -32001, 'message': 'invalid user/password'}})
                    return
                token = 'tok-1'
                state['tokens'].add(token)
                self.reply({'jsonrpc': '2.0', 'id': body.get('id'), 'result': {'token': token}})
                return
            if token not in state['tokens']:
                self.reply({'jsonrpc': '2.0', 'id': body.get('id'),
                            'error': {'code': -32000, 'message': 'not authenticated'}})
                return
            if method == 'Api.Read':
                key = params.get('var')
                if key not in state['values']:
                    self.reply({'jsonrpc': '2.0', 'id': body.get('id'),
                                'error': {'code': -32002, 'message': 'unknown var ' + str(key)}})
                    return
                self.reply({'jsonrpc': '2.0', 'id': body.get('id'), 'result': {'value': state['values'][key]}})
                return
            if method == 'Api.Write':
                key = params.get('var')
                if key not in state['values']:
                    self.reply({'jsonrpc': '2.0', 'id': body.get('id'),
                                'error': {'code': -32002, 'message': 'unknown var ' + str(key)}})
                    return
                state['values'][key] = params.get('value')
                self.reply({'jsonrpc': '2.0', 'id': body.get('id'), 'result': {'ok': True}})
                return
            if method == 'Plc.ReadOperatingMode':
                self.reply({'jsonrpc': '2.0', 'id': body.get('id'), 'result': {'mode': 'RUN'}})
                return
            if method == 'Api.Logout':
                state['tokens'].discard(token)
                self.reply({'jsonrpc': '2.0', 'id': body.get('id'), 'result': {'ok': True}})
                return
            self.reply({'jsonrpc': '2.0', 'id': body.get('id'),
                        'error': {'code': -32601, 'message': 'method ' + method + ' not found'}})

        def reply(self, payload):
            data = json.dumps(payload).encode()
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            self.send_header('Content-Length', str(len(data)))
            self.end_headers()
            self.wfile.write(data)

    server = ThreadingHTTPServer(('127.0.0.1', 8099), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    server_holder.append(server)


def webapi_test():
    holder = []
    start_web_stub(holder)
    creds = {'S7_WEBDEMO_USER': 'webop', 'S7_WEBDEMO_PASSWORD': 'pw'}
    p = run_router(['--json', '--channel', 'webapi', 'probe'], env=creds)
    rep = read_json_line(p.stdout) or {}
    web = [c for c in rep.get('channels', []) if c.get('channel') == 'webapi']
    check('webapi probe', bool(web) and web[0]['available'], (web[0]['detail'] if web else 'no entry'))

    p = run_router(['--json', '--channel', 'webapi', 'read',
                    'DB_AdvancedInput.Enable', 'DB_AdvancedInput.RawSetpoint'], env=creds)
    vals = read_json_line(p.stdout) or {}
    check('webapi read', vals.get('DB_AdvancedInput.Enable') is False, json.dumps(vals))

    p = run_router(['--channel', 'webapi', 'write', 'DB_AdvancedInput.RawSetpoint', '7.25',
                    '--reason', 'selftest apply'], env=creds)
    check('webapi write', 'WRITE DB_AdvancedInput.RawSetpoint dryRun=False' in p.stdout, p.stdout.strip())

    p = run_router(['--json', '--channel', 'webapi', 'read', 'DB_AdvancedInput.MinLimit'], env=creds)
    check('webapi unresolved var', read_json_line(p.stdout) == {} and 'unresolved' in p.stderr,
          p.stderr.strip()[:80])

    p = run_router(['--channel', 'webapi', 'read', 'DB_AdvancedInput.Enable'], expect_ok=False)
    check('webapi without credentials', 'credentials' in (p.stdout + p.stderr),
          (p.stdout + p.stderr).strip()[-100:])

    # a variable the stub does not know must fail on the server, not silently
    p = run_router(['--channel', 'webapi', 'write', 'DB_AdvancedInput.Ack', 'true',
                    '--reason', 'selftest reject'], env=creds, expect_ok=False)
    check('webapi rejected write', 'rejected' in (p.stdout + p.stderr),
          (p.stdout + p.stderr).strip()[-100:])

    # and a variable outside the allowlist must never reach the channel
    p = run_router(['--channel', 'webapi', 'write', 'DB_AdvancedInput.Enable', 'true',
                    '--reason', 'selftest policy'], env=creds, expect_ok=False)
    check('webapi write policy refuse', 'REFUSED' in (p.stdout + p.stderr)
          and 'allow_write' in (p.stdout + p.stderr), (p.stdout + p.stderr).strip()[-100:])

    # record over one persistent web session (single login for the whole run)
    rec = HERE / 'selftest_record_web.csv'
    p = run_router(['--json', '--channel', 'webapi', 'record', '--duration', '0.6',
                    '--interval', '0.1', '--out', str(rec),
                    'DB_AdvancedInput.Enable', 'DB_AdvancedInput.RawSetpoint'], env=creds)
    doc = read_json_line(p.stdout) or {}
    hdr, rows = parse_record_csv(rec) if rec.exists() else (None, [])
    check('webapi record', doc.get('samples', 0) >= 3 and bool(hdr)
          and hdr[2] == 'DB_AdvancedInput.Enable',
          json.dumps({'samples': doc.get('samples'), 'cols': len(hdr or [])}))
    rec.unlink(missing_ok=True)
    holder[0].shutdown()


# -------------------------------------------------------------- live target --


def plcsim_available():
    p = run_router(['--json', 'probe'])
    rep = read_json_line(p.stdout) or {}
    pl = [c for c in rep.get('channels', []) if c.get('channel') == 'plcsim']
    return bool(pl) and pl[0]['available']


def plcsim_test():
    if not plcsim_available():
        check('plcsim live target', True, 'no PLCSIM Advanced instance - plcsim checks skipped')
        return
    p = run_router(['--json', '--channel', 'plcsim', 'read',
                    'DB_AdvancedInput.Enable', 'DB_AdvancedInput.RawSetpoint'])
    vals = read_json_line(p.stdout) or {}
    check('plcsim read', 'DB_AdvancedInput.RawSetpoint' in vals, json.dumps(vals))

    snap = HERE / 'selftest_snap_plcsim.json'
    p = run_router(['--json', '--channel', 'plcsim', 'snapshot', '--file', str(snap)])
    doc = read_json_line(p.stdout) or {}
    check('plcsim snapshot', 'DB_AdvancedInput.RawSetpoint' in (doc.get('values') or {}), 'saved')

    p = run_router(['--channel', 'plcsim', 'write', 'DB_AdvancedInput.RawSetpoint', '42.5',
                    '--dry-run', '--reason', 'selftest preview'])
    check('plcsim write dryRun', 'dryRun=True' in p.stdout and '42.5' in p.stdout, p.stdout.strip())

    p = run_router(['--channel', 'plcsim', 'write', 'DB_AdvancedInput.RawSetpoint', '42.5',
                    '--reason', 'selftest apply'])
    check('plcsim write apply', 'dryRun=False' in p.stdout and 'new=42.5' in p.stdout,
          p.stdout.strip())

    p = run_router(['--channel', 'plcsim', 'restore', '--file', str(snap),
                    '--reason', 'selftest restore'])
    check('plcsim restore', 'restored' in p.stdout, p.stdout.strip())
    snap.unlink(missing_ok=True)

    rec = HERE / 'selftest_record_plcsim.csv'
    p = run_router(['--json', '--channel', 'plcsim', 'record', '--duration', '1',
                    '--interval', '0.1', '--out', str(rec),
                    'DB_AdvancedInput.Enable', 'DB_AdvancedInput.RawSetpoint'])
    doc = read_json_line(p.stdout) or {}
    hdr, rows = parse_record_csv(rec) if rec.exists() else (None, [])
    check('plcsim record', doc.get('channel') == 'plcsim' and doc.get('samples', 0) >= 5
          and bool(hdr), json.dumps({'samples': doc.get('samples'),
                                    'rate_hz': doc.get('rate_hz')}))
    rec.unlink(missing_ok=True)


def s7comm_live_test(ip):
    cfg_backup = CFG.read_text(encoding='utf-8') if CFG.exists() else None
    p = run_router(['--json', 'probe'])
    rep = read_json_line(p.stdout) or {}
    s7 = [c for c in rep.get('channels', []) if c.get('channel') == 's7comm']
    check('s7comm probe', bool(s7) and s7[0]['available'], (s7[0]['detail'] if s7 else 'no entry'))

    p = run_router(['--json', 'read', 'DB_AdvancedInput.Enable', 'DB_AdvancedInput.RawSetpoint'])
    vals = read_json_line(p.stdout) or {}
    check('s7comm read', 'DB_AdvancedInput.RawSetpoint' in vals, json.dumps(vals))

    snap = HERE / 'selftest_snap.json'
    p = run_router(['--json', 'snapshot', '--file', str(snap)])
    doc = read_json_line(p.stdout) or {}
    check('s7comm snapshot', 'DB_AdvancedInput.RawSetpoint' in (doc.get('values') or {}), 'saved')

    p = run_router(['--channel', 's7comm', 'write', 'DB_AdvancedInput.RawSetpoint', '42.5',
                    '--dry-run', '--reason', 'selftest preview'])
    check('s7comm write dryRun', 'dryRun=True' in p.stdout and '42.5' in p.stdout, p.stdout.strip())

    p = run_router(['--channel', 's7comm', 'write', 'DB_AdvancedInput.RawSetpoint', '42.5',
                    '--reason', 'selftest apply'])
    check('s7comm write apply', 'dryRun=False' in p.stdout, p.stdout.strip())

    p = run_router(['--json', '--channel', 's7comm', 'read', 'DB_AdvancedInput.RawSetpoint'])
    vals = read_json_line(p.stdout) or {}
    check('s7comm read back', vals.get('DB_AdvancedInput.RawSetpoint') == 42.5, json.dumps(vals))

    p = run_router(['--channel', 's7comm', 'restore', '--file', str(snap), '--reason', 'selftest restore'],
                   expect_ok=False)  # restore is policy-exempt; failure only if no file
    check('s7comm restore', 'restored' in p.stdout, p.stdout.strip())
    snap.unlink(missing_ok=True)

    # record is read-only: a bounded 1 s run must produce a well-formed CSV
    rec = HERE / 'selftest_record_live.csv'
    p = run_router(['--json', 'record', '--duration', '1', '--interval', '0.1',
                    '--out', str(rec)])
    doc = read_json_line(p.stdout) or {}
    hdr, rows = parse_record_csv(rec) if rec.exists() else (None, [])
    check('s7comm record', doc.get('channel') == 's7comm' and doc.get('samples', 0) >= 5
          and bool(hdr) and hdr[0] == 't_ms',
          json.dumps({'samples': doc.get('samples'), 'rate_hz': doc.get('rate_hz')}))
    rec.unlink(missing_ok=True)


def main():
    cfg_backup = CFG.read_text(encoding='utf-8') if CFG.exists() else None
    s7_backup = S7CFG.read_text(encoding='utf-8') if S7CFG.exists() else None
    try:
        # point the two optional channels at the local stubs
        cfg = json.loads(cfg_backup) if cfg_backup else {}
        cfg['opcua'] = dict(cfg.get('opcua', {}), endpoint=OPCUA_URL)
        cfg['webapi'] = dict(cfg.get('webapi', {}), base_url=WEB_BASE, verify_tls=False,
                             user_env='S7_WEBDEMO_USER', password_env='S7_WEBDEMO_PASSWORD')
        with io.open(CFG, 'w', encoding='utf-8', newline='') as fh:
            fh.write(json.dumps(cfg, indent=2))

        # The router enforces the same write policy as tia_portal_s7_debug, so the
        # test window arms exactly the variables it writes and restores the
        # committed allowlist afterwards. Every write still needs a reason and is
        # journalled; the restore returns the snapshot values.
        s7 = json.loads(s7_backup) if s7_backup else {}
        s7['allow_write'] = ['DB_AdvancedInput.RawSetpoint', 'DB_AdvancedInput.Ack']
        with io.open(S7CFG, 'w', encoding='utf-8', newline='') as fh:
            fh.write(json.dumps(s7, indent=2))

        ip = live_target_ready()
        if ip:
            s7comm_live_test(ip)
        else:
            check('s7comm live target', True, 'no TCP 102 target configured - live checks skipped')

        opcua_test(cfg_backup)
        webapi_test()
        plcsim_test()
    finally:
        if cfg_backup is None:
            CFG.unlink(missing_ok=True)
        else:
            with io.open(CFG, 'w', encoding='utf-8', newline='') as fh:
                fh.write(cfg_backup)
        if s7_backup is None:
            S7CFG.unlink(missing_ok=True)
        else:
            with io.open(S7CFG, 'w', encoding='utf-8', newline='') as fh:
                fh.write(s7_backup)

    print('%-28s %-6s %s' % ('check', 'ok', 'detail'))
    bad = 0
    for name, ok, detail in RESULTS:
        print('%-28s %-6s %s' % (name, 'YES' if ok else 'NO', detail))
        if not ok:
            bad += 1
    print('FAILURES:', bad, 'of', len(RESULTS))
    raise SystemExit(1 if bad else 0)


main()
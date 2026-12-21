# Using this MCP server — workflows

`tia-portal-mcp-server.ps1` merges 19 upstream tools (the `TiaMcpServer`
engine in `vendor/upstream/`) with native tools. Access mode is enforced
twice (wrapper gate + upstream `--access-mode`): `read-only` refuses every
mutation; `read-write` allows guarded writes and lifecycle/runs ask one
elicitation confirmation per actual lifecycle call (answered locally by
the wrapper — see pitfalls).

## 0. Session anatomy

- The server attaches by **exact project path** to a running TIA Portal
  GUI instance (`bind_project`) or opens one itself (`open_project`,
  lifecycle tools). It never attaches to "the first enumerated process"
  and never guesses between multiple candidates (`target_ambiguous`
  fails closed).
- Only projects in the **allowlist** (`allowed_projects.json`, managed in
  the dashboard; ship-shape copy in `allowed_projects.example.json`) can
  be bound or mutated. An empty allowlist refuses everything.
- **Attached vs owned:** binding to a GUI-open project is enough for
  Openness writes (reads and writes both work); the GUI keeps ownership
  of the files. `open_project` needs an environment that can launch/own
  a TIA instance — if the worker dies instantly with no TIA process
  appearing, have the user open TIA in the GUI and bind instead.
- Health/diagnostics: `tia_portal_status` (environment + attachment),
  `tia_portal_session` (bound project, unsaved flag, last save, counts),
  `tia_portal_preflight` (S7/doctor checks). Run preflight when tools
  error opaquely before debugging the project.

## 1. The golden path for PLC content writes

```
bind_project (exact path) -> plc_read (hash) -> plc_write dryRun=true
  -> inspect effects/guards -> plc_write apply (expectedContentHash)
  -> compile_check (0 errors) -> plc_read again (canonical post-compile hash)
  -> save_project ONLY on explicit instruction
```
Compile before the verification re-read matters: a just-imported block's
pre-compile XML export is source-only and its hash differs from the
canonical post-compile document. Hashes are only stable at a fixed
compile state (see pitfalls.md).

Semantics that must be in your head:

- `plc_write` takes up to 50 operations in caller order, stops at the
  first failure, **never rolls back**, and may use objects created by
  earlier items in the same call. After any failure: re-read before
  retrying; never replay the batch blindly.
- Content ops (`update_block_logic`, `update_type_content`) require
  `content` + `expectedContentHash` from a `plc_read` of the same object
  **in the same format**, same session. Drift → `state_changed` rejection.
  Values omitted for size have no hash and cannot be written (see
  budgets in pitfalls).
- Guards block name collisions, `create_block` on existing blocks,
  default-tag-table deletion and unreadable evidence before anything
  runs; delete consequences and address overlaps are reported as info.
- Verification reads back content hash only — a hash match proves the
  write landed, compile proves it is valid. Both, in that order.
- `dryRun=true` returns `phase: preview` with effects and **no**
  elicitation prompt. Preview validates schema/hash/planning only —
  it does **not** compile-check content: syntactically broken code
  previews successfully and fails at apply (fast, with import/compile
  stage detail). Treat a broken apply as a committed broken state:
  re-read for the fresh hash, restore, recompile. Lifecycle dry runs likewise preview without
  prompting; actual lifecycle calls in read-write need the form
  confirmation (`confirm: true`), answered locally by the wrapper.

## 2. Read workflows

- `browse_project_tree`: paged snapshots with opaque cursors; cursors
  are pinned to the binding (a rebind invalidates them).
- `plc_read`: up to 50 independent ops (`get_block_content`,
  `get_type_content`, `list_tag_tables`); `format=source|xml`;
  `withDependencies=true` returns a multi-object context document that
  is **not writable** (writes refuse multi-object sources).
- `read_cross_references`: one target (block/type/tag/constant) or a
  swept PLC/software-unit/folder. The tool for "who writes this tag?"
- `get_project_status` / `compile_check`: structured result at
  `result.value`; compiler errors set `success:false` with diagnostics
  retained (MCP `isError:false`).

## 3. HMI workflows

- Upstream `hmi_read` (≤50 ops: devices, tags, connections, alarms,
  screens/items, faceplates, scripts, `validate`) and `hmi_write`
  (tag tables/tags/alarms, dryRun preview, stops at first failure).
  Classic WinCC devices are listed but not readable.
- Native: `tia_portal_hmi_probe` (item attributes + dynamization/event
  compositions, recursive screen-group search),
  `tia_portal_screen_item_write` (create/set/delete items),
  `tia_portal_hmi_dynamization_write` (`Tag`/`ScriptCode`; `PlcTag`
  read-only), `tia_portal_script_export`/`import`,
  `tia_portal_design_screen` / `tia_portal_build_demo_screens` /
  `tia_portal_screen_create` / `tia_portal_set_start_screen`,
  `tia_portal_animate_screen`, `tia_portal_hmi_tag_usage`
  (unused-tag analysis per table), `tia_portal_db_member_probe`
  (DB member attributes, e.g. HMI access flags).
- After structural HMI changes: run `validate` (via `hmi_read`) and
  compile the HMI device in TIA.

## 4. Hardware / network

- `network_read`: `read_hardware_config`, `search_equipment_catalog`,
  `list_network_objects`, `inspect_network_object`.
- `network_write`: `add_network_device`, `configure_network_device`
  (exact device/node + subnet/IO tuple — no first-match guessing),
  `create_subnet`/`update_subnet`/`delete_subnet`. Sequential,
  stop-on-first-failure, no rollback; re-read before retrying.
- Large hardware reads: filter by `deviceName`; use cursor pagination
  (`pageSize`/`cursor`) for `read_hardware_config`.

## 5. VCI, libraries, watch tables, CAx

- VCI (`vci_read`/`vci_write`, native bridge `tia_portal_vci`):
  workspaces/mappings; **screens cannot be imported/exported** — script
  modules (`.hmi.js`/`.hmi.yml`) only. Save the project to persist
  workspaces/mappings.
- Libraries: `library_read`/`library_write` upstream (global + project
  libraries, type versions); native `tia_portal_library_list`.
- Watch tables: `tia_portal_watch_table_list` / `_write`;
  CAx: `tia_portal_cax_export` / `_import`; archive retrieve:
  `tia_portal_retrieve_from_archive`.
- Change journal: `tia_portal_change_log` baseline/diff — take a
  baseline before large refactorings.

## 6. Live S7 (no TIA GUI needed)

- `tia_portal_s7_config` regenerates `tools/s7/s7_config.json` from the
  bound project (every standard-layout DB + UDT flattened to dotted /
  indexed paths with computed byte offsets; optimized DBs reported
  skipped). IP/rack/slot and write policy survive regeneration.
- `tia_portal_s7_debug` ops (`config`, `setip`, `read`, `watch`,
  `snapshot`, `write`, `pulse`, `reset`, `diag`, `dump`) via the Python
  client in `tools/s7/`. Writes are denied by default: `dryRun` default
  true, exact-name `allow_write` lists, `require_reason` audit journal.
  Requires PUT/GET access enabled, standard DB layout, PG communication.
- The vendored Python `snap7` package is **not redistributed** (no license
  shipped with it — see `THIRD_PARTY_NOTICES.md`); `s7_debug` needs a
  compatible `snap7` package placed next to it. `tia_portal_preflight`
  reports this.

## 7. Dashboard & passwords

- `dashboard.ps1` (launcher `start-tia-mcp.ps1`): browser GUI on
  `127.0.0.1:8787` managing the allowlist and per-project passwords,
  running probes through a child server process.
- Password store: DPAPI (CurrentUser), ciphertext bound to the project
  path as entropy, keys `plc` and `safety` kept strictly separate.
  `tia_portal_password_status` reports presence/readability only.
  Never accept a password as a tool argument.

## 8. Fast paths (measured on a V21 demo project, warm session)

Per-call times below are warm-session medians from the Phase-3 sweep;
cold spawn+bind adds ~3-5s once per session. Char counts are MCP
response sizes (the token bill), not just document sizes.

- **One warm session per task.** Spawn/initialize ~1.2s, first bind
  ~3.3s; after that most reads are 0.1-1s. Never spawn a fresh server
  per call — batch the work into one session.
- **Batch independent reads** (`plc_read` up to 50 ops): ~0.56s/op in a
  10-op batch vs ~0.77s/op as single calls (~25% saving, fewer round
  trips). Watch the shared 180k response budget: split batches so the
  summed documents stay well under it (a 10-block XML batch measured
  162k chars — near the limit, with per-item omissions beyond it).
- **Status:** `tia_portal_session` (0.8s, 726 chars) for routine state.
  `get_project_status` was 2,054 chars on a fresh demo but grows with
  project history (long-lived projects: many KB of history entries) —
  call it only when you need that metadata.
- **Browse:** depth-2 first (0.8s, 844 chars), then targeted deeper
  reads. Full-depth single-shot (6,948 chars) beats paged follow
  (10,398 chars, +50%) on small trees; page only when the tree is
  large/unknown. Cursors are process-local — finish paging inside the
  session that opened them.
- **Compile:** block-scoped during iteration (~0.9-1.3s), PLC-scoped
  before save (adds the safety-consistency scope lines). When
  everything is up-to-date both are ~1s — scope choice is about
  message noise, not speed.
- **DryRun tax:** previewing an identical XML update cost 2.3s vs
  5.2s to apply (~45% overhead). Mandatory for deletes, creates,
  interface changes and first-write-in-session; optional for small
  hash-verified logic edits — but remember dryRun never
  compile-checks content (see pitfalls).
- **Docs:** first search in a session pays ~4.5s catalog load;
  subsequent titles searches ~0.3s. Batch your doc lookups early in
  the session. Fulltext is ~4s — titles first, always. A docs page
  read is instant but ~9.3k chars: read targeted pages only.

## 9. Access modes in one breath

`read-only`: 9-ish safest tools, zero mutation (docs tools included).
`read-write`: + writes/compile/lifecycle (lifecycle prompts once each).
There is no mode that skips block guards.

## Live troubleshooting: watch tables and live values

The toolchain already contains most of what is needed — do not build a
parallel live-value stack:

- `tia_portal_s7_config` regenerates `tools/s7/s7_config.json` from the
  bound project: standard-layout DB members become symbolic names with
  byte/bit offsets (optimized DBs are invisible to S7 and reported as
  skipped).
- `tia_portal_s7_debug` reads/writes those symbols over S7comm TCP 102.
  `operation=read|watch|snapshot` accept **`names`** (array of symbolic
  variables) and **`structured=true`** for machine-readable JSON;
  `watch` supports `interval`, `count` and `delta` against a baseline
  snapshot. `operation=write|pulse` accept `name` (or `names[0]`) with the
  standing policy: `dryRun` defaults to true, real writes need `reason`
  and `allow_write`, safety-related names need `allowSafety`, all writes
  are journalled and `restore` replays the auto-created pre-write snapshot.
- `tia_portal_watch_table_list` / `_write` (create/delete/export/import)
  manage the **TIA GUI** watch table. V21 Openness cannot create watch
  entries programmatically — generate a SimaticML XML and use
  `operation=import`, then verify by listing in a **fresh session** (the
  create/delete path can commit yet hang the caller).

### Two channels, do not confuse them

| Channel | Gives | Needs |
|---|---|---|
| TIA GUI watch table + online | Native symbolic monitoring for the human | PLCSIM Softbus or TIA online connection; human looks at GUI |
| S7comm live values | Agent-visible JSON values, polling/deltas | CPU reachable at TCP 102, standard-layout DBs, PUT/GET + classic PG enabled, `s7_config` generated; **PLCSIM Softbus mode serves no TCP client** — switch the instance to TCP/IP Single Adapter or use a real PLC |

### Recommended sequence

bind → `tia_portal_s7_config` → `s7_debug diag` → `s7_debug read/watch`
with explicit `names` + `structured=true` → (optional guarded write with
dryRun first, then restore) → generate/import a TIA watch table for the
GUI → verify via `watch_table_list` in a fresh session.

Never write live values to a real CPU without explicit instruction;
keep the dryRun/allowlist/journal/restore policy intact.

`**tia_portal_watch_table_generate**` is the one-call generator: pass
`tableName` + `variables` (full or short names from `s7_config.json`);
it emits SimaticML from `tools/s7/generate_watch_table.py` and imports it
via the same Openness path. Verified: dryRun preview, apply, and
`watch_table_list` showing all three entries in a fresh session.
`watch_table_list` itself was fixed to parse the fully-qualified
SimaticML element names (incident #48).

## Live channel routing (S7comm is not guaranteed on a plant)

S7comm (TCP 102) is the fastest live channel and the first one to disappear:
on a plant CPU "Permit access with PUT/GET communication from remote partners"
is off by default and IT keeps it off on purpose, and PG communication is
restricted too. One live API covers all of them:

    tia_portal_live_router
      probe | channels | read | watch | record | snapshot | write | restore | diag

**Always start with `probe`.** It reports every channel in preference order
(s7comm -> opcua -> webapi -> plcsim), whether it answers now, why it does not, and the
concrete fix. `read/watch/snapshot/write/restore` then run over the first
channel that answers unless `channel` pins one. The probe performs a real DB
read on s7comm, so a TCP-open port with PUT/GET disabled is reported DOWN
(incident #71), never as a false green.

| Channel | Endpoint | Survives PUT/GET off? | Needs | Speed |
|---|---|---|---|---|
| s7comm | TCP 102 | **no** | PUT/GET enabled, `EnableLegacyCommunication=True`, standard-layout DBs, PLCSIM TCP/IP Single Adapter (Softbus serves no TCP client) | ms |
| opcua | TCP 4840 | **yes** | OPC UA server activated in the CPU properties; `python -m pip install asyncua` (optional dependency) | ms |
| webapi | HTTPS `/api/jsonrpc` | **yes** | web server activated in the CPU properties, a web-server user, and a watch table assigned to the web server | 100s of ms |
| plcsim | PLCSIM Advanced API | **yes** (no network at all) | a running PLCSIM Advanced instance; **simulator-only** - reads the simulated CPU's tag memory through the Simulation Runtime API | ms |
| TIA online watch table | TCP 102 (PG) | separate mechanism (Secure PG/PC + access level + Anonymous user rights) | a human in front of TIA; the MCP cannot read GUI monitor columns | slowest |

Docs basis: *Functional description of S7-1200 CPUs* -> "Restriction of
communication services" (page 64) for what PUT/GET-off really blocks,
*Configuring automation systems* -> "Information about the web server" (page 21)
for the Web API URL, and the *TIA Portal Openness* manual -> "Assigning watch &
force tables for web server and PLC display" (page 252) for the
`WatchAndForceTableAccessManager` service used to enable it.

### Locked-down CPU: what remains (decision tree)

The CPU can be as restrictive as a hardened plant CPU: PUT/GET off, no legacy
PG communication, OPC UA unlicensed or off, web server dead or no user. Then:

1. `probe` shows the per-channel reason. PUT/GET-off appears as
   `S7ProtocolError (class=0x81, code=0x04)` - the port is open, the data read
   is rejected. Do not read a TCP-open port as "available".
2. Real CPU: OPC UA if licensed and activated; Web API if the web server
   answers and a web-server user exists; otherwise the TIA online watch table
   (a human monitors - the MCP cannot read GUI monitor columns).
3. Simulator (PLCSIM Advanced): the `plcsim` channel survives - it talks to the
   simulation runtime, not the CPU's network stack, so the CPU protection
   settings do not apply. That is a property of the simulator, NOT a way around
   a real CPU's protection.
4. Never weaken the CPU protection just to get live values. PUT/GET is a
   security trade-off and only the plant owner can approve enabling it.

Verified on PLCSIM with the demo project downloaded with
`ProtectionEnablePutGetCommunication=False` and
`EnableLegacyCommunication=False`: s7comm/opcua/webapi all DOWN (web server:
TLS reset on 443, refused on 80), `plcsim` OK; read, watch, record (9 Hz, 0
gaps), write 0.0 -> 42.5 and restore -> 0.0 all through the `plcsim` channel.

### The two engineering-time moves that make the fallback real

Channels are not created by the tool, they are created in the project:

1. **Web server + watch table** (works even with PUT/GET off):
   a. `tia_portal_cpu_web_enable activate=true` sets the Openness CPU
      attribute `WebserverActivate` on the CPU device item (the TIA UI
      setting "Activate web server on this module"; HTTPS-only is already a
      separate attribute, `WebserverHttpsOnly`). Held in memory.
   b. `tia_portal_watch_table_web_enable tableName=... access=Read|Write`
      assigns an existing watch table to the web server through
      `WatchAndForceTableAccessManager` (`access=Write` is the TIA UI
      "Read/Write"). `operation=open` lists the current rules and their
      access level. The assignment is the one that can **commit and then hang
      the caller** (same shape as watch-table create/delete) - bound the
      timeout and verify with `operation=open` in a fresh session.
   c. `save_project`, compile the hardware configuration, and download
      hardware+software. Only then does the CPU answer on the web port.
   Verified end to end on the demo project: web server activated
   (`WebserverActivate=True`, `WebserverHttpsOnly=True`), MotorWatch assigned
   with `access=Write`, compile Success / 0 errors, and
   `tia_portal_live_router probe` reporting the webapi endpoint once the
   download happened.
2. **OPC UA server**: activate in the CPU properties (OPC UA > Server >
   General), then `python -m pip install asyncua` and probe again. The client
   resolves `DB.Member` paths through the server address space
   (Objects/.../DataBlocksGlobal/<db>/<member>), so symbolic names from
   `s7_config.json` keep working. Note the CPU attribute
   `OpcUaPurchasedLicense`: 0 means no license, and the CPU serves no OPC UA
   endpoint - the router's probe reports that port as closed.

### Write contract is identical on every channel

`dryRun` defaults to true; a real write needs `dryRun=false`, a `reason`, and
the variable in `allow_write` of `s7_config.json`; safety-related names also
need `allowSafety=true`; writes are journalled as `WRITE` lines copied into the
project action journal; `restore` replays the snapshot. Channel credentials are
never tool arguments: `S7_OPCUA_USER`/`S7_OPCUA_PASSWORD` and
`S7_WEBAPI_USER`/`S7_WEBAPI_PASSWORD` are read from the environment by
`tools/s7/live_router.py`.

### Recording: file logging of live values (`operation=record`)

A watch table cannot save itself to a file (pure UI; Openness has no live-value
API - the Openness manual covers only the safety-function `TraceConfiguration`,
entries 528-530, and the general S7 trace is GUI-only with no API anywhere in
the corpus). The router's `record` operation fills the gap: it polls the chosen
channel and appends timestamped rows to a CSV. Read-only - no write policy is
involved.

- **Modes**: `full` (default) streams every sample; `window` (`preTrigger>0`)
  keeps the last N samples in a RAM ring buffer and writes them only when the
  trigger fires (ring + firing sample, then `postTrigger` seconds of streaming;
  if the trigger never fires the file keeps header rows only).
- **Trigger**: `Name OP value` with OP in `>= <= == != > <` and value a number
  or true/false; short names resolve through `s7_config`. The firing sample is
  marked `trig=1`; the recording ends `postTrigger` seconds after firing
  (default 2). `duration` bounds every recording (the wrapper waits for the
  process to exit) and is required when a trigger is set.
- **CSV**: `#` comment header (started, channel, endpoint, interval, mode,
  trigger), then `t_ms,t_iso[,trig],<var...>`; bools as true/false; timestamps
  are host-side (monotonic ms + wall clock).
- **Rate**: s7comm ~10 Hz for 20 variables on PLCSIM (one batched read per DB
  group per sample); opcua similar (address space indexed once per recording);
  webapi slower (one RPC per variable, single login for the whole recording).
- **Limits**: host-side timestamps and polling, not cycle-synchronous - enough
  for cause-effect ordering and latency, not a replacement for the CPU-internal
  Trace (which is GUI-only anyway).

Verified live: 1477 samples / 150 s / 9.8 Hz / 0 gaps; the recording captured a
rate-fault injection (RawSetpoint 0->800) rippling through 10 variables within
one sample interval, the ~56 s latched window, the Ack recovery, and the ramp
down - cause->effect latency resolved to a single 102 ms sample.

### Verification without a PLC

`python.exe tools\s7\selftest_live_router.py` (from the installed package
folder) starts a local OPC UA server and
a local JSON-RPC Web API stub and exercises both transports through the router
(probe, read, dryRun write, apply, read-back, policy refusal, snapshot,
restore, unresolved variable, missing credentials, server-side rejection) plus
the record modes (full, window+trigger, never-fires, invalid trigger) and, when
a PLCSIM Advanced instance is running, the `plcsim` channel (read, snapshot,
dryRun write, apply, restore, record). All checks pass: 22 in stub mode, 27 with
a PLCSIM instance. The live s7comm block runs only when the CPU actually serves
DB reads - a PUT/GET-disabled CPU is reported as skipped, not failed. The test
arms `allow_write` for the duration and restores it afterwards; every write is
journalled with its reason.

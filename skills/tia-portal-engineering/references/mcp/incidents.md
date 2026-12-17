# Incident log — issues encountered and their final working solutions

**This file is the permanent record.** Rules for maintaining it are in
`../../SKILL.md` ("Mandatory: log every resolved issue") and in the repo's
`AGENTS.md`. When a new problem is diagnosed and solved, append an entry
here in the same shape — symptom, root cause, final working solution,
verification, status. Keep secrets/passwords/project paths out of entries.

Status legend: `FIXED` (code/wrapper change), `DOCUMENTED` (behavioral rule
or limitation), `IT` (needs Bitdefender/admin action), `PROCEDURE` (user
GUI step, MCP cannot do it).

## 2026-11 — Foundation issues (all FIXED unless noted)

| # | Symptom | Root cause | Final solution | Verification | Status |
|---|---|---|---|---|---|
| 1 | Every mutating upstream call refused: "requires form elicitation, client does not support capability"; driver stalled on confirmation | Wrapper initialized upstream with `capabilities = @{}` | Advertise `elicitation.form` (protocol 2025-06-18) and answer upstream `elicitation/create` **locally in `TiaMcp-ReadOne`**, never via outer client relay | no-op `plc_write` + `save_project` applied | FIXED |
| 2 | `plc_write` changed SCL source of LAD+SCL FB → `Block import did not complete` | `plc_read` returns a multi-file document (.xml interface + compiled networks, .s7dcl source, .s7res texts); full-doc import only works byte-identical | `Normalize-UpstreamArgs` forwards `.s7dcl`+`.s7res` tail for changed source; `expectedContentHash` stays hash of the **full** document | real FB edit applied, compile 0 | FIXED |
| 3 | First mutation refused: `backup refused mutation` on OneDrive-locked file | Backup was fail-closed | Fail **open** with loud WARN; still attempt/keep backups; `-NoBackup` explicit override | mutation proceeds with warning | FIXED |
| 4 | Write hung forever; GUI could not close project | Timed-out `mcp-call.ps1` runs left orphaned `tia-portal-mcp-server.ps1` + `dotnet TiaMcpServer.dll` pairs attached to TIA | List processes with parentage, kill strays (keep live client pair) in same shell command as relaunch, exclude own PID | after cleanup, no-op write and bind succeeded | DOCUMENTED/FIXED workflow |
| 5 | `open_project` failed in ms with `worker_crashed`, no TIA process | Headless/Openness worker cannot launch TIA in this desktop session | User opens TIA GUI, MCP `bind_project` by exact path; attached mode supports writes | repeated successful binds | DOCUMENTED |
| 6 | Block read/write failed in online mode | Openness `ExportAsDocuments` not supported online | Go offline in GUI before block-level work | reads resume | DOCUMENTED |
| 7 | Large block read: `resultExceededItemCharLimit`, omitted, no hash → unwritable | 60k/180k default response budgets | `-MaxItemChars`/`-MaxDocumentChars` (env or wrapper params); hard cap: item ≤ document, document ≤ 1,000,000; invalid values kill upstream at startup; wrapper now logs upstream stderr on merge failure | 245k-char FB read with raised budgets | FIXED/DOCUMENTED |
| 8 | Hash drift after write / no-op XML reimport | Import regenerates IDs, DocumentInfo, line numbers | Always re-read for a fresh hash after **any** write; compile before the canonical re-read | repeated cycles | DOCUMENTED |
| 9 | Multiple TIA instances → ambiguous attach | Upstream refuses first-enumerated fallback | Bind by exact `.ap21` path; native `Connect-Project` filters by allowlist | dual-instance machine works | DOCUMENTED |
| 10 | Dashboard probe could not spawn its own server | Single-instance lock held by OpenCode-owned server | Documented; needs either OpenCode closed or lock-namespace redesign | dashboard HTTP serves, probe path limited | DOCUMENTED |

## 2026-12-11 — Phase 1/2 tool sweep issues

| # | Symptom | Root cause | Final solution | Verification | Status |
|---|---|---|---|---|---|
| 11 | `watch_table_write` dryRun **created** the table; create/delete sometimes hung minutes | `dryRun` ignored on create/export/import; TIA-side commit-then-no-return coupling | Honest previews (create/export/import), cache file delete-before-export, bounded driver timeouts, verify by list in fresh session | dryRun 2.0s/no creation; list clean | FIXED (hang: TIA-side, bounded) |
| 12 | `tia_portal_watch_table_list` dropped tables, warning "Export ... file already exists" | Stale `_ref/wt_cache/*.xml` file blocked Openness Export | Delete cache file before Export | Force table appears, no warnings | FIXED |
| 13 | `hmi_probe` 16k chars even for one item; dynamization attributes missing | Targeted modes dumped all tag tables/connections; `GetAttributeInfos()` throws on dynamizations | Skip bulk dumps in targeted modes; read PropertyName/Tag/PlcTag/ScriptCode directly | 2.7k chars; dynamization visible | FIXED |
| 14 | `set_start_screen` always failed (StartScreen/attribute missing) | Wrong object — start screen lives on `RuntimeSettings` | Use `hmi.RuntimeSettings.StartScreen` property/attribute, return previous value | set + restore verified | FIXED |
| 15 | `change_log baseline` returned `baseline: null` | `$dir.Name` on a DirectoryInfo string | `Split-Path $dir -Leaf` | baselines list correct | FIXED |
| 16 | `s7_debug diag/read` dumped raw Python traceback | No IP configured | Clean `validation_error` pre-check: arg → env → config | instant typed error | FIXED |
| 17 | `tia_portal_plc_sim compile` threw `-32603` when plcName omitted | Handler assigned to read-only `$toolArgs.plcName`; overallState read from wrong payload shape | Build args dict directly; parse overallState from text content | compile succeeds, state reported | FIXED |
| 18 | `format=source` apply on existing called FB: import committed but verification hung 300s, binding lost | One-off first-import/verification stall in attached GUI | On timeout: rebind (now automatic), re-read, compile, never blind retry; XML is the predictable write path for existing blocks | later identical source apply 2.7s | DOCUMENTED |
| 19 | Apply "success" but nothing changed on pure LAD | Wrapper forwarded only `.s7dcl` tail; FlgNet networks live in `.xml` section | `Normalize-UpstreamArgs` compares submitted `.xml` section with live block, forwards FULL document when different; hand-authored FlgNet topology still rejected → `.s7dcl` text edits for rung changes, GUI for new boxes/branches | symbol swap, series, negation, TON rung all landed | FIXED/DOCUMENTED |
| 20 | GRAPH applies report `postcondition_failed` though edit landed | Import regenerates document, verification hash differs | Never trust success flag for GRAPH: re-read + compile to confirm | token literal edit verified | DOCUMENTED |
| 21 | GRAPH step insertion rejected even with correct topology/renumbering/interface statics | GUI step insertion regenerates ~1,500 diff lines (RT_DATA offsets, counters) | GUI-first for new steps; MCP for textual edits only | 3 hand-made variants rejected, no corruption | DOCUMENTED |
| 22 | `create_block language=GRAPH` fails: "CompileUnit should not be empty" | Upstream limitation (dryRun previews fine) | Create GRAPH FB in TIA GUI, then edit via MCP | reproduced twice | DOCUMENTED |
| 23 | `hmi_write create_tag` symbolic DB-member `plcTag` fails at apply (both `PLC.DB.Member` and `DB.Member` forms); dryRun passes | Upstream/Openness cannot resolve symbolic DB-member paths in this project | Use PLC tag-table tags as PlcTag source, internal HMI tags, or GUI | 4 path forms tried | DOCUMENTED |
| 24 | `archive_project` apply: "not possible while project has unsaved changes" | TIA requirement | Save first (explicit user approval), then archive | dryRun previews, save→archive worked 7.9s | PROCEDURE |
| 25 | Whole write batches rejected with strict field errors (`plcPath`, `content` on create_block, missing `tableName`) | Upstream validates every op before running any | Read exact schemas from `tools/list`, name fields exactly; create_block creates an empty block, then fill with update_block_logic | schema-correct batches applied | DOCUMENTED |
| 26 | Package zip would ship GBs of backups/change_log and local allowlist paths | `package.ps1` zipped whole dist folder | Stage a clean copy (exclude backups/change_log/_ref/project exports), ship empty allowlist example, sync skill, verify extracted copy in isolated LogDir | zip 138 entries/3.5MB, verify healthy | FIXED |
| 27 | Upstream 4.6.0 worker `Acceso denegado` (WinError 5) on direct launch | Endpoint-protection reputation block on the new unsigned worker binary (4.3.0 launches fine) | Stay on bundled 4.3.0; ask IT for legitimate exclusion if upgrade wanted | both paths tested | IT |
| 28 | Read-only mode allowed `tia_portal_save`, screen_create, build_demo_screens, set_start_screen, dynamization_write; VCI/safety/S7 ungated | Mutation classification lists incomplete | Added tools to project/machine lists + arg-sensitive classification for VCI/safety/S7 | all 7 holes now refuse instantly, reads unaffected | FIXED |
| 29 | `get_project_status` grew with project history (demo 2k vs real project 16k chars, 155 history entries) | Payload includes full metadata/history | Prefer `tia_portal_session` (727c) for routine state; call status only when metadata needed | measured on real project | DOCUMENTED |
| 30 | XML path collapses at scale: 245k source → 13.5MB XML, >1M hard cap | Compiled networks duplicate SCL source in SimaticML | Source path for huge SCL blocks with raised budgets (22.5s edit verified); LAD/GRAPH docs >1M are GUI territory | read/edit/delete cycle clean | DOCUMENTED |
| 31 | Titles docs search surfaced classic-panel book for a Unified question | Panel-family ambiguity in titles ranking | Prefer RT Unified hits; confirm with fulltext phrase before citing | "scalar arrays" example | DOCUMENTED |
| 32 | First docs search per session ~4.5s | Catalog load tax | Batch doc lookups early; later searches ~0.3s | measured | DOCUMENTED |

## 2026-12-14/17 — Bitdefender ATC and PLCSIM V8 incidents

| # | Symptom | Root cause | Final solution | Verification | Status |
|---|---|---|---|---|---|
| 33 | 12:14 disinfection + 12:18 block of powershell.exe, hash `ATC.SuspiciousBehavior.1DF000274E32F7FC`; OpenCode restarted; all shell spawns denied | ATC scoring of UIAutomation desktop-tree walks during `tia_portal_plc_sim` against PLCSIM V8 with multiple PowerShell processes (the old Add-Type/P/Invoke cause was already removed) | Keep `-DisablePlcSim` for unattended/agent sessions; UIA only interactively, one short session, never parallel PowerShell-heavy work; IT exclusion is the legitimate fix; after block: stop PowerShell, wait for reboot, no retries | guard archive entry `atc-plcsim-uia-20261214` + user screenshots | IT/DOCUMENTED |
| 34 | Disinfection deleted root+dist server, worker exe, s7_config, dist allowlist; git checkout initially "Permission denied" | Real-time protection actively blocking recreation | After reboot, `git checkout -- <files>` worked; dist allowlist restored from root copy; verify root==dist and parse clean | files restored, hashes identical | RECOVERY ACTION |
| 35 | PLCSIM V8 `go_online` → `Incompatible`; GoOnline exception | Instance `20_PLC_SIM` had **no program downloaded**; blank simulated CPU identity did not match project; TCP probe misleading because instance in **PLCSIM (Softbus)** mode uses no TCP | User downloaded hardware via TIA GUI; then `go_online` succeeded (Offline → Online) in 13.3s; returned offline after proof | final test: state Online, goOffline clean | PROCEDURE |
| 36 | Host adapter change to instance subnet denied (`New-NetIPAddress` Access denied) | No admin rights (machine policy) | Not needed: Softbus mode does not use TCP; instance IP 192.168.0.1 is internal; adapter stays 192.168.20.253 | documented; no change attempted again | DOCUMENTED |
| 37 | Download blocked by "Download password for confidential PLC configuration data / Validate again" | Confidential-config-data password enabled but unset — **different secret** from PLC access-level password (full access/no protection) | Enter the same password twice in that dialog; manual: Online & Diagnostics → Functions → "Password to protect the PLC configuration data" → Set; CPU must be STOP (TIA asks to switch from RUN) | user completed download | PROCEDURE |
| 38 | `.253:102` TCP "open" misread as PLCSIM instance | `s7oiehsx64.exe` (Siemens S7 online host service) listens on 0.0.0.0:102 | Subnet scan: only .253 answers; Softbus instance never serves TCP; don't use TCP probe as Softbus proof | netstat PID 7360 | DOCUMENTED |

## 2026-12-17 — Skill eval discoveries

| # | Symptom | Root cause | Final solution | Verification | Status |
|---|---|---|---|---|---|
| 39 | `plc_read` of `MotorGraphDemo` now fails: "No document could be exported ... know-how-protected and cannot be exported" (both XML and s7dcl paths) | The GRAPH FB acquired know-how protection in the GUI after the December 14 tests (when it was readable with raised budgets); know-how protection blocks Openness export entirely, so no hash and no `plc_write` | Remove know-how protection in the TIA GUI (or accept that a protected block is read-only-invisible to MCP); re-test read with raised budgets after unprotecting. Do not attempt content writes on a protected block | eval case C02, message captured | PROCEDURE |
| 40 | First `bind_project` in a fresh server session failed with Openness "Security error / timed out"; retry succeeded in 3s | First-attach Openness dialog timing race — same class as #4/#5, not a regression | Retry once; native tools attach independently and remain usable; log as transient (no code change) | eval C00 then direct retry | DOCUMENTED |

Full eval evidence: `skill-eval-report.md` in this folder (11 expected
behaviors confirmed, no mutations, one new incident).

## 2026-12-17 — LAD/GRAPH harvest follow-ups

| # | Symptom | Root cause | Final solution | Verification | Status |
|---|---|---|---|---|---|
| 41 | Earlier GRAPH export failure was attributed to know-how protection (#39), but the user confirmed the block is **not** protected | The FB was **uncompiled** after GUI edits; an uncompiled GRAPH block fails both export paths with a misleading protection-style message | Compile first (`compile_check`), then re-read with raised budgets; confirm protection in the block's Properties if an export fails again | after compile: GRAPH read succeeded, 72 KB | FIXED (supersedes #39 attribution) |
| 42 | Cloned LAD network with a new `S7_NetworkTitle` was rejected at import | New multilingual title ID has no matching entry in `.s7res` | Clone the network with only `{ S7_Language := "LAD" }` (no title), change operands, insert before END_FUNCTION_BLOCK in the `.s7dcl` body | clone with `NE_Contact(in2 := 5)` applied, compiled 0 errors, landed | FIXED/DOCUMENTED |
| 43 | Full-document revert of a landed LAD clone rejected again (recurrence of #8) | Import regenerates interface metadata; stale source hash | Revert by replacing only the `.s7dcl` body with the saved original, keeping current `.xml`/`.s7res` and using the current hash | restore applied, compile 0, one NE_Contact confirmed | DOCUMENTED |

`references/programming/ladder-graph.md` now carries the harvested LAD
rung vocabulary (parallel wires, NE_Contact, MOVE, TON, S/R coils) and the
GRAPH BranchRef/AltBegin/SimBegin wiring with tested build rules.

| # | Symptom | Root cause | Final solution | Verification | Status |
|---|---|---|---|---|---|
| 44 | First `bind_project` in a fresh session failed with "Security error / timed out" (#40 recurrence) | First-attach Openness dialog timing | `Invoke-UpstreamTool` now retries **bind_project once** after 2s only for `worker_operation_failed` messages matching Security error/timed out; logs WARN | normal bind still succeeds; transient path not reproducible on demand | FIXED |
| 45 | `hmi_write create_tag` with dotted `plcTag` failed at apply while dryRun previewed success (#23) | Upstream `set_PlcTag` cannot resolve symbolic DB-member paths | Wrapper pre-flight guard rejects dotted/symbolic `plcTag` with a validation_error naming the three working alternatives, before any mutation; plain tags unaffected | guarded call rejected in 8s with typed error; plain-tag dryRun still previews | FIXED |

## 2026-11 — Original material-pool case (closed)

- Material-pool IO fields blank/brown: root cause was a PLC-side write/write race in a recipes FB plus the field's own BackColor script; fixed in the PLC with a guarded state machine and index-preserving copy. The apparent off-by-one between PLC and HMI element indices is the documented 1-based PLC / 0-based HMI mapping, **not** a bug. No HMI change was needed. Generic pattern details are in `../programming/hmi.md`; no recurrence.

## 2026-12-17 — Live-watch implementation findings

| # | Symptom | Root cause | Final solution | Verification | Status |
|---|---|---|---|---|---|
| 46 | MCP could only read all variables or one `--filter` substring; `s7_debug.py` itself already supports multiple names | Wrapper schema/handler never exposed CLI `names`, and CLI output was text only | Added `names` (array) + `structured` to `tia_portal_s7_debug`; forwarded as positional names for read/watch/snapshot and `--json` for machine-readable output; `name` falls back to `names[0]` for write/pulse | read with 2 names + structured reached the TCP connect (argparse clean); config still works | FIXED |
| 47 | S7 connect failures leaked a raw Python traceback to the AI | `connect()` exception uncaught in `s7_debug.main` | Catch and emit a clean `Cannot connect to PLC at <ip>:102 - <reason>` runtime error | typed failure returned from MCP | FIXED |

## 2026-12-17 — Watch-table generator implementation findings

| # | Symptom | Root cause | Final solution | Verification | Status |
|---|---|---|---|---|---|
| 48 | `watch_table_list` reported `entries=[]` for every table although the cached XML contained 16/3 entries | SimaticML element names are fully qualified (`SW.WatchAndForceTables.PlcWatchTableEntry`); XPath matched only the short `local-name()` | Use `contains(local-name(),"PlcWatchTableEntry")` / `PlcForceTableEntry` in `Get-WatchTableXmlEntries` | fresh-session list: MotorWatch 16 entries, generated table 3 entries | FIXED |
| 49 | New TCP single-adapter instance `PLC_1_WATCH` connected at TCP 102 but CPU was STOP and DB3/DB4 did not exist | Instance created fresh without a program download (mode change itself does not erase a program, but this was a new instance) | User must download MotorDemo to that instance from TIA GUI before live S7 reads; MCP cannot download for an attached GUI | `s7 diag`: CPU1500 (PLCSIM), state STOP, DB reads 0x0a | PROCEDURE |
| 50 | All `s7_debug` calls failed with "property 'name' not found" after adding a `names[0]` fallback | JSON toolArgs PSCustomObject is read-only; assigning `$toolArgs.name` throws | Compute `$effectiveName` locally and use it for policy checks and CLI args; never assign to toolArgs | diag/read/generate flows succeeded after fix | FIXED |

## 2026-12-17 — Live write/delta proof findings

| # | Symptom | Root cause | Final solution | Verification | Status |
|---|---|---|---|---|---|
| 51 | `s7_debug operation=restore` refused: "MaxRate is not in allow_write" — the undo path was blocked by the same policy as new writes | Restore replays whole auto-snapshot (19 variables, incl. safety-name matches); allow_write/safety check applied to it | Restore is now exempt from allow_write/safety policy (still requires reason and dryRun=false); `s7_debug` marks restored writes with `restore=True` so `_write_one` skips the check | restore applied, RawSetpoint back to 0.0 | FIXED |
| 52 | `structured=true` output still mixed a `connected to …:102` line with JSON | Connect message printed unconditionally | Suppress the connect line in JSON mode | read/watch output is pure JSON lines | FIXED |

Live proof (PLC_1_WATCH, TCP/IP Single Adapter, X2 `192.168.20.20`):
`s7 diag` → CPU 1515TF-2 PN RUN, DB3 35 bytes / DB4 1 byte readable;
`read(names=[Enable,RawSetpoint,FaultCode,MotorEnable], structured=true)`
→ all four values; `watch` 6 JSON samples; guarded write
dryRun 0.0→42.0 preview, apply 42.0, delta watch showed `0.0->42.0`,
restore returned 0.0.

## 2026-12-17 - Live channel router (multi-transport live variable access)

| # | Symptom | Root cause | Final solution | Verification | Status |
|---|---|---|---|---|---|
| 53 | S7comm live reads/writes stop working the moment a plant CPU has "Permit access with PUT/GET communication from remote partners" disabled (the default) | That CPU option is the documented gate for TCP-102 client access; by default read/write access exists only for connections configured or programmed on **both** sides (S7-1200 functional description, "Restriction of communication services", page 64) | Do not depend on one channel: `tia_portal_live_router` (tools/s7/live_router.py) probes s7comm -> OPC UA -> Web API in preference order, states why each unavailable channel is unavailable with the fix, then runs read/watch/snapshot/write/restore over the first channel that answers (or a pinned one). Same dryRun/allow_write/reason/safety/journal/restore contract on every channel | live router verified against PLCSIM (probe, read, write dryRun+apply, restore) and against local stubs for the other two transports; selftest 22/22 | FIXED |
| 54 | OPC UA transport needed a client library; the machine has no OPC UA package preinstalled | asyncua is a pure-Python optional dependency, not vendored | `live_router.py` imports `asyncua.sync.Client` lazily; probe reports "asyncua is not installed. Fix: python -m pip install asyncua" and keeps the channel listed as unavailable instead of failing the whole call | probe text; transport read/write verified against a local asyncua server | DOCUMENTED |
| 55 | The raw asyncua `Client` is asyncio-based; calling `client.connect()` from sync code returned a coroutine and nothing worked | Wrong facade for synchronous scripts | Use `from asyncua.sync import Client` (thread-backed sync wrapper); keep `from asyncua import ua` only for type constants | read/write/restore through the router over a local OPC UA server | FIXED |
| 56 | Web API method names could not be verified in the offline documentation corpus | the Siemens "Webserver" function manual (entry 59193560) is not part of the corpus; the local STEP 7 books document only the endpoint (POST https://<ip>/api/jsonrpc) and the JSON-RPC 2.0 shape, and name `Syslog.Browse`, `Plc.ReadOperatingMode`, `Api.GetTickets`, `Api.GetTicketStatus`, `Api.CloseTicket` | method names live in `live_channels.json` under `webapi.methods` (Api.Login/Logout/Read/Write, Plc.ReadOperatingMode), flagged in the config `_note` as coming from the function manual and editable; the JSON-RPC transport itself was verified against a local stub using exactly those names | stub test: login -> read -> write -> error propagation -> logout; unresolved variable and missing-credential paths | DOCUMENTED |
| 57 | Watch table could not be assigned to the web server: "Operation cannot be performed when the web server is disabled" | the web server is off in the CPU properties of the demo project; the assignment API is correct but preconditioned | `tia_portal_watch_table_web_enable` returns this as an `engineering_rejected` failure with the fix (CPU properties > Web server > General: activate web server, HTTPS only, compile and download), and `operation=open` lists the current web-server watch-table rules | service resolution on an S7-1500 confirmed (WatchAndForceTableAccessManager, WatchtableAccessRules, Create(PlcWatchTable, WatchAndForceTableAccess)); clean rejection while the server is disabled | FIXED |
| 58 | First version of the web-enable tool failed with three different type errors in a row | service namespace (`SW.Blocks.WatchAndForceTableAccessManager` vs the real `HW.Features.WatchAndForceTableAccessManager`), the access enum (`ReadWrite` vs the real `Write` = TIA UI "Read/Write"), `GetService`/`Create` call shapes, and the watch-table lookup (`BlockGroup.Blocks` vs `PlcSoftware.WatchAndForceTableGroup.WatchTables`) | resolved each against the Openness API manual page 252 and V21 `Siemens.Engineering.Step7.dll` reflection: service `Siemens.Engineering.HW.Features.WatchAndForceTableAccessManager`, enum `None/Read/Write` (Write = Read/Write), generic `GetService[type]` via `Invoke-GetService`, `Create(PlcWatchTable, WatchAndForceTableAccess)` | assignment reached the real engineering rejection (row 57) instead of a type error | FIXED |
| 59 | Router read/watch/snapshot with no `names` crashed with `TypeError: NoneType is not iterable` after an OPC UA channel selection | `s7_debug` defaults to "all variables in the config"; the router passed `None` straight into the transports | resolve names to the full `s7_config.json` variable list when none are requested, on every channel | opcua snapshot/read without names | FIXED |
| 60 | Sub-command options were silently dropped: `live_router.py --json probe` produced text and `--reason` after the subcommand disappeared | argparse copies the whole sub-namespace back, so subparser defaults overwrite values given before the subcommand | the same options exist on the main parser (dest prefix `g_`) and on every subparser; both are merged after parsing | JSON probe and reason-carrying restore verified | FIXED |
| 61 | OPC UA write test failed with `struct.error: required argument is not a float` | the raw value string was packed as the S7 type without conversion | `_ua_value()` converts bool/int/float per the variable's S7 type before building the Variant | write 42.5 to a REAL, then read back 42.5 | FIXED |
| 62 | Writing a tag over OPC UA failed with `BadNotWritable` on the test server | test-server setup detail, not a client defect (a real CPU only allows writes to HMI/OPC UA-writable tags) | test stubs call `set_writable()` on every variable, matching a real CPU with writable tags | selftest writes and restores | DOCUMENTED |

| 63 | CPU web server was off, so no watch table could be assigned and no Web API channel existed ("Operation cannot be performed when the web server is disabled") | the CPU property "Activate web server on this module" is off by default and is not touched by any tool | `tia_portal_cpu_web_enable` sets the Openness attribute `WebserverActivate` on the CPU device item (verified on CPU 1515TF-2 PN V2.9: `attr_read` round-trip False -> True, `WebserverHttpsOnly` already True); assignment then commits. Hardware change: save + compile hardware + download before the CPU serves it | attr_read round-trip; then `watch_table_web_enable open` shows the rule; compile Success / 0 errors | FIXED |
| 64 | `WatchTableAccessRule` access level always read back as an empty string, and setting it failed with "property not found on this object" | the property is named `Access` (type `WatchAndForceTableAccess`); the Siemens prose uses the type name, which misleads | read/set `$rule.Access`; `Create(PlcWatchTable, WatchAndForceTableAccess)` takes the level at creation time | `open` now reports `access=Write` for MotorWatch after `Create(table, Write)` | FIXED |
| 65 | Watch-table assignment to the web server committed but the MCP call never returned | same commit-then-hang shape as watch-table create/delete (entry 48): the Openness call returns nothing to the stdio caller | bound the driver timeout, then verify with `operation=open` in a fresh session instead of trusting the return value | fresh-session `open` showed MotorWatch assigned with access Write | PROCEDURE |
| 66 | OPC UA channel not usable on the demo CPU | `OpcUaPurchasedLicense = 0` on the CPU (the S7-1500 OPC UA server needs a purchased runtime license), and TCP 4840 is closed | reported by the router probe as a closed endpoint with the activation/licensing fix; the attribute is also surfaced by `tia_portal_cpu_web_enable` so the operator sees it without a docs search | probe output; attr_read on the CPU item | DOCUMENTED |

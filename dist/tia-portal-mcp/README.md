# TIA Portal MCP server — portable package (1.2.0)

A local (stdio) MCP server for Siemens TIA Portal. It exposes **46 tools** to any MCP
client: 19 upstream tools from `TiaMcpServer` and 27 in-house tools for HMI screen design,
animation, script modules, watch tables, CAx exchange, project status, the F-program
(safety) session, PLCSIM Advanced control, online operations and per-project password
status — the documentation tools among them work with no TIA at all.

Written in PowerShell, so there is nothing to compile and no binary to trust.

Version 1.2.0 adds the guardrails that make it safe to point at a real machine: access
modes, a fail-closed pre-edit backup, no implicit saves, destructive-call guards, a
persistent log, online operations, and the offline documentation search.

---

## Requirements

| Requirement | Needed for | Notes |
|---|---|---|
| Windows 10/11 | everything | PowerShell 5.1 is built in |
| TIA Portal V15-V21 (Openness) | the 27 in-house tools | the installer auto-detects `Portal V*\PublicAPI\V*\net48` |
| .NET runtime 8/10 + `dotnet` on PATH | the 19 upstream tools | runs the **bundled** `TiaMcpServer.dll`; nothing is installed globally |
| PLCSIM Advanced | `tia_portal_plc_sim`, `tia_portal_online` | optional; the other tools work without it |
| Offline docs corpus | `tia_portal_docs_*` | optional; see *Offline documentation* |
| Claude Code | client | or any other MCP client |

The server starts and answers `tools/list` even when TIA Portal, .NET or the docs corpus
is missing — the affected tools return a clear error instead of the process dying.

**Openness permissions on the target PC.** The account that runs the MCP server must be
a member of the local Windows group **`Siemens TIA Openness`** (created by TIA Portal),
or Openness calls will be refused even when the project is allowlisted. Adding the user
to that group requires a sign-out/sign-in (or restart) to take effect. If you cannot
change group membership, the first attach will also need the *Openness access* prompt
answered — see the safety model below.

---

## Install

To regenerate the zip from the repository (it is intentionally gitignored), run
`powershell -NoProfile -ExecutionPolicy Bypass -File package.ps1` in the repo root. It
syncs the tracked scripts into `dist\tia-portal-mcp\`, rebuilds `tia-portal-mcp-1.2.0.zip`
and verifies the *extracted* copy (expect `40 tools` and `RESULT: healthy`). Use this
after any source edit or if untracked files disappear.

1. Copy the whole folder to the target PC.
2. Double-click **`install.cmd`**, or run:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File install.ps1 -ProjectPath "D:\TiaProjects\Demo\Demo.ap21"
```

`install.ps1` will:

- copy the server to `%LOCALAPPDATA%\TiaPortalMcp` (override with `-InstallDir`)
- clear Mark-of-the-Web on the copied files
- create `allowed_projects.json` seeded with `-ProjectPath`
- use the bundled upstream server — **no global `dotnet tool install`**
- register the server with Claude Code (`claude mcp add --scope user`)
- run a self-test and print the tool count

### Parameters

| Parameter | Default | Meaning |
|---|---|---|
| `-ProjectPath` | none | project(s) to allowlist; repeatable via `-ProjectPath a.ap21,b.ap21` |
| `-InstallDir` | `%LOCALAPPDATA%\TiaPortalMcp` | where the server is installed |
| `-WorkspaceRoot` | the install dir | folder that file-writing tools may touch |
| `-AccessMode` | `read-write` | `read-only` refuses every mutation |
| `-DocsRoot` | none | offline documentation corpus (see below) |
| `-Scope` | `user` | Claude Code scope: `user`, `project` or `local` |
| `-NoRegister` | off | skip Claude Code registration |
| `-SkipVerify` | off | skip the self-test |

---

## Claude Code configuration

`install.ps1` runs this for you:

```powershell
claude mcp add --scope user tia-portal -- powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\Users\<you>\AppData\Local\TiaPortalMcp\tia-portal-mcp-server.ps1" -AccessMode read-write
```

If you prefer a project-scoped `.mcp.json`, copy `claude\mcp.json.example` to your
project root as `.mcp.json` and fix the path:

```json
{
  "mcpServers": {
    "tia-portal": {
      "command": "powershell.exe",
      "args": [
        "-NoProfile", "-ExecutionPolicy", "Bypass",
        "-File", "C:\\Users\\<you>\\AppData\\Local\\TiaPortalMcp\\tia-portal-mcp-server.ps1",
        "-AccessMode", "read-write"
      ]
    }
  }
}
```

Check it with `claude mcp list` (expect `Connected`), or `/mcp` inside Claude Code.

---

## Server switches

| Switch | Default | Meaning |
|---|---|---|
| `-AccessMode` | `read-write` | `read-only` refuses every mutating call (native and upstream) |
| `-NoBackup` | off | skip the automatic pre-edit project backup |
| `-BackupRetention` | `10` | how many automatic backups to keep |
| `-DocsRoot` | none | offline documentation corpus (also `$env:TIA_DOCS_ROOT`) |
| `-NoAutoApproveOpenness` | off (auto-approval **on**) | leave TIA's "Openness access" prompt for a human instead of answering it automatically |
| `-DisablePlcSim` | off | make `tia_portal_plc_sim` fail immediately without any UI Automation. Use this on machines where endpoint protection flags the desktop-wide window scan (see below). |
| `-LogDir` | `%LOCALAPPDATA%\TiaPortalMcp\logs` | where the diagnostic log is written |
| `-Trace` | off | mirror diagnostics to stderr (stdout stays pure JSON-RPC) |
| `-WorkspaceRoot` | the script folder | folder that file-writing tools may touch |

---

## Safety model

The server is deliberately narrow. Every point below is enforced in code, not by
convention.

**Project allowlist.** `allowed_projects.json` lists the only `.ap21` files that may be
opened, bound, saved or archived. An empty list blocks everything.

**Workspace root.** Tools that write files (exports, script modules, CAx) refuse any
path outside `-WorkspaceRoot`.

**Attach only.** It attaches to an *already open* TIA GUI instance; it never launches
TIA Portal itself, so it cannot disturb other projects you have open.

**Openness access prompt.** The first time an Openness client attaches, TIA Portal shows
a modal *"Openness access"* dialog and blocks the attach until someone clicks
*Yes to all*. An MCP server has no UI, so every tool would time out. By default the
server watches for that dialog from a background runspace and answers it with
*Yes to all* — which makes TIA remember the authorisation, so later attaches do not
prompt at all. It only answers prompts naming an application this server owns (the
PowerShell host or the bundled Openness worker); a prompt from any other application
is logged for a human and left untouched. Pass `-NoAutoApproveOpenness` to disable this
and click *Yes to all* yourself. Note the prompt is a *child* of the TIA main window, so
it is invisible to a desktop-level window scan; that is why the server walks the TIA
window's descendants.

**Access mode.** `-AccessMode read-only` is enforced twice: the upstream server is
launched with `--access-mode read-only` (which hides 11 of its 19 tools), and every
mutating native tool is refused here before it can touch anything. The refusal names the
tool and tells you how to lift it:

```
'tia_portal_device_delete' changes the project, but this server is running in
read-only mode. Restart it with -AccessMode read-write to allow changes.
```

Read-only-safe operations stay available: `plc_sim status|compile` and
`online state|interfaces`.

**No implicit saves.** No tool calls `project.Save()` behind your back. Mutations stay in
memory and every response says `saved=false` with a hint to call `save_project`. You
decide when the project on disk changes — which also means an accidental edit is
discarded by closing the project without saving.

**Pre-edit backup, fail-closed.** Before the first mutation of a session the whole
project folder is copied to `backups\<name>-pre-edit-<timestamp>` (a plain folder copy:
it needs no Openness binding, so it also works when TIA is in a state where the archive
API refuses to cooperate — exactly when a backup matters). The newest 10 are kept
(`-BackupRetention`). If the backup cannot be taken, **the mutation is refused**;
`-NoBackup` overrides that.

**Destructive calls are gated.**

| Tool | Guard |
|---|---|
| `tia_portal_design_screen` | refuses to wipe a non-empty screen unless `wipe=true` |
| `tia_portal_screen_item_write` (`delete`) | disabled; needs `TIA_MCP_ALLOW_SCREEN_ITEM_DELETE=1` because Openness `Delete()` on Unified screen items has hung TIA for 180 s+ |
| `tia_portal_watch_table_write` (`delete`) | needs `confirm=true` |
| `tia_portal_device_delete` | needs `confirm=true` |
| `tia_portal_online` (`download`) | needs `confirm=true`; it overwrites the program in the CPU |
| `device_delete`, `cax_import`, `retrieve_from_archive`, `watch_table_write`, `online download/go_online` | support `dryRun=true` to report what would happen without doing it |

**No network.** Nothing is sent anywhere.

### Logging

Diagnostics never go to stdout (stdout carries JSON-RPC only). They go to
`%LOCALAPPDATA%\TiaPortalMcp\logs\server-YYYYMMDD.log`, rotated daily and pruned after
7 days. Every mutation decision, backup and tool error is recorded there, so a session
can be reconstructed afterwards. `-Trace` mirrors the same lines to stderr.

---

## Offline documentation

`tia_portal_docs_search` and `tia_portal_docs_read` search a local copy of the TIA Portal
Information System (662 books, ~91 000 pages, ~4.5 GB) with no TIA Portal, no Openness
and no network. Both tools work in read-only mode.

Point the server at the corpus with `-DocsRoot`, the `TIA_DOCS_ROOT` environment
variable, or by dropping it in one of these folders (first hit wins):

```
<WorkspaceRoot>\tia_docs_full
<WorkspaceRoot>\docs
<WorkspaceRoot>\..\tia_docs_full   (dist parent - when running the dist copy)
<WorkspaceRoot>\..\..\tia_docs_full (repo root - default output of scripts\siemens-docs)
%LOCALAPPDATA%\TiaPortalMcp\docs
```

Expected layout — the format the offline docs downloader produces:

```
<root>\en-US\INDEX.md                       book catalog
<root>\en-US\<book folder>\index.csv        page catalog of that book
<root>\en-US\<book folder>\<book>_full.md   all pages, each as "# <order>. <title>"
```

The page catalog (~91k page titles) is parsed once and cached as TSV in
`%LOCALAPPDATA%\TiaPortalMcp\cache`, so the first search of a session costs a few
seconds and later ones are instant.

```
tia_portal_docs_search query="TOF off-delay" version=v21
  1. ---( TOF )---: Start off-delay timer (S7-1200, S7-1500, S7-1200 G2)
     book: LAD (S7-1200, S7-1500, S7-1200 G2)   [STEP 7, v21]   page 29 of 192
     read: path="en-US\121_v21_LAD (...)\121_v21_LAD (...)_full.md" page=29

tia_portal_docs_read path="en-US\121_v21_LAD (...)\121_v21_LAD (...)_full.md" page=29
```

- `mode=titles` (default) ranks page titles first — that is where the real subjects live
  — then book titles.
- `mode=fulltext` greps inside the books, best candidates first, and keeps scanning other
  books when no title matches. Inline base64 screenshots are skipped.
- `version=v21` filters out the v19/v20 duplicates the corpus also carries.
- Nothing outside the corpus root is ever read.

---

## Tools

**Upstream (19)** — `get_project_status`, `browse_project_tree`, `bind_project`,
`network_read`, `plc_read`, `hmi_read`, `read_cross_references`, `vci_read`,
`compile_check`, `network_write`, `plc_write`, `hmi_write`, `vci_write`,
`open_project`, `create_project`, `save_project`, `save_project_as`,
`archive_project`, `close_project`

**In-house (31)** - `tia_portal_status`, `tia_portal_save`, `tia_portal_design_screen`,
`tia_portal_screen_create`, `tia_portal_build_demo_screens`, `tia_portal_hmi_probe`,
`tia_portal_set_start_screen`, `tia_portal_animate_screen`, `tia_portal_script_export`,
`tia_portal_script_import`, `tia_portal_attr_read`, `tia_portal_watch_table_list`,
`tia_portal_watch_table_write`, `tia_portal_block_source_bulk`, `tia_portal_library_list`,
`tia_portal_cax_export`, `tia_portal_cax_import`, `tia_portal_settings_list`,
`tia_portal_screen_item_write`, `tia_portal_device_delete`,
`tia_portal_retrieve_from_archive`, `tia_portal_password_status`,
`tia_portal_safety_login`, `tia_portal_plc_sim`, `tia_portal_online`,
`tia_portal_s7_debug`, `tia_portal_s7_config`, `tia_portal_change_log`, `tia_portal_vci`,
`tia_portal_preflight`, `tia_portal_session`

**Documentation (2)** — `tia_portal_docs_search`, `tia_portal_docs_read`

`tia_portal_plc_sim` operations: `compile`, `status`, `start_instance`,
`fill_instance`, `power_on`, `power_off`, `run_cpu`, `stop_cpu`,
`online_access_on`, `online_access_off`.

`tia_portal_s7_debug` is the live-value bridge: `config`, `setip`, `read`, `watch`,
`snapshot`, `write`, `pulse`, `reset`, `diag`, `dump`. It shells out to the bundled Python
S7 client under `tools\s7\`, takes an optional `ip` override, and requires Python 3 on
PATH. `watch` supports `delta` + `baseline` to print only changes against a saved
`snapshot`; `snapshot` accepts `file`. See *Live PLC debugging* below.

`tia_portal_s7_config` regenerates `s7_config.json` from the bound project: it exports
every standard-layout DB and every UDT (`SW.Types.PlcStruct`) as SIMATIC ML, then calls
`tools\s7\generate_config.py` to resolve UDT references, flatten inline structs/UDTs into
dotted paths and arrays into indexed paths, and compute S7 byte/bit offsets (TIA does not
export offsets). `maxArrayElements` bounds expansion. IP/rack/slot and the write policy
are preserved from the previous config, and optimized DBs are reported as skipped.

`tia_portal_safety_login` operations: `status`, `login`, `logoff`, `lock`, `unlock`.
It reports whether the PLC has an F-program password and whether the session is logged on
to the safety offline program, which Openness requires before an F-block may be changed.
The password is never a tool argument; it is read from the same per-project store under a
separate `safety` key (see *PLC configuration passwords*).

### Online operations

`tia_portal_online` drives the CPU through the attached TIA instance:

- `state` and `interfaces` are read-only-safe. `state` also reports `downloadAvailable`
  (true on TIA V21 for an attached GUI).
- `configure` selects a PC interface and a target interface. **Virtual adapters are
  never selected automatically** — that would send the connection to a VMware/VirtualBox
  NIC or to the PLCSIM "virtual ethernet adapter" (the NIO path, not the Softbus). The
  order is: an explicitly named `pcInterface`, then PLCSIM over Softbus, then an
  interface belonging to a mode called "Softbus", then the *only* physical interface.
  Anything else **fails closed** with the list of available interfaces; start PLCSIM
  Advanced for the Softbus path or pass `pcInterface` explicitly. A `dryRun` reports the
  chosen interface in `selectedBecause`.
- `go_online` answers the certificate prompt with *Trusted*, the same way the GUI does,
  and reports the resulting state. `Incompatible` and `Protected` come with the usual
  cause: the confidential PLC configuration password is not set in the PLC properties,
  or the CPU needs a higher access level.
- `download` needs `confirm=true` and supports `dryRun`. It uses TIA's `DownloadProvider`
  on the attached instance; if TIA does not expose one for the attached client, the tool
  reports that explicitly instead of pretending to work. `dryRun` still reports the
  interface it would use and never changes the CPU.

---

## PLC configuration passwords (one per project)

Protected S7-1500 CPUs can ask Openness for a password during Go Online / Download
(and the confidential-configuration-data warning can block compilation). The server
can answer those prompts from a **per-project** store:

- **Dashboard** (developer machine): *PLC configuration passwords* — one form per
  allowlisted project. Save, Show/Hide, or Clear. The UI only shows *stored* / *not set*,
  never the password.
- **Target PC**: run `set-project-password.ps1 -ProjectPath "D:\...\Demo.ap21"`;
  it prompts securely and never echoes the password. Use `-Clear` to remove it.

Storage is `%LOCALAPPDATA%\TiaPortalMcp\project-secrets.json`: DPAPI-encrypted for the
current Windows user, with the project path used as entropy (a blob cannot be moved to
another project) and an ACL restricted to that user. Nothing leaves the machine. The
server reads the entry for the currently bound project and calls
`SetPassword(SecureString)` when TIA raises a password-bearing legitimation prompt;
TLS trust prompts are still answered with *Trusted*. Check it with
`tia_portal_password_status` (`configured`, `decryptable` — never the secret itself).

**Scope:** this store *answers prompts*; it does not change the project's protection
settings. The *access level* password cannot be changed from an attached client
(`PlcAccessLevelProvider.SetPassword()` fails with "Cannot set password for the access
level"), but the **confidential PLC configuration data password is the master secret**
and Openness can set it through
`cpuDeviceItem.GetService<Siemens.Engineering.HW.Features.PlcMasterSecretConfigurator>()`
(`Protect`, `ChangePassword`, `Unprotect`, `Reset`, plus `MasterSecretConfiguration` to
read the current state). The Demo project needed exactly that: the hardware compile failed with
two password/certificate errors until `Protect()` had been called, after which it
compiled with 0 errors and the PLC communication certificate was generated.

The store holds a second, deliberately separate secret per project: the **F-program
(safety) password** used by `tia_portal_safety_login` before an F-block may be changed.
It lives under the key `safety|<project path>`, so it can never be confused with the PLC
configuration password (bare project path key). Store it with:

```powershell
powershell -NoProfile -ExecutionPolicy RemoteSigned -File set-project-password.ps1 `
    -ProjectPath "D:\TiaProjects\Demo\Demo.ap21" -Kind safety
```

Both kinds are different passwords by design; setting one never overwrites the other.
Openness cannot set or revoke the F-program password from a client in this project either
(`SafetyAdministration` is only used to log on), so that password is still created in the
TIA GUI.

---

## Running with Bitdefender (or any endpoint protection)

This package is designed to install cleanly on a machine with Bitdefender:

- **Advanced Threat Control (ATC)** on some installations flags the *behaviour* of UI
  Automation, not just files. Two features are therefore opt-out: the Openness prompt
  approver keeps a background runspace that enumerates all top-level windows
  (`-NoAutoApproveOpenness`), and `tia_portal_plc_sim` walks the PLCSIM window tree
  (`-DisablePlcSim`). On a machine with strict ATC, pass both switches and answer the
  one-time "Openness access" prompt in the TIA GUI by hand. Without them, ATC can
  disinfect the `powershell.exe` process and force an endpoint reboot.
  After any such block, PowerShell stays denied until the machine reboots.
- **The upstream Openness worker** `vendor\upstream\openness-worker\TiaMcpServer.OpennessWorker.exe`
  is unsigned and is sometimes quarantined. If `bind_project` reports `worker_crashed`,
  restore that file from the 1.2.0 zip before retrying — the rest of the package is unaffected.
- **No executable we build.** Everything authored here is `.ps1` / `.cmd` text plus
  `.dll` data, so there is no newly compiled binary for heuristics to flag. A freshly
  built `.exe` installer *is* blocked on such machines (verified: "Access denied" on
  launch). The only `.exe` in the package is the upstream Openness worker described
  below.
- **No global install.** The upstream server ships in `vendor\upstream\` and runs as
  `dotnet <that dll>`; nothing is written to `~\.dotnet\tools`.
- **No downloads.** Setup works fully offline.
- **No writes outside two folders.** `%LOCALAPPDATA%\TiaPortalMcp` and the workspace root.

If Bitdefender still blocks something, add these as exceptions
(*Protection > Antivirus > Settings > Manage exceptions*):

```
%LOCALAPPDATA%\TiaPortalMcp
<your workspace root>
```

Two things are worth knowing:

- **The one binary in this package.** `vendor\upstream\openness-worker\TiaMcpServer.OpennessWorker.exe`
  ships inside the upstream `TiaMcpServer` package, is unsigned, and is used by the
  upstream tools that talk to Openness out of process. Bitdefender has blocked this
  exact file on the machine this package was built on — it left behind a
  `TiaMcpServer.OpennessWorker.exe.blocked.bak` copy in the NuGet store. If that
  happens on your machine, the 21 native tools keep working and the upstream
  Openness-dependent tools fail; add the install folder to Bitdefender's exceptions
  to restore them. (The stray `.blocked.bak` file was deleted from this package.)
- Bitdefender's **ransomware protection** guards Desktop and Documents. Keep the
  workspace root outside those folders (the default, `%LOCALAPPDATA%\TiaPortalMcp`,
  is already outside) if file-writing tools misbehave.
- If the zip was downloaded or emailed, run `Unblock-File` — the installer does this
  automatically for the package files, but a `.ps1` opened by hand may still prompt.

## Troubleshooting

| Symptom | Fix |
|---|---|
| `MCP server failed` in `claude mcp list` | run `verify.ps1`; it prints the exact handshake failure |
| Only 20 tools | upstream missing: re-run `install.ps1` so `vendor\upstream\` is present (nothing is installed globally) |
| `Openness is not available on this machine` | TIA Portal not installed, or set `TIA_OPENNESS_API_DIR` to `...\Portal V21\PublicAPI\V21\net48` |
| An Openness tool hangs for minutes | TIA is waiting on the modal *Openness access* prompt. The server answers it automatically by default; if you passed `-NoAutoApproveOpenness`, click *Yes to all* in the TIA GUI (the dialog is a child of the TIA main window, not a separate window). Check the server log for `openness: attaching...` with no matching `attach returned`. |
| `Project access denied` | add your `.ap21` to `allowed_projects.json` |
| `No TIA Portal process holds an ALLOWED project` | open the project in the TIA GUI first |
| `Automatic backup failed ... Refusing to modify the project` | the project folder could not be copied; free some space, or pass `-NoBackup` if you have your own backup |
| `changes the project, but this server is running in read-only mode` | restart with `-AccessMode read-write` |
| `go_online` returns `Incompatible` | the confidential PLC configuration password (master secret) is not set, or the CPU needs a higher access level. Check `PlcMasterSecretConfigurator.MasterSecretConfiguration` on the CPU device item and compile the hardware again; also try `Configuration.EnableLegacyCommunication = true` for FW 2.9 CPUs. Openness strips the reason, so the GUI's *Online & diagnostics* remains the reference |
| `download` fails with `Loading or overloading fail-safe data in Openness is not permitted` | the project contains an F-program: Openness cannot load fail-safe data at all. Do the first download in the TIA GUI; `CompareToOnline` and the watch-table tools still work afterwards |
| `download` fails with `Difference between the configured serial numbers in the Safety Administration Editor` | the offline safety serial numbers do not match the target CPU (typical for a freshly created PLCSIM instance). Accept or update them in the GUI's Safety Administration before downloading |
| TIA asks for a PLC password during Download | the server answers from the per-project store; if none is configured you will see the prompt in the GUI. Store it as described above. |
| `No PC/target interface matched` | no safe interface was selected: virtual adapters are never chosen automatically. Start PLCSIM Advanced for the Softbus path, or pass `pcInterface` explicitly (see `interface=interfaces`). |
| `No documentation corpus is configured` | pass `-DocsRoot`, set `TIA_DOCS_ROOT`, or drop the corpus in `%LOCALAPPDATA%\TiaPortalMcp\docs` |
| Server exits immediately | it is meant to be launched by an MCP client, not by double-click |

Run `powershell -NoProfile -ExecutionPolicy Bypass -File verify.ps1` at any time for a
full self-test. Details of a session are in
`%LOCALAPPDATA%\TiaPortalMcp\logs\server-YYYYMMDD.log`.

---

## Uninstall

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File uninstall.ps1
```

Removes the Claude Code registration and, with `-RemoveFiles`, the install folder.

---

## Notes on packaging

The MCP server is intentionally **not** shipped as a compiled `.exe`:

- TIA Openness assemblies are part of your TIA Portal installation and are not
  redistributable, so a compiled server would still need TIA installed.
- A fresh unsigned executable is exactly what endpoint protection flags. A `.ps1`
  launched by `powershell.exe` has no new hash to quarantine.
- The server logic needs no compilation, so an `.exe` would only add risk.

`build_exe.ps1` can still wrap this folder with the Windows built-in IExpress into
`Install-TiaPortalMcp.exe`. That was tested on a Bitdefender machine and the resulting
`.exe` was denied execution ("Access denied"), so **do not use it where endpoint
protection is active** - use the zip and `install.cmd`.

---

## Live PLC debugging (optional S7 client)

The Openness API in TIA V21 cannot read live variable values and the watch-table grid is
not exposed through UI Automation. For live reads/writes the package includes a small
Python S7comm client under `tools\s7\`. It talks to the PLC over TCP port 102, so the
same commands work with a real PLC - no PLCSIM dependency and no screenshots.

Files: `tools\s7\s7_debug.py`, `tools\s7\s7_config.json`, `tools\s7\snap7\` (vendored
python-snap7). Python 3 is required; there is no global install.

Change the device IP in one place, or override it per call:

```powershell
python tools\s7\s7_debug.py setip <PLC-IP>      # persists in s7_config.json
python tools\s7\s7_debug.py --ip 10.0.0.5 read     # one-off override
$env:S7_PLC_IP = '<PLC-IP>'                     # environment override
```

Everyday commands (run from the package folder):

```powershell
python tools\s7\s7_debug.py config
python tools\s7\s7_debug.py diag                       # CPU identity, state, DB readability
python tools\s7\s7_debug.py read                       # all 19 variables once
python tools\s7\s7_debug.py watch --interval 1 --count 10
python tools\s7\s7_debug.py snapshot                    # baseline of every watched value
python tools\s7\s7_debug.py watch --delta --interval 0.5 --count 10
python tools\s7\s7_debug.py snapshot --file C:\temp\before.json
python tools\s7\s7_debug.py write RawSetpoint 800
python tools\s7\s7_debug.py pulse Ack 0.5
python tools\s7\s7_debug.py reset                      # Ack + MotorEnable
python tools\s7\s7_debug.py dump --group input         # hex + float scan of a DB
```

`s7_config.json` holds the IP, rack/slot, DB numbers, read sizes and every variable's
byte/bit/type. Generate it for a new project with the MCP tool `tia_portal_s7_config`
(bind the project first), then adjust `plc_ip` with `setip` if needed.
The generator walks all standard-layout DBs, computes offsets and reports which DBs are
unreadable by an S7 client. `REAL`/`DWORD` align to even byte offsets in S7 standard DBs.
Reads are chunked to 200 bytes per request, so large DBs work. Variables can be addressed
by full name (`DB_AdvancedInput.RawSetpoint`) or by a unique short name (`RawSetpoint`).

For project-wide impact analysis: take a `snapshot` baseline, make one controlled change,
then `watch --delta` prints only the variables that moved and a cumulative change list.
Combine that with `read_cross_references` for the static dependency map: cross-references
show what *could* be affected, the delta shows what *actually* changed. Sampling cannot
prove causality on its own, and F-program internals, optimized DBs and values that change
between samples stay invisible.

Project-side requirements (see `RECOVERY_NOTES.md` for the full investigation):

- CPU protection: "Permit access with PUT/GET communication from remote partner"
- DBs to be read/written must **not** use optimized block access
- classic PG communication enabled (`EnableLegacyCommunication = True`); with TLS-only
  the CPU answers S7 reads with `0x81 0x04`. This weakens communication security - use
  only on a trusted network.
- PLCSIM Advanced must use the Virtual Ethernet Adapter (Softbus cannot be reached by
  an S7 TCP client); a real PLC needs none of this.

Known limits: force tables and the fail-safe program are not accessible this way; the
instance DB `MotorSimulation_DB` is optimized and cannot be read by a classic S7 client.
All findings, including the FOB simulation-support fix, watch-table XML schema, LAD FB
import, upload restrictions and OPC UA license requirement, are in `RECOVERY_NOTES.md`.

### Project history: change log and VCI

`tia_portal_change_log` is the practical change history. `operation=baseline [label]`
exports the project (blocks, tag tables, watch/force tables, device configuration) into
`change_log\<project>\<timestamp>-<label>\`, stores the exported files and SHA-256 hashes
in `manifest.json`. `operation=diff [baseline]` reports added/removed/modified objects by
comparing hashes with the current project; `operation=list` shows all baselines. It needs
no prior setup and works from the first baseline onward. Exported XML is normalized before
hashing (DocumentInfo and generated `ID` attributes removed) so repeated exports of an
unchanged project produce a clean 0-change diff. F-blocks that refuse export fall back to
a stable attribute snapshot and are recorded with their error.

`tia_portal_vci` is a thin bridge to the upstream VCI implementation (`vci_read`/
`vci_write`): `workspaces`, `create`, `export`, `sync_out`, `sync_in`, `delete_mapping`,
`delete_workspace`, `mappings` (with `withStatus`). VCI compares against a **previously
exported workspace**; with no workspace there is no history (`list_workspaces` returns an
empty list). TIA's own `Project.HistoryEntries` is not a change log either - on the Demo project
it contains only "Created by script in version V21". Use the change log for "what changed
since we started recording", and VCI for TIA-native export/sync workflows.

### Bounded results and session state

Large projects need bounded responses. `tia_portal_s7_debug` accepts `filter`, `limit` and
`offset` for `config`/`read`/`watch` and prints a `page` envelope
(`total, filtered, offset, limit, returned, truncated`). `tia_portal_change_log list/journal`
returns the same envelope for rows. `browse_project_tree` remains the paginated inventory
tool (`cursor`/`depth`/`pageSize`) - use it to discover selectors before calling other tools.

`tia_portal_session operation=status` returns TIA processes, bound project, allowed flag,
unsaved flag, last save time, S7 target IP and the last journal timestamp. After a TIA
restart, `operation=rebind` re-attaches by allowed project path and reports the Portal PID.

### Guarded live writes and general preflight

Live writes are **deny-by-default**. `tia_portal_s7_debug write/pulse/reset/restore`
default to `dryRun=true` and print `old` and `proposed` values without writing. A real write
requires all of: `dryRun=false`, a non-empty `reason`, and the exact variable name in
`allow_write` in `s7_config.json`. Names matching safety patterns (Safety/F_/FOB/RTG1/...)
additionally require `allowSafety=true`. The first real write auto-creates `s7_restore.json`
with all current values; `operation=restore` writes them back under the same guards. Every
real or dry write appends a `s7_write` record with old→new values and reason to the action
journal. `tia_portal_preflight` reports `write_allowlist` as failed while it is empty,
which is expected on a fresh config.

`tia_portal_preflight` is the general health check: it reuses the S7 doctor checks and adds
Python/vendored-client availability, config validity, configured PLC IP, write policy,
allowed projects, TIA process, unsaved-project state, journal writability and upstream tool
availability. Each failed item carries a concrete fix; run it before debugging any tool
failure. `includeS7=false` restricts it to environment-only checks.

Prerequisites are stated **inside the tool descriptions** so an agent sees them before
calling. `tia_portal_s7_debug operation=doctor` returns an explicit checklist
(`s7_config`, `bound_project`, `cpu_item`, `put_get`, `classic_pg`, `standard_dbs`,
`tcp_102`), each with the current value and the exact fix - run it first when a live read
fails. A failing `tcp_102` means the CPU IP is unreachable (PLCSIM Advanced in Softbus mode,
wrong IP or firewall), not that the tool is broken.

**Nothing is recorded automatically into a baseline**: `tia_portal_change_log` and VCI are
passive - call `baseline` before changes and `diff` afterwards, or export a VCI workspace
once and read `mappings withStatus`. To give a chronological record without manual calls,
the server now appends every successful **mutating** tool call to
`change_log\<project>\journal.jsonl` (timestamp, tool name, redacted arguments, project
path); `tia_portal_change_log operation=journal` reads it back. Passwords/tokens are
redacted. The journal records *actions*, not content hashes - keep explicit baselines for
"what exactly changed".

VCI practical notes (verified with a real workspace): `create` needs `rootPath` and writes
`.vci\workspace.vci.config`; `export` takes a scope from `browse_project_tree`
(`Device` → `PlcSoftware` node types) and writes real `.xml` files into that directory.
F-blocks that are inconsistent refuse VCI export too. `mappings` with `withStatus` shows
`Equal` / `Unequal` with details such as `WorkspaceFileChanged`. `delete_workspace` removes
the workspace from the project but **leaves files on disk**, and workspaces/mappings are
lost on close unless you call `save_project` afterwards.

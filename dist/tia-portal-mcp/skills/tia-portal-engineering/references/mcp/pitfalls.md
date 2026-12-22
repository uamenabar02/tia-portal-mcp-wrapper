# MCP/Openness pitfalls (distilled field notes)

Each entry: symptom → cause → rule. These cost real hours; check here
before debugging a "mysterious" failure. For the full historical record
of issues and their final working solutions (with dates and verification
evidence), see `incidents.md` — and **append a new entry there whenever
you solve a new one** (mandatory rule in `../../SKILL.md`).

## Hash staleness (the #1 self-inflicted wound)

- **Symptom:** a write is rejected, or a re-read "changed" content you
  didn't touch.
- **Cause:** a no-op XML reimport regenerates volatile metadata (IDs,
  DocumentInfo timestamps, line numbers); any successful write changes
  the hash. `expectedContentHash` is compared against the live block.
- **Rule:** always re-read and take a fresh hash after **any** successful
  write before the next one. Hashes are format-specific (`xml:sha256:…`
  vs `source:sha256:…`) and session-specific.

## Multi-file XML import (LAD blocks carrying SCL source)

- **Symptom:** `validation_error: Block import did not complete` for any
  changed content, while a byte-identical write succeeds.
- **Cause:** `plc_read format=xml` returns three sections
  (`.xml` interface+compiled networks, `.s7dcl` SCL source, `.s7res`
  texts). Importing the whole document only works when nothing changes;
  changed SCL must go in as source sections only, so TIA regenerates the
  XML interface/networks.
- **Rule:** our wrapper normalizes this (`Normalize-UpstreamArgs`
  forwards `.s7dcl` + `.s7res` onward when a `.s7dcl` marker is present).
  `expectedContentHash` stays the hash of the **full** document. Manual
  patches must reproduce this split exactly. See
  `../programming/core.md` §3.

## Response-size budgets

- **Symptom:** a read returns omitted content and no hash; writes refuse.
- **Cause:** upstream budgets default to 60,000 chars/value and 180,000
  per response. A value over budget is omitted whole, never cut — and
  without a hash it cannot be updated via `plc_write`.
- **Rule:** raise at server start with env
  `TIA_MCP_MAX_ITEM_CHARS` / `TIA_MCP_MAX_DOCUMENT_CHARS`, or the wrapper's
  `-MaxItemChars` / `-MaxDocumentChars` server parameters (forwarded as
  upstream CLI args). Upstream validates: item ≤ document, document
  within 180000..1000000 — out-of-range values make upstream exit at
  startup (the wrapper log now surfaces upstream stderr on merge
  failure). Narrow reads (single block, no `withDependencies`) before
  raising budgets.

## Elicitation (confirmations that can stall a server)

- **Symptom:** `access_denied: This write requires form elicitation, but
  this client does not support the required elicitation capability`, or a
  server that stalls and stops after a confirmation round-trip.
- **Cause:** upstream lifecycle writes need MCP form elicitation. The
  wrapper advertises `elicitation.form` (protocol `2025-06-18`) to
  upstream and answers `elicitation/create` **locally in
  `TiaMcp-ReadOne`** with a fixed policy (first enum / `true` / `1` /
  `[]` / `{}` / `"yes"` — same policy as `tools/mcp-call.ps1`).
- **Rule:** do not rely on the outer MCP client to relay elicitation;
  observed to stall. `dryRun=true` previews never prompt. Content writes
  (`plc_write`) never prompt in any mode.

## Orphaned MCP processes (writes hang, GUI won't close)

- **Symptom:** mutating calls time out (even tiny no-op writes), TIA GUI
  refuses to close the project, backup copy stalls on locked files
  (e.g. OneDrive-hosted `Context.wrk\...\ChromIdentification.rdf`).
- **Cause:** timed-out driver runs (`mcp-call.ps1` etc.) can leave
  `tia-portal-mcp-server.ps1` + `dotnet TiaMcpServer.dll` pairs alive
  and attached to TIA. Reads keep working; mutations queue behind the
  strays. A second server instance is refused by the single-instance
  guard (`verify.ps1` reports "already running").
- **Rule:** before retrying a hung write, list
  `tia-portal-mcp-server|TiaMcpServer` processes with parentage and
  creation time; kill strays (keep the live client-owned pair), in the
  **same shell command** that relaunches the driver, excluding your own
  shell PID from the filter. Then retry the smallest read to confirm.

## Backup guard

- **Symptom:** first mutation of a session refused with a backup error,
  or a long stall copying the project folder.
- **Cause:** the pre-edit backup is a plain folder copy (deliberately
  Openness-free). Locked files (OneDrive sync locks, open GUI) can stall
  or fail it.
- **Rule:** current behavior fails **open** — loud WARN, mutation
  proceeds, backup still attempted and created for local-disk projects.
  `-NoBackup` skips explicitly (rely on your own manual backup then);
  `-BackupRetention` bounds kept copies. If a backup matters for a
  risky change, take a manual copy of the `.ap21` folder first.

## Attached vs owned projects

- `bind_project` adopts a GUI-open project by exact path — writes work
  in attached mode; the GUI remains owner.
- `open_project` must launch/own a TIA instance. In headless/stdio
  sessions the Openness worker can die in milliseconds
  (`worker_crashed`, no TIA process appears): that is an environment
  limit (no interactive desktop session for the worker), not a project
  lock. Fallback: user opens TIA GUI + project, you bind.
- Multiple candidate portals/projects fail `target_ambiguous` by design
  — never attach "to the first one".

## Online mode blocks engineering I/O

- In online mode, block export/import-class operations fail ("This
  function is not supported in online mode"). Go **offline** in the GUI
  for `plc_read`/`plc_write` debugging. Fail-safe data load via Openness
  is never permitted (GUI download by user).

## Worker timeouts and budgets

- Upstream worker timeout is 5 minutes per operation (configurable via
  `--worker-timeout-minutes`). Large-block imports/compiles on big
  projects can exceed driver timeouts first — raise the *driver*
  timeout before concluding the write failed; then re-read to learn the
  actual state (a timed-out write may have committed).

## Passwords

- Never pass passwords as tool arguments. Store: DPAPI CurrentUser,
  ciphertext bound to project path; kinds `plc` and `safety` are
  different secrets by design. `tia_portal_password_status` reports only
  presence/readability. Edit via the dashboard.

## Endpoint protection (Bitdefender-class)

- Desktop-wide UI Automation (PLCSIM control, legacy Openness-prompt
  approver) is what endpoint protection flags. `-DisablePlcSim` keeps
  the tool registered but inert. Never generate dynamic-code patterns
  (`Add-Type -TypeDefinition`, P/Invoke, encoded commands) in scripts —
  ATC-class heuristics block the host process. Prefer the supported
  Openness Confirmation/Notification events (`-NoAutoApproveOpenness`
  hands dialogs back to a human).

## Intermittent post-commit hangs (source apply, watch tables)

- **Symptom:** a write (observed: `format=source` update on an existing
  called FB; watch-table create/delete) blocks until the 5-minute
  worker timeout or indefinitely, yet the change **committed**
  (re-read shows it landed). The GUI may show TIA's own import progress
  ("changes are being made…") during the block.
- **Cause:** TIA-side progress/modal coupling in attached-GUI mode;
  the Openness call sometimes does not return after committing.
- **Rule:** prefer `format=xml` for updates to existing blocks (proven
  fast path); source format remains fine for reads and for filling
  newly created blocks. Bound every mutating call with a driver
  timeout. On timeout: do not blind-retry — kill only the wedged
  session's server process tree, start fresh (auto-rebind now recovers
  the upstream binding), re-read to learn the true state, compile.
- Native-tool wedges (watch create/delete) block the wrapper process
  itself; killing the upstream worker does not unblock it — restart
  that server instance and verify by listing in a fresh session.

## Archive requires a saved project

- **Symptom:** `archive_project` apply fails in <1s: "Operation is not
  possible while project has unsaved changes, please save…".
- **Rule:** save first (explicit user approval), then archive.
  DryRuns preview fine on a dirty project and do not reveal this.

## HMI create_tag plcTag resolution

- **Symptom:** `hmi_write create_tag` previews fine, then apply fails:
  `set_PlcTag … controller tag <path> was not found` for symbolic
  DB-member paths (tried `DB.Name.Member`, `PLC.DB.Name.Member`,
  quoted and connection-qualified forms on a demo project).
- **Rule:** dryRun does not resolve `plcTag`. Prefer PLC **tag-table**
  tags as the PlcTag source (create the PLC tag first), or internal
  HMI tags; always read the tag back after apply.

## Measured: the source-apply hang is intermittent, not systematic

Follow-up measurements after the original 300s hang: identical-content
`format=source` applies on the same existing block later succeeded in
2.7s (`phase=applied, success=true`), as did a source fill of a newly
created block (9.5s batch). Treat the hang as a rare first-import /
verification stall: bounded timeout → fresh session (auto-rebind) →
re-read → compile → continue. Do not conclude "source writes are
broken" from one timeout, and do not retry blind — the import usually
committed. XML-format updates remain the most predictable path
(5.2s measured for an identical apply, 13.6s batch for a real change).

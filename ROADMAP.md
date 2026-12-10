# MCP roadmap - from lab demo to big-project engineering tool

Status: 2026-11-22. Current state: 50 tools (31 native, 19 upstream), verified healthy.
The tools proven on the Demo project must survive contact with a project containing hundreds of
blocks, several PLCs, HMI stations, and a real machine. This document is a plan, not a
commitment; items are ordered by value/risk.

## Guiding principles

1. **Read first, write guarded.** Every mutating tool gets an explicit allowlist,
   dry-run default, before/after evidence and an audit record. No silent writes.
2. **Preflight over postmortem.** Every tool with a prerequisite carries it in its
   description and can be checked by a generic doctor; failures return a fix, not just
   an error code. (`tia_portal_s7_debug doctor` is the pattern to generalise.)
3. **Bounded results.** No tool should ever return an unbounded JSON document. Filters,
   pagination, summary-first responses and explicit truncation notices everywhere.
4. **Auditable history.** Every change attributable to tool, time, target and reason;
   baselines are content-addressed and comparable to each other, not only to "now".
5. **Machine-state isolation.** A debug session must be reversible: snapshot process
   values, limit writes, restore on exit, never touch safety data by accident.
6. **No new global installs or compiled binaries.** Keep everything local to the project.

## Gap analysis

| Area | Today | Gap for big projects |
| --- | --- | --- |
| Scale | Works on 25 objects / 2 DBs | No uniform paging or filtering; baseline and config generation export everything; watch returns all values every tick |
| Variable coverage | Flat standard-layout DB members | Structs, UDTs, arrays, PLC tags (%I/%Q/%M), multiple PLCs/profiles are missing or skipped |
| Write safety | `write` writes any configured variable | No allowlist, dry-run, confirm, rollback, or per-target policy |
| Preconditions | New tools carry REQUIRES + `doctor` | Older/native/upstream tools still fail opaquely; no general preflight engine |
| Diagnosis | Compare + cross-references + S7 delta | No CPU diagnostic buffer/alarm reader, no correlated "impact report" |
| Live values | Classic S7comm needs PUT/GET + legacy (unsecured) comm | Not acceptable on many plants; needs TLS-capable S7 or licensed OPC UA client |
| Change history | Manual baselines + automatic action journal | No baseline-to-baseline compare, no source-level unified diffs, no retention/compression, no external git link |
| VCI | Create/export/sync/status bridge | No guided workflow, conflict resolution, or save_project integration |
| Reliability | TIA exited 3x today; manual rebind | No session watchdog, auto-rebind, or checkpoint/restore workflow |
| Testing | verify.ps1 checks protocol only | No integration tests against a sandbox project or tool-contract tests |

## P0 - before touching a real machine

> **Status 2026-11-22: all P0 items are DONE** - P0.1 guarded writes, P0.2 general preflight,
> P0.3 bounded results (S7 config/read + change-log list/journal paging) and P0.4 session
> health (`tia_portal_session` with status/rebind). Language support was also assessed:
> SCL/STL/LAD work, GRAPH needs a GUI-created XML template (see `LANGUAGE_SUPPORT.md`).

1. **[DONE] Guarded writes for `tia_portal_s7_debug`.** Add `allow_write` to `s7_config.json`,
   `dryRun` (echo old→new without writing), mandatory `reason`, automatic restore file and
   a `restore` operation. Refuse writes to F-/safety-symbolic names and to anything outside
   the allowlist. Emit every write to the action journal with old/new values.
2. **[DONE] General preflight.** Extract `doctor` into a `tia_portal_preflight` tool with
   declarative checks per tool (bound project, Openness ready, tool enabled, project
   setting, network endpoint, write policy). Every failed tool call appends the relevant
   check and its fix to the response. Add a `requirements` field to all tool descriptions.
3. **[DONE] Pagination/filter contract.** Define one response envelope (`items`, `nextCursor`,
   `total`, `truncated`) and apply it to block/tag/screen/change-list/diagnostic tools.
   Deprecate unbounded shapes rather than breaking them silently.
4. **[DONE] Session health.** `tia_portal_session` reports process/binding/apartment, active PLC,
   S7 config, last save, journal state; auto-rebind by project path after a TIA restart;
   warn when the project has unsaved modifications before mutating calls.

## P1 - make it usable on large projects

5. **Richer S7 config generator.** Flatten nested structs/UDTs with correct S7 alignment;
   include PLC tags with addressed areas; support named PLC profiles (`plc_ip`, rack/slot,
   DB map) so one config serves several CPUs. Add `scope` to generate only what a debug
   session needs (current: whole project).
6. **Event-triggered S7 trace.** Server-side ring buffer sampling with a trigger condition
   (e.g. `Fault=true`), pre/post samples and a single compact result; avoids streaming
   thousands of variables per tick and catches intermittent faults.
7. **CPU diagnostics tool.** `tia_portal_plc_diagnostics`: read the diagnostic buffer,
   module/LED state, CPU mode and F-system diagnostics via Openness; correlate with the
   action journal and cross-references in one `impact_report`.
8. **Change-log v2.** Compare two baselines (not only baseline↔current), unified text
   diffs for exported sources, compression and retention, authoritative labels/author/
   reason, and an `export_git` operation that writes a git-friendly tree so the MCP repo
   itself can host project history. Keep generated baselines out of the MCP repo.
9. **VCI workflow tool.** Guided sequence: create → export → status → resolve → sync →
   compile → save; explicit conflict reporting; no implicit sync. Reliable workaround for
   the still-unavailable program upload and HMI screen export, where VCI supports them.

## P2 - strategic / needs a decision

10. **Secure live transport.** Replace legacy S7comm with a TLS-capable S7 client or an
    OPC UA client (requires the SIMATIC OPC UA S7-1500 medium license). Until then, keep
    `EnableLegacyCommunication` opt-in and prominently flagged as a security trade-off.
11. **Upload and HMI Unified exports.** Both are blocked by TIA V21 API limits; revisit
    only with a GUI/Add-In route or a newer TIA version, and document as unsupported.
12. **Integration tests and tool contracts.** A sandbox `.ap21` plus assertions for each
    tool's success/failure shape, run by `verify.ps1`; prevents regressions when adding
    tools and gives agents reliable schemas to reason about.

## Immediate next step (needs your priority call)

Which of P0.1-4 should I implement first? My recommendation: **P0.1 guarded writes +
P0.2 preflight**, because together they make every existing live-debugging tool safe to
point at a real PLC, and they build directly on the config/doctor/journal work already
committed. P1.5 and P1.8 are the next pair for genuinely large projects.

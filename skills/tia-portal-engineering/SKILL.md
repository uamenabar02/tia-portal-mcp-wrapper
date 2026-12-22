---
name: tia-portal-engineering
description: Full guide for programming Siemens TIA Portal projects and using the tia-portal-mcp-wrapper MCP server to do it. Use when editing or inspecting PLC blocks (SCL/LAD/FBD/STL), UDTs, tag tables or DBs; working on WinCC Unified HMI screens, tags, scripts or dynamizations; handling safety/F-programs, downloads, PLCSIM or online operations; triaging compile errors; or whenever unsure how TIA Portal, STEP 7 or the Openness API behaves in a specific version (search the official Siemens documentation first). Also use when unsure which MCP tool fits a task (bind_project, plc_read/plc_write, hmi tools, compile_check, docs search, S7 tools, dashboard).
---

# TIA Portal Engineering

Two intertwined disciplines, one rule above both:

> **The official Siemens documentation is the authority for tool/version
> behavior; the project itself is the authority for its own structure.**
> Never answer a version-specific question from memory when you can read
> the project or search the docs. If neither is available, say what you
> could not verify instead of guessing.

## Router — load the reference for the task

| Task | Load |
|---|---|
| Editing/inspecting PLC code, DBs, UDTs, tag tables; SCL patterns; compile cycles | `references/programming/core.md` |
| Building/editing LAD rungs or GRAPH sequences; UDT happy paths | `references/programming/ladder-graph.md` |
| WinCC Unified screens, items, tags, IO fields, scripts, dynamizations, faceplates | `references/programming/hmi.md` |
| Safety/F-program work, legitimation passwords, downloads, PLCSIM Advanced, going online | `references/programming/safety-online.md` |
| Live variable values, watch tables, troubleshooting a running program | `references/mcp/workflows.md` (Live troubleshooting) |
| S7comm is closed on the plant (PUT/GET off) and you need live values anyway; choosing a live channel | `references/mcp/workflows.md` (Live channel routing) |
| Any MCP operation: bind/read/write/compile/save sequences, tool choice, dashboard | `references/mcp/workflows.md` |
| Something MCP/Openness-related failed, timed out, or behaved unexpectedly | `references/mcp/pitfalls.md` **and** `references/mcp/incidents.md` (check for this issue before inventing a new theory) |
| You just diagnosed and solved an issue with the MCP, TIA, or this skill | `references/mcp/incidents.md` — **mandatory update, see below** |
| Unsure how TIA/Openness/a library instruction behaves; need a manual answer with citation | `references/docs/query.md` |

Load only what the task needs. **Always** load `mcp/workflows.md` before the
first mutating call of a session, and `docs/query.md` before answering any
"how does X work in TIA" question from knowledge.

## The engineering loop (every task, no exceptions)

1. **Bind and look before touching.** `bind_project` to the exact project,
   then read the tree/blocks/tags you are about to change. Never edit from
   assumptions about names, layout (optimized vs standard), or versions.
2. **Verify the unknowns in the docs** when behavior is version-specific,
   API-shaped, or safety/HMI-semantics related — see `docs/query.md`.
   Basic SCL control flow from memory is fine; library-instruction
   semantics, Openness member names and HMI tag rules are not.
3. **Change minimally, in the project's own idioms.** Match existing
   patterns, names and comment languages. Prefer the smallest diff that
   fixes the root cause.
4. **Prove it:** re-read after writes (fresh content hash), `compile_check`
   to 0 errors for PLC changes, and re-inspect HMI items after screen edits.
5. **Save only on explicit instruction.** Writes dirty the in-memory
   project; there are no implicit saves. Report what remains unsaved.

## Hard rules (MCP work)

- Mutations only against a **verified binding** to an allowlisted project.
  No binding, no writes — fail closed.
- Content writes are **hash-guarded**: read → `expectedContentHash` →
  apply → re-read. A stale hash means stop and re-read, never force.
- Preview before apply on anything destructive or large: `dryRun=true`
  first, read the effects/guards, then apply.
- `plc_write` batches stop at the first failure and **never roll back**.
  After any failure, re-read state before retrying; do not replay blindly.
- Passwords are **never tool arguments**. PLC vs safety passwords are
  different secrets (different store kinds); use the dashboard-managed
  DPAPI store and `tia_portal_password_status` / `tia_portal_safety_login`.
- Never select PLCSIM/virtual adapters automatically for online access;
  never download to a real CPU without an explicit instruction to do so.
- When a tool times out, suspect an **orphaned MCP server/worker pair**
  still attached to TIA before suspecting the project — clean up strays,
  then retry the read. Details in `mcp/pitfalls.md`.

## Mandatory: log every resolved issue

`references/mcp/incidents.md` is the permanent incident history of this
toolchain. When you diagnose **any** problem — MCP wrapper, upstream,
Openness, Siemens GUI, Bitdefender, packaging, budgets, tool schemas —
and reach a working solution:

1. **First read `incidents.md`** — the answer is often already there.
2. After the fix/verification, append a row with: date, symptom, root
   cause (observed vs suspected), **final working solution**, verification
   evidence, and status (`FIXED` / `DOCUMENTED` / `IT` / `PROCEDURE`).
   If a later finding supersedes an old entry, add a new row referencing
   it — never silently rewrite history.
3. Never store passwords, secrets, personal paths or customer program
   content in the log. Generic categories only.
4. Commit the log entry **with the code/docs fix**, not as an afterthought.
   The repo's `AGENTS.md` carries the same rule for development work.

This rule exists because the same failure classes recur across sessions:
an unlogged fix is a fix the next session has to rediscover.

## Answer standard

- Behavioral claims carry a source: a project read (block/tag path), a docs
  citation (book + page), an explicit "unverified — corpus/project not
  available", or an incident-log entry. No fabricated page numbers,
  member names or citations.
- Report tool outcomes honestly, including partial application: which
  operations committed before a failure, and what state the project is in.

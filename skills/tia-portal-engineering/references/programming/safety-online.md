# Safety (F-programs), online access, downloads, PLCSIM

The parts where a wrong guess is expensive. Verify specifics in the docs
(`../docs/query.md`); the workflow rules below are operational, not
manual quotations.

## 1. Safety programs (F-blocks)

- Changing an F-block via Openness requires an **F-program safety login**
  first: check with `tia_portal_safety_login` operation `status`
  (`passwordSet`, logged-on state), then `login`/`logoff`/`lock`/`unlock`
  as the task requires.
- The safety offline-program password is a **different secret** from the
  PLC configuration password. Our store keeps them under separate keys
  (`plc` vs `safety`); never answer a safety legitimation prompt with the
  PLC password or vice versa. Passwords are never tool arguments —
  manage them in the dashboard; check presence with
  `tia_portal_password_status`.
- **Fail-safe data cannot be loaded through Openness** for F-projects
  ("Loading or overloading fail-safe data in Openness is not permitted").
  Downloading an F-project is a **GUI operation by the user** — plan the
  handover explicitly: what was changed, compiled (safety compile scope
  reports 0 errors), and what the user must download in TIA.
- Safety compiles appear as their own diagnostics scope inside
  `compile_check` results; a consistent safety program is not recompiled.

## 2. Going online / interface selection

- `tia_portal_online` operations: `state` / `interfaces` (read-only-safe),
  `configure`, `go_online`, `go_offline`, `download`.
- **Virtual adapters are never auto-selected** (VMware NAT/bridged NICs
  and the PLCSIM "virtual ethernet adapter" NIO path are not the Softbus).
  Selection order: explicitly named `pcInterface` → PLCSIM over Softbus →
  interface whose mode is "Softbus" → the *only* physical interface.
  Anything else fails closed with the available list; use `dryRun` to see
  `selectedBecause` before committing.
- `go_online` answers the certificate prompt as "Trusted" (same as the
  GUI). `Incompatible` / `Protected` outcomes usually mean: confidential
  PLC-configuration password unset in PLC properties, or CPU access level
  too low — legitimation uses the stored per-project password.
- **Offline mode required for block export/import work:** in online mode
  the worker refuses `ExportAsDocuments`-family operations ("This
  function is not supported in online mode"). Go offline in the GUI
  before export/import debugging.
- `download` needs `confirm=true`, supports `dryRun`, and uses TIA's
  `DownloadProvider` on the attached instance. If the attached instance
  exposes no provider, the tool says so — do not pretend otherwise.
  Never download to a production CPU without explicit instruction.

## 3. PLCSIM Advanced

Controlled via `tia_portal_plc_sim`: `compile` (delegates to upstream
`compile_check`), `status`, `start_instance`, `fill_instance`
(name/IP/mask/gateway), `confirm_instance`, `power_on`/`power_off`,
`run_cpu`/`stop_cpu`, `online_access_on`/`online_access_off`.

- Distinguish the two paths: **Softbus** (TIA ↔ PLCSIM instance, no IP
  needed) vs **virtual Ethernet adapter** (real IP subnet between host
  and instance; host adapter IP/mask must share the instance subnet —
  a mismatch makes the instance unreachable even though it "started").
- Instance naming: simulation instance names are project-machine-local;
  `status` reports the instance row it can find. If your tooling expects
  a specific instance name, set `TIA_PLCSIM_INSTANCE` (exact name or
  `*_Sim` wildcard) rather than hard-coding it in code.
- PLCSIM UI automation is the part endpoint protection most often flags;
  `-DisablePlcSim` on the server keeps the tool registered but makes it
  fail immediately without UI activity (see `../mcp/pitfalls.md`).

## 4. Pre-download checklist (any target)

1. Project saved state understood (`isModified`); required changes
   compiled to 0 errors (including safety scope when present).
2. Correct target selected deliberately (`dryRun` reviewed), CPU state
   acceptable, no production machine in cycle unless explicitly ordered.
3. Password legitimation available (stored password kind correct).
4. User informed of exactly what will change on the device.
5. Archiving (when planned) requires a **saved** project — TIA refuses
   to archive with unsaved changes, even with saveBeforeArchive=false
   (dryRuns preview fine and hide this).

# Repository instructions — TIA Portal MCP wrapper

These rules apply to every agent working in this repository.

## 1. Mandatory incident log

`skills/tia-portal-engineering/references/mcp/incidents.md` is the permanent
record of every issue encountered with this toolchain and its **final working
solution**. When you diagnose and resolve a problem (MCP wrapper, upstream
server, Openness, TIA GUI, Siemens docs, Bitdefender, packaging, budgets,
tool schemas):

- Read the log **first** — most failure classes have happened before.
- Append a row: date, symptom, root cause (observed vs suspected), final
  working solution, verification evidence, status
  (`FIXED`/`DOCUMENTED`/`IT`/`PROCEDURE`). Reference earlier rows when a
  finding supersedes them; never erase history.
- Commit the log entry **together with the fix**, in the same commit.
- No passwords, secrets, personal paths, or customer program content.

## 2. Root and dist server copies stay byte-identical

`tia-portal-mcp-server.ps1` (repo root) and
`dist/tia-portal-mcp/tia-portal-mcp-server.ps1` must have the same hash.
After editing one, copy it over the other. Clients usually run the dist
copy. Sync the skill folder into `dist/tia-portal-mcp/skills/` too;
`package.ps1` does this on release.

## 3. Never generate dynamic C# or P/Invoke in PowerShell

Bitdefender ATC blocked this machine twice for `Add-Type -TypeDefinition`,
`DllImport`, and desktop-wide UIAutomation enumeration under concurrent
PowerShell-heavy sessions. Never add those patterns. Use pure PowerShell
UIAutomation Invoke/SelectionItem/Toggle patterns; keep `-DisablePlcSim`
for unattended sessions. See `RECOVERY_NOTES.md` and guard entry
`atc-plcsim-uia-20261214`. Never bypass or disable Bitdefender — an
exclusion is an IT decision.

## 4. Public-repo hygiene

Never commit absolute local project paths, allowlists, backups, change
logs, exports, or machine-local secrets. The allowlist ships as
`allowed_projects.example.json` only. `package.ps1` stages a clean copy
and verifies the extracted zip.

## 5. Verification standard

Every change must be exercised through a real MCP session against the
demo project (or an equivalent copy): bind → read → mutate (dryRun first)
→ compile/re-read → revert or clean up. No untested "should work" fixes.

## 6. Official documentation is the authority

Version-specific TIA/Openness/HMI behavior is verified with
`tia_portal_docs_search`/`docs_read` (see the skill's `docs/query.md`)
before being encoded in code or guidance. When the corpus is absent, say
so and use the online links from `scripts/siemens-docs/INDEX_en-US.md`.

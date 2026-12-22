# TIA Portal MCP Wrapper

A PowerShell MCP (Model Context Protocol) server and browser dashboard for
Siemens **TIA Portal V21**, built around the upstream
[TiaMcpServer](https://github.com/Czarnak/tia-portal-mcp) engine. It merges
the 19 upstream tools (guarded PLC/HMI/network/VCI reads and writes, project
lifecycle, compile checks) with an in-house native toolset: WinCC Unified
screen design and scripting, watch tables, CAx exchange, PLCSIM Advanced and
online/download operations, per-project PLC password legitimation, live S7
debugging, offline Siemens documentation search, and a fail-closed safety
model (project allowlist, read-only mode, automatic pre-edit backups).

No compilation and no global installs: the server is PowerShell 5.1 plus the
bundled upstream binaries in `dist\tia-portal-mcp\vendor\upstream\`.

> **Not affiliated** with Siemens AG or with the upstream TiaMcpServer author.
> See `THIRD_PARTY_NOTICES.md`.

## Architecture

```
MCP client (Claude Code, OpenCode, ...)
        │  stdio (JSON-RPC)
        ▼
tia-portal-mcp-server.ps1 ── native tools ─────────────► TIA Portal (Openness)
        │                └─ Openness confirmation events auto-answered
        └─ upstream proxy ─► TiaMcpServer.dll (.NET 10 host)
                             └─ TiaMcpServer.OpennessWorker.exe (.NET FW 4.8)
                                └─ Siemens.Engineering.* ─► TIA Portal (Openness)

dashboard.ps1 ── browser GUI (http://127.0.0.1:8787/) ── spawns the server as a child
tia_portal_docs_* ── searches a locally built Siemens docs corpus (optional)
```

The server answers `tools/list` and works (with clear per-tool errors) even
when TIA Portal, .NET or the docs corpus is missing.

## Repository layout

| Path | What |
|---|---|
| `tia-portal-mcp-server.ps1` | MCP server source (native tools + upstream proxy). Must stay byte-identical to the dist copy. |
| `dist\tia-portal-mcp\` | Portable package: server copy, `install.ps1`, `verify.ps1`, full package README, bundled upstream binaries (`vendor\upstream\`). |
| `dist\tia-portal-mcp\README.md` | Complete package manual: install, client config, switches, safety model, tool reference, troubleshooting. |
| `dashboard.ps1` / `dashboard.html` | Browser dashboard (project allowlist, password store, tool probes). |
| `start-tia-mcp.ps1` | Desktop launcher: starts the dashboard (no TIA GUI is started). |
| `tools\mcp-call.ps1` | Standalone stdio driver for scripted tool calls (auto-answers elicitation forms). |
| `tools\s7\` | Live S7 debugger helpers (`s7_debug.py`, `generate_config.py`). |
| `tools\hmi_tag_usage.py`, `tools\hmi_powertag_report.py` | HMI tag-usage / PowerTag analysers. |
| `scripts\siemens-docs\` | Scripts to build the optional offline Siemens documentation corpus locally + generated book index. |
| `RECOVERY_NOTES.md`, `ROADMAP.md` | Development notes: failure modes, fixes and roadmap. |
| `package.ps1` | Syncs sources into `dist\`, rebuilds the zip, verifies the extracted copy. |

## Quick start

### Requirements

- Windows 10/11 with PowerShell 5.1
- TIA Portal V21 with Openness installed; your account in the local
  **Siemens TIA Openness** group (sign out/in after joining)
- .NET runtime 8/10 with `dotnet` on PATH (runs the bundled upstream server)
- Optional: PLCSIM Advanced, Python 3 (S7/HMI analyser tools), the offline
  Siemens docs corpus (below)

### Install and run

```powershell
git clone https://github.com/uamenabar02/tia-portal-mcp-wrapper.git
cd tia-portal-mcp-wrapper\dist\tia-portal-mcp
powershell -NoProfile -ExecutionPolicy RemoteSigned -File .\install.ps1 -ProjectPath "D:\TiaProjects\Demo\Demo.ap21"
powershell -NoProfile -ExecutionPolicy RemoteSigned -File .\verify.ps1
```

`install.ps1` copies the package to `%LOCALAPPDATA%\TiaPortalMcp`, seeds
`allowed_projects.json` with `-ProjectPath`, and prints the MCP client
registration snippet. Or just run `start-tia-mcp.ps1` in the repo root to get
the browser dashboard, which manages the allowlist and spawns the server.

Manual MCP registration (stdio):

```json
{
  "mcpServers": {
    "tia-portal": {
      "command": "powershell.exe",
      "args": [
        "-NoProfile", "-ExecutionPolicy", "RemoteSigned",
        "-File", "C:\\path\\to\\tia-portal-mcp-server.ps1",
        "-AccessMode", "read-write", "-DisablePlcSim"
      ]
    }
  }
}
```

Full install, client-configuration and troubleshooting documentation:
[`dist\tia-portal-mcp\README.md`](dist/tia-portal-mcp/README.md).

> **Work on a copy.** Bind the agent to a *separate copy* of your project and
> keep the original for engineering work. Lifecycle/open tools need a
> confirmed elicitation in read-write mode; block guards stop destructive
> calls in every mode.

## Offline Siemens documentation

`tia_portal_docs_search` / `tia_portal_docs_read` search a local copy of the
TIA Portal Information System (~660 books, ~91k pages) with no TIA and no
network. The corpus is copyrighted Siemens documentation and is **not**
redistributed in this repository (it is gitignored, ~4.5 GB). Build your own
copy with the included scripts — see
[`scripts\siemens-docs\README.md`](scripts/siemens-docs/README.md) — then
point the server at it with `-DocsRoot` or `TIA_DOCS_ROOT` (a corpus at the repo root `tia_docs_full\` is also auto-detected when running either the root or the dist server):

```powershell
powershell -NoProfile -ExecutionPolicy RemoteSigned -File .\tia-portal-mcp-server.ps1 -DocsRoot C:\path\to\tia_docs_full
```

## Agent skill: `tia-portal-engineering`

`skills/tia-portal-engineering/` is a self-contained agent skill (router
`SKILL.md` + progressive-disclosure references) covering both programming
in TIA Portal (PLC core, WinCC Unified HMI, safety/online/PLCSIM) and
using this MCP to do it (workflows, pitfalls distilled from field
experience, and the official-docs-first query discipline). Install it
with the server:

```powershell
powershell -NoProfile -ExecutionPolicy RemoteSigned -File dist\tia-portal-mcp\install.ps1 -InstallSkill
# copies to %USERPROFILE%\.agents\skills\tia-portal-engineering (override: -SkillInstallDir)
```

For Claude Code, copy the same folder to `%USERPROFILE%\.claude\skills\`.
Restart your MCP client afterwards. The skill works whether or not the
offline Siemens docs corpus is present (graceful fallback documented in
`references/docs/query.md`).

## Safety model (summary)

- **Allowlist, fail-closed:** only projects listed in `allowed_projects.json`
  (managed in the dashboard; ship-shape default is the empty
  `allowed_projects.example.json`) can be bound or mutated.
- **Access modes:** `read-write` (default) vs `read-only` (every mutating
  native and upstream call refused). Upstream lifecycle calls in read-write
  require one elicitation confirmation per actual call.
- **Pre-edit backup:** the project folder is copied before the first mutation
  of a session; if the backup cannot be taken the mutation is refused
  (`-NoBackup` overrides, `-BackupRetention` limits kept copies).
- **Passwords are never tool arguments.** Per-project PLC/F-program passwords
  live in a DPAPI (CurrentUser) store managed by the dashboard.
- **No implicit saves:** writes dirty the project in memory; save explicitly.

Details: *Safety model* in the package README.

## Development

- Edit `tia-portal-mcp-server.ps1` in the repo root, then copy it over
  `dist\tia-portal-mcp\tia-portal-mcp-server.ps1` (byte-identical; the dist
  copy is what most clients actually run). `package.ps1` does the sync plus
  a zip rebuild and an extracted-copy health check.
- `tools\mcp-call.ps1` drives the server over stdio from PowerShell for
  scripted tests and answers upstream elicitation forms automatically.
- `RECOVERY_NOTES.md` records hard-won failure modes (elicitation handshake,
  multi-file XML import normalization, backup-guard behaviour, PLCSIM
  notes); `ROADMAP.md` tracks planned work.

## License and credits

Code written for this repository: **MIT** (see `LICENSE`).

Bundled upstream binaries (`vendor\upstream\`) are from
[Czarnak/tia-portal-mcp](https://github.com/Czarnak/tia-portal-mcp) (MIT,
(c) 2026 Łukasz Czarnacki). The vendored Python `snap7` package and the
Siemens documentation corpus are intentionally **not** redistributed here —
see `THIRD_PARTY_NOTICES.md`.

SIMATIC, TIA Portal, STEP 7, WinCC and PLCSIM are trademarks of Siemens AG.

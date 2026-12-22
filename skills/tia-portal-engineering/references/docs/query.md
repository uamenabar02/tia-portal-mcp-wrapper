# Querying the official Siemens documentation

The corpus is the authority for anything version-specific. This file is
the interface contract between the skill and the documentation —
`tia_portal_docs_search` / `tia_portal_docs_read` when available, the
online Information System otherwise.

## When searching is mandatory

- Openness API member names/signatures, or behavior that differs between
  TIA versions.
- Library instruction semantics (timers, counters, motion, communication).
- HMI tag/screen/script semantics (arrays, dynamizations, faceplates).
- Safety/F-program rules, legitimation, download prerequisites.
- Anything you are about to assert about TIA behavior that you have not
  personally read in the current project.

Basic SCL syntax/control flow and generic programming patterns are safe
from memory. When in doubt, search — a search is cheaper than a wrong
download.

## Corpus: build once, point the server at it

The corpus (en-US Information System, ~660 books / ~91k pages / ~4.5 GB of
HTML+Markdown) is **copyrighted Siemens documentation and is not
redistributed** with this repository. Build your own copy from
`docs.tia.siemens.cloud` with the included scripts (repo root):

```powershell
powershell -NoProfile -ExecutionPolicy RemoteSigned -File scripts\siemens-docs\build_catlog_enus.ps1
powershell -NoProfile -ExecutionPolicy RemoteSigned -File scripts\siemens-docs\download_all_enus.ps1
powershell -NoProfile -ExecutionPolicy RemoteSigned -File scripts\siemens-docs\convert_all_enus.ps1
# -> <repo>\tia_docs_full\   (gitignored; resumable; entitlement-locked books skipped)
```

Fresh-user wiring (server resolution order: `TIA_DOCS_ROOT` env →
`-DocsRoot` arg → `<WorkspaceRoot>\tia_docs_full` / `docs` → up to two
ancestors' `tia_docs_full` → `%LOCALAPPDATA%\TiaPortalMcp\docs`):

- Running from a repo clone (root or `dist\` server): the repo-root
  corpus is auto-detected.
- Installed copy (`install.ps1` → `%LOCALAPPDATA%\TiaPortalMcp`): pass
  `-DocsRoot <path>` at install time or set `TIA_DOCS_ROOT`.
- Inside a team: build once, share the folder (NAS/USB), each machine
  just points `TIA_DOCS_ROOT` at it — no per-machine rebuild.

Expected layout: `<root>\en-US\INDEX.md`, per-book `index.csv` +
`<book>_full.md`. First search builds a page-title cache (TSV) under
`%LOCALAPPDATA%\TiaPortalMcp\cache`; later searches are instant.

## Search workflow

1. `tia_portal_docs_search` with `mode=titles` (default): page/book
   titles ranked first — that is where real subjects live.
2. Add `version=v21` (or your project's version) to drop older duplicates.
3. Follow the returned `read: path="…" page=N` hint with
   `tia_portal_docs_read` — do not guess file paths.
4. `mode=fulltext` only when titles miss: it greps book bodies,
   best candidates first, skipping inline base64 screenshots.
5. **Cite** book title + page/order in your answer. A claim without a
   source is a guess; label it as such.

Query craft: short subject terms (`TOF off-delay`, `scalar arrays`,
`confirmation event`), product tokens (`RT Unified`, `STEP 7`,
`S7-1500`), and version filters beat long natural-language questions.
Mind panel family: titles search can surface classic-panel
(Basic/Comfort) books above the RT Unified one for the same topic
(measured: "scalar arrays" titles → Basic Panels book first). For
Unified questions, prefer hits in RT Unified books and confirm with a
fulltext phrase search (e.g. "only scalar arrays are supported" lands
in *Configuring tags (RT Unified)*) before citing.
Try EN synonyms when a term misses; German book titles exist in the
catalog but the en-US corpus is the supported one here.

## If no corpus is configured

1. Say so plainly — do not fabricate citations or paraphrase remembered
   manual text as quotes.
2. Fall back to the canonical online links: `scripts/siemens-docs/INDEX_en-US.md`
   lists every book with its `docs.tia.siemens.cloud` reader URL.
3. Offer the 3-command build above (or a shared corpus path) as the fix.
4. Nothing outside the corpus root is ever read by the docs tools.

## Worked example

```
tia_portal_docs_search query="TOF off-delay" version=v21
  1. ---( TOF )---: Start off-delay timer (S7-1200, S7-1500, S7-1200 G2)
     book: LAD (S7-1200, S7-1500, S7-1200 G2)   [STEP 7, v21]   page 29 of 192
     read: path="en-US\121_v21_LAD (...)\121_v21_LAD (...)_full.md" page=29

tia_portal_docs_read path="en-US\121_v21_LAD (...)\121_v21_LAD (...)_full.md" page=29
```

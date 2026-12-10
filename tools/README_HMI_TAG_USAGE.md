# HMI tag-usage tool

`tia_portal_hmi_tag_usage(tableName, cacheDir?, crossrefFile?)`

Classifies every tag of one HMI tag table as `USED`, `USED_DYNAMIC`,
`USED_OTHER_INSTANCE` or `UNUSED`, and returns evidence (screens, items,
script expressions) for each tag. Read-only.

## Implementation

- MCP tool: `tia_portal_hmi_tag_usage` in `tia-portal-mcp-server.ps1`
- Analyser: `tools/hmi_tag_usage.py`

Evidence sources, all offline from caches:

1. TIA cross-references (optional JSONL passed as `crossrefFile`)
2. Screen item dumps: `hmi-screen-dumps/*.json`
3. `Tags(...)` calls from all HMI `.rdf` files: `hmi-rdf-tag-calls.json`
4. Verbatim tag names in screen RDFs (covers `SetBitInTag` and other runtime APIs)
5. Global scripts: `hmi-global-script-tags.json`; faceplate interfaces: `hmi-extra-chunks/*.json`
6. Tag table inventory: `hmi-all-tables.json`

## Cache generation

Default cache directory: `%TEMP%\tia-portal-mcp-cache` (override with `--cache-dir`).
For a different project, regenerate with the existing read-only MCP tools:

- `tia_portal_hmi_tagtable_list` -> save response as `hmi-all-tables.json`
- `tia_portal_hmi_screen_list` -> screen names
- `tia_portal_hmi_screen_dump(screenName)` -> one JSON per screen in `hmi-screen-dumps/`
- `tia_portal_hmi_pressed_tags(screenNames)` -> `hmi-extra-chunks/` (faceplate bindings)
- `extract-rdf-tag-calls.py` -> `hmi-rdf-tag-calls.json` (auto-generated if missing)
- global script literals -> `hmi-global-script-tags.json`

The analyser never modifies the TIA project.

## Validation so far

| Table | Tags | Unused |
| --- | --- | --- |
| Default tag table | 581 | 136 |
| COUNTERS | 91 | 2 |
| CYLINDERS | 127 | 0 |
| DISABLE_OPERATION | 97 | 0 |

Each result was cross-checked with a word-boundary search over all project files
and, where available, with TIA cross-references.


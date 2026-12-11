# WinCC Unified HMI in TIA Portal

Screens, items, tags and scripts — and the semantics that bite.

## 1. Model essentials

- **Tag tables** hold HMI tags; each tag has a name, data type, connection
  and address (typically a PLC variable via a connection). Classic WinCC
  devices cannot be read through this MCP stack; Unified devices can.
- **Screens** contain items (IO fields, buttons, rectangles, texts…) whose
  behavior comes from attributes plus **dynamizations** and **events**:
  - *Tag dynamization* — item attribute bound to a tag (`ProcessValue`,
    `BackColor`, …).
  - *PlcTag dynamization* — direct PLC variable binding (read-only via
    our tool; configure in TIA).
  - *Script dynamization / events* — JavaScript (`Tags("…").Read()` /
    `.Write()`) run on trigger/click/change.
- **Script modules** are global `.hmi.js` script files (exported/imported
  as `.hmi.js` + `.hmi.yml` pairs), shared by screens. VCI workspaces move
  script modules only — never screens (see `../mcp/workflows.md`).

## 2. The scalar-array rule (verify in docs, respect always)

From the TIA/manual documentation (Basics on arrays, Configuring tags):

- Only elementary data types without substructure can be an HMI array
  tag's element type, and **only scalar arrays are supported**.
  `Array[1..N] of String/WString` elements are **not** scalar — element
  writes to such array tags do not behave like scalar writes.
- Changing one array element read-modify-writes the **whole array**,
  so HMI and PLC must never write the same array concurrently.

Proven pattern when an operator must edit strings that live in a PLC
array: give the HMI **separate scalar tags** (one per editable element),
let the PLC copy scalars into the array in one defined step, and copy
array → scalars on screen entry. Whole-array transfer via BlockArray or
script loops is the alternative.

## 3. Index mapping is not a bug

PLC `Array[1..N]` element `k` appears on the HMI as index `k-1`
(0-based). Before "fixing" an apparent off-by-one between PLC symbol
`…Material[6]` and HMI tag `…Material[5]`, check the array declaration
in the PLC: if it is 1-based, the mapping is correct by design.

## 4. "Field looks wrong / clears on Enter" triage

In order, before touching any code:

1. **Read the tag value** (`hmi_read` / cross-references): empty/garbage
   value ⇒ the field is telling the truth; find who cleared it.
2. **Probe the item** (`tia_portal_hmi_probe`): type, attributes,
   dynamizations and event handlers actually attached — developers often
   script `BackColor` on empty value (the field's own script paints it
   red/brown; that is cosmetic, not corruption).
3. **Find the writer**: cross-references for the tag; check PLC networks
   that copy over the HMI pool while a load/request flag is still set,
   and HMI events on screen-enter that overwrite operator input.
4. **Check the tag type** against §2 if the tag is an array element.

## 5. Editing screens through the MCP

- Inspect before writing: `tia_portal_hmi_probe` for item shape;
  `tia_portal_screen_item_write` for create/set/delete item operations.
- Screens can live inside nested screen groups — our probe/write tools
  search groups recursively; don't assume top level.
- `tia_portal_hmi_dynamization_write` sets `Tag`/`ScriptCode` on one
  dynamization; `PlcTag` is read-only through it (set in TIA or via
  cross-reference-safe paths).
- `tia_portal_hmi_tag_usage` analyses one tag table for unused tags
  (cross-references + screen dumps + .rdf tag calls). Use it before
  deleting "unused" tags — faceplate interfaces and script strings hide
  real usages.
- Always re-probe the item after a write, and compile the HMI device in
  TIA after structural screen changes (see `../mcp/workflows.md`).

## 6. Verify in the docs

Array/tag fundamentals, script API (`Tags()`, system functions),
dynamization precedence, and faceplate interface binding rules are all
version-sensitive. Search first (`../docs/query.md`, e.g. "Basics on
arrays (RT Unified)", "Configuring tags") and cite book + page.

## 7. PlcTag symbolic addressing limits

`hmi_write create_tag` resolves `plcTag` at apply time (dryRun does
not): symbolic DB-member paths (e.g. `DB_Name.Member`, with or without
PLC/connection prefixes and quoting) were not resolvable on the demo
project — `set_PlcTag` reports the controller tag not found even when
the DB/member visibly exists. Working approaches: create the PLC tag
in a **PLC tag table** first and reference that tag, use internal HMI
tags where no PLC link is needed, or set the PlcTag in the TIA GUI.
Always read the tag back after creating it.

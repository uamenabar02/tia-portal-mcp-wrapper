# PLC programming in TIA Portal

How to change PLC software inside a TIA Portal project (via the MCP — tool
mechanics in `../mcp/workflows.md`). Everything version-specific here is a
pointer to verify in the official docs (`../docs/query.md`), not a fact to
memorize.

## 1. Read the project before editing it

- Browse the tree first (`browse_project_tree`): device → PLC software →
  program blocks / PLC tag tables / UDTs. Note the PLC name and its exact
  block-group path format (`<PLC>/Blocks/...`); paths are case- and
  name-exact, never guessed.
- Read every block/DB/UDT you will touch **in the format you will write**
  (hashes are format-specific). A read you did not take is a change you
  cannot safely make.
- Establish layout facts that gate strategy:
  - **Optimized vs standard DB layout.** Optimized blocks/DBs are not
    S7-readable from outside (live S7 access needs standard layout);
    exports and SCL source still work. Check `MemoryLayout`-type
    attributes via `tia_portal_db_member_probe` / block details when unsure.
  - **Array indexing bases.** PLC arrays are commonly `Array[1..N]`
    (1-based). HMI-side tags for array elements are 0-based — PLC element
    `[k]` ↔ HMI index `k-1` is the documented mapping, **not a defect**.
    Do not "correct" it.
  - Who writes what: for every shared variable, identify the single
    writer (PLC only / HMI only / PLC copies HMI scalars). Most
    "impossible" data bugs are two writers racing (see HMI reference).

## 2. SCL patterns that survive contact with reality

- **State machines for multi-scan sequences.** Model load/save/handshake
  sequences as an explicit step variable (`CASE #Step OF ...`) with:
  a guarded entry condition, one action per step, and a **defined exit/
  reset** (e.g. return to step 0 when the trigger clears). Avoid
  edge-triggered one-shot copies spread across multiple networks — that is
  how "the copy runs again while the operator is editing" races happen.
- **Handshake discipline.** Request/acknowledge flags have one owner each:
  the requester sets, the executor clears after completion. Never let two
  networks (or PLC + HMI) set and clear the same flag.
- **Copy whole structures atomically-ish.** For pool/array transfers,
  copy in one network/step, not interleaved with the trigger logic.
  Preserve source indices when compacting: writing `Index[j] := j` after
  filtering loses the original identity — copy `Index[j] := Src.Index[i]`.
- **Clear before fill** when a target array is rebuilt from a source list,
  and bound loops by the actual element count, not the array maximum.
- Keep code at the project's comment language and naming style; preserve
  existing comments unless they become wrong.

## 3. Block formats and the multi-file trap

- `format=source` (S7DCL) is available only for **SCL-language
  FB/FC/OB, global DBs and PLC data types**. LAD/FBD/STL blocks must use
  `format=xml`.
- A LAD block may still *carry* SCL source networks. Its `plc_read`
  `format=xml` document is **multi-file**: `--- FILE: <Block>.xml ---`
  (interface + compiled networks), `--- FILE: <Block>.s7dcl ---` (SCL
  source), `--- FILE: <Block>.s7res ---` (multilingual texts).
  Byte-identical re-import of the whole document works; **changed** SCL
  must be imported as source sections only (`.s7dcl` + `.s7res`) so TIA
  regenerates the XML interface/networks. Our wrapper's
  `Normalize-UpstreamArgs` does this normalization — but
  `expectedContentHash` must still be the hash of the **full** document
  from `plc_read`. Full story: `../mcp/pitfalls.md`.
- Never edit one section of a multi-file document and resubmit the whole
  thing expecting a surgical import.

## 4. Compile discipline

- After any PLC structural change: `compile_check` (PLC or block scope)
  until **0 errors**. Treat warnings introduced by your change as defects.
- A compile failure after a content write usually means the imported
  source disagrees with the interface (types, DB structure, optimized
  access). Re-read the block (the written state is the truth), fix the
  smallest surface, re-read for a fresh hash, retry — never stack edits
  on a stale hash.
- Safety programs compile as their own scope ("Compile safety program …"
  in diagnostics); see `safety-online.md` before touching F-blocks.

## 5. What to verify in the docs (examples)

Search the corpus (version-filtered) before relying on memory for:
library instruction semantics (timers/counters/motion blocks), retentivity
and startup behavior, memory-reserve/optimized-access rules, SCL
instruction edge cases (e.g. `EXIT`/`CONTINUE` in loops, `REGION`),
and any Openness member name. Query craft in `../docs/query.md`.

## 6. Read format ≠ write format

Measured on a demo project (V21): `plc_read format=source` is 5–15×
fewer characters than `format=xml` for SCL blocks — prefer source for
*reading* SCL FBs/DBs. For *writing*, prefer `format=xml` multi-file
documents (edit the `.s7dcl` section; the wrapper forwards source
sections): source-format applies to existing/called blocks can commit
then hang in post-write verification until the worker timeout
(see `../mcp/pitfalls.md`). Source-format fill *is* proven for newly
created empty blocks (`create_block` has no content field — it creates
an empty block; fill it with `update_block_logic`).

Measured (demo project, warm session): reading one SCL FB cost
0.6s / 3.2k chars as source vs 0.9s / 36.7k chars as XML (response
envelope included). Writing the same block identical: XML apply
5.2s, source apply 2.7s when it does not stall. Net policy: source
for reading, XML for updating existing blocks, either for filling
new blocks — always with the timeout/recovery protocol in
`../mcp/pitfalls.md`.

Scale amendment (measured, synthetic ~245k-char SCL FB): export sizes
were **311k chars as source vs 13.5M chars as XML** — XML documents
duplicate the program as compiled networks, so they hit the 1M
document ceiling (hard upstream cap) long before source does. At that
scale the XML path is not merely slower, it is *unusable at any
budget setting* (reads omit, no hash, no writes). Decision matrix:

| Block | Read | Write |
|---|---|---|
| SCL FB/FC/OB, xml doc fits budgets | source (small) | xml (reliable) |
| SCL huge (source export >60k) | source, raised budgets | **source** (proven: 22.5s apply at 245k chars), raised budgets |
| New empty block | — | source fill proven fast |
| LAD FB small/medium | xml | xml, edit `.s7dcl` section only |
| LAD/GRAPH xml doc >1M chars | — | **GUI territory**: no upstream setting admits the document; split the block or edit in TIA, then compile-verify via MCP |

Raised budgets go through the wrapper's `-MaxItemChars` /
`-MaxDocumentChars` (see `../mcp/pitfalls.md` for ranges); without
them, blocks exporting >60k are omitted on read and have no hash —
unwritable through `plc_write` at all.

Pure-LAD network edits (measured): LAD networks live in the .xml
section as FlgNet graph XML (Parts/Wires/Access symbols), not as
text. The wrapper now detects .xml-section changes (compares against
the live block) and forwards the FULL document for those; .s7dcl-only
edits keep the fast source-section path. Symbol swaps (changing an
Access operand) import cleanly. Invented element names do NOT: a
guessed NegatedContact part was rejected at import
(importStage=unknown). Rule: copy element vocabulary verbatim from
existing TIA exports of the same block type - never invent FlgNet
element names.

## 7. LAD and GRAPH authoring — what is (and is not) proven

Measured on a demo project (V21):

**LAD (ladder):**
- Reading: `format=xml` FlgNet graph (Parts/Wires/Access symbols). ✓
- Editing existing networks: operand/symbol swaps in the `.xml`
  section apply and compile cleanly; the wrapper detects `.xml`
  changes vs the live block and forwards the full document (earlier
  `.s7dcl`-only forwarding silently dropped such edits — do not
  reintroduce it).
- Building new networks with boxes (timers, compare, MOVE, calls):
  **not yet proven**. FlgNet element vocabulary must be copied
  verbatim from real TIA exports of the same constructs — invented
  element names are rejected at import (`importStage=unknown`).
  Harvest patterns from a GUI-authored reference block before
  attempting generated LAD at scale.

**GRAPH (GRAFCET):**
- Reading: `format=xml` only (single SimaticML document; Steps with
  Actions/Supervisions as Token streams, transitions as
  StepRef/TransitionRef nodes, conditions as FlgNet). Know-how
  protected blocks lose the `.s7dcl` section (warning) but remain
  fully readable/writable as XML.
- Editing existing blocks: textual edits (step names, action token
  literals) land and compile — **but the apply reports
  `postcondition_failed` anyway** because import regenerates the
  document, so the verification hash differs. For GRAPH, always
  verify by re-read + compile; never trust the success flag alone,
  and never blind-retry a "failed" GRAPH apply.
- **Creating GRAPH FBs via `create_block` is broken upstream**
  ("The CompileUnit of a GRAPH block should not be empty" — dryRun
  previews fine). Create the GRAPH FB in the TIA GUI first (even a
  minimal sequence), then edit via MCP.
- Authoring whole new sequences (steps, alternate/parallel
  divergences) by hand-written GRAPH XML is **not proven**; treat
  as GUI-first with MCP surgical edits until a pattern library
  harvested from real exports exists.

Trial results (measured, demo project): structural FlgNet edits by
hand — series contact insertion, parallel branch, negated-contact
variants, and GRAPH step/transition insertion (topology-correct,
renumbered, rewired) — are all **rejected at import**
(`Block import did not complete`, importStage=unknown), while
edits that only change existing elements (operand symbols, action
tokens, literals) apply and compile cleanly. Conclusion: do not
hand-author FlgNet/GRAPH topology from guessed patterns. Harvest
exact patterns from GUI-authored reference blocks (export → diff →
clone), and keep MCP edits to existing-structure mutations until
such a pattern library exists. GRAPH applies additionally report a
false `postcondition_failed` even when the edit landed (import
regenerates the document) — always verify GRAPH outcomes by
re-read + compile, never by the success flag.

Final verdicts from the follow-up trials (same demo project):

- **LAD via `.s7dcl` text: proven for rung-level edits.** Series
  contact insertion, `I_Contact` negation, and adding a second TON
  instance + call rung all applied and compiled clean (each verified
  by re-read). Appending a whole new NETWORK was **not** proven
  (apply reported failure; the marker substring pre-existed).
  Reverts must also go through the `.s7dcl`-body replacement path —
  re-applying a stale full document is rejected.
- **GRAPH structural authoring: not viable by hand.** Adding a step
  requires regenerating interface statics (per-step
  `G7_StepPlus_V6` members) **and** RT_DATA offset/count regions —
  a GUI step insertion diffs ~1,500 lines. Hand-cloned steps with
  correct topology but incomplete interface regeneration are
  rejected at import. GUI-first for new steps/sequences; MCP for
  textual edits (step names, action tokens) with verify-by-read.
- Apply success flags are unreliable in both directions for
  LAD/GRAPH (false failures with landed edits, false successes with
  dropped edits). The only trustworthy confirmation is compile +
  re-read of the affected section.

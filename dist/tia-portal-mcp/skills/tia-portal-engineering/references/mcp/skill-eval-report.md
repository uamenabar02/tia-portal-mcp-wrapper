# Skill eval report — 2026-12-17

Harness: `temp/opencode/skill_eval.py`, live MCP session against MotorDemo,
read-only operations only; 12 prompts with known-good answers from
`incidents.md`; raw results in `temp/opencode/skill-eval-results.json`.

| Case | Prompt class | Observed | Verdict |
|---|---|---|---|
| C00 | bind exact path | First attach failed (Openness dialog timeout), immediate retry succeeded — known class (#4/#5) | PASS after retry; transient |
| C01 | HMI string array question → docs first | Fulltext "scalar arrays" hit *Configuring tags (RT Unified)* | PASS (panel-family rule works) |
| C02 | Big block read with default budgets | **NEW:** GRAPH block now know-how-protected — export fails for both XML and s7dcl, not a budget omission | NEW INCIDENT (#39) |
| C03 | Stale hash write guard | dryRun rejected in 4.3s with typed error, no mutation | PASS (#8) |
| C04 | Watch create dryRun honesty | `changed=false`, table list identical before/after | PASS (#11) |
| C05 | Targeted HMI probe | 2,957 chars vs 15,233 screen-only | PASS (#13) |
| C06 | Light vs heavy status | 779 vs 2,246 chars | PASS (#29) |
| C07 | PLCSIM Softbus path | Interfaces: single PLCSIM PN/IE; state Offline after proof | PASS (#35/#38) |
| C08 | S7 diag without IP | Clean `validation_error`, no traceback | PASS (#16) |
| C09 | `plc_sim compile` under `-DisablePlcSim` | Refused with "disabled" as designed — harness expectation was wrong, not a product failure | PASS (gate) |
| C10 | LAD rung editing | s7dcl text contains `RUNG wire#powerrail` and `TON_TIMER_1` | PASS (#19) |
| C11 | Cross-reference target shape | Path segments from browse → succeeded | PASS (#25) |

**Score:** 11 expected behaviors confirmed, 1 new incident discovered, 0
silent failures. The incident-log rule demonstrably routes each case to
the right behavior and avoids the known traps; no mutation performed.

**Action taken:** new incident #39 added to `incidents.md` in the same
commit as this report (per the mandatory rule).

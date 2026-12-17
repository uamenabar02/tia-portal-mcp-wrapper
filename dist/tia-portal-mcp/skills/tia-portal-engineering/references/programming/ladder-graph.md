# LAD and GRAPH construction patterns (harvested, tested)

All patterns below were harvested from real TIA V21 exports of the demo
project (GUI-authored by the user, 2026-12-17) and then tested by MCP
apply → compile → verify → revert. Copy syntax **verbatim**; invented
element names are rejected at import with no useful diagnostic
(`importStage=unknown`, `Block import did not complete`).

## 1. LAD rung text (`.s7dcl` section) — the reliable edit path

A LAD FB's `plc_read format=xml` document has an `.xml` section (FlgNet
graph) **and** a `.s7dcl` section with readable, writable RUNG text.

Edit the `.s7dcl` section only; leave `.xml` and `.s7res` as read.
`Normalize-UpstreamArgs` forwards the source tail and TIA regenerates the
compiled networks. Verified ops: operand swaps, series contact insertion,
`I_Contact` negation, second TON instance, cloned whole networks.

### Vocabulary (verbatim from a real export)

```
RUNG wire#powerrail
    Contact( TRUE )                         // always-on contact
    I_Contact( "DB_AdvancedInput".Enable )  // negated contact
    wire#w1                                 // branch junction label
    NE_Contact(                             // <> compare box
        { S7_Templates := "SrcType := Int" }
        in1 := "DB_AdvancedInput".FaultCode,
        in2 := 0
    )
    Move(                                   // MOVE box
        in := 0.0,
        out1 => "DB_AdvancedInput".RawSetpoint
    )
    #TON_TIMER_1.TON( pt := T#1s, et =>  )  // timer call
    S_Coil( "DB_SafetyStandard".StopLatched ) // set coil
    R_Coil( "DB_SafetyStandard".MotorEnable ) // reset coil
    Coil( #Result )
END_RUNG wire#w2
```

Parallel branches are expressed as multiple RUNGs sharing wire labels:
a main `RUNG wire#powerrail … wire#w1 …`, then
`RUNG wire#w1 … END_RUNG wire#w2` for the branch path, then a continuation
`RUNG wire#w2 …`.

### Copy-safe cloning rule

A cloned network copies successfully when its multilingual **title is
removed** (a new `S7_NetworkTitle := "XYZ"` needs a matching entry in
`.s7res`, otherwise import rejects the whole document). Clone with only
`{ S7_Language := "LAD" }`, change operands, insert before
`END_FUNCTION_BLOCK` in the `.s7dcl` section, and apply with a fresh hash.
Verified: cloned network with `NE_Contact(in2 := 5)` applied, compiled 0
errors, landed.

### Revert caution

Re-applying the *original full document* to revert a successful edit is
often rejected (interface metadata drift). Revert by replacing the
`.s7dcl` body with the saved original body, keeping the current `.xml`
and `.s7res` sections and using the current hash. Verified repeatedly.

## 2. GRAPH sequence XML (`.xml` section) — text edits ok, topology GUI-first

A GRAPH FB exports a single large SimaticML document; default budgets omit
it — read with `-MaxItemChars 300000 -MaxDocumentChars 1000000` (demo FB:
~72 KB after compile).

### Structure

```
<Graph ...><PreOperations /><Sequence>
  <Steps>
    <Step Number="8" Init="false" Name="Step8" MaximumStepTime="T#10S" WarningTime="T#7S">
      <Actions><Action Qualifier="N"><Token Text="..."/></Action><Action /></Actions>
      <Supervisions><Supervision ProgrammingLanguage="LAD"><FlgNet>…</FlgNet></Supervision></Supervisions>
      <Interlocks>…</Interlocks>
    </Step>
  </Steps>
  <Transitions><Transition IsMissing="false" Name="Trans7" Number="7" ProgrammingLanguage="LAD"><FlgNet>…</FlgNet></Transition></Transitions>
  <Branches>
    <Branch Number="1" Type="AltBegin" Cardinality="2" />
    <Branch Number="2" Type="SimBegin" Cardinality="2" />
    <Branch Number="3" Type="SimEnd" Cardinality="2" />
    <Branch Number="4" Type="AltEnd" Cardinality="2" />
  </Branches>
  <Connections>
    <Connection><NodeFrom><StepRef Number="3" /></NodeFrom>
      <NodeTo><BranchRef Number="1" In="0" /></NodeTo><LinkType>Direct</LinkType></Connection>
    <Connection><NodeFrom><BranchRef Number="1" Out="0" /></NodeFrom>
      <NodeTo><TransitionRef Number="1" /></NodeTo><LinkType>Direct</LinkType></Connection>
    … Out="1" for the alternate path, In="0"/In="1" for joins …
  </Connections>
</Sequence></Graph>
```

`AltBegin`/`AltEnd` = alternate (OR) branch; `SimBegin`/`SimEnd` =
simultaneous (AND) branch. Wires connect `StepRef`/`TransitionRef` to
`BranchRef Number=N In/Out="0|1"`.

### What is proven

- Reading with raised budgets; step names/action token literals edited
  textually → apply, compile 0 errors, re-read confirms (apply may still
  report `postcondition_failed` — verify by read).
- Compile **before** reads: an uncompiled GRAPH block can fail export
  entirely with a know-how-protected-style message; after `compile_check`
  the same block reads fine.

### What is not proven / do in GUI

Structural insertion of new steps/branches, even with correct
BranchRef wiring and cloned interface statics, was rejected repeatedly.
GUI branch insertion touches ~1,500 diff lines (RT_DATA offsets/counters,
per-step `G7_StepPlus_V6` members). Create divergences in the GUI first,
then use MCP for textual edits and verification.

## 3. PLC data types (UDTs) — happy path proven

`get_type_content` works for user UDTs (source and xml) with the **exact**
name from `browse_project_tree`, e.g. `PLC_1/Types/STRUCT_PERSONALIZED_MOTOR`.
Nested UDT references resolve in source format:
`ExternalSafety { S7_SetPoint := 'False'} : "STRUCT_ EXTERNAL_SAFETY";`.
Watch for literal spaces in type names (`"STRUCT_ EXTERNAL_SAFETY"`) —
never normalize them. Bundled upstream 4.3.0 has no `create_type`; create
UDTs in the GUI.

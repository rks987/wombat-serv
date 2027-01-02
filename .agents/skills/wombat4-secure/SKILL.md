---
name: wombat4-secure
description: >-
  Write, audit, verify, and compile opt-in Secure Mode (`%^secure` / `--secure`)
  Wombat4 programs, capability-scoped shells (`wlib/std/cap.wh`), information-flow
  code (`wlib/std/sec.wh`), separation proofs (`wlib/spec/sep.wh`), TLA+ refinement
  & `Unchanged%` specs, `LAWS.wh` supply-chain capability policies, property fuzzing
  (`check-prop`), and `-O0`/`-O2` validation (`validate-opt`). Load ONLY when
  working on security-critical or `%^secure` Wombat4 code; for ordinary Wombat4
  programs use the lean `wombat4` skill instead.
---

# Wombat4 Secure Mode Skill (`%^secure`)

Wombat4's Secure Mode is **strictly opt-in**. Once a file or `LAWS.wh` activates
`%^secure` (or `--secure` is passed to `wombat_c`), the compiler enforces *"does what
is intended — and nothing more"* with zero silent escape hatches.

## 1. CLI Verification Workflow

```bash
wombat_c check --secure <wlib_dir> path/to/file.w
wombat_c verify-laws --secure <wlib_dir> path/to/laws_dir
wombat_c check-prop <wlib_dir> path/to/file.w 100
wombat_c check-smt  <wlib_dir> path/to/file.w
wombat_c emit-wi --secure <wlib_dir> path/to/file.w /tmp/mod.wi && wombat_c check-wi <wlib_dir> /tmp/mod.wi
wombat_c validate-opt --secure <wlib_dir> <runtime_dir> path/to/file.w
```

## 2. The Golden Rule: Functional Core, Thin Capability Shell

- **Pure `=>>` procedures** (and `~>>` procedures whose mutations stay strictly inside
  private fresh `local` / `withRegion` slots, promoting automatically to `=>>`) require
  **zero** `[' ... ]` footprint annotations and **zero** capability plumbing.
- Keep `~>>[' ... ]` actions strictly in the thin outer shell (`wlib/std/cap.wh`).

## 3. Effect Footprint Syntax (`[' ... ]`)

Use the **primed bracket** `[' ... ]` immediately after an arrow (never `[ ... ]` or `{ ... }`):
```wombat
`flipCoin : Unit ~>>[' needs(Rng) ] [0, 1];
`transfer : (Assignable(Nat)`from * Assignable(Nat)`to * Nat`amt)
            ~>>[' modifies(from, to), disjoint(from, to), io(∅) ] Unit;
`parse    : String =>[' fails(ParseErr) ] Nat;
```
Clauses: `modifies(...)`, `reads(...)`, `needs(...)`, `io(∅)`, `fails(...)`,
`disjoint(...)`, `noAlloc`, `idempotent`.

## 4. Non-Rollbackable External Effects (`wlib/std/cap.wh`) & Information Flow (`wlib/std/sec.wh`)

1. **Guard-Then-Commit in non-final `~` branches:** Pure failing guards *before* the first
   external `needs(...)` call are allowed; at and after the first external I/O action,
   everything in a non-final `~` branch must be **total** (`~>>` / `=>>`) returning `Outcome`.
2. **Capabilities (`%/include std/cap.wh`):** Attenuate `RootCap` (`rootCapFromOs` / `simRootCap`)
   into `capFsRead`, `capFsWrite` (`fsWriteAtomic`), `capNet`, `capStdout`, `capStdin`, `capPort`,
   `capClock`, `capRng`, `capDb` (`withDbTx`), `withFile`, `sagaRun`, `retryWithBudget`,
   `prepareAction`/`approveAction`/`executeApproved`.
3. **Taint & Secrets (`%/include std/sec.wh`):**
   - Wrap external inputs in `Untrusted` (`untrustedWrap`); sanitize via `validateIdent`,
     `validatePathSeg`, `validatePosNat`, `validateSqlParam` before FS/DB/Net sinks.
   - Wrap secrets in `Secret` (`secWrap`); never use `=`, `==`, `<`, `.at` on `Secret`—use
     `ctEq`, `ctSelect`, and explicit `declassify(val, .reason)`.
   - Enforce state machines via `ProtocolSpec` (`protoOpen`, `protoStep`).

## 5. Canonical `%^secure` `LAWS.wh` + `PROOF.w` Template (`verify-laws --secure`)

**Critical syntax rules for `LAWS.wh` & `PROOF.w`:**
1. Use `%^import wombat.spec.nat` and `%^import wombat.spec.temporal` (`%^import`, **NOT** `%/include`!).
2. In `StepProp(S)`, **always bind `S\`s * S\`s'`** (with ASCII apostrophe `s'`) so `Unchanged%([s.field])` pairs `s.field` with `s'.field` in Mini-TLC!
3. In `PROOF.w`, `%/include LAWS.wh` brings all law propositions into scope (**do NOT re-declare them!**). Prove a `Prop` law `MyLaw%` by binding a typed proof witness `` `proofMyLaw : MyLaw% = omega; `` (`omega` is a proof witness value, **NOT** a function call `omega(MyLaw%)`!).

**`LAWS.wh`:**
```wombat
%^secure
%^import wombat.spec.nat
%^import wombat.spec.temporal

`BudgetSafe% : Prop =
  ∀%{ Nat`used * Nat`cap =>> Prop :
    (used <% cap) Implies% ((used + 1) <=% cap)
  };

`JobState = < : `status : String; `runs : Nat; >;
`JobVars  = { JobState`s =>> String * Nat : (s.status, s.runs) };

`JobInit : StateProp(JobState) =
  { JobState`s =>> Prop : (s.status =% "idle") And% (s.runs =% 0) };

`JobStart : StepProp(JobState) =
  { JobState`s * JobState`s' =>> Prop :
    (s.status =% "idle") And% (s.runs =% 0)
    And% (s'.status =% "running") And% (s'.runs =% 1)
  };

`JobFinish : StepProp(JobState) =
  { JobState`s * JobState`s' =>> Prop :
    (s.status =% "running") And% (s'.status =% "done")
    And% Unchanged%([s.runs])
  };

`JobNext : StepProp(JobState) =
  { JobState`s * JobState`s' =>> Prop : JobStart(s, s') Or% JobFinish(s, s') };

`JobSpec : TempProp(JobState) =
  JobInit And% □%[JobNext]_JobVars And% WF%(JobVars, JobFinish);

`JobAtMostOnce% = JobSpec Implies% □%{ JobState`s =>> Prop : s.runs <=% 1 };

`JobRunning : StateProp(JobState) = { JobState`s =>> Prop : s.status =% "running" };
`JobDone    : StateProp(JobState) = { JobState`s =>> Prop : s.status =% "done" };
`JobFinishes% = JobSpec Implies% (JobRunning ↝% JobDone);

`WorkerCapPolicy% : Prop = PolicyCap(io(∅), noStatic, noEvil, noExtern);
```

**`PROOF.w`:**
```wombat
%/include wombat.wh
%^secure
%/include LAWS.wh

`proofBudgetSafe : BudgetSafe% = omega;

`canStartJob = { JobState`s =>> Bool :
  ({ : s.status = "idle"; s.runs = 0; Bool.true } ~
   { : Bool.false })(unit)
};

canStartJob(@<JobState : status = "idle"; runs = 0;>) = Bool.true;
unit
```

## 6. Quick Checklist of What `%^secure` Forbids

| Disallowed in `%^secure` | Write Instead |
|---|---|
| Ambient `print`/`readFile`/`runCmd` (`wlib/std/io.wh`) | Attenuated capabilities from `RootCap` (`wlib/std/cap.wh`) |
| Ambient mutable `static(...)` | Immutable constants or `Assignable` in `modifies(...)` |
| Unannotated external `~>>` / `~>` | Pure `=>>` / `local` encapsulation, or `~>>[' ... ]` |
| Partial `=>` / `~>` without `fails(...)` | Total `=>>` / `~>>` returning `Outcome`, or `[' fails(...) ]` |
| Failing guard after external I/O in non-final `~` | Execute total `~>>` first, dispatch on `Outcome` |
| Recursive `~>>` without decreasing parameter | Use `for \`x in xs do ... od` or decreasing `Nat` fuel (`fuel - 1`) |
| `=`, `==`, `<`, `.at` on `Secret` | `ctEq`, `ctSelect`, explicit `declassify(v, .reason)` |
| Passing `Untrusted` to FS/DB/Net sinks | `validateIdent` / `validatePathSeg` / `validatePosNat` / `validateSqlParam` |
| Undischarged `$TBS`, `🕱`, un-audited `@extern` | Prove with `omega`/`proof.wh`, or `%^allow-extern` in `LAWS.wh` |

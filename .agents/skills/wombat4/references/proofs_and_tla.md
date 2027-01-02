# Topos `Prop` Proofs, `omega`, `Action`s & TLA+ Model Checking

## 1. Topos `Prop`, `Class`, `omega`, and `$TBS`

- `Type` is a `Class` (`Type isa Class`), blocking Russell's paradox without universe clutter.
- `Prop` is the small subobject classifier $\Omega$, with `⊤` (`$Top`) and `⊥` (`$Bottom`).
- Propositions & combinators: `And%`, `Or%`, `Not%`, `Implies%`, `Iff%`, `=%`, `≠%`, `<%`, `<=%`, `>%`, `>=%`,
  `∀%{ ... }`, `∃%{ ... }`, `∃!%{ ... }`.
- **Linear arithmetic proof discharge (`omega`):**
  `omega` is a **proof witness keyword** typed by `: MyProp%` (it is **NOT** a function call `omega(MyProp%)`!):
  ```wombat
  `BudgetSafe% : Prop =
    ∀%{ Nat`used * Nat`cap =>> Prop :
      (used <% cap) Implies% ((used + 1) <=% cap)
    };

  `proofBudgetSafe : BudgetSafe% = omega;
  ```
- Unfinished proof holes use `$TBS` (accepted by `check-proofs`, rejected by `strict-proofs` and `verify-laws`).

## 2. Rigid `Structure`s & Multi-Implementation `NewType`s

- **Small `Structure`** (all fields in `Type`) is directly a rigid `Type`:
  ```wombat
  `Complex = < : `re : Real; `im : Real; >;
  `i = @<Complex : re = 0; im = 1;>;
  ```
- **Large `Structure`** (has `Type`/`Class` fields, e.g. `Monoid`, `NatSpec`, `Category`) defines a theory/sketch;
  when contractible (`∃!%` isomorphism), `NewType` packages it as a small `Type` with swappable implementations.

## 3. `Action`s, `Assignable` / `Pointer`, and `TimeOrder`

- Pure procedures (`=>>`, `=>`, `<=>>`, `<<=>>`) cannot perform external I/O or outer mutation.
- Impure `Action`s (`~>>`, `~>`) execute in `TimeOrder` with transactional memory rollback on `~>` failure:
  ```wombat
  `c = local(Nat, 0);      # Assignable(Nat) -- read via c.get, mutate via := / +:=
  c := 5;
  c +:= 3;                 # Atomic read-modify-write -> 8
  c.get                    # -> 8 (NEVER write c.asPointer.get on an Assignable!)
  ```

## 4. Executable TLA+ Specifications & Mini-TLC (`check-tla` & `LAWS.wh`)

Import `%^import wombat.spec.nat` and `%^import wombat.spec.temporal` (using `%^import`, **not** `%/include`!).

**Critical Mini-TLC conventions:**
1. State predicates have type `StateProp(S)` (`{ S\`s =>> Prop : ... }`).
2. Step actions have type `StepProp(S)` and **MUST name the current and next-state parameters `s` and `s'` (ASCII apostrophe)** (`{ S\`s * S\`s' =>> Prop : ... }`) so `Unchanged%([s.field1, s.field2])` automatically constrains `s'.field1 =% s.field1`!
3. Use `=%`, `<%`, `<=%`, `And%`, `Or%`, `Not%`, `Implies%` inside `Prop` formulas (never `=` or `==`).

Complete canonical TLA+ pattern:
```wombat
%^import wombat.spec.nat
%^import wombat.spec.temporal

`JobState = < :
  `status : String;
  `runs : Nat;
>;

`JobVars = { JobState`s =>> String * Nat : (s.status, s.runs) };

`JobInit : StateProp(JobState) =
  { JobState`s =>> Prop :
    (s.status =% "idle") And% (s.runs =% 0)
  };

`JobStart : StepProp(JobState) =
  { JobState`s * JobState`s' =>> Prop :
    (s.status =% "idle") And% (s.runs =% 0)
    And% (s'.status =% "running") And% (s'.runs =% 1)
  };

`JobFinish : StepProp(JobState) =
  { JobState`s * JobState`s' =>> Prop :
    (s.status =% "running")
    And% (s'.status =% "done")
    And% Unchanged%([s.runs])
  };

`JobNext : StepProp(JobState) =
  { JobState`s * JobState`s' =>> Prop :
    JobStart(s, s') Or% JobFinish(s, s')
  };

`JobSpec : TempProp(JobState) =
  JobInit And% □%[JobNext]_JobVars And% WF%(JobVars, JobFinish);

`JobAtMostOnce% =
  JobSpec Implies% □%{ JobState`s =>> Prop : s.runs <=% 1 };

`JobRunning : StateProp(JobState) = { JobState`s =>> Prop : s.status =% "running" };
`JobDone    : StateProp(JobState) = { JobState`s =>> Prop : s.status =% "done" };
`JobFinishes% = JobSpec Implies% (JobRunning ↝% JobDone);
```

## 5. Approximate Numbers in Core `wombat.wh`

In strict `wombat.wh`, `Float64` has no exact `+` or `×`; use single-rounding choice chains `a +' b -' c`
and `a ×' b /' c`, outward-rounded `Interval.of(lo, hi)`, or `Dist.pushforward(mu, rv)`.

---
name: wombat4
description: >-
  Write, debug, verify, and compile Wombat4 (.w and .wh) programs, proofs, TLA+
  specs, Scientific Wombat (sciw) calculations, and Literate Wombat PDFs. Use
  whenever authoring, editing, explaining, or reviewing Wombat4 code, custom
  operator environments, or Topos/Prop/TLA+ specifications, to avoid syntax and
  semantic misconceptions from Haskell, Rust, C, Python, or ML.
---

# Wombat4 Programming Skill

Wombat4 is a declarative, constraint-narrowing programming language whose pure
core is the internal (Mitchell--Bénabou) language of an **Elementary Topos**
with adhesive subtyping, bidirectional embeddings, explicit time-ordered
`Action`s, and user-defined mixfix/repeating operators.

## 1. Choose the Right Header First

Every `.w` file **must** begin with an include (except `#%` literate comment
lines, which may appear before `%/include`). `wombat_c [-I <ext_wlib>] <cmd> <wlib_dir> <file.w>`
searches `<wlib_dir>` and any `-I <dir>` paths automatically:

- **Strict mathematical core** (exact arithmetic, proofs, Topos/Class, TLA+):
  ```wombat
  %/include wombat.wh
  # Optional stdlib headers (include whichever you use):
  %/include std/string.wh
  %/include std/list.wh
  %/include std/map.wh
  %/include std/json.wh
  ```
  *(Inside `wombat/examples/`, relative `%/include ../wlib/wombat.wh` also works.)*
- **Scientific Wombat** (`-I ../wombat-sciw/wlib`; Julia/Fortran ergonomics, `Float64` `+`/`*`,
  Matrices, Tensors, AD, Geometric Algebra `Cl(p,q,r)`, Torsors, SI Units, physics):
  ```wombat
  %/include sciw.wh
  ```

## 2. Core Syntax & Mental Model

1. **Backticks on FIRST binding ONLY (critical!):**
   - `` `x = expr; `` (or pattern `` (`x, `y) = $; ``) binds a **new** identifier in the current scope.
   - **NEVER put a backtick on subsequent reads/uses of an already-bound variable!**
     Write `` `n = $; (n × n) + f(n - 1) `` — **never** `` (`n × `n) ``.
   - `` ``x `` (double backtick) introduces a free/type-pattern variable (e.g. `` `Torsor(``G:Group) ``).
   - No `let`, `var`, `def`, or `fn` keywords.
2. **Everything is a declarative constraint / type-lattice narrowing (NO `assert` keyword!):**
   - Writing `` `x = 5; `` or `x = 5` narrows `x` to `Nat//[5]`. Re-binding `x = 6` in
     the same scope *intersects* constraints (failing if incompatible!).
   - **Never write `assert ...`!** There is no `assert` keyword in Wombat4—a top-level unification
     statement `f(4) = 30;` **is** a runtime assertion (aborting if `f(4)` does not equal `30`).
   - Statements are separated by `;`; the last expression in a block or file is its result
     (end standalone scripts/tests with `unit`).
3. **Closures & implicit `$`:**
   - `{ : body }` is a closure taking implicit parameter `$` (`$in` / `$out`).
   - Typed closure: `` { Nat`n =>> Nat : ... } `` or `` { Nat`a * Nat`b =>> Nat : ... } ``
     or untyped destructuring `` { : (`a, `b) = $; a + b } ``.
   - Calling a procedure uses juxtaposition/space `f(x)` or `f x` — they are
     the **same** operator `[" "]` (`2+3` and `2 + 3` are identical).
4. **No `if`/`else` — use guarded combine (`+`) and fallback (`~`), and CALL `(unit)` inside bodies:**
   - `=` is **fail-or-left** unification/equality (`(x = 0)` succeeds if `x` unifies with `0`,
     otherwise fails the branch!).
   - `+` and `~` combine **closures** (`{ : ... } ~ { : ... }`), producing a **new closure**.
   - **CRITICAL:** When defining a function at top level, bind the combined closure directly;
     when branching **inside** a function or `for` loop body, you **MUST invoke** the combined
     closure with `(unit)` (or pipe a value into it via `val | ({ : ... } ~ { : ... })`):
   ```wombat
   # Top-level function definition (already a closureNat =>> Nat):
   `fact =
     { Nat`n =>> Nat : n = 0; 1 } ~
     { Nat`n =>> Nat : n × fact(n - 1) };

   # Branching INSIDE a procedure or `for` loop body -- MUST invoke `(unit)`!
   `clampInt = { Int * Int * Int =>> Int :
     (`x, `lo, `hi) = $;
     ({ : x < lo; lo } ~
      { : x > hi; hi } ~
      { : x })(unit)
   };
   ```
5. **Three distinct comparison operator families:**
   - **Fail-or-left** (control flow / guards): `=`, `≠`, `<`, `<=`, `>`, `>=`
   - **Boolean (`Bool`)**: `==`, `=?`, `≠?`, `<?`, `<=?`, `>?`, `>=?`
   - **Proposition (`Prop`)**: `=%`, `≠%`, `<%`, `<=%`, `>%`, `>=%`
   - Note: Wombat has **no** `&`/`&&`/`||` Boolean operators — use `allTrue([c1, c2])`
     (in `sciw.wh`), nested guards `{ : c1 = Bool.true; c2 = Bool.true; ... }`, or `And%`/`Or%` (in `Prop`).

## 3. Arrow Kinds, Structures, `DisjointUnion`, Maps, Refs & Streams

- **Arrow kinds (never write `->` for function types! `->` is `namedValue`):**
  - `=>` partial procedure | `=>>` total procedure (mechanically checked for structural descent!)
  - `<=>>` bidirectional embedding (`.rev` / `⁻¹`) | `<<=>>` isomorphism
  - `~>` partial `Action` | `~>>` total `Action` (time-ordered, may use `:=` / `new`)
  - `🕱=>`, `🕱=>>`, `🕱~>`, `🕱~>>` unchecked ("evil") fast overrides requiring a proof obligation
- **Subtyping & tuple products:**
  - `Nat isa Int isa Rational isa Real`; `Empty` is bottom, `Any` is top.
  - Subtypes/refinements: `Nat // { : $ > 0 }` or singleton `Nat//[42]`.
  - Tuple type product: `A * B` (in core `wombat.wh`, multiplication is `×`, **not** `*`!).
- **Structures (product records):**
  - Definition: `` `JobState = < : `status : String; `runs : Nat; >; ``
  - Instantiation: `` `s0 = @<JobState : status = "idle"; runs = 0;>; `` (`s0.status`, `s0.runs`).
- **`DisjointUnion` (tagged sum types / ADTs) & pattern matching (`|` + `~`):**
  - Declare variants with `.tag -> PayloadType` (using `->`, comma-separated, **no** `< : ... >`!):
  ```wombat
  `Expr = DisjointUnion(
    .lit -> Int,
    .add -> (Any * Any),
    .neg -> Any
  );

  # Construct values: Expr.lit(10), Expr.add((e1, e2)), Expr.neg(e1)
  # Pattern-match by piping `e | ( { : $ = Expr.tag `payload; ... } ~ ... )`:
  `evalExpr =
    { Nat`fuel * Expr _ =>> Int : fuel = 0; 0 } ~
    { Nat`fuel * Expr`e =>> Int :
      `f1 = fuel - 1;
      e | (
        { : $ = Expr.lit `n; n } ~
        { : $ = Expr.add (`a, `b); evalExpr(f1, a) + evalExpr(f1, b) } ~
        { : $ = Expr.neg `a; 0 - evalExpr(f1, a) } ~
        { : 0 }
      )
    };
  ```
- **Mutable references (`Assignable` vs `Pointer`) & Local Effect Encapsulation:**
  - `local(T, init)` creates a lexical block-scoped mutable `Assignable(T)`. Always parenthesize `local(Type, init)`, **read its current value via `r.get` (NEVER `r.asPointer.get`!)**, and mutate via `r := v` or `r +:= 1`.
  - Other lifetimes: `withRegion { \`r : ... }`, `new(T, init)` / `delete(p)`, `static(T, init)`.
  - **Local effect encapsulation (`~>>` $\to$ `=>>`):** Any `~>>` closure whose mutations touch *only* fresh private `local` / `withRegion` slots automatically promotes to pure `=>>`!
- **Persistent `Map(K, V)` & `FinSet(K)` (`%/include std/map.wh`) and `List` (`%/include std/list.wh`):**
  - `emptyMap` and `emptyFinSet` are **values** (never write `emptyMap()`).
  - Persistent `Map` methods: `m.has(k)` (`Bool`), `m.get(k)` (`V`, fails if absent), `m.put(k, v)` (returns updated `Map` — **use `.put`, NOT `.set`!**), `m.remove(k)`, `m.keys` (`List(K)` property, no parens).
  - Updating a `local` map accumulator:
    ```wombat
    `freqMap = { List(String)`xs ~>> Map(String, Nat) :
      `m = local(Map(String, Nat), emptyMap);
      for `s in xs do
        `prev = ({ : m.get.has(s) = Bool.true; m.get.get(s) } ~ { : 0 })(unit);
        m := m.get.put(s, prev + 1)
      od;
      m.get
    };
    ```
  - List methods & `std/list.wh`: `[1, 2, 3]`, `.length`, `.at(i)`, `listAppend(xs, x)`, `listConcat(a, b)`, `listContains(xs, x)`, `listReverse(xs)`, `listMap`, `listFilter`.
- **Lazy Streams (`Stream` / `ActionStream`, `yield`, `yieldFrom`, `take`, `for`):**
  - Every `{' X : ... }` stream body must be **pure and total (`=>>`)** (it may only call `=>>` functions, never partial `=>` functions!). Therefore recursive `{'` stream generators take a decreasing `Nat` step budget `rem` (`rem - 1`):
    ```wombat
    `arithStream = { Nat`rem * Nat`cur * Nat`step =>> Stream(Nat) :
      ({ : rem = 0; {' Nat : unit } } ~
       { : {' Nat : yield(cur); yieldFrom(arithStream(rem - 1, cur + step, step)) } })(unit)
    };
    # Extract prefix as List(Nat): take(4, arithStream(10, 5, 3)) -> [5, 8, 11, 14]
    ```
  - Loop over `List` or `Stream`: `` for `x in xs do ... od ``.

## 4. Top AI Misconceptions (Don't vs. Do)

| Mistake | Why It Fails | Write Instead |
|---|---|---|
| `` `n = $; `n + 1 `` | Backtick used on second reference to `n` | `` `n = $; n + 1 `` (backtick **first** binding only!) |
| `{ : x < 0; 0 } ~ { : x }` inside body | Combined closures are not called automatically | `({ : x < 0; 0 } ~ { : x })(unit)` |
| `DisjointUnion(< : ... >)` | Wrong sum-type syntax | `DisjointUnion(.a -> Int, .b -> String)` |
| `m.set(k, v)` on a `Map` | `.set` is for `Pointer`; `Map` is persistent | `m.put(k, v)` (and `m := m.get.put(k, v)` on `local`) |
| `Nat -> Nat` | `->` is `namedValue`, not function arrow | `Nat =>> Nat` |
| `a * b` in `wombat.wh` | `*` is tuple type product in `wombat.wh` | `a × b` in `wombat.wh`, or `a * b` in `sciw.wh` |
| `0.1 + 0.2` in `wombat.wh` | `Float64` has no exact `+` in `wombat.wh` | `0.1 +' 0.2` in `wombat.wh`, or use `sciw.wh` |
| `deriv({ Real => Real : ... }, 3.0)` | `deriv` passes a `DualVal`, not `Real` | Untyped closure: `deriv({ : \`x = $; ... }, 3.0)` |
| `local List(T) fn(x)` | Juxtaposition parses `(List(T) fn)(x)` | Always parenthesize `local(List(T), fn(x))` |
| `emptyMap(unit)` / `m.keys()` | `emptyMap`, `emptyFinSet`, `m.keys` are values | Write `emptyMap`, `emptyFinSet`, `m.keys` |
| Non-descending recursion in `=>>` | `totality.wh` checks direct structural descent on `=>>` | Pass `n - 1` / `fuel - 1` **directly** in the recursive call `f(n - 1)` (not via an alias `` `p = n - 1; f(p) ``), or use `=>` |
| Writing `assert f(x) = y;` or `=%` in runtime code | No `assert` keyword; `=%` builds a `Prop`, not a guard | Write `f(x) = y;` for assertions/guards, `==` for `Bool`, `=%` only inside `Prop` specs |
| Putting `@⊥` in non-final `~` branch | `@⊥` fails branch and falls through to next `~` | Put `@⊥` only in the final `~` branch |

## 5. Mandatory Verification Workflow

Always validate any Wombat4 file with `wombat_c` before presenting it (pass `-I <ext_wlib>` for external libraries like `../wombat-sciw/wlib`):

```bash
# 0. Bootstrap the native self-hosted compiler (C99 seed -> Stage 2)
make -C /path/to/wombat bootstrap

# 1. Static check & precedence/bracketing lint (W001..W006)
wombat_c check /path/to/wombat/wlib path/to/file.w
wombat_c lint  /path/to/wombat/wlib path/to/file.w

# 2. Check Prop proofs / Mini-TLC TLA+ / LAWS.wh contracts
wombat_c strict-proofs /path/to/wombat/wlib path/to/file.w
wombat_c check-tla     /path/to/wombat/wlib path/to/file.w
wombat_c verify-laws   /path/to/wombat/wlib path/to/laws_dir

# 3. Compile to a native C99 executable and run it
wombat_c build-c /path/to/wombat/wlib /path/to/wombat/runtime path/to/file.w /tmp/prog && /tmp/prog

# 4. Literate PDF & LSP (via companion repo ../wombat-ui)
../wombat-ui/build/wombat_ui literate ../wombat/wlib ../wombat/runtime path/to/file.w path/to/file.pdf
../wombat-ui/build/wombat_ui lsp ../wombat/wlib
```

## 6. Deeper References (Load When Needed)

- **Scientific Wombat (`sciw.wh`), AD, GA, Differential Geometry, DEC/PDEs, Spectral/Quantum/NCG, Exact Physics & Literate PDFs:**
  see [references/sciw_and_physics.md](./references/sciw_and_physics.md)
- **Topos `Prop` Proofs, `omega`, `$TBS`, `Action`/`TimeOrder`, and TLA+ (`check-tla` / `LAWS.wh`):**
  see [references/proofs_and_tla.md](./references/proofs_and_tla.md)
- **User-Defined Mixfix/Repeating Operators & Custom `.wh` Environments:**
  see [references/operators_and_envs.md](./references/operators_and_envs.md)
- **Opt-In Secure Mode (`%^secure`, `[' ... ]` footprints, capabilities, `LAWS.wh` `PolicyCap`, `validate-opt`):**
  use the sibling skill [wombat4-secure](../wombat4-secure/SKILL.md).

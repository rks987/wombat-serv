# Wombat4 Ecosystem Governance & Stewardship

The Wombat4 programming language and its companion repositories (`wombat`, `wombat-sciw`, `wombat-serv`, `wombat-ui`, `wombat-docs`, and `wombat-edugames`) are open-source software licensed under the **Apache License, Version 2.0**.

## Guiding Principles

All technical evolution across the ecosystem follows the architectural principles of Wombat4:
1. **Topos & Declarative Integrity:** Preserving the pure Mitchell–Bénabou Topos core, declarative constraint narrowing, and the separation of fail-or-left guards (`=`, `<`), `Bool` (`==`, `<?`), and `Prop` (`=%`, `<%`).
2. **Zero-Dependency C99 Durability:** Core `wombat` always maintains a bit-for-bit 3-stage self-hosting fixed point over portable C99 without heavy external compiler dependencies.
3. **Proof- & Law-Guarded Security:** Changes to `%^secure` packages must pass `wombat_c check --secure` and `verify-laws --secure` with zero `$TBS` holes and intact `PolicyCap` guarantees.

## Contribution & Stewardship Tiers

1. **Users & Explorers:** Report bugs, ask questions, test examples, and propose documentation or educational game ideas.
2. **Contributors:** Submit pull requests under Apache-2.0 ("inbound = outbound") passing `make test` and `wombat_c lint`.
3. **Subproject Maintainers:** Trusted contributors granted maintainer access to specific companion repositories (such as `wombat-edugames`, `wombat-docs`, or `wombat-sciw`).
4. **Core Stewards:** Seasoned maintainers entrusted with Organization co-ownership, core compiler/runtime stewardship, and long-term project continuity.

## Long-Term Continuity

To guarantee permanent scientific and engineering availability regardless of individual availability:
- Every public repository is explicitly licensed under **Apache-2.0**.
- Core `wombat` ships a self-contained C99 bootstrap seed (`bootstrap/wombat_c.c`) requiring only a standard C99 compiler.
- Public releases are intended for permanent archival via **Software Heritage** and **Zenodo**.
- If the founder or an active Core Steward becomes unreachable for 60 consecutive days, remaining designated Core Stewards (or the designated GitHub Account Successor) assume stewardship under these principles.

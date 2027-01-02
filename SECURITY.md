# Security Policy

## Wombat4 Security Model (`%^secure` & `LAWS.wh`)

Wombat4 provides compiler-enforced capability safety, taint/secret information-flow tracking, mechanical structural totality, and independent `LAWS.wh` / Mini-TLC TLA+ contract verification via opt-in Secure Mode (`%^secure` / `wombat_c --secure`).

Security-sensitive modules (such as `wombat-serv`'s `wlib/serv/core.wh` and `wombat-supervise`'s `wlib/supervise/core.wh`) enforce:
- `PolicyCap(io(∅), noStatic, noEvil, noExtern)` in `LAWS.wh`
- Zero undischarged `$TBS` proof holes (`verify-laws --secure`)
- Explicit validation of all `Untrusted` external inputs before reaching file, command, SQL, or HTML/URL sinks

## Reporting a Vulnerability

Please **do not** open a public GitHub issue for suspected security vulnerabilities (such as `%^secure` soundness bypasses, C99 runtime memory-safety bugs in `wombat_rt.c`, `verify-laws` contract bypasses, or `wombat-serv` XSS/session/SQL flaws).

Instead:
1. Use **GitHub Private Vulnerability Reporting** ("Report a vulnerability" under the repository's **Security** tab on GitHub), or
2. Contact the repository maintainer/stewards privately via the contact listed on the GitHub Organization profile.

Please include a minimal `.w` / `.wh` reproduction and the output of `wombat_c check --secure` or `verify-laws --secure` where applicable.

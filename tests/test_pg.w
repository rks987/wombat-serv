%/include serv.wh
# tests/test_pg.w -- Live PostgreSQL 18 Integration Test Suite in Pure Wombat4
#
# Usage:
#   test_pg <path/to/wombat_pg> <pg_dsn>

`argv = cliArgs();
argv.length >= 2;
`conn = pgConn(argv.at(0), argv.at(1));

# --- 1. Typed PgTable Schema & DDL Generation ---

`ACCOUNTS_TBL = pgTable("accounts", [
  pgColSerialPk("id"),
  pgColUniqueText("owner"),
  pgColCheckInt("balance", "balance >= 0", "0"),
  pgColBool("active", Bool.true)
]);

`ddl = pgCreateTableSql(ACCOUNTS_TBL);
strContains(ddl, "CREATE TABLE IF NOT EXISTS accounts") = Bool.true;
strContains(ddl, "owner TEXT NOT NULL UNIQUE") = Bool.true;
strContains(ddl, "CHECK (balance >= 0)") = Bool.true;

pgExec(conn, pgSql("DROP TABLE IF EXISTS accounts"));
pgExec(conn, pgSql(ddl));

# --- 2. Parameterized Queries (SQL-Injection Proof via PQexecParams) ---

pgExec(conn, pgStmt("INSERT INTO accounts (owner, balance) VALUES ($1, $2)", ["Alice", "100"]));
pgExec(conn, pgStmt("INSERT INTO accounts (owner, balance) VALUES ($1, $2)", ["Bob", "50"]));

# Hostile SQL-injection payload must be stored literally as a single text value!
`hostile = "O'Reilly'; DROP TABLE accounts; --";
pgExec(conn, pgStmt("INSERT INTO accounts (owner, balance) VALUES ($1, $2)", [hostile, "25"]));

`rHostile = pgQueryOne(conn, pgStmt("SELECT owner, balance FROM accounts WHERE owner = $1", [hostile]));
pgRowStr(rHostile, "owner") = hostile;
pgRowInt(rHostile, "balance") = 25;

# --- 3. `pgQueryOne` Uses Failure (`Empty`) Instead of NULL ---

`rAlice = pgQueryOne(conn, pgStmt("SELECT owner, balance, active FROM accounts WHERE owner = $1", ["Alice"]));
pgRowStr(rAlice, "owner") = "Alice";
pgRowInt(rAlice, "balance") = 100;
pgRowBool(rAlice, "active") = Bool.true;

`missingFallback = ({ :
  `r = pgQueryOne(conn, pgStmt("SELECT owner FROM accounts WHERE owner = $1", ["Nobody"]));
  pgRowStr(r, "owner")
} ~ { : "NOT_FOUND" })(unit);
missingFallback = "NOT_FOUND";

# --- 4. `pgStream` Lazy `ActionStream(PgRow)` Cursor ---

`totalBal = local Int 0;
`rowCount = local Nat 0;
for `row in pgStream(conn, pgSql("SELECT owner, balance FROM accounts ORDER BY id ASC")) do
  totalBal +:= pgRowInt(row, "balance");
  rowCount +:= 1
od;
rowCount.get = 3;
totalBal.get = 175;

# --- 5. ACID `pgTx`: Successful Atomic Transfer (Alice -30, Bob +30) ---

pgTx(conn, { PgTx`tx ~> Unit :
  txAdd(tx, pgStmt("UPDATE accounts SET balance = balance - $1 WHERE owner = $2", ["30", "Alice"]));
  txAdd(tx, pgStmt("UPDATE accounts SET balance = balance + $1 WHERE owner = $2", ["30", "Bob"]));
  unit
});

pgRowInt(pgQueryOne(conn, pgStmt("SELECT balance FROM accounts WHERE owner = $1", ["Alice"])), "balance") = 70;
pgRowInt(pgQueryOne(conn, pgStmt("SELECT balance FROM accounts WHERE owner = $1", ["Bob"])), "balance") = 80;

# --- 6. ACID `pgTx`: Rollback on Wombat4 `~>` Guard Failure (Nothing Committed!) ---

`wombatGuardAbort = ({ :
  pgTx(conn, { PgTx`tx ~> Unit :
    txAdd(tx, pgStmt("UPDATE accounts SET balance = balance + $1 WHERE owner = $2", ["999", "Bob"]));
    # Wombat guard fails (70 >= 999 narrows to Empty) -> pgTx aborts before COMMIT!
    70 >= 999;
    unit
  });
  "COMMITTED"
} ~ { : "ABORTED_BY_WOMBAT" })(unit);
wombatGuardAbort = "ABORTED_BY_WOMBAT";

pgRowInt(pgQueryOne(conn, pgStmt("SELECT balance FROM accounts WHERE owner = $1", ["Bob"])), "balance") = 80;

# --- 7. ACID `pgTx`: Rollback on Postgres `CHECK (balance >= 0)` Constraint Violation ---

`pgCheckRollback = ({ :
  pgTx(conn, { PgTx`tx ~> Unit :
    # First update succeeds inside BEGIN, second violates CHECK (balance >= 0) -> FULL ROLLBACK!
    txAdd(tx, pgStmt("UPDATE accounts SET balance = balance + $1 WHERE owner = $2", ["200", "Bob"]));
    txAdd(tx, pgStmt("UPDATE accounts SET balance = balance - $1 WHERE owner = $2", ["200", "Alice"]));
    unit
  });
  "COMMITTED"
} ~ { : "ROLLED_BACK_BY_PG" })(unit);
pgCheckRollback = "ROLLED_BACK_BY_PG";

# Verify Bob did NOT keep the +200 from statement 1!
pgRowInt(pgQueryOne(conn, pgStmt("SELECT balance FROM accounts WHERE owner = $1", ["Alice"])), "balance") = 70;
pgRowInt(pgQueryOne(conn, pgStmt("SELECT balance FROM accounts WHERE owner = $1", ["Bob"])), "balance") = 80;

# --- 8. Live PostgreSQL `LISTEN` / `NOTIFY` ---

(`gotNt, `ntCh, `ntPl) = pgListenOnce(conn, "wombat_test_ch", 1000, "hello_from_pg18");
gotNt = Bool.true;
ntCh = "wombat_test_ch";
ntPl = "hello_from_pg18";

print("[test_pg] ALL POSTGRESQL 18 INTEGRATION CHECKS PASSED");
unit

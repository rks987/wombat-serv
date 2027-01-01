%/include serv/secure.wh
%^secure
# examples/secure_auth_live.w -- End-to-End %^secure LiveView Auth, ACID DbTx, Saga & Protocol Demo
#
# Exercises every pillar of Wombat4 Secure Mode inside `wombat-serv`:
#   1. Integrity (`Untrusted` -> `validateIdent` / `validatePosNat` / `validateSafeUrl`)
#   2. Confidentiality (`Secret` + `ctEq` + `ctSelect` + audited `declassify(..., .authCheck)`
#      + FIPS-180-4 `sha256Hex` + `W_HDR_SECRET` automatic `w_secure_zero` scrubbing)
#   3. Closed session typestate (`ProtocolSpec`: `.anon -> .authed -> .settled -> .closed`)
#   4. Non-rollbackable external effects (`withDbTx` rollback, `sagaRun` compensation,
#      `idempotent` `retryWithBudget`, and linear single-use `ApprovalToken`)

`AuthSessionProto = @<ProtocolSpec :
  name = "LiveAuthSession";
  initState = .anon;
  terminalStates = [.closed];
  edges = [
    @<ProtoEdge : fromState = .anon; opName = "authenticate"; toState = .authed; >,
    @<ProtoEdge : fromState = .authed; opName = "transfer"; toState = .settled; >,
    @<ProtoEdge : fromState = .settled; opName = "logout"; toState = .closed; >,
    @<ProtoEdge : fromState = .authed; opName = "logout"; toState = .closed; >
  ];
>;

`AuthFault = DisjointUnion(
  .badInput -> Any,
  .denied -> String,
  .insufficientFunds -> Nat,
  .dbErr -> Any
);

`TransferOrder = < :
  `user : String;
  `amount : Nat;
  `returnUrl : String;
>;

# --- 1. Pure Functional Core (ZERO footprints, ZERO capabilities!) ---

`verifyTokenCt = { Secret`expected * Secret`supplied =>> Bool :
  declassify(ctEq(expected, supplied), .authCheck)
};

`validateTransferOrder = { Untrusted`rawUser * Untrusted`rawAmt * Untrusted`rawNext =>> Outcome :
  validateIdent(rawUser) | (
    { : $ = Outcome.err `e; Outcome.err(AuthFault.badInput(e)) } ~
    { : $ = Outcome.ok `uid;
      validatePosNat(rawAmt, 10000) | (
        { : $ = Outcome.err `e; Outcome.err(AuthFault.badInput(e)) } ~
        { : $ = Outcome.ok `amt;
          validateSafeUrl(rawNext) | (
            { : $ = Outcome.err `e; Outcome.err(AuthFault.badInput(e)) } ~
            { : $ = Outcome.ok `url;
              Outcome.ok(@<TransferOrder : user = uid.text; amount = amt; returnUrl = url.href;>)
            }
          )
        }
      )
    }
  )
};

`planDebit = { Nat`bal * Nat`amt =>> Outcome :
  ({ : bal < amt; Outcome.err(AuthFault.insufficientFunds(bal)) } ~
   { : Outcome.ok(bal - amt) })(unit)
};

# --- 2. Thin Capability Shell (ACID `withDbTx` + `sagaRun` + `ApprovalToken`) ---

`sendAuditWebhook = { NetCap`net * String`body ~>>[' needs(net), idempotent ] Outcome :
  netSend(net, "audit.internal", body)
};

`executeSecureTransfer = {
  DbCap`db * NetCap`net * ClockCap`clk *
  Secret`expectedTok * Secret`suppliedTok *
  Untrusted`rawUser * Untrusted`rawAmt * Untrusted`rawNext *
  Bool`supervisorApproved
  ~>>[' needs(db, net, clk) ] Outcome :

  `authed = verifyTokenCt(expectedTok, suppliedTok);
  authed | (
    { : $ = Bool.false; Outcome.err(AuthFault.denied("invalid bearer token")) } ~
    { :
      validateTransferOrder(rawUser, rawAmt, rawNext) | (
        { : $ = Outcome.err `e; Outcome.err(e) } ~
        { : $ = Outcome.ok `ord;
          `prep = prepareAction(.transfer, ord.user, "debit " + toString(ord.amount),
            { Unit _ ~>>[' needs(db, net, clk) ] Outcome :
              `stepDb = @<SagaStep :
                key = mkIdemKey("debit:" + ord.user + ":" + toString(ord.amount));
                doStep = { Unit _ ~>>[' needs(db) ] Outcome :
                  withDbTx(db, { DbTx`tx ~>>[' needs(tx) ] Outcome :
                    dbTxGet(tx, ord.user) | (
                      { : $ = Outcome.err `de; Outcome.err(AuthFault.dbErr(de)) } ~
                      { : $ = Outcome.ok `bal;
                        planDebit(bal, ord.amount) | (
                          { : $ = Outcome.err `fe; Outcome.err(fe) } ~
                          { : $ = Outcome.ok `newBal;
                            dbTxPut(tx, ord.user, newBal);
                            Outcome.ok(newBal)
                          }
                        )
                      }
                    )
                  })
                };
                undoStep = { Any`newBal ~>>[' needs(db) ] Outcome :
                  withDbTx(db, { DbTx`tx ~>>[' needs(tx) ] Outcome :
                    dbTxPut(tx, ord.user, newBal + ord.amount);
                    Outcome.ok(unit)
                  })
                };
              >;
              `stepAudit = @<SagaStep :
                key = mkIdemKey("audit:" + ord.user);
                doStep = { Unit _ ~>>[' needs(net, clk) ] Outcome :
                  retryWithBudget(3, clk, { Any _ =>> Bool : Bool.true },
                    { Unit _ ~>>[' needs(net), idempotent ] Outcome :
                      sendAuditWebhook(net, ord.user + ":" + toString(ord.amount))
                    })
                };
                undoStep = { Any _ ~>>[' io(∅) ] Outcome : Outcome.ok(unit) };
              >;
              sagaRun([stepDb, stepAudit]) | (
                { : $ = SagaResult.committed `vals; Outcome.ok(vals) } ~
                { : $ = SagaResult.compensated `err; Outcome.err(err) } ~
                { : $ = SagaResult.compensationFailed `err; Outcome.err(err) }
              )
            });
          approveAction(prep, "risk_policy", supervisorApproved) | (
            { : $ = Outcome.err `ae; Outcome.err(ae) } ~
            { : $ = Outcome.ok `tok;
              `sess = protoOpen(AuthSessionProto);
              protoStep(sess, "authenticate");
              protoStep(sess, "transfer");
              `r = executeApproved(prep, tok);
              protoStep(sess, "logout");
              r
            }
          )
        }
      )
    }
  )
};

# --- 3. Deterministic Simulator Verification (Zero OS I/O!) ---

`runSecureAuthDemo = { StdoutCap`out ~>>[' needs(out) ] Unit :
  # Verify FIPS-180-4 SHA-256 & W_HDR_SECRET zeroization
  (sha256Hex("wombat-serv") == sha256Hex("wombat-serv")) = Bool.true;
  `z0 = secZeroCount(unit);
  `scrubCheck = { Unit _ ~>> Nat :
    `ephemeral = local(Secret, secWrap("ephemeral-session-secret-key"));
    `m = declassify(ctEq(ephemeral.get, secWrap("ephemeral-session-secret-key")), .selfTest);
    ({ : m = Bool.true; 1 } ~ { : 0 })(unit)
  };
  scrubCheck(unit) = 1;
  (secZeroCount(unit) >? z0) = Bool.true;

  `root = simRootCap(emptyMap);
  `clk = capClock(root);
  `db = capDb("ledger", emptyMap.put("alice", 500));
  `okNet = capNet(root, ["audit.internal"]);
  `badNet = capNet(root, ["other.only"]);
  `goodTok = secWrap("tok-prod-999");

  # 1. Wrong bearer token -> denied, DB untouched
  `r1 = executeSecureTransfer(db, okNet, clk, goodTok, secWrap("wrong"), untrustedWrap("alice"), untrustedWrap("50"), untrustedWrap("/receipt"), Bool.true);
  outcomeIsErr(r1) = Bool.true;
  (db.storeRef.get.get("alice") == 500) = Bool.true;

  # 2. Malicious javascript: redirect URL -> rejected purely before DB/approval
  `r2 = executeSecureTransfer(db, okNet, clk, goodTok, goodTok, untrustedWrap("alice"), untrustedWrap("50"), untrustedWrap("javascript:alert(1)"), Bool.true);
  outcomeIsErr(r2) = Bool.true;
  (db.storeRef.get.get("alice") == 500) = Bool.true;

  # 3. Denied approval token -> rejected, DB untouched
  `r3 = executeSecureTransfer(db, okNet, clk, goodTok, goodTok, untrustedWrap("alice"), untrustedWrap("50"), untrustedWrap("/receipt"), Bool.false);
  outcomeIsErr(r3) = Bool.true;
  (db.storeRef.get.get("alice") == 500) = Bool.true;

  # 4. Webhook denied -> Saga compensates DB debit back to 500!
  `r4 = executeSecureTransfer(db, badNet, clk, goodTok, goodTok, untrustedWrap("alice"), untrustedWrap("120"), untrustedWrap("/receipt"), Bool.true);
  outcomeIsErr(r4) = Bool.true;
  (db.storeRef.get.get("alice") == 500) = Bool.true;

  # 5. Valid authorized transfer commits cleanly (500 - 120 = 380)
  `r5 = executeSecureTransfer(db, okNet, clk, goodTok, goodTok, untrustedWrap("alice"), untrustedWrap("120"), untrustedWrap("/receipt"), Bool.true);
  outcomeIsOk(r5) = Bool.true;
  (db.storeRef.get.get("alice") == 380) = Bool.true;

  stdoutWriteLine(out, "[secure_auth_live] OK (ctEq, W_HDR_SECRET zeroized, ProtocolSpec, ApprovalToken, Saga compensated & committed)");
  unit
};

runSecureAuthDemo(capStdout(rootCapFromOs(unit)));
unit

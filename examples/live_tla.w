%/include wombat.wh
# examples/live_tla.w -- TLA+ Safety, Liveness & Stuttering-Refinement Verification of LiveView
#
# Exhaustively model-checked by Mini-TLC (`wombat_c check-tla`):
#   1. Counter LiveView (`CtrSpec`):
#        - `CtrBoundSafe%`: count never exceeds bound 5
#   2. Multi-Stage Checkout LiveView (`CheckoutSpec`):
#        - Uses `Unchanged%([...])` frame conditions
#        - `CheckoutNoDoubleCharge%`: `submissions <=% 1` in every reachable state
#        - `CheckoutAuthGuard%`: never `"submitting"` or `"confirmed"` while logged out
#        - `CheckoutSettles%`: `(phase =% "submitting") ↝% (confirmed Or% failed)` under `WF%`
#        - `CheckoutRefinesAbs%`: concrete UI state machine stutter-refines `AbsCheckoutSpec`

%^import wombat.spec.temporal

# ===========================================================================
# 1. Bounded Counter LiveView Model
# ===========================================================================

`CtrModel = < :
  `count : Nat;
  `locked : Bool;
>;

`CtrVars = { CtrModel`s =>> Nat * Bool : (s.count, s.locked) };

`CtrInit : StateProp(CtrModel) =
  { CtrModel`s =>> Prop : (s.count =% 0) And% (s.locked =% Bool.false) };

`CtrInc : StepProp(CtrModel) =
  { CtrModel`s * CtrModel`s' =>> Prop :
    (s.locked =% Bool.false) And% (s.count <% 5)
    And% (s'.count =% s.count + 1) And% Unchanged%(s.locked)
  };

`CtrToggle : StepProp(CtrModel) =
  { CtrModel`s * CtrModel`s' =>> Prop :
    Unchanged%(s.count)
    And% (((s.locked =% Bool.false) And% (s'.locked =% Bool.true))
          Or% ((s.locked =% Bool.true) And% (s'.locked =% Bool.false)))
  };

`CtrNext : StepProp(CtrModel) =
  { CtrModel`s * CtrModel`s' =>> Prop : CtrInc(s, s') Or% CtrToggle(s, s') };

`CtrSpec : TempProp(CtrModel) =
  CtrInit And% □%[CtrNext]_CtrVars And% WF%(CtrVars, CtrInc);

`CtrBoundSafe% = CtrSpec Implies% □%{ CtrModel`s =>> Prop : s.count <=% 5 };

# ===========================================================================
# 2. Abstract Business Checkout Spec & Concrete Multi-Stage LiveView Model
# ===========================================================================

`AbsCkState = < :
  `loggedIn : Bool;
  `submissions : Nat;
  `settled : Bool;
>;

`AbsCkVars = { AbsCkState`s =>> Bool * Nat * Bool : (s.loggedIn, s.submissions, s.settled) };

`AbsCkInit : StateProp(AbsCkState) =
  { AbsCkState`s =>> Prop :
    (s.loggedIn =% Bool.false) And% (s.submissions =% 0) And% (s.settled =% Bool.false)
  };

`AbsCkNext : StepProp(AbsCkState) =
  { AbsCkState`s * AbsCkState`s' =>> Prop :
    ((s.loggedIn =% Bool.false) And% (s'.loggedIn =% Bool.true) And% Unchanged%([s.submissions, s.settled]))
    Or%
    ((s.loggedIn =% Bool.true) And% (s.submissions =% 0) And% (s.settled =% Bool.false)
      And% (s'.submissions =% 1) And% Unchanged%([s.loggedIn, s.settled]))
    Or%
    ((s.submissions =% 1) And% (s.settled =% Bool.false)
      And% (s'.settled =% Bool.true) And% Unchanged%([s.loggedIn, s.submissions]))
    Or%
    ((s.settled =% Bool.true) And% Unchanged%([s.loggedIn, s.submissions, s.settled]))
  };

`AbsCheckoutSpec : TempProp(AbsCkState) =
  AbsCkInit And% □%[AbsCkNext]_AbsCkVars;

`CkState = < :
  `phase : String;
  `loggedIn : Bool;
  `items : Nat;
  `submissions : Nat;
  `settled : Bool;
>;

`CkVars = { CkState`s =>> String * Bool * Nat * Nat * Bool :
  (s.phase, s.loggedIn, s.items, s.submissions, s.settled)
};

`CkInit : StateProp(CkState) =
  { CkState`s =>> Prop :
    (s.phase =% "cart") And% (s.loggedIn =% Bool.false)
    And% (s.items =% 0) And% (s.submissions =% 0) And% (s.settled =% Bool.false)
  };

`CkLogin : StepProp(CkState) =
  { CkState`s * CkState`s' =>> Prop :
    (s.loggedIn =% Bool.false)
    And% (s'.loggedIn =% Bool.true)
    And% Unchanged%([s.phase, s.items, s.submissions, s.settled])
  };

`CkAddItem : StepProp(CkState) =
  { CkState`s * CkState`s' =>> Prop :
    (s.phase =% "cart") And% (s.items <% 2)
    And% (s'.items =% s.items + 1)
    And% Unchanged%([s.phase, s.loggedIn, s.submissions, s.settled])
  };

`CkReview : StepProp(CkState) =
  { CkState`s * CkState`s' =>> Prop :
    (s.phase =% "cart") And% (s.loggedIn =% Bool.true) And% (s.items >% 0)
    And% (s'.phase =% "review")
    And% Unchanged%([s.loggedIn, s.items, s.submissions, s.settled])
  };

`CkSubmit : StepProp(CkState) =
  { CkState`s * CkState`s' =>> Prop :
    (s.phase =% "review") And% (s.loggedIn =% Bool.true) And% (s.submissions =% 0)
    And% (s'.phase =% "submitting") And% (s'.submissions =% s.submissions + 1)
    And% Unchanged%([s.loggedIn, s.items, s.settled])
  };

`CkSettle : StepProp(CkState) =
  { CkState`s * CkState`s' =>> Prop :
    (s.phase =% "submitting")
    And% ((s'.phase =% "confirmed") Or% (s'.phase =% "failed"))
    And% (s'.settled =% Bool.true)
    And% Unchanged%([s.loggedIn, s.items, s.submissions])
  };

`CkNext : StepProp(CkState) =
  { CkState`s * CkState`s' =>> Prop :
    CkLogin(s, s') Or% CkAddItem(s, s') Or% CkReview(s, s') Or% CkSubmit(s, s') Or% CkSettle(s, s')
  };

`CheckoutSpec : TempProp(CkState) =
  CkInit And% □%[CkNext]_CkVars And% WF%(CkVars, CkSettle);

`absCkMap = { CkState`s =>> AbsCkState :
  @<AbsCkState : loggedIn = s.loggedIn; submissions = s.submissions; settled = s.settled;>
};

`CheckoutNoDoubleCharge% =
  CheckoutSpec Implies% □%{ CkState`s =>> Prop : s.submissions <=% 1 };

`CheckoutAuthGuard% =
  CheckoutSpec Implies% □%{ CkState`s =>> Prop :
    Not%((s.loggedIn =% Bool.false) And% ((s.phase =% "submitting") Or% (s.phase =% "confirmed")))
  };

`CkSubmitting : StateProp(CkState) = { CkState`s =>> Prop : s.phase =% "submitting" };
`CkSettled    : StateProp(CkState) = { CkState`s =>> Prop : (s.phase =% "confirmed") Or% (s.phase =% "failed") };
`CheckoutSettles% = CheckoutSpec Implies% (CkSubmitting ↝% CkSettled);

`CheckoutRefinesAbs% = CheckoutSpec Implies% Refines%(AbsCheckoutSpec, absCkMap);

unit

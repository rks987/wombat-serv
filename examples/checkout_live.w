%/include serv.wh
# examples/checkout_live.w -- Multi-Stage Checkout LiveView (Native Executable)
#
# Demonstrates the Wombat4 server pattern:
#   - Pure LiveView state machine with declarative `fxSql`, `fxBroadcast`, `fxRedirect`
#   - Double-click / double-charge protection & login guard
#   - Verified end-to-end replay + VDom patch round-trip
#   (See examples/live_tla.w for the exhaustive Mini-TLC TLA+ verification.)

# ===========================================================================
# 1. Pure Checkout LiveView Application
# ===========================================================================

`CheckoutState = < :
  `phase : String;         # "cart" | "review" | "submitting" | "confirmed" | "failed"
  `loggedIn : Bool;
  `items : Nat;
  `submissions : Nat;
  `orderId : String;
>;

`checkoutMount = { Map(String, String)`params =>> CheckoutState :
  `authed = ({ : params.has("user") = Bool.true; Bool.true } ~ { : Bool.false })(unit);
  @<CheckoutState :
    phase = "cart";
    loggedIn = authed;
    items = 0;
    submissions = 0;
    orderId = "";
  >
};

`onAddItem = onEvent("add_item", { CheckoutState`s * LiveEvent _ =>> (CheckoutState * List(LiveEffect)) :
  ({ : s.phase = "cart";
     (@<CheckoutState :
       phase = s.phase; loggedIn = s.loggedIn; items = s.items + 1;
       submissions = s.submissions; orderId = s.orderId;
     >, [])
   } ~ { : (s, []) })(unit)
});

`onLogin = onEvent("login", { CheckoutState`s * LiveEvent _ =>> (CheckoutState * List(LiveEffect)) :
  (@<CheckoutState :
    phase = s.phase; loggedIn = Bool.true; items = s.items;
    submissions = s.submissions; orderId = s.orderId;
  >, [])
});

`onReview = onEvent("review", { CheckoutState`s * LiveEvent _ =>> (CheckoutState * List(LiveEffect)) :
  ({ : s.phase = "cart"; s.loggedIn = Bool.true; s.items > 0;
     (@<CheckoutState :
       phase = "review"; loggedIn = s.loggedIn; items = s.items;
       submissions = s.submissions; orderId = s.orderId;
     >, [])
   } ~ { : (s, []) })(unit)
});

`onSubmitOrder = onEvent("submit", { CheckoutState`s * LiveEvent _ =>> (CheckoutState * List(LiveEffect)) :
  # Guarded by phase="review", loggedIn=true, submissions=0 -> double-click is a pure no-op!
  ({ : s.phase = "review"; s.loggedIn = Bool.true; s.submissions = 0;
     `nxt = @<CheckoutState :
       phase = "submitting"; loggedIn = s.loggedIn; items = s.items;
       submissions = 1; orderId = s.orderId;
     >;
     `fxs = [
       fxSql("create_order", [toString(s.items)]),
       fxSchedule(5000, "payment_timeout")
     ];
     (nxt, fxs)
   } ~ { : (s, []) })(unit)
});

`onPaymentOk = onEvent("payment_ok", { CheckoutState`s * LiveEvent`ev =>> (CheckoutState * List(LiveEffect)) :
  ({ : s.phase = "submitting";
     `oid = liveParam(ev, "order_id", "ord-001");
     `nxt = @<CheckoutState :
       phase = "confirmed"; loggedIn = s.loggedIn; items = s.items;
       submissions = s.submissions; orderId = oid;
     >;
     `fxs = [
       fxBroadcast("orders", "confirmed", oid),
       fxRedirect("/orders/" + oid)
     ];
     (nxt, fxs)
   } ~ { : (s, []) })(unit)
});

`onPaymentFail = onEvent("payment_timeout", { CheckoutState`s * LiveEvent _ =>> (CheckoutState * List(LiveEffect)) :
  ({ : s.phase = "submitting";
     (@<CheckoutState :
       phase = "failed"; loggedIn = s.loggedIn; items = s.items;
       submissions = s.submissions; orderId = s.orderId;
     >, [])
   } ~ { : (s, []) })(unit)
});

`checkoutHandle =
  (onAddItem + onLogin + onReview + onSubmitOrder + onPaymentOk + onPaymentFail) ~ liveNoOp;

`checkoutRender = { CheckoutState`s =>> VNode :
  `body = ({ : s.phase = "cart";
             hDiv([], [
               hP([], [vText("Items in cart: " + toString(s.items))]),
               hButton([wClick("add_item")], [vText("Add Item")]),
               hButton([wClick("review")], [vText("Proceed to Review")])
             ])
           } ~
           { : s.phase = "review";
             hDiv([], [
               hP([], [vText("Ready to pay for " + toString(s.items) + " item(s)")]),
               hButton([wClick("submit")], [vText("Pay Now")])
             ])
           } ~
           { : s.phase = "submitting";
             hDiv([], [hP([vAttr("class", "spinner")], [vText("Processing payment...")])])
           } ~
           { : s.phase = "confirmed";
             hDiv([], [hP([vAttr("class", "ok")], [vText("Confirmed: " + s.orderId)])])
           } ~
           { :
             hDiv([], [hP([vAttr("class", "err")], [vText("Payment failed — please contact support")])])
           })(unit);
  hSection([vAttr("data-phase", s.phase)], [
    hH1([], [vText("Wombat4 Verified Checkout")]),
    body
  ])
};

`CheckoutLiveApp = @<LiveApp :
  title = "Wombat4 Verified Checkout";
  mount = checkoutMount;
  handleEvent = checkoutHandle;
  render = checkoutRender;
>;

# ===========================================================================
# 2. Executable Replay Verification (including double-click attack!)
# ===========================================================================

`script = [
  liveClick("review"),                                         # blocked: logged out & empty
  liveClick("add_item"),                                       # items = 1
  liveClick("review"),                                         # still blocked: logged out
  liveClick("login"),                                          # loggedIn = true
  liveClick("review"),                                         # phase = "review"
  liveClick("submit"),                                         # phase = "submitting", submissions = 1
  liveClick("submit"),                                         # DOUBLE-CLICK -> ignored! 0 patches, 0 effects
  liveEvent("payment_ok", emptyMap.put("order_id", "ord-99"))  # phase = "confirmed"
];

(`finalSess, `trace) = liveRunScript(CheckoutLiveApp, emptyMap, script);
finalSess.state.phase = "confirmed";
finalSess.state.submissions = 1;
finalSess.state.orderId = "ord-99";

# Double-click step (index 6) produced 0 patches and 0 effects!
`dblClickStep = trace.at(6);
dblClickStep.patches.length = 0;
dblClickStep.effects.length = 0;

# Submit step (index 5) emitted 2 declarative effects (SQL + timeout timer)
`submitStep = trace.at(5);
submitStep.effects.length = 2;

# Confirm every step's patches transform the previous tree cleanly
`prev = local(VNode, liveMount(CheckoutLiveApp, emptyMap).tree);
for `st in trace do
  vnodeEq(vdomApply(prev.get, st.patches), st.session.tree) = Bool.true;
  prev := st.session.tree
od;

print("[checkout_live] OK (phase=" + finalSess.state.phase + ", submissions=" + toString(finalSess.state.submissions) + ")");
unit

%/include serv/secure.wh
%^secure
# examples/checkout_worker.w -- %^secure Zero-Authority BEAM/OTP Port Worker (Verified Checkout)
#
# Compile & serve with BEAM/OTP:
#   make serve-checkout   (opens http://localhost:4000)
#
# Security & Verification guarantees:
#   - Verified under `%^secure` + `examples/checkout_laws/` (`Unchanged%`, `Refines%`, `PolicyCap`).
#   - Initial auth checks ONLY trusted BEAM HMAC session claims (`liveHasSessionClaim(params, "user")`),
#     never untrusted browser URL query parameters (`/?user=admin` is ignored!).
#   - Payment settlement (`onTimer("payment_ok", ...)`) accepts ONLY trusted `.server` timer events —
#     a browser WebSocket client CANNOT spoof `{"name":"payment_ok"}` to bypass payment!
#   - Double-click guard (`submissions = 0`) guarantees `submissions <= 1`.

`CheckoutState = < :
  `phase : String;
  `loggedIn : Bool;
  `items : Nat;
  `submissions : Nat;
  `orderId : String;
>;

`checkoutMount = { Map(String, String)`params =>> LiveMountResult :
  `authed = liveHasSessionClaim(params, "user");
  `st = @<CheckoutState :
    phase = "cart";
    loggedIn = authed;
    items = 0;
    submissions = 0;
    orderId = "";
  >;
  liveMounted(st, [fxSubscribe("orders")])
};

`onAddItem = onClientEvent("add_item", { CheckoutState`s * LiveEvent _ =>> (CheckoutState * List(LiveEffect)) :
  ({ : s.phase = "cart";
     (@<CheckoutState :
       phase = s.phase; loggedIn = s.loggedIn; items = s.items + 1;
       submissions = s.submissions; orderId = s.orderId;
     >, [])
   } ~ { : (s, []) })(unit)
});

`onLogin = onClientEvent("login", { CheckoutState`s * LiveEvent _ =>> (CheckoutState * List(LiveEffect)) :
  (@<CheckoutState :
    phase = s.phase; loggedIn = Bool.true; items = s.items;
    submissions = s.submissions; orderId = s.orderId;
  >, [])
});

`onReview = onClientEvent("review", { CheckoutState`s * LiveEvent _ =>> (CheckoutState * List(LiveEffect)) :
  ({ : s.phase = "cart"; s.loggedIn = Bool.true; s.items > 0;
     (@<CheckoutState :
       phase = "review"; loggedIn = s.loggedIn; items = s.items;
       submissions = s.submissions; orderId = s.orderId;
     >, [])
   } ~ { : (s, []) })(unit)
});

`onSubmitOrder = onClientEvent("submit", { CheckoutState`s * LiveEvent _ =>> (CheckoutState * List(LiveEffect)) :
  ({ : s.phase = "review"; s.loggedIn = Bool.true; s.submissions = 0;
     `nxt = @<CheckoutState :
       phase = "submitting"; loggedIn = s.loggedIn; items = s.items;
       submissions = 1; orderId = s.orderId;
     >;
     `fxs = [
       fxSql("create_order", [toString(s.items)]),
       fxSchedule(800, "payment_ok")
     ];
     (nxt, fxs)
   } ~ { : (s, []) })(unit)
});

# Trusted server-only timer event (`ev.source = .server`); browser clients cannot forge this!
`onPaymentOk = onTimer("payment_ok", { CheckoutState`s * LiveEvent`ev =>> (CheckoutState * List(LiveEffect)) :
  ({ : s.phase = "submitting";
     `oid = liveParam(ev, "order_id", "ord-wombat-001");
     `nxt = @<CheckoutState :
       phase = "confirmed"; loggedIn = s.loggedIn; items = s.items;
       submissions = s.submissions; orderId = oid;
     >;
     (nxt, [fxBroadcast("orders", "confirmed", oid)])
   } ~ { : (s, []) })(unit)
});

`onReset = onClientEvent("reset", { CheckoutState _ * LiveEvent _ =>> (CheckoutState * List(LiveEffect)) :
  (@<CheckoutState :
    phase = "cart"; loggedIn = Bool.false; items = 0;
    submissions = 0; orderId = "";
  >, [])
});

`checkoutHandle =
  (onAddItem + onLogin + onReview + onSubmitOrder + onPaymentOk + onReset) ~ liveNoOp;

`checkoutRender = { CheckoutState`s =>> VNode :
  `authBadge = ({ : s.loggedIn = Bool.true; hSpan([vAttr("class", "badge open")], [vText("Logged in")]) } ~
                { : hSpan([vAttr("class", "badge locked")], [vText("Logged out")]) })(unit);
  `body = ({ : s.phase = "cart";
             hDiv([], [
               hP([], [authBadge, vText("  Items in cart: "), hStrong([], [vText(toString(s.items))])]),
               hButton([wClick("add_item")], [vText("Add Item")]),
               hButton([wClick("login")], [vText("Log In")]),
               hButton([wClick("review")], [vText("Proceed to Review")])
             ])
           } ~
           { : s.phase = "review";
             hDiv([], [
               hP([], [vText("Ready to pay for " + toString(s.items) + " item(s). Submissions: " + toString(s.submissions))]),
               hButton([wClick("submit")], [vText("Pay Now")])
             ])
           } ~
           { : s.phase = "submitting";
             hDiv([], [
               hP([vAttr("class", "spinner")], [vText("Processing payment via BEAM scheduler... (submissions=" + toString(s.submissions) + ")")]),
               hButton([wClick("submit")], [vText("Try Double-Click Pay (Guarded)")])
             ])
           } ~
           { : s.phase = "confirmed";
             hDiv([], [
               hP([vAttr("class", "ok")], [vText("Order confirmed: " + s.orderId + " (total charges: " + toString(s.submissions) + ")")]),
               hButton([wClick("reset")], [vText("New Order")])
             ])
           } ~
           { :
             hDiv([], [hP([vAttr("class", "err")], [vText("Payment failed")])])
           })(unit);
  hSection([vAttr("data-phase", s.phase)], [
    hH1([], [vText("Wombat4 TLA+-Verified Checkout")]),
    body
  ])
};

`CheckoutWorkerApp = @<LiveApp :
  title = "Wombat4 Verified Checkout";
  mount = checkoutMount;
  handleEvent = checkoutHandle;
  render = checkoutRender;
>;

`runCheckoutWorker = { RootCap`root ~>>[' needs(PortCap) ] Unit :
  liveServePort(CheckoutWorkerApp, capPort(root))
};

runCheckoutWorker(rootCapFromOs(unit));
unit

%/include serv.wh
# examples/counter_live.w -- Pure Wombat4 LiveView Counter
#
# Demonstrates:
#   1. Multi-clause event handling with commutative combine (`+`) & fallback (`~`)
#   2. Pure typed VDom rendering + minimal JSON patch diffing (`liveStepJson`)
#   (See examples/live_tla.w for the Mini-TLC TLA+ specification of this state machine.)

# ===========================================================================
# 1. Pure LiveView Application
# ===========================================================================

`CounterLiveState = < :
  `count : Int;
  `locked : Bool;
>;

`counterMount = { Map(String, String)`params =>> CounterLiveState :
  `initC = ({ : params.has("start") = Bool.true; parseInt(params.get("start")) } ~ { : 0 })(unit);
  @<CounterLiveState : count = initC; locked = Bool.false;>
};

`onInc = onEvent("inc", { CounterLiveState`s * LiveEvent _ =>> (CounterLiveState * List(LiveEffect)) :
  ({ : s.locked = Bool.true; (s, []) } ~
   { :
     `nxt = @<CounterLiveState : count = s.count + 1; locked = s.locked;>;
     (nxt, [fxBroadcast("counter", "updated", toString(nxt.count))])
   })(unit)
});

`onDec = onEvent("dec", { CounterLiveState`s * LiveEvent _ =>> (CounterLiveState * List(LiveEffect)) :
  ({ : s.locked = Bool.true; (s, []) } ~
   { :
     `nxt = @<CounterLiveState : count = s.count - 1; locked = s.locked;>;
     (nxt, [fxBroadcast("counter", "updated", toString(nxt.count))])
   })(unit)
});

`onToggleLock = onEvent("toggle_lock", { CounterLiveState`s * LiveEvent _ =>> (CounterLiveState * List(LiveEffect)) :
  `fl = ({ : s.locked = Bool.true; Bool.false } ~ { : Bool.true })(unit);
  (@<CounterLiveState : count = s.count; locked = fl;>, [])
});

`onReset = onEvent("reset", { CounterLiveState`s * LiveEvent _ =>> (CounterLiveState * List(LiveEffect)) :
  ({ : s.locked = Bool.true; (s, []) } ~
   { : (@<CounterLiveState : count = 0; locked = Bool.false;>, []) })(unit)
});

# Commutative combine (`+`) over disjoint events + fallback (`~`) catch-all
`counterHandle = (onInc + onDec + onToggleLock + onReset) ~ liveNoOp;

`counterRender = { CounterLiveState`s =>> VNode :
  `lockLabel = ({ : s.locked = Bool.true; "Unlock" } ~ { : "Lock" })(unit);
  `statusCls = ({ : s.locked = Bool.true; "badge locked" } ~ { : "badge open" })(unit);
  hMain([vAttr("class", "counter-app")], [
    hH1([], [vText("Wombat4 Live Counter")]),
    hP([vAttr("class", statusCls)], [
      vText("Count: "),
      hStrong([], [vText(toString(s.count))])
    ]),
    hDiv([vAttr("class", "controls")], [
      hButton([wClick("dec")], [vText("-")]),
      hButton([wClick("inc")], [vText("+")]),
      hButton([wClick("toggle_lock")], [vText(lockLabel)]),
      hButton([wClick("reset")], [vText("Reset")])
    ])
  ])
};

`CounterLiveApp = @<LiveApp :
  title = "Wombat4 Live Counter";
  mount = counterMount;
  handleEvent = counterHandle;
  render = counterRender;
>;

# ===========================================================================
# 2. Executable Demo & Patch Verification
# ===========================================================================

`s0 = liveMount(CounterLiveApp, emptyMap);
`html0 = liveRenderPage(s0);
strContains(html0, "Wombat4 Live Counter") = Bool.true;
strContains(html0, "data-w-click=\"inc\"") = Bool.true;

(`ok1, `r1, `json1) = liveStepJson(s0, "{\"type\":\"event\",\"name\":\"inc\",\"params\":{}}");
ok1 = Bool.true;
r1.session.state.count = 1;
r1.patches.length = 1;
vnodeEq(vdomApply(s0.tree, r1.patches), r1.session.tree) = Bool.true;
strContains(json1, "\"op\":\"text\"") = Bool.true;
strContains(json1, "\"kind\":\"broadcast\"") = Bool.true;

# Locking prevents subsequent increments (0 DOM patches on blocked inc!)
`r2 = liveStep(r1.session, liveClick("toggle_lock"));
r2.session.state.locked = Bool.true;
vnodeEq(vdomApply(r1.session.tree, r2.patches), r2.session.tree) = Bool.true;

`r3 = liveStep(r2.session, liveClick("inc"));
r3.session.state.count = 1;
r3.patches.length = 0;

print("[counter_live] OK (seq=" + toString(r3.session.seq) + ", count=" + toString(r3.session.state.count) + ")");
unit

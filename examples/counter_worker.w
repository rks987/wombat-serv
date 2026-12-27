%/include serv.wh
# examples/counter_worker.w -- Live BEAM/OTP Port Worker for the Wombat4 Counter LiveView
#
# Compile & serve with BEAM/OTP:
#   make serve-counter   (opens http://localhost:4000)
#
# Open two browser tabs: clicking +/- in one tab broadcasts via BEAM PubSub
# (`fxBroadcast`) and patches the other tab in real time!

`CounterLiveState = < :
  `count : Int;
  `locked : Bool;
  `syncNote : String;
>;

`counterMount = { Map(String, String)`params =>> CounterLiveState :
  `initC = ({ : params.has("start") = Bool.true; parseInt(params.get("start")) } ~ { : 0 })(unit);
  @<CounterLiveState : count = initC; locked = Bool.false; syncNote = "Connected (BEAM/OTP + Wombat4)";>
};

`onInc = onEvent("inc", { CounterLiveState`s * LiveEvent _ =>> (CounterLiveState * List(LiveEffect)) :
  ({ : s.locked = Bool.true; (s, []) } ~
   { :
     `nxt = @<CounterLiveState : count = s.count + 1; locked = s.locked; syncNote = "Updated locally";>;
     (nxt, [fxBroadcast("counter", "updated", toString(nxt.count))])
   })(unit)
});

`onDec = onEvent("dec", { CounterLiveState`s * LiveEvent _ =>> (CounterLiveState * List(LiveEffect)) :
  ({ : s.locked = Bool.true; (s, []) } ~
   { :
     `nxt = @<CounterLiveState : count = s.count - 1; locked = s.locked; syncNote = "Updated locally";>;
     (nxt, [fxBroadcast("counter", "updated", toString(nxt.count))])
   })(unit)
});

`onToggleLock = onEvent("toggle_lock", { CounterLiveState`s * LiveEvent _ =>> (CounterLiveState * List(LiveEffect)) :
  `fl = ({ : s.locked = Bool.true; Bool.false } ~ { : Bool.true })(unit);
  `note = ({ : fl = Bool.true; "Locked" } ~ { : "Unlocked" })(unit);
  (@<CounterLiveState : count = s.count; locked = fl; syncNote = note;>, [])
});

`onReset = onEvent("reset", { CounterLiveState`s * LiveEvent _ =>> (CounterLiveState * List(LiveEffect)) :
  ({ : s.locked = Bool.true; (s, []) } ~
   { :
     `nxt = @<CounterLiveState : count = 0; locked = Bool.false; syncNote = "Reset to 0";>;
     (nxt, [fxBroadcast("counter", "updated", "0")])
   })(unit)
});

`onPubSubSync = onEvent("__pubsub:counter:updated", { CounterLiveState`s * LiveEvent`ev =>> (CounterLiveState * List(LiveEffect)) :
  `v = ({ : parseInt(liveParam(ev, "payload", "0")) } ~ { : s.count })(unit);
  (@<CounterLiveState : count = v; locked = s.locked; syncNote = "Synced via BEAM PubSub";>, [])
});

`counterHandle = (onInc + onDec + onToggleLock + onReset + onPubSubSync) ~ liveNoOp;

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
    ]),
    hP([], [hSmall([], [vText(s.syncNote)])])
  ])
};

`CounterWorkerApp = @<LiveApp :
  title = "Wombat4 Live Counter";
  mount = counterMount;
  handleEvent = counterHandle;
  render = counterRender;
>;

liveServeStdio(CounterWorkerApp)

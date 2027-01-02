%/include serv/secure.wh
%^secure
# examples/counter_worker.w -- %^secure Zero-Authority BEAM/OTP Port Worker (Counter LiveView)
#
# Compile & serve with BEAM/OTP:
#   make serve-counter   (opens http://localhost:4000)
#
# Security guarantees (verified by `wombat_c -I wlib check --secure`):
#   - Zero ambient `wombat.std.io`, zero `static` globals, zero `runCmd` / FS / Net authority.
#   - Only OS capability is `PortCap` (`stdin`/`stdout` OTP Port channel).
#   - Untrusted query/PubSub integers pass through `validateSignedInt` (`validate*` sanitizer).
#   - Client clicks (`onClientEvent`) and BEAM PubSub (`onPubSub`) use separate trust channels.

`CounterLiveState = < :
  `count : Int;
  `locked : Bool;
  `topic : String;
  `syncNote : String;
>;

`validateSignedInt = { Untrusted`u * Int`minV * Int`maxV ~>> Outcome :
  `s = strTrim(u.raw);
  ({ : s.length = 0; Outcome.err(ParseFault.emptyInput("empty int")) } ~
   { : s.length > 12; Outcome.err(ParseFault.tooLong("int too long")) } ~
   { :
     ({ : `v = parseInt(s);
          ({ : v < minV; Outcome.err(ParseFault.badNumber("below min")) } ~
           { : v > maxV; Outcome.err(ParseFault.badNumber("above max")) } ~
           { : Outcome.ok(v) })(unit)
      } ~
      { : Outcome.err(ParseFault.badNumber("invalid integer")) })(unit)
   })(unit)
};

`counterMount = { Map(String, String)`params =>> LiveMountResult :
  `initC = validateSignedInt(liveQueryUntrusted(params, "start", "0"), 0 - 1000000, 1000000) | (
    { : $ = Outcome.ok `n; n } ~
    { : 0 }
  );
  `topic = validateIdent(liveQueryUntrusted(params, "room", "")) | (
    { : $ = Outcome.ok `r; "counter:" + r.text } ~
    { : "counter" }
  );
  `st = @<CounterLiveState : count = initC; locked = Bool.false; topic = topic; syncNote = "Connected (%^secure BEAM/OTP + Wombat4)";>;
  liveMounted(st, [fxSubscribe(topic)])
};

`onInc = onClientEvent("inc", { CounterLiveState`s * LiveEvent _ =>> (CounterLiveState * List(LiveEffect)) :
  ({ : s.locked = Bool.true; (s, []) } ~
   { :
     `nxt = @<CounterLiveState : count = s.count + 1; locked = s.locked; topic = s.topic; syncNote = "Updated locally";>;
     (nxt, [fxBroadcast(s.topic, "updated", toString(nxt.count))])
   })(unit)
});

`onDec = onClientEvent("dec", { CounterLiveState`s * LiveEvent _ =>> (CounterLiveState * List(LiveEffect)) :
  ({ : s.locked = Bool.true; (s, []) } ~
   { :
     `nxt = @<CounterLiveState : count = s.count - 1; locked = s.locked; topic = s.topic; syncNote = "Updated locally";>;
     (nxt, [fxBroadcast(s.topic, "updated", toString(nxt.count))])
   })(unit)
});

`onToggleLock = onClientEvent("toggle_lock", { CounterLiveState`s * LiveEvent _ =>> (CounterLiveState * List(LiveEffect)) :
  `fl = ({ : s.locked = Bool.true; Bool.false } ~ { : Bool.true })(unit);
  `note = ({ : fl = Bool.true; "Locked" } ~ { : "Unlocked" })(unit);
  (@<CounterLiveState : count = s.count; locked = fl; topic = s.topic; syncNote = note;>, [])
});

`onReset = onClientEvent("reset", { CounterLiveState`s * LiveEvent _ =>> (CounterLiveState * List(LiveEffect)) :
  ({ : s.locked = Bool.true; (s, []) } ~
   { :
     `nxt = @<CounterLiveState : count = 0; locked = Bool.false; topic = s.topic; syncNote = "Reset to 0";>;
     (nxt, [fxBroadcast(s.topic, "updated", "0")])
   })(unit)
});

# Server-only topic-scoped PubSub channel (cannot be forged by a browser WebSocket client!)
`onPubSubSync = onPubSubEvent("updated", { CounterLiveState`s * LiveEvent`ev =>> (CounterLiveState * List(LiveEffect)) :
  ({ : liveParam(ev, "topic", "") ≠ s.topic; (s, []) } ~
   { :
     `v = validateSignedInt(liveParamUntrusted(ev, "payload", ""), 0 - 1000000, 1000000) | (
       { : $ = Outcome.ok `n; n } ~
       { : s.count }
     );
     (@<CounterLiveState : count = v; locked = s.locked; topic = s.topic; syncNote = "Synced via BEAM PubSub";>, [])
   })(unit)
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

`runCounterWorker = { RootCap`root ~>>[' needs(PortCap) ] Unit :
  liveServePort(CounterWorkerApp, capPort(root))
};

runCounterWorker(rootCapFromOs(unit));
unit

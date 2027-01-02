%/include serv/secure.wh
%^secure
# examples/counter_nif.w -- Zero-Pipe Pinned-Thread BEAM NIF Target for Counter LiveView
#
# Identical `%^secure` LiveApp to `examples/counter_worker.w`, but returns
# `makeMuxLiveHost(CounterNifApp)` from `w_program_init(0, NULL)` so `c_src/wombat_nif_live.c`
# can embed it directly inside BEAM as a shared library (`build/counter_nif.so`) with zero OS
# processes and zero stdio pipe overhead!
#
# Build:
#   make build-nif-counter

`CounterNifState = < :
  `count : Int;
  `locked : Bool;
  `topic : String;
  `syncNote : String;
>;

`validateNifInt = { Untrusted`u * Int`minV * Int`maxV ~>> Outcome :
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

`nifCounterMount = { Map(String, String)`params =>> LiveMountResult :
  `initC = validateNifInt(liveQueryUntrusted(params, "start", "0"), 0 - 1000000, 1000000) | (
    { : $ = Outcome.ok `n; n } ~
    { : 0 }
  );
  `topic = validateIdent(liveQueryUntrusted(params, "room", "")) | (
    { : $ = Outcome.ok `r; "counter:" + r.text } ~
    { : "counter" }
  );
  `st = @<CounterNifState : count = initC; locked = Bool.false; topic = topic; syncNote = "Connected (%^secure Zero-Pipe BEAM NIF + Wombat4)";>;
  liveMounted(st, [fxSubscribe(topic)])
};

`nifOnInc = onClientEvent("inc", { CounterNifState`s * LiveEvent _ =>> (CounterNifState * List(LiveEffect)) :
  ({ : s.locked = Bool.true; (s, []) } ~
   { :
     `nxt = @<CounterNifState : count = s.count + 1; locked = s.locked; topic = s.topic; syncNote = "Updated locally (NIF)";>;
     (nxt, [fxBroadcast(s.topic, "updated", toString(nxt.count))])
   })(unit)
});

`nifOnDec = onClientEvent("dec", { CounterNifState`s * LiveEvent _ =>> (CounterNifState * List(LiveEffect)) :
  ({ : s.locked = Bool.true; (s, []) } ~
   { :
     `nxt = @<CounterNifState : count = s.count - 1; locked = s.locked; topic = s.topic; syncNote = "Updated locally (NIF)";>;
     (nxt, [fxBroadcast(s.topic, "updated", toString(nxt.count))])
   })(unit)
});

`nifOnToggleLock = onClientEvent("toggle_lock", { CounterNifState`s * LiveEvent _ =>> (CounterNifState * List(LiveEffect)) :
  `fl = ({ : s.locked = Bool.true; Bool.false } ~ { : Bool.true })(unit);
  `note = ({ : fl = Bool.true; "Locked" } ~ { : "Unlocked" })(unit);
  (@<CounterNifState : count = s.count; locked = fl; topic = s.topic; syncNote = note;>, [])
});

`nifOnReset = onClientEvent("reset", { CounterNifState`s * LiveEvent _ =>> (CounterNifState * List(LiveEffect)) :
  ({ : s.locked = Bool.true; (s, []) } ~
   { :
     `nxt = @<CounterNifState : count = 0; locked = Bool.false; topic = s.topic; syncNote = "Reset to 0";>;
     (nxt, [fxBroadcast(s.topic, "updated", "0")])
   })(unit)
});

`nifOnPubSubSync = onPubSubEvent("updated", { CounterNifState`s * LiveEvent`ev =>> (CounterNifState * List(LiveEffect)) :
  ({ : liveParam(ev, "topic", "") ≠ s.topic; (s, []) } ~
   { :
     `v = validateNifInt(liveParamUntrusted(ev, "payload", ""), 0 - 1000000, 1000000) | (
       { : $ = Outcome.ok `n; n } ~
       { : s.count }
     );
     (@<CounterNifState : count = v; locked = s.locked; topic = s.topic; syncNote = "Synced via BEAM PubSub";>, [])
   })(unit)
});

`nifCounterHandle = (nifOnInc + nifOnDec + nifOnToggleLock + nifOnReset + nifOnPubSubSync) ~ liveNoOp;

`nifCounterRender = { CounterNifState`s =>> VNode :
  `lockLabel = ({ : s.locked = Bool.true; "Unlock" } ~ { : "Lock" })(unit);
  `statusCls = ({ : s.locked = Bool.true; "badge locked" } ~ { : "badge open" })(unit);
  hMain([vAttr("class", "counter-app")], [
    hH1([], [vText("Wombat4 Live Counter (NIF)")]),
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

`CounterNifApp = @<LiveApp :
  title = "Wombat4 Live Counter (NIF)";
  mount = nifCounterMount;
  handleEvent = nifCounterHandle;
  render = nifCounterRender;
>;

makeMuxLiveHost(CounterNifApp)

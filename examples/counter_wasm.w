%/include serv/secure.wh
%^secure
# examples/counter_wasm.w -- Pure %^secure Wombat4 LiveView Compiled to WebAssembly (Emscripten)
#
# Zero OS I/O, zero `PortCap`, zero `static` globals, zero backend required!
# Emits a `WasmLiveHost` record from `w_program_init(0, NULL)` consumed by `c_src/wombat_wasm_live.c`
# and driven in the browser via `client/wombat_live.js` (`WombatLive.connectWasm`).
#
# Build:
#   make build-wasm-counter

`WasmCounterState = < :
  `count : Int;
  `locked : Bool;
  `topic : String;
  `note : String;
>;

`validateWasmStart = { Untrusted`u * Int`minV * Int`maxV ~>> Outcome :
  `s = strTrim(u.raw);
  ({ : s.length = 0; Outcome.err(ParseFault.emptyInput("empty")) } ~
   { : s.length > 12; Outcome.err(ParseFault.tooLong("too long")) } ~
   { :
     ({ : `v = parseInt(s);
          ({ : v < minV; Outcome.err(ParseFault.badNumber("too small")) } ~
           { : v > maxV; Outcome.err(ParseFault.badNumber("too large")) } ~
           { : Outcome.ok(v) })(unit)
      } ~
      { : Outcome.err(ParseFault.badNumber("not an integer")) })(unit)
   })(unit)
};

`wasmCounterMount = { Map(String, String)`params =>> LiveMountResult :
  `initC = validateWasmStart(liveQueryUntrusted(params, "start", "0"), 0 - 1000000, 1000000) | (
    { : $ = Outcome.ok `n; n } ~
    { : 0 }
  );
  `topic = validateIdent(liveQueryUntrusted(params, "room", "")) | (
    { : $ = Outcome.ok `r; "counter:" + r.text } ~
    { : "counter:wasm" }
  );
  `st = @<WasmCounterState :
    count = initC;
    locked = Bool.false;
    topic = topic;
    note = "Running pure %^secure Wombat4 inside WebAssembly (zero server round-trip!)";
  >;
  liveMounted(st, [fxSubscribe(topic)])
};

`wasmOnInc = onClientEvent("inc", { WasmCounterState`s * LiveEvent _ =>> (WasmCounterState * List(LiveEffect)) :
  ({ : s.locked = Bool.true; (s, []) } ~
   { :
     `nxt = @<WasmCounterState : count = s.count + 1; locked = s.locked; topic = s.topic; note = "Incremented in WASM";>;
     (nxt, [fxBroadcast(s.topic, "updated", toString(nxt.count))])
   })(unit)
});

`wasmOnDec = onClientEvent("dec", { WasmCounterState`s * LiveEvent _ =>> (WasmCounterState * List(LiveEffect)) :
  ({ : s.locked = Bool.true; (s, []) } ~
   { :
     `nxt = @<WasmCounterState : count = s.count - 1; locked = s.locked; topic = s.topic; note = "Decremented in WASM";>;
     (nxt, [fxBroadcast(s.topic, "updated", toString(nxt.count))])
   })(unit)
});

`wasmOnToggleLock = onClientEvent("toggle_lock", { WasmCounterState`s * LiveEvent _ =>> (WasmCounterState * List(LiveEffect)) :
  `fl = ({ : s.locked = Bool.true; Bool.false } ~ { : Bool.true })(unit);
  `msg = ({ : fl = Bool.true; "Locked in WASM" } ~ { : "Unlocked in WASM" })(unit);
  (@<WasmCounterState : count = s.count; locked = fl; topic = s.topic; note = msg;>, [])
});

`wasmOnReset = onClientEvent("reset", { WasmCounterState`s * LiveEvent _ =>> (WasmCounterState * List(LiveEffect)) :
  ({ : s.locked = Bool.true; (s, []) } ~
   { :
     `nxt = @<WasmCounterState : count = 0; locked = Bool.false; topic = s.topic; note = "Reset to 0 in WASM";>;
     (nxt, [fxBroadcast(s.topic, "updated", "0")])
   })(unit)
});

# Hybrid WASM + BEAM `/live/relay` peer PubSub sync (server-channel `.server` info frame)
`wasmOnPeerSync = onPubSubEvent("updated", { WasmCounterState`s * LiveEvent`ev =>> (WasmCounterState * List(LiveEffect)) :
  ({ : liveParam(ev, "topic", "") ≠ s.topic; (s, []) } ~
   { :
     `v = validateWasmStart(liveParamUntrusted(ev, "payload", ""), 0 - 1000000, 1000000) | (
       { : $ = Outcome.ok `n; n } ~
       { : s.count }
     );
     (@<WasmCounterState : count = v; locked = s.locked; topic = s.topic; note = "Synced in WASM via BEAM Relay";>, [])
   })(unit)
});

`wasmCounterHandle = (wasmOnInc + wasmOnDec + wasmOnToggleLock + wasmOnReset + wasmOnPeerSync) ~ liveNoOp;

`wasmCounterRender = { WasmCounterState`s =>> VNode :
  `lockLabel = ({ : s.locked = Bool.true; "Unlock" } ~ { : "Lock" })(unit);
  `statusCls = ({ : s.locked = Bool.true; "badge locked" } ~ { : "badge open" })(unit);
  hMain([vAttr("class", "counter-app")], [
    hH1([], [vText("Wombat4 Live Counter (WebAssembly)")]),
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
    hP([], [hSmall([], [vText(s.note)])])
  ])
};

`CounterWasmApp = @<LiveApp :
  title = "Wombat4 WebAssembly Counter";
  mount = wasmCounterMount;
  handleEvent = wasmCounterHandle;
  render = wasmCounterRender;
>;

# Returned directly from `w_program_init(0, NULL)` to `c_src/wombat_wasm_live.c`!
makeWasmLiveHost(CounterWasmApp)

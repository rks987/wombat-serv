%/include serv/secure.wh
%^secure
# tests/test_secure_live.w -- %^secure Native Test Suite for wombat-serv Core & PortCap Transport
#
# Zero ambient `wombat.std.io`, zero `static` globals, passes:
#   wombat_c -I wlib check --secure ../wombat/wlib tests/test_secure_live.w
#   wombat_c -I wlib validate-opt --secure ../wombat/wlib ../wombat/runtime tests/test_secure_live.w

`SecCounterState = < :
  `count : Int;
  `owner : String;
  `settled : Bool;
>;

`secMount = { Map(String, String)`params =>> SecCounterState :
  `who = liveSessionClaim(params, "user", "guest");
  `startN = validatePosNat(liveQueryUntrusted(params, "start", "1"), 1000) | (
    { : $ = Outcome.ok `n; n } ~
    { : 0 }
  );
  @<SecCounterState : count = startN; owner = who; settled = Bool.false;>
};

`secOnInc = onClientEvent("inc", { SecCounterState`s * LiveEvent _ =>> (SecCounterState * List(LiveEffect)) :
  (@<SecCounterState : count = s.count + 1; owner = s.owner; settled = s.settled;>, [])
});

`secOnTimer = onTimer("settle", { SecCounterState`s * LiveEvent _ =>> (SecCounterState * List(LiveEffect)) :
  (@<SecCounterState : count = s.count; owner = s.owner; settled = Bool.true;>, [])
});

`secOnDb = onDbReply("load", { SecCounterState`s * LiveEvent`ev =>> (SecCounterState * List(LiveEffect)) :
  liveDecodeDbReply(ev) | (
    { : $ = Outcome.ok `res;
      `c = ({ : res.rows.length >= 1; pgRowIntOr(res.rows.at(0), "cnt", s.count) } ~ { : s.count })(unit);
      (@<SecCounterState : count = c; owner = s.owner; settled = s.settled;>, [])
    } ~
    { : (s, []) }
  )
});

`SecTestApp = @<LiveApp :
  title = "Secure LiveView Test";
  mount = secMount;
  handleEvent = (secOnInc + secOnTimer + secOnDb) ~ liveNoOp;
  render = { SecCounterState`s =>> VNode :
    hDiv([vAttr("data-owner", s.owner)], [
      hStrong([], [vText(toString(s.count))]),
      hSpan([], [vText(({ : s.settled = Bool.true; "SETTLED" } ~ { : "PENDING" })(unit))])
    ])
  };
>;

`runAllSecureChecks = { StdoutCap`out ~>>[' needs(out) ] Unit :
  # --- 1. VDom Tag/Attr/URL Injection Guards ---
  isSafeHtmlTag("div") = Bool.true;
  isSafeHtmlTag("div onclick=x") = Bool.false;
  isSafeAttrName("data-w-click") = Bool.true;
  isSafeAttrName("x\" onclick=\"evil") = Bool.false;
  isInlineEventAttr("onclick") = Bool.true;
  isInlineEventAttr("ONERROR") = Bool.true;
  isInlineEventAttr("class") = Bool.false;

  # Unsafe tags & inline JS event attributes are stripped/neutralized on SSR!
  `evilNode = vElem("script><img", [vAttr("onclick", "alert(1)"), vAttr("class", "ok"), vAttr("bad attr", "x")], [vText("hi")]);
  vdomRenderHtml(evilNode) = "<span class=\"ok\">hi</span>";

  # SafeUrl validator accepts safe relative/https URLs and blocks javascript:/data:/protocol-relative
  outcomeIsOk(validateSafeUrl(untrustedWrap("/orders/123"))) = Bool.true;
  outcomeIsOk(validateSafeUrl(untrustedWrap("https://wombat.example/docs"))) = Bool.true;
  outcomeIsErr(validateSafeUrl(untrustedWrap("javascript:alert(1)"))) = Bool.true;
  outcomeIsErr(validateSafeUrl(untrustedWrap("data:text/html,<script>"))) = Bool.true;
  outcomeIsErr(validateSafeUrl(untrustedWrap("//evil.example/phish"))) = Bool.true;

  outcomeIsOk(vSafeAttr("class", "btn")) = Bool.true;
  outcomeIsErr(vSafeAttr("onclick", "evil()")) = Bool.true;
  outcomeIsErr(vSafeAttr("href", "javascript:alert(1)")) = Bool.true;

  # TrustedHtml explicit boundary
  vdomRenderHtml(vTrustedHtml(trustStaticHtml("<em>ok</em>"))) = "<em>ok</em>";

  # --- 2. Trust Boundary Isolation (`params` vs `session`, `.client` vs `.server`) ---
  # Attacker trying to inject `__session:user=admin` via URL query string MUST be stripped!
  `merged = liveMergeMountParams(
    emptyMap.put("__session:user", "admin").put("start", "7"),
    emptyMap.put("user", "alice")
  );
  liveSessionClaim(merged, "user", "none") = "alice";
  merged.getOr("start", "") = "7";

  # Reserved internal event name rejected by client JSON decoder
  (`badEvOk, _) = liveDecodeEventJson("{\"name\":\"__pubsub:counter:updated\",\"params\":{}}");
  badEvOk = Bool.false;

  # --- 3. Deterministic In-Memory `PortCap` Replay (`simPortCap`, ZERO OS process!) ---
  `simLines = [
    "{\"op\":\"mount\",\"params\":{\"start\":\"5\",\"__session:user\":\"attacker\"},\"session\":{\"user\":\"bob\"}}",
    "{\"op\":\"event\",\"name\":\"inc\",\"params\":{}}",
    "{\"op\":\"event\",\"name\":\"__timer:settle\",\"params\":{}}",
    "{\"op\":\"info\",\"kind\":\"timer\",\"event\":\"settle\",\"params\":{}}",
    "{\"op\":\"info\",\"kind\":\"db_reply\",\"reqId\":\"load\",\"result\":{\"ok\":true,\"cols\":[\"cnt\"],\"rows\":[[\"42\"]],\"affected\":1}}",
    "{\"op\":\"ping\"}",
    "{\"op\":\"quit\"}"
  ];
  `port = simPortCap(simLines);
  `runRes = liveServePortBounded(20, SecTestApp, port);
  outcomeIsOk(runRes) = Bool.true;

  `outs = simStdoutLines(port.stdout);
  outs.length = 7;

  # Frame 0: mounted as trusted "bob" (NOT "attacker") with validated start=5
  (`mOk0, `mJv0) = jsonParse(outs.at(0));
  mOk0 = Bool.true;
  `mBody0 = jAsStr(jGet(mJv0, "body"), "");
  strContains(mBody0, "data-owner=\"bob\"") = Bool.true;
  strContains(mBody0, "<strong>5</strong>") = Bool.true;
  strContains(mBody0, "PENDING") = Bool.true;

  # Frame 1: client inc -> 6
  strContains(outs.at(1), "\"v\":\"6\"") = Bool.true;

  # Frame 2: client spoofing `__timer:settle` -> REJECTED!
  strContains(outs.at(2), "reserved internal event name") = Bool.true;

  # Frame 3: trusted server timer -> SETTLED!
  strContains(outs.at(3), "\"v\":\"SETTLED\"") = Bool.true;

  # Frame 4: trusted server db_reply -> cnt=42!
  strContains(outs.at(4), "\"v\":\"42\"") = Bool.true;

  # Frame 5 & 6: ping -> pong, quit -> bye
  strContains(outs.at(5), "\"pong\"") = Bool.true;
  strContains(outs.at(6), "\"bye\"") = Bool.true;

  # --- 4. Pure `pg_schema.wh` Reply & Rolled-Back Transaction Decoding ---
  `rbDec = pgDecodeReplyJson("{\"ok\":false,\"err\":\"check constraint failed\",\"rolledBack\":true}");
  `isRb = rbDec | (
    { : $ = Outcome.err `f;
      f | ({ : $ = PgFault.rolledBack _; Bool.true } ~ { : Bool.false })
    } ~ { : Bool.false }
  );
  isRb = Bool.true;

  # --- 5. Multiplexed Multi-Session `PortCap` Replay & `fxSubscribe`/`fxUnsubscribe` ---
  `subJson = jsonEncode(liveEffectToJson(fxSubscribe("room:alpha")));
  strContains(subJson, "\"kind\":\"subscribe\"") = Bool.true;
  strContains(subJson, "\"topic\":\"room:alpha\"") = Bool.true;
  `unsubJson = jsonEncode(liveEffectToJson(fxUnsubscribe("room:alpha")));
  strContains(unsubJson, "\"kind\":\"unsubscribe\"") = Bool.true;

  `muxLines = [
    "{\"op\":\"mount\",\"sid\":\"alice\",\"params\":{\"start\":\"10\"},\"session\":{\"user\":\"alice\"}}",
    "{\"op\":\"mount\",\"sid\":\"bob\",\"params\":{\"start\":\"20\"},\"session\":{\"user\":\"bob\"}}",
    "{\"op\":\"stats\"}",
    "{\"op\":\"event\",\"sid\":\"alice\",\"name\":\"inc\",\"params\":{}}",
    "{\"op\":\"event\",\"sid\":\"bob\",\"name\":\"inc\",\"params\":{}}",
    "{\"op\":\"close\",\"sid\":\"alice\"}",
    "{\"op\":\"stats\"}",
    "{\"op\":\"event\",\"sid\":\"alice\",\"name\":\"inc\",\"params\":{}}",
    "{\"op\":\"close\",\"sid\":\"bob\"}",
    "{\"op\":\"stats\"}",
    "{\"op\":\"quit\"}"
  ];
  `muxPort = simPortCap(muxLines);
  `muxRes = liveServePortBounded(30, SecTestApp, muxPort);
  outcomeIsOk(muxRes) = Bool.true;
  `muxOuts = simStdoutLines(muxPort.stdout);
  muxOuts.length = 11;

  # Frame 2: 2 isolated sessions mounted inside 1 worker
  strContains(muxOuts.at(2), "\"sessions\":2") = Bool.true;
  # Frame 3: alice 10 -> 11; Frame 4: bob 20 -> 21 (strictly isolated!)
  strContains(muxOuts.at(3), "\"v\":\"11\"") = Bool.true;
  strContains(muxOuts.at(4), "\"v\":\"21\"") = Bool.true;
  # Frame 5: alice closed; Frame 6: 1 session remaining; Frame 7: event on closed sid rejected
  strContains(muxOuts.at(5), "\"closed\"") = Bool.true;
  strContains(muxOuts.at(6), "\"sessions\":1") = Bool.true;
  strContains(muxOuts.at(7), "unknown session") = Bool.true;
  # Frame 8: bob closed; Frame 9: 0 sessions remaining (zero leaks!)
  strContains(muxOuts.at(8), "\"closed\"") = Bool.true;
  strContains(muxOuts.at(9), "\"sessions\":0") = Bool.true;
  strContains(muxOuts.at(10), "\"bye\"") = Bool.true;

  stdoutWriteLine(out, "[test_secure_live] ALL %^secure LIVEVIEW & PORTCAP CHECKS PASSED");
  unit
};

runAllSecureChecks(capStdout(rootCapFromOs(unit)));
unit

%/include serv.wh
# tests/test_live.w -- Native Executable Test Suite for Wombat4 Pure LiveView Core

# --- 1. XSS-Safe HTML Escaping & SSR ---

`xss = vText("<script>alert(\"x\" & 'y')</script>");
vdomRenderHtml(xss) = "&lt;script&gt;alert(&quot;x&quot; &amp; &#39;y&#39;)&lt;/script&gt;";

`raw = vRawHtml("<em>trusted</em>");
vdomRenderHtml(raw) = "<em>trusted</em>";

`inp = hInput([vAttr("type", "text"), vAttr("value", "a\"b"), wChange("edit")]);
vdomRenderHtml(inp) = "<input type=\"text\" value=\"a&quot;b\" data-w-change=\"edit\">";

`keyedLi = vKeyed("li", "item-1", [vAttr("class", "row")], [vText("Hello")]);
vdomRenderHtml(keyedLi) = "<li data-w-key=\"item-1\" class=\"row\">Hello</li>";

# --- 2. VDom Diff / Apply Round-Trip Law: vdomApply(old, vdomDiff(old, new)) == new ---

`checkRoundTrip = { VNode`oldN * VNode`newN ~>> Nat :
  `ps = vdomDiff(oldN, newN);
  `applied = vdomApply(oldN, ps);
  vnodeEq(applied, newN) = Bool.true;
  ps.length
};

# 2a. Identical trees -> 0 patches
`tBase = hDiv([vAttr("id", "app"), vAttr("class", "light")], [
  hH1([], [vText("Title")]),
  hUl([], [
    hLi([], [vText("one")]),
    hLi([], [vText("two")])
  ])
]);
checkRoundTrip(tBase, tBase) = 0;

# 2b. Deep text change only -> 1 patch
`tText = hDiv([vAttr("id", "app"), vAttr("class", "light")], [
  hH1([], [vText("Updated Title")]),
  hUl([], [
    hLi([], [vText("one")]),
    hLi([], [vText("two")])
  ])
]);
checkRoundTrip(tBase, tText) = 1;

# 2c. Attribute update + add + remove
`tAttrs = hDiv([vAttr("id", "app"), vAttr("data-theme", "dark")], [
  hH1([], [vText("Title")]),
  hUl([], [
    hLi([], [vText("one")]),
    hLi([], [vText("two")])
  ])
]);
# sets data-theme, removes class -> 2 patches
checkRoundTrip(tBase, tAttrs) = 2;

# 2d. Appending children (list growth)
`tGrow = hDiv([vAttr("id", "app"), vAttr("class", "light")], [
  hH1([], [vText("Title")]),
  hUl([], [
    hLi([], [vText("one")]),
    hLi([], [vText("two")]),
    hLi([], [vText("three")]),
    hLi([], [vText("four")])
  ])
]);
checkRoundTrip(tBase, tGrow) = 2;

# 2e. Shrinking children (right-to-left removal preserves indices!)
checkRoundTrip(tGrow, tBase) = 2;

# 2f. Truncating all children -> empty list
`tEmpty = hDiv([vAttr("id", "app"), vAttr("class", "light")], [
  hH1([], [vText("Title")]),
  hUl([], [])
]);
checkRoundTrip(tGrow, tEmpty) = 4;
checkRoundTrip(tEmpty, tGrow) = 4;

# 2g. Tag replacement at nested path
`tTagSwap = hDiv([vAttr("id", "app"), vAttr("class", "light")], [
  hH2([], [vText("Title")]),
  hUl([], [
    hLi([], [vText("one")]),
    hLi([], [vText("two")])
  ])
]);
checkRoundTrip(tBase, tTagSwap) = 1;

# 2h. Key change triggers replacement even with identical tag
`k1 = vKeyed("div", "k1", [], [vText("A")]);
`k2 = vKeyed("div", "k2", [], [vText("A")]);
checkRoundTrip(k1, k2) = 1;

# 2i. Text <-> Element swap at root & identical vRawHtml
checkRoundTrip(vText("hi"), hSpan([], [vText("hi")])) = 1;
checkRoundTrip(hSpan([], [vText("hi")]), vText("hi")) = 1;
checkRoundTrip(vRawHtml("<b>same</b>"), vRawHtml("<b>same</b>")) = 0;

# 2j. Combined complex transformation (attrs + nested text + child add/remove)
`tComplex = hDiv([vAttr("id", "app"), vAttr("role", "main")], [
  hH1([vAttr("class", "big")], [vText("New")]),
  hUl([], [
    hLi([vAttr("class", "done")], [vText("ONE")]),
    hLi([], [vText("two")]),
    hLi([], [vText("three")])
  ]),
  hP([], [vText("footer")])
]);
`cLen = checkRoundTrip(tBase, tComplex);
(cLen >? 0) = Bool.true;
`cBack = checkRoundTrip(tComplex, tBase);
(cBack >? 0) = Bool.true;

# 2k. Phase 2 Keyed Child Reconciliation (prepend, head-delete, move-to-front, complex shuffle)
`makeKeyedList = { List(String)`ks ~>> VNode :
  `cs = local List(Any) [];
  for `k in ks do
    cs := listAppend(cs.get, vKeyed("li", k, [], [vText("item-" + k)]))
  od;
  hUl([], cs.get)
};

`klBase = makeKeyedList(["k1", "k2", "k3", "k4", "k5", "k6", "k7", "k8", "k9", "k10"]);
# Prepend 1 item -> EXACTLY 1 `pInsertChild` patch (NOT 11 replacements!)
`klPrepend = makeKeyedList(["k0", "k1", "k2", "k3", "k4", "k5", "k6", "k7", "k8", "k9", "k10"]);
checkRoundTrip(klBase, klPrepend) = 1;

# Delete first item -> EXACTLY 1 `pRemoveChild` patch (NOT 10 replacements!)
`klDelHead = makeKeyedList(["k2", "k3", "k4", "k5", "k6", "k7", "k8", "k9", "k10"]);
checkRoundTrip(klBase, klDelHead) = 1;

# Move last item to front -> EXACTLY 1 `pMoveChild` patch!
`klMoveFront = makeKeyedList(["k10", "k1", "k2", "k3", "k4", "k5", "k6", "k7", "k8", "k9"]);
`mvPatches = vdomDiff(klBase, klMoveFront);
mvPatches.length = 1;
vnodeEq(vdomApply(klBase, mvPatches), klMoveFront) = Bool.true;
`mvJson = vpatchesEncodeJson(mvPatches);
strContains(mvJson, "\"op\":\"move\"") = Bool.true;
strContains(mvJson, "\"f\":9") = Bool.true;
strContains(mvJson, "\"t\":0") = Bool.true;

# Mixed delete + reorder + insert + nested text edit -> exact round-trip!
`klMixed = hUl([], [
  vKeyed("li", "k8", [], [vText("EDITED-k8")]),
  vKeyed("li", "k1", [], [vText("item-k1")]),
  vKeyed("li", "knew", [], [vText("brand-new")]),
  vKeyed("li", "k4", [], [vText("item-k4")])
]);
`mixLen = checkRoundTrip(klBase, klMixed);
(mixLen >? 0) = Bool.true;
`mixBack = checkRoundTrip(klMixed, klBase);
(mixBack >? 0) = Bool.true;

# --- 3. JSON Wire Encoding & Decoding ---

`jsonPatches = vpatchesEncodeJson(vdomDiff(tBase, tText));
strContains(jsonPatches, "\"op\":\"text\"") = Bool.true;
strContains(jsonPatches, "\"v\":\"Updated Title\"") = Bool.true;
(`jpOk, _) = jsonParse(jsonPatches);
jpOk = Bool.true;

(`evOk, `evDec) = liveDecodeEventJson("{\"type\":\"event\",\"name\":\"save\",\"params\":{\"title\":\"Wombat\",\"count\":3,\"ok\":true}}");
evOk = Bool.true;
evDec.name = "save";
liveParam(evDec, "title", "") = "Wombat";
liveParam(evDec, "count", "") = "3";
liveParam(evDec, "ok", "") = "true";
liveParam(evDec, "missing", "fallback") = "fallback";

(`badOk, _) = liveDecodeEventJson("not json");
badOk = Bool.false;

(`missingNameOk, _) = liveDecodeEventJson("{\"type\":\"event\"}");
missingNameOk = Bool.false;

# --- 4. LiveSession Lifecycle, Effects, and `+`/`~` Handler Composition ---

`TodoState = < : `items : List(String); >;

`todoMount = { Map(String, String) _ =>> TodoState :
  @<TodoState : items = [];>
};

`todoAdd = onEvent("add", { TodoState`s * LiveEvent`ev =>> (TodoState * List(LiveEffect)) :
  `txt = liveParam(ev, "text", "");
  ({ : txt.length = 0; (s, []) } ~
   { :
     `nxt = @<TodoState : items = listAppend(s.items, txt);>;
     (nxt, [fxSql("insert_todo", [txt]), fxBroadcast("todos", "added", txt)])
   })(unit)
});

`todoClear = onEvent("clear", { TodoState _ * LiveEvent _ =>> (TodoState * List(LiveEffect)) :
  (@<TodoState : items = [];>, [fxSql("clear_todos", []), fxRedirect("/cleared")])
});

`todoRender = { TodoState`s ~>> VNode :
  `lis = local List(Any) [];
  for `it in s.items do
    lis := listAppend(lis.get, hLi([], [vText(it)]))
  od;
  hDiv([], [
    hUl([], lis.get),
    hSmall([], [vText(toString(s.items.length) + " item(s)")])
  ])
};

`TodoApp = @<LiveApp :
  title = "Todos <Wombat>";
  mount = todoMount;
  handleEvent = (todoAdd + todoClear) ~ liveNoOp;
  render = todoRender;
>;

`ts0 = liveMount(TodoApp, emptyMap);
`pageHtml = liveRenderPage(ts0);
strContains(pageHtml, "<title>Todos &lt;Wombat&gt;</title>") = Bool.true;
strContains(pageHtml, "<script src=\"/wombat_live.js\"></script>") = Bool.true;

(`sOk1, `step1, `frame1) = liveStepJson(ts0, "{\"type\":\"event\",\"name\":\"add\",\"params\":{\"text\":\"Write LiveView\"}}");
sOk1 = Bool.true;
step1.session.seq = 1;
step1.session.state.items = ["Write LiveView"];
step1.effects.length = 2;
vnodeEq(vdomApply(ts0.tree, step1.patches), step1.session.tree) = Bool.true;
strContains(frame1, "\"type\":\"patch\"") = Bool.true;
strContains(frame1, "\"seq\":1") = Bool.true;
strContains(frame1, "\"kind\":\"sql\"") = Bool.true;
strContains(frame1, "\"kind\":\"broadcast\"") = Bool.true;

# Unknown event hits `~ liveNoOp` with 0 patches & 0 effects
`stepUnknown = liveStep(step1.session, liveClick("unknown_ev"));
stepUnknown.patches.length = 0;
stepUnknown.effects.length = 0;
stepUnknown.session.state.items = ["Write LiveView"];

# Clear event removes item and emits SQL + Redirect effects
`stepClear = liveStep(stepUnknown.session, liveClick("clear"));
stepClear.session.state.items = [];
stepClear.effects.length = 2;
vnodeEq(vdomApply(stepUnknown.session.tree, stepClear.patches), stepClear.session.tree) = Bool.true;

print("[wombat-serv] ALL LIVEVIEW TESTS PASSED");
unit

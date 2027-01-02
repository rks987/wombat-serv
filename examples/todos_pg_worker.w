%/include serv/secure.wh
%^secure
# examples/todos_pg_worker.w -- %^secure Zero-Authority PostgreSQL + BEAM/OTP + Wombat4 LiveView
#
# Full `%^secure` multi-boundary architecture:
#   - ZERO `runCmd`, ZERO `/tmp` files, ZERO `wombat.std.io`, ZERO `static` globals!
#   - Worker holds ONLY `PortCap` (cannot touch filesystem, network, or DB credentials).
#   - `mount` emits declarative `fxPgTx("init_todos", [DDL, SELECT])`; BEAM's persistent
#     `WombatLive.PgWorker` executes it inside Postgres and returns `db_reply` (hydrating both
#     SSR `GET /` and live WebSocket mounts with zero fork/exec overhead!).
#   - Browser inputs (`title`, `id`) are wrapped as `Untrusted` and sanitized via
#     `validateSqlParam` / `validatePosNat` before emitting parameterized `$1` SQL effects.
#   - PostgreSQL `LISTEN/NOTIFY` updates arrive on the trusted server-only `onPubSub` channel.
#
# Run live in browser:
#   make serve-todos-pg

`TODOS_TABLE = pgTable("todos", [
  pgColSerialPk("id"),
  pgColText("title", Bool.true),
  pgColBool("done", Bool.false)
]);

`TODOS_CHANNEL = @<SafeIdent : text = "wombat_todos";>;
`TODOS_SELECT_SQL = "SELECT id, title, done FROM todos ORDER BY id ASC";

`TodoItem = < :
  `id : Int;
  `title : String;
  `done : Bool;
>;

`TodoPgState = < :
  `items : List(TodoItem);
  `status : String;
>;

`rowsToTodos = { List(PgRow)`rows ~>> List(TodoItem) :
  `out = local List(TodoItem) [];
  for `row in rows do
    `it = @<TodoItem :
      id = pgRowIntOr(row, "id", 0);
      title = pgRowStrOr(row, "title", "");
      done = pgRowBoolOr(row, "done", Bool.false);
    >;
    out := listAppend(out.get, it)
  od;
  out.get
};

`todosMount = { Map(String, String) _ =>> LiveMountResult :
  `st = @<TodoPgState :
    items = [];
    status = "Connected (%^secure PostgreSQL + BEAM/OTP)";
  >;
  `initTx = fxPgTx("init_todos", [
    pgSql(pgCreateTableSql(TODOS_TABLE)),
    pgSql(TODOS_SELECT_SQL)
  ]);
  liveMounted(st, [fxSubscribe("wombat_todos"), initTx])
};

`onInitTodos = onDbReply("init_todos", { TodoPgState`s * LiveEvent`ev =>> (TodoPgState * List(LiveEffect)) :
  liveDecodeDbReply(ev) | (
    { : $ = Outcome.err _;
      (@<TodoPgState : items = s.items; status = "PostgreSQL init error (fail-closed)";>, [])
    } ~
    { : $ = Outcome.ok `resList;
      `rows = ({ : resList.length >= 2; resList.at(1).rows } ~ { : [] })(unit);
      (@<TodoPgState : items = rowsToTodos(rows); status = "Connected (%^secure PostgreSQL + BEAM/OTP)";>, [])
    }
  )
});

`onReloadTodos = onDbReply("reload_todos", { TodoPgState`s * LiveEvent`ev =>> (TodoPgState * List(LiveEffect)) :
  liveDecodeDbReply(ev) | (
    { : $ = Outcome.err _;
      (@<TodoPgState : items = s.items; status = "PostgreSQL reload error (fail-closed)";>, [])
    } ~
    { : $ = Outcome.ok `pgRes;
      (@<TodoPgState : items = rowsToTodos(pgRes.rows); status = s.status;>, [])
    }
  )
});

`onAddTodo = onClientEvent("add", { TodoPgState`s * LiveEvent`ev =>> (TodoPgState * List(LiveEffect)) :
  validateSqlParam(liveParamUntrusted(ev, "title", ""), 200) | (
    { : $ = Outcome.err _;
      (@<TodoPgState : items = s.items; status = "Invalid todo title rejected";>, [])
    } ~
    { : $ = Outcome.ok `sp;
      `clean = strTrim(sp.value);
      ({ : clean.length = 0; (s, []) } ~
       { :
         `safeParam = @<SqlParam : value = clean;>;
         `nxt = @<TodoPgState : items = s.items; status = "Saving to PostgreSQL...";>;
         `fxs = [
           fxPgExecSafe("INSERT INTO todos (title) VALUES ($1)", [safeParam]),
           fxPgNotifySafe(TODOS_CHANNEL, "added")
         ];
         (nxt, fxs)
       })(unit)
    }
  )
});

`onToggleTodo = onClientEvent("toggle", { TodoPgState`s * LiveEvent`ev =>> (TodoPgState * List(LiveEffect)) :
  validatePosNat(liveParamUntrusted(ev, "id", ""), 1000000000) | (
    { : $ = Outcome.err _; (s, []) } ~
    { : $ = Outcome.ok `idNum;
      `fxs = [
        fxPgExec("UPDATE todos SET done = NOT done WHERE id = $1", [toString(idNum)]),
        fxPgNotifySafe(TODOS_CHANNEL, "toggled")
      ];
      (s, fxs)
    }
  )
});

`onDeleteTodo = onClientEvent("delete", { TodoPgState`s * LiveEvent`ev =>> (TodoPgState * List(LiveEffect)) :
  validatePosNat(liveParamUntrusted(ev, "id", ""), 1000000000) | (
    { : $ = Outcome.err _; (s, []) } ~
    { : $ = Outcome.ok `idNum;
      `fxs = [
        fxPgExec("DELETE FROM todos WHERE id = $1", [toString(idNum)]),
        fxPgNotifySafe(TODOS_CHANNEL, "deleted")
      ];
      (s, fxs)
    }
  )
});

# Server-only PostgreSQL LISTEN/NOTIFY PubSub -> zero-fork persistent BEAM `fxPgQuery` reload!
`onPgNotify = onPubSub("wombat_todos", "notify", { TodoPgState`s * LiveEvent`ev =>> (TodoPgState * List(LiveEffect)) :
  `pl = liveParam(ev, "payload", "changed");
  `nxt = @<TodoPgState :
    items = s.items;
    status = "Synced via PostgreSQL NOTIFY (" + pl + ")";
  >;
  (nxt, [fxPgQuery("reload_todos", TODOS_SELECT_SQL, [])])
});

`todosHandle =
  (onInitTodos + onReloadTodos + onAddTodo + onToggleTodo + onDeleteTodo + onPgNotify) ~ liveNoOp;

`todosRender = { TodoPgState`s ~>> VNode :
  `lis = local List(Any) [];
  for `it in s.items do
    `idS = toString(it.id);
    `mark = ({ : it.done = Bool.true; "[x] " } ~ { : "[ ] " })(unit);
    `cls = ({ : it.done = Bool.true; "todo-done" } ~ { : "todo-open" })(unit);
    lis := listAppend(
      lis.get,
      vKeyed("li", "todo-" + idS, [vAttr("class", cls)], [
        hSpan([], [vText(mark + it.title + " ")]),
        hButton([wClick("toggle"), wVal("id", idS)], [vText("Toggle")]),
        hButton([wClick("delete"), wVal("id", idS)], [vText("Delete")])
      ])
    )
  od;
  hMain([vAttr("class", "todos-pg")], [
    hH1([], [vText("Wombat4 + BEAM/OTP + PostgreSQL Todos")]),
    hForm([wSubmit("add")], [
      hInput([vAttr("type", "text"), vAttr("name", "title"), vAttr("placeholder", "Add a persistent todo...")]),
      hButton([vAttr("type", "submit")], [vText("Add")])
    ]),
    hUl([], lis.get),
    hP([], [hSmall([], [vText(toString(s.items.length) + " item(s) — " + s.status)])])
  ])
};

`TodosPgApp = @<LiveApp :
  title = "Wombat4 + PostgreSQL Todos";
  mount = todosMount;
  handleEvent = todosHandle;
  render = todosRender;
>;

`runTodosWorker = { RootCap`root ~>>[' needs(PortCap) ] Unit :
  liveServePort(TodosPgApp, capPort(root))
};

runTodosWorker(rootCapFromOs(unit));
unit

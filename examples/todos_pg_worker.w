%/include serv.wh
# examples/todos_pg_worker.w -- Real-Time PostgreSQL + BEAM/OTP + Wombat4 LiveView Todo App
#
# Full stack in action:
#   - Typed `PgTable` schema generates `CREATE TABLE IF NOT EXISTS todos (...)`
#   - `mount` hydrates state from PostgreSQL 18 via `ActionStream(PgRow)` (`pgStream`)
#   - User events emit declarative `fxPgExec` (parameterized `$1`) + `fxPgNotify`
#   - BEAM `WombatLive.PgWorker` executes SQL inside Postgres; `WombatLive.PgListener`
#     streams `LISTEN/NOTIFY` back to ALL connected browser tabs in real time (even
#     for rows inserted directly via `psql`!).
#
# Run live in browser:
#   make serve-todos-pg

`TODOS_TABLE = pgTable("todos", [
  pgColSerialPk("id"),
  pgColText("title", Bool.true),
  pgColBool("done", Bool.false)
]);

`TodoItem = < :
  `id : Int;
  `title : String;
  `done : Bool;
>;

`TodoPgState = < :
  `pgBin : String;
  `pgDsn : String;
  `items : List(TodoItem);
  `status : String;
>;

`loadTodos = { String`bin * String`dsn ~>> List(TodoItem) :
  ({ : dsn.length = 0; [] } ~
   { :
     `conn = pgConn(bin, dsn);
     ({ : pgExec(conn, pgSql(pgCreateTableSql(TODOS_TABLE))) } ~ { : unit })(unit);
     `out = local List(TodoItem) [];
     for `row in pgStream(conn, pgSql("SELECT id, title, done FROM todos ORDER BY id ASC")) do
       `it = @<TodoItem :
         id = pgRowIntOr(row, "id", 0);
         title = pgRowStrOr(row, "title", "");
         done = ({ : pgRowBool(row, "done") } ~ { : Bool.false })(unit);
       >;
       out := listAppend(out.get, it)
     od;
     out.get
   })(unit)
};

`todosMount = { Map(String, String)`params ~>> TodoPgState :
  `bin = params.getOr("pg_bin", "build/wombat_pg");
  `dsn = params.getOr("pg_dsn", "");
  `rows = loadTodos(bin, dsn);
  @<TodoPgState :
    pgBin = bin;
    pgDsn = dsn;
    items = rows;
    status = "Connected to PostgreSQL + BEAM/OTP";
  >
};

`onAddTodo = onEvent("add", { TodoPgState`s * LiveEvent`ev =>> (TodoPgState * List(LiveEffect)) :
  `title = strTrim(liveParam(ev, "title", ""));
  ({ : title.length = 0; (s, []) } ~
   { :
     `nxt = @<TodoPgState :
       pgBin = s.pgBin; pgDsn = s.pgDsn; items = s.items; status = "Saving to PostgreSQL...";
     >;
     `fxs = [
       fxPgExec("INSERT INTO todos (title) VALUES ($1)", [title]),
       fxPgNotify("wombat_todos", "added")
     ];
     (nxt, fxs)
   })(unit)
});

`onToggleTodo = onEvent("toggle", { TodoPgState`s * LiveEvent`ev =>> (TodoPgState * List(LiveEffect)) :
  `idStr = liveParam(ev, "id", "");
  ({ : idStr.length = 0; (s, []) } ~
   { :
     `fxs = [
       fxPgExec("UPDATE todos SET done = NOT done WHERE id = $1", [idStr]),
       fxPgNotify("wombat_todos", "toggled")
     ];
     (s, fxs)
   })(unit)
});

`onDeleteTodo = onEvent("delete", { TodoPgState`s * LiveEvent`ev =>> (TodoPgState * List(LiveEffect)) :
  `idStr = liveParam(ev, "id", "");
  ({ : idStr.length = 0; (s, []) } ~
   { :
     `fxs = [
       fxPgExec("DELETE FROM todos WHERE id = $1", [idStr]),
       fxPgNotify("wombat_todos", "deleted")
     ];
     (s, fxs)
   })(unit)
});

`onPgNotify = onEvent("__pubsub:wombat_todos:notify", { TodoPgState`s * LiveEvent`ev ~>> (TodoPgState * List(LiveEffect)) :
  `rows = loadTodos(s.pgBin, s.pgDsn);
  `pl = liveParam(ev, "payload", "changed");
  (@<TodoPgState :
    pgBin = s.pgBin;
    pgDsn = s.pgDsn;
    items = rows;
    status = "Synced via PostgreSQL NOTIFY (" + pl + ")";
  >, [])
});

`todosHandle = (onAddTodo + onToggleTodo + onDeleteTodo + onPgNotify) ~ liveNoOp;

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

liveServeStdio(TodosPgApp)

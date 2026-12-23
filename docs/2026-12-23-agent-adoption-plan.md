# Agent adoption plan

Agents working for days in a large host app, in several checkouts with one dev
server each, never called the toolbar. Five hypotheses about why were probed on
0.0.8 (a scratch app, LiveView 1.2.13 and 1.1.36, Postgres 17). This plan fixes
what the probes confirmed:

| Finding | Task |
|---|---|
| Hiding the bar for screenshots means `enabled: false`, which also removes capture and MCP | T1 |
| No MCP answer says which checkout the server runs from | T2 |
| `begin` and `commit` count as queries and raise false N+1 groups | T3 |
| One click reads as 2 queries when it caused 5 (task, `handle_async`, PubSub message) | T4 |
| `handle_info` has no duration, messages merge, `handle_async` is labelled `handle_info` | T5 |
| A flat query list hides transactions, lock order and hold time | T6 |

One task per commit (T5 is two), tests first, ADRs edited in place, one
CHANGELOG line each. Three releases, each useful alone:

1. **T1, T2, T3** (small): agents can keep the toolbar on, and trust its counts.
2. **T4, T5**: what one interaction really costs.
3. **T6**: transactions.

T2 and T3 both edit `mcp/tools.ex` and `report.ex`: run them one after the
other. T1 is independent. T4 comes before T5 (it adds the process ids T5 joins
on). T6 needs T3 only.

Combined reviewer for T4, T5 and T6 (code running in host processes). T1 to T3
are covered by the final review.

## Decisions

- **`inject:` is app wide only.** A per request switch (`?pdt_inject=0` with a
  cookie, as `?pdt_label=`) waits until someone needs both modes on one server.
- **The checkout is told in `instructions`, not only in `serverInfo`**: clients
  pass `instructions` to the model, `serverInfo` often stays in the client.
- **No proxy, no mix task.** `curl` reaches any port in about 15 ms; a mix task
  took 1.1 to 2.1 s and can wait on the build lock. ADR 17 stays Proposed, with
  one addition: it needs a `port` argument per call to serve several checkouts.
- **`handle_info` is timed by tracing, not by `attach_hook`**: a hook needs host
  code outside the plug's block (ADR 01) and has no "after" side.
- **Budgets are numbers first.** No generated test snippet: the toolbar is not
  installed in test, so a snippet could not use it.
- **Not planned**: polling `pg_locks` or `pg_blocking_pids` (an extra host
  connection, and the answer is gone once the wait ends), and lock order
  warnings (matching by table missed a 1 to 2 / 2 to 1 transfer, matching by row
  missed the same inversion on other rows).

## Tasks

### T1: capture without the bar (`inject: false`)

- `config.ex`: `inject?/0` next to `reserve_space?/0` (lines 41-46), `true`
  unless `false`; `warn_ui/0` (line 155) warns once about a non boolean, which
  counts as `true`.
- `plug.ex`: `maybe_inject/3` (lines 469-494) returns `{conn, false}` when off:
  body, `etag` and `content-length` stay untouched. `track/2`, `record/4`, the
  panel, the assets and MCP do not change.
- Docs: README "Turning it off for one run" (lines 217-227) first says "to hide
  only the bar, use `inject: false`", with the env variable recipe; what is lost
  is the client `phx:` event log, the element inspector and the sid in the HTML
  (`list_pages` has it). `guides/agent-setup.md` step 4.3 checks with
  `data-pdt-sid`: add a `list_pages` check for `inject: false`. ADR 04.
- Tests: `plug_test.exs` (HTML byte for byte the same, `etag` kept, request
  recorded with `injected?: false`), one end to end test (dead render, connected
  mount and an event on one page, read through `Report`), `config_ui_test.exs`.

### T2: which checkout is this

- `collector.ex`: `resolve_host_roots/0` (lines 93-120) already reads the Mix
  project. Store the project directory in its own persistent_term at attach;
  `Collector.project_root/0` returns a string or nil. For an umbrella it is the
  umbrella's directory, not its apps.
- `mcp/endpoint.ex` `respond/2`: pass `project_root:` in `opts`.
- `mcp/protocol.ex`: `initialize` and `server/discover` append "This server runs
  the checkout at <root>." to `instructions`. Nothing is added when it is nil.
- `mcp/tools.ex`: `project_root` in `list_pages` and `page_summary` (lines
  315-344). `mcp_hint.ex`: the root in the boot line.
- Docs (README "MCP server", agent guide, usage rules, skill): the `curl` recipe
  takes a port variable; "compare `project_root` with your working directory
  before trusting a number"; `${PORT:-4000}` in the `.mcp.json` URL. Check that
  form in Claude Code first, and the reconnect paragraphs too: its docs now
  describe retries that ours deny.
- ADR 15; one line in ADR 17 about the `port` argument.
- Tests: `mcp/protocol_test.exs`, `mcp/tools_test.exs`, `mcp_hint_test.exs`: root
  present, nil, and still there in a result cut by the size cap.

### T3: transaction control is not a query

- `query_frames.ex`: `transaction/1` returns `:begin | :commit | :rollback | nil`
  from the SQL, case insensitive, the whole statement only (`ROLLBACK TO
  SAVEPOINT` is not one). Adapters may log their own text for `begin`: test the
  strings Postgrex and Exqlite really emit. DBConnection logs a commit that
  could not commit as `rollback`.
- `n_plus_one.ex`: `add/2` skips them, which covers the badge, the tab, `Report`
  and the export.
- `plugins/ecto.ex` `summary_add/2` (lines 164-188), `report.ex` `summary/2` and
  `query_groups/3`: left out of the count and of `slowest`, counted apart in
  `queries.transactions` (`count` and `total_us`: a commit can be slow).
  Unattributed, `heaviest` and callback counts follow the same rule.
- Rows stay in the tab and in `page_queries`, with a `transaction` field, a tag
  next to `framework` (`components.ex` lines 66-100) and a filter chip
  (`query_tags.ex`). `report/markdown.ex` (lines 59-73) says how many.
- ADR 08, 13, 15. The CHANGELOG line says counts go down: a `compare_pages`
  across the upgrade is not possible (captures live in memory), but numbers
  noted by hand will differ.
- Tests: `query_frames_test.exs`, `n_plus_one_test.exs`, `report_test.exs`, and on
  the real SQLite repo six one query transactions in one callback: one N+1 group
  (the query), 6 queries, 12 transaction statements.

### T4: the queries of one interaction (combined review)

- Collection:
  - `plugins/ecto.ex` `collect/3`: `pids`, the emitting process plus its
    `$callers`, at most 5.
  - `live_view_compat.ex`: `async_pids/1` reads `socket.private.live_async`
    (`key => {ref, pid, kind}`, same in 1.1 and 1.2), at most 20 pids; any other
    shape gives `[]` and warns once, as `push_event_names/1` does.
  - `plugins/live_view.ex`: a snapshot of `async_pids/1` when a `handle_event`
    starts (kept in the process dictionary until it stops). Its `:stop` event
    stores `async_running` (the snapshot) and `async_pids` (listed now, not in the
    snapshot), so a task started by a `mount`, a timer or an earlier click is never
    credited to this one. Other callbacks store neither.
- `report.ex`: `interaction(target, opts)`, options `event:` (default: the newest
  `handle_event`) and `quiet_ms:` (500). The window opens at the callback's start
  (`at - duration`) and closes at the page's next `handle_event`, or at the first
  gap longer than `quiet_ms` with no later query of this event's own tasks. Those
  tasks' queries always count, even past the window; queries of tasks that were
  already running, or that another event started, never do. Every other query in it
  goes to one bucket:

  | Bucket | Rule | Certainty |
  |---|---|---|
  | `callback` | same `{sid, span}` as the `handle_event` | certain |
  | `tasks` | its `pids` hold one of the event's `async_pids` | certain |
  | `follow_up` | owned by another callback or render | likely |
  | `inferred` | anything else in the window: `handle_info`, `handle_async` | guess |

- Result: `total`, the four counts with their time, `transactions` and `noise`
  apart, `groups` (caller, SQL preview, count), `settled` (false while a listed
  task is alive or the quiet time has not passed), `overlapped` (another event
  closed the window, or an earlier event's task ran in it), and `usable` with a
  `reason`: false when the event raised, is not settled or overlapped, the session
  dropped events, or trimming reached the window (no older query is left).
- MCP `page_interaction` (`sid`, `path`, `event`, `quiet_ms`). Its description
  says what makes a test count differ: seed data, caches, job settings, the dead
  render, and async work the test does not wait for.
- ADR 02 (pids), 13, 15; README, usage rules, skill, agent guide list the tool.
- Harness: a button on the Events page that queries, broadcasts and starts a
  task.
- Tests: the probe's click gives 5 (2 `callback`, 1 `tasks`, 2 `inferred`); a task
  already running before the click is not its own; a second click overlaps; a
  dropped event makes it unusable; `assign_async`; a LiveComponent event;
  `live_view_compat_test.exs` for the shape. Run `agent-tools/ci-min.sh`.

### T5: time `handle_info` and `handle_async` (OTP 27+, combined review)

Opt-in: `{PhoenixDevToolbar.Plugins.LiveView, trace_messages: true}`. New ADR 19
"Message Tracing". The probe measured 3 to 4.5 µs more per message, whatever the
size of the assigns.

**T5a, the tracer** (new `lib/phoenix_dev_toolbar/message_tracer.ex`):

- A child like `Tracer` and `TelemetryDiscovery`, idle unless the option is on.
  One trace session, two local patterns: `Phoenix.LiveView.Channel`
  `view_handle_info/2` and `Phoenix.LiveView.Async` `handle_async/6`. Load both
  modules first: a pattern on an unloaded module matches nothing.
- Flags `call`, `arity`, `return_to`, `monotonic_timestamp`, and a match spec that
  returns only the message's tag: an atom, a tuple's first atom, a broadcast's
  `event` when it is a binary (cut to 128 bytes on receipt), else `:other`. For
  `handle_async`: the kind, the component module, the task's `ref`, and the key by the
  same rule (the first key of an `assign_async` list). Never any other term: a struct
  field or a key can hold anything. Never the arguments or
  `return_trace`: with a 100k item list in the assigns those cost 2.2 ms per
  message.
- `tracker.ex` `adopt/2` (line 115) casts the pid, never a call. At most 20 pids,
  the oldest leaves. Each is monitored.
- A call and its `return_to` make one event, stored under its own plugin id
  `:live_view_message` (reserved in `plugin.ex` line 151), so messages have their
  own 500 cap and never push callbacks out. Times come from the trace's monotonic
  timestamp, converted to the events' clock.
- A process that dies inside a message leaves no `return_to`: on its `DOWN`, ask for
  `:trace.delivered/2` first, then close what is still open as crashed (the `DOWN` can
  overtake the last trace messages).
- Limits: 50 events a second per pid, the rest only counted; a mailbox over
  10 000 stops tracing for this boot, with one log line. If a pattern matches no
  function, or on OTP 26, the option logs one line and today's inference stays.

**T5b, the readers**:

- `report.ex` `inferred_of/2`: on a session with message events, a query belongs
  to the message whose interval holds its `at` and whose pid ran it (`pids`, T4).
  Those entries are `callback: :handle_info` or `:handle_async`, `inferred:
  false`, with `duration_us` and a new `message` field.
- T4 gets better with it: the event stores the refs of the tasks it started, so a
  `handle_async` with one of them moves from `inferred` to `tasks`, exactly. Message
  events count as activity, so a `handle_info` without queries keeps the window open.
- LiveView tab rows with `data-pdt-message` (ADR 14), profiler lines per message
  tag, `page_callbacks`, Markdown. Screenshot of the profiler.
- Tests, tagged `:trace_sessions`: three messages give three entries with their
  own queries; a 30 ms message without a query is there; a crash in `handle_info`
  closes its interval; no trace message is larger than 50 words with large
  assigns; a flood stops the tracer; both patterns match on the CI matrix. Repeat
  the overhead measurement on the final code and write it in ADR 19.

### T6: transactions and locks (T6a the model and its readers for agents, T6b the tab; reviewed apart)

Measured on Postgres 17 with Ecto: inside a transaction (or `Repo.checkout`) no query has
a `queue_time`, `begin` always has one; a nested `Repo.transaction` emits nothing; a
query that waited 200 ms for a row lock ended within 1 ms of the holder's `commit`; a
deadlock reads `40P01 (deadlock_detected)` on the victim's query, then `rollback`; a
`NOWAIT` failure reads `55P03 (lock_not_available)`; an aborted `commit` reads `rollback`.

**Built at read time, nothing new in the host's processes** (replaces the process
dictionary id first planned): `PhoenixDevToolbar.Transactions` is a pure fold over stored
Ecto events, grouped by `{sid, hd(pids), repo}` in `seq` order.

- `begin` that succeeded opens; `commit` or `rollback` closes; queries without
  `queue_time` in between belong to it. A query with a `queue_time`, or another `begin`,
  proves the connection was lost: the open one ends as `lost`. Still open: `open`. An end
  whose `begin` was trimmed: `partial: true`, its times unknown (nil), never guessed.
- Times: `held_us` from the end of `begin` to the end of the last statement; `sql_us`;
  `idle_us` = held minus SQL (the connection and the locks held while Elixir did something
  else) and `longest_gap` (`us`, `after_seq`).
- The one hot path change: when the stored SQL is cut, the raw one's last 200 bytes are
  stored too (`sql_tail`), since a `FOR UPDATE` clause is at the end.

**Locks** (`PhoenixDevToolbar.Locks`, pure, read time; string literals and comments never
match):

- Explicit: `FOR UPDATE | NO KEY UPDATE | SHARE | KEY SHARE` with `OF`, `NOWAIT`, `SKIP
  LOCKED`, in a subquery too; `LOCK IN SHARE MODE`; `LOCK TABLE ... IN x MODE`;
  `pg_advisory_*` and `pg_try_advisory_*` (session or transaction scope, shared or not).
- Implied: `UPDATE`, `DELETE`, `INSERT ... ON CONFLICT DO UPDATE`: mode `write`,
  `explicit: false`. Most deadlocks need no `FOR UPDATE`.
- Each: `mode`, `explicit`, `scope`, `tables` (joins included, `OF` respected), `rows` (the
  redacted params preview), `wait` option, `seq`, `origin`, `requested_us` and `held_us`
  relative to the transaction, `duration_us` (any wait included), `result` (`acquired`,
  `none`: no rows, `failed`). SQLite has no row locks: transactions only.

**Findings**, each with a `kind`, a plain sentence, the seqs, and `certain` true or false:

| Kind | When | Certain |
|---|---|---|
| `deadlock`, `lock_timeout`, `serialization` | the database said so | yes |
| `lock_outside_transaction` | an explicit row or `xact` lock on a query with a `queue_time` and no transaction: released at once | yes |
| `session_advisory` | a session advisory lock: outlives the transaction on a pooled connection | yes |
| `opposite_order` | two transactions of different processes take the same two resources in opposite order: rows (same SQL and params) or, weaker, tables | no |
| `waited` | a lock query ended just after the end of a transaction that held the same resource in a conflicting mode and started before it | no |
| `held_idle` | locks held while no SQL ran, 100 ms or more in one gap | yes |

A wait is never claimed from a duration alone. `retry_of` links a transaction to the one
that just failed with the same `begin` origin, process and repo.

**For agents**: `Report.transactions/2` and MCP `page_transactions` (one page: `sort`
`time | longest | idle`, `locks_only`, compact unless `verbose`), and
`Report.lock_conflicts/1` and MCP `lock_conflicts` across every captured page, since the
other side of a deadlock is usually another tab or user. `page_queries` rows carry `txn`
and `lock`; `summary` and Markdown name the longest transaction and the findings.

**In the tab** (T6b): sub-tabs Queries and Transactions in the Ecto tab.

- A card per transaction: outcome, time held, callback, what was found, in words; and a
  waterfall on the transaction's own time axis: a SQL lane where gaps are visible, then a
  lane per lock, from its request (hatched while the query ran) to its release (solid).
- A finding about two transactions draws both on one shared axis, so the crossing or the
  wait can be seen. Other pages are read on demand (a button), never on every event.
- Query rows link to their transaction (`txn #n`) and name their lock.
- Never colour alone: mode and state are written. SVG with a text list of the same facts.
- Harness: a Locks page when `PDT_POSTGRES_URL` is set (SQLite has no row locks), with a
  held lock, a wait, opposite orders and a real deadlock. A screenshot in the README.

New ADR 20 (transactions and locks); ADR 05, 08, 13, 14, 15 where they change. Tests: pure
folds on built events; SQLite for grouping, rollback, nesting, parallel tasks; Postgres
(`:postgres`) for every mode, a wait, a `NOWAIT` failure, a real deadlock and its retry.

Open limits: foreign key and unique index locks, the row order of a multi row `FOR
UPDATE`, savepoints, two dynamic repos of one module, locks taken in triggers or
functions, and transactions of processes the toolbar does not track (a background job or
another node can be the blocker: "not seen" is not "not blocked").

### T7: close each release

- **Instructions pass, in one commit per release**: README, `guides/agent-setup.md`,
  `usage-rules.md`, `usage-rules/skills/phoenix-dev-toolbar-report/SKILL.md`, the
  `PhoenixDevToolbar.Plug` moduledoc and the MCP tool descriptions say the same
  thing, are checked by running their commands against `mix dev`, and lead with
  what an agent should do. Task commits leave these files alone (the moduledoc
  and tool descriptions aside), so tasks can run in parallel.
- Final `feature-review` over the release's commits, `mix precommit`,
  `agent-tools/ci-min.sh`, `mix dev` in a real browser (the probes used
  `LiveViewTest` and `curl` only), roadmap lines.
- After release 1, use the toolbar for one real task from an agent in a second
  checkout with `inject: false`, and note what it still skipped. The five reasons
  were never checked against real use: do this before starting T5 and T6.

## Risks

- **Hot path cost**: T4 adds one list per tracked query and one map read per
  callback `:stop`; T6 a copy of at
  most 200 bytes, only for SQL that was cut. All of it runs after attribution, so untracked processes
  pay nothing. T5 costs a traced LiveView a few µs per message and other
  processes nothing the probe could measure.
- **Never raise**: T4 and T6 run inside the plugin's `catch`. A mistake there
  quarantines the whole Ecto tab, so SQL that is not a binary is matched first.
- **Private LiveView functions** (T5): `view_handle_info/2` exists in the five
  releases checked, 1.1.0 to 1.2.18, but can go in any patch. The fallback is
  today's behaviour plus one log line, and the CI matrix fails first.
- **Memory bounds**: pids capped at 5 and 20, message events in their own cap. Two
  shared limits remain: the store's `max_session_events` and its 200 events a
  second per session. The tracer's 50 a second keeps messages from starving
  queries; a test covers it.
- **Production footprint**: nothing new outside `enabled?/0`. The tracer is a
  child only when enabled, and holds no session unless opted in.
- **Host conflicts**: a trace session of our own, never the global tracer. T1
  removes the only change made to host HTML.
- **Privacy**: `project_root` is a local path. It follows the MCP client rule
  (this machine by default); the docs say `clients: :any` shows it to anyone who
  reaches the server. Lock params are the stored, redacted ones.
- **Wrong numbers read as facts**: `inferred` can hold another tab's broadcast or
  a poll. It is never merged silently into the certain buckets, and `usable`
  says when not to pin a budget.
- **Public API**: new keys, functions and tools are additions. Changed counts
  (T3) and `inferred: false` entries for `handle_info` (T5, opt-in) are CHANGELOG
  lines.

## Open questions

- T4: is 500 ms the right quiet time? Try it on the harness and on a page with a
  poll before fixing the default.
- T5: opt-in first. On by default for OTP 27+ once a release has run without
  trouble?

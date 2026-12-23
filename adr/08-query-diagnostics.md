# ADR 08: Query Diagnostics: N+1 Detector and EXPLAIN

**Status:** Implemented (2026-11-06)  
**Area:** ui  
**Related:** [ADR 02](./02-telemetry-collection-and-correlation.md) (callback spans), [ADR 03](./03-event-storage.md) (the explain payload's bounds), [ADR 05](./05-plugin-behaviour.md) (the Ecto plugin and its tab)

## Context

The Ecto tab lists what ran. The usual questions on a slow page are why: the same
query repeated once per row (N+1), or a query the database runs badly. Both answers
need data the tab did not have: which LiveView callback a query ran in, and the
params needed to replay a query.

## Decision

**Two sub-tabs**: Queries (the list, the default) and Transactions (ADR 20). A query
row carries the `txn #n` of its transaction, a link to it, and the lock it asked
for. The tags are folded one event at a time (`Panels.EctoTags`, the rules of
`Transactions`, one entry per open transaction), so a row never re-folds the page;
a reset or a filter change takes them from `Transactions.index/1` over the whole page.

**N+1 detector** (`PhoenixDevToolbar.NPlusOne`, pure, folded event by event in the
panel: in the Ecto summary for the badge and in the Ecto tab for the list).
- A group is the same SQL from the same origin in one callback span of one session
  (`Event.span`, ADR 02). The origin is the first stacktrace frame outside Ecto,
  DBConnection and the repo: it needs the repo's `stacktrace: true`; without it the
  SQL alone is the key and the tab says so.
- A group reaching the threshold is an N+1. A group is one SQL and origin: repeats in
  other callbacks or sessions (the dead render and the connected mount, every click)
  join it, counted as callbacks, with the time it last repeated. The tab's Clear button
  stores a `:n_plus_one_cleared` event in the page's session: the badge and the tab
  fold it like any other event and start over, so after a fix the developer sees
  whether the N+1 comes back. The threshold is the Ecto plugin's
  `n_plus_one:` option, 5 by default, an integer of at least 2, or `false` to turn the
  detector off.
- UI: an "N+1 ×k" badge at `:warn` (k distinct groups), the groups above the queries
  (SQL, origin, the most repeats in one callback, how many callbacks, HTTP or live, the
  last time), advice (preload or join), and an `N+1` tag on the rows from the threshold
  on.
- Bounds: counts for the last 4 spans of each sid (processes of one sid, nested
  LiveViews, interleave their spans), at most 500 distinct queries per span, keyed by
  a hash of SQL and origin; at most 50 groups kept, newest first, with the true total.
  Each group keeps its last 10 spans (sid, span, count reached), so `Report` names
  the callbacks it repeated in (`ran_in`, ADR 13).

**Caller** (`PhoenixDevToolbar.QueryFrames`, read time only: `Report`, never a
telemetry handler). `origin` is the Repo call site, so a shared helper (a permission
check, a loader) reports the same origin for every page. `caller` is the first stored
frame, the origin included, of a module matching the Ecto plugin's
`caller_modules:` (regexes on the module name or module name prefixes; default a
`*Web` namespace, a `*Live` or `*Controller` module) or of a LiveView callback by
name and arity (`mount/3`, `handle_params/3`, `handle_event/3`, `handle_info/2`,
`handle_async/3`, `on_mount/4`), outside Phoenix, Plug, Ecto and other framework
modules; else the frame after the origin; nil without a stacktrace. Frames are parsed
as strings: no atom is created. N+1 groups stay keyed by SQL and origin and list
their distinct callers with counts (at most 5), so one call shows which pages
trigger a repeated check. The stored stacktrace has at most 10 frames (ADR 03): a
caller deeper than that falls back to the frame after the origin.

**Framework noise**. `Phoenix.Ecto.CheckRepoStatus` runs `CREATE TABLE IF NOT EXISTS
"schema_migrations"` and a `SELECT` on it at every dev request. A query whose SQL
names `schema_migrations` or whose stacktrace holds a `Phoenix.Ecto.CheckRepoStatus`
frame is `noise: "check_repo_status"`; one whose every frame is framework code is
`noise: "framework"`; no stacktrace is never noise. Noise is kept (queries, export,
the tab, dimmed with a `framework` tag) but left out of the counts: the Ecto badge
(named in its title) and `Report.summary/2`, which counts it in `queries.noise`.
The detection reads strings only and never touches `Phoenix.Ecto`. `phoenix_ecto` is
an optional dependency (hosts without it are unaffected) used by the harness and by
`DemoWeb.Endpoint`, which plug `Phoenix.Ecto.CheckRepoStatus` behind
`Code.ensure_loaded?/1`: one end to end test runs its real queries through the panel
and `Report`.

**Transaction control**. Ecto emits query telemetry for `begin`, `commit` and
`rollback`: `sql` is that word, with no source (DBConnection logs its own action name,
and a commit that could not commit as `rollback`). `QueryFrames.transaction/1` is
`:begin`, `:commit` or `:rollback` when the whole statement is one of them (any case, a
trailing `;`, and the longer forms such as `BEGIN IMMEDIATE` or `START TRANSACTION` an
adapter or the host may run), nil otherwise, savepoints included, so a query that only
contains the word is a query. Such a statement is not a query: the N+1 detector ignores
it, and it is left out of the badge's count and time and of `Report`'s counts (ADR 13).
The rows stay (queries, the export, whose full format carries `transaction` and `noise`, and
the tab, dimmed with a `transaction` tag), and a failed
one is still a failure: it marks the badge and counts in `queries.transactions.failed`.
A hand-written statement with a comment around it is not recognised and counts as a query
(`Repo.transaction` is not affected). It is never `framework` noise: only a `CheckRepoStatus` frame
makes it noise, and then it is noise and not `transaction`, so it is counted once.

Those statements also delimit the transactions read with their locks (ADR 20). For
that, SQL cut at 8 KB keeps its last 200 bytes besides (`sql_tail`, on a UTF-8
boundary): a `FOR UPDATE` clause comes last. The full export adds `txn` and `lock` to
each query. So that two statements on one row can be told apart from two rows, an
`UPDATE` or `DELETE` also keeps the values of its last 3 params (`where_params`, never
output; bounds in ADR 20).

**EXPLAIN** (`PhoenixDevToolbar.Explain`).
- Capture, in `collect/3` (the host process): a query whose SQL starts with `SELECT`
  or `WITH` (after whitespace and comments) and is stored whole (8 KB, ADR 03) keeps
  its dumped `params` (what the driver received, not `cast_params`) in
  `data.explain`, when they are at most 50 scalars and 4 KB of binaries in all:
  integers, floats, booleans, nil, binaries (copied, so a sub-binary does not keep its
  parent alive), date and time structs, `Decimal`, `Duration`, `Postgrex.Interval`,
  `Postgrex.INET`, and one level of arrays of those (each array and element counts).
  Anything else stores why it cannot be explained. The raw params are never rendered.
  Cost: about 1 µs per tracked query.
- Run, from the Ecto tab: a button on each explainable row. The browser sends only the
  row's seq; the component reads that event back from the Store, from this page's sids
  only, and `Explain.run/2` checks it again: an Ecto query of a configured repo that
  succeeded (the database parsed that SQL as the query it ran, so the prefix can only
  explain it: a failed query could hide a comment that turns the prefix into `EXPLAIN
  ANALYZE`), with captured params, a `SELECT` or `WITH`, no MySQL versioned comment
  (`/*!`), no backslash (an escape in MySQL strings, not in Postgres ones), and no `;`
  separator outside quotes and comments (defence in depth: Postgrex and MyXQL prepare
  single statements, Exqlite drops a statement's tail). The prefix depends on the
  adapter: `EXPLAIN` (Postgres, MyXQL), `EXPLAIN
  QUERY PLAN` (SQLite3); other adapters get no button. Never `ANALYZE`, which runs the
  query. It runs through `repo.query/3` in a transaction that is always rolled back,
  with a 5 s timeout (and `SET LOCAL statement_timeout` on Postgres), in `start_async/3`,
  one at a time per panel; a page change cancels a running one, so it never holds a
  pool connection past its page. A plan can be hidden; a late result for a row that
  left the list is dropped. The button keeps focus while it runs (`aria-busy`) and is
  named after its query. The plan (Postgres' text lines, otherwise
  `Ecto.Adapters.SQL.format_table/1`), truncated to 8 KB, or the error, replaces the row.

**Filter** (`PhoenixDevToolbar.QueryTags`, pure; the row under the export form).
- One toggle chip per source table of the page (sorted, at most 50; the rest are counted
  and stay shown), then `no source`, `framework`, `transaction` (a transaction statement has this tag
  instead of `no source`) and `task`, each with its page count, plus
  `all` and `none`. Everything starts shown; a query is hidden when any of its tags is off.
  A counter shows `N of M shown`.
- View only: the toolbar badge, the N+1 list, the export and the report API stay unfiltered.
- Hidden tags live in the tab's component and outlive the page (so `framework` stays off
  while navigating); tags new to a page start shown. Only tags of the page's queries are
  accepted from the browser, as strings: a client never grows the set.
- A toggle re-reads the events already delivered from the Store (newer ones are still on
  their way to `handle_events/2`) and resets the stream; open details and plans are kept.

**Export** (`PhoenixDevToolbar.EctoExport`, pure; the form above the Ecto tab's list).
- Two formats of the page's queries (its sids, read from the Store, oldest first):
  `short` (seq, SQL, params, location: the origin frame) and `full` (adds time, duration,
  phase HTTP or live, repo, source, result, timings, task, N+1 tag folded like the tab,
  stacktrace, and an `explain` status). Params are the stored, redacted string: the raw
  params kept for EXPLAIN are never exported.
- `full` with EXPLAIN runs `Explain.run/2` (same checks and rollback as the button) one
  query at a time, at most 50 queries within 15 s; the rest are `skipped`, non explainable
  ones carry the reason.
- **Download** is a plain link, `<path>/export/ecto.json?format=&explain=&root=&sids=`,
  relative to the panel's URL, answered by `PhoenixDevToolbar.Plug` as an attachment
  (`EctoExport.request/1`): same origin, so a host CSP's `frame-src 'self'` allows it,
  where Firefox blocks a `blob:` link clicked in the iframe. The sids (at most 4, each a
  session in the Store, the root one of them) are the access key, as for the panel. It is encoded with the
  host's JSON library (`Phoenix.json_library/0`, pretty printed when it is Jason) and runs
  in the request process, untracked, so its EXPLAINs are never recorded.
- **Copy** builds the same map in `start_async/3` (cancelled by a page change; a copy and
  a single EXPLAIN never run together: Copy is disabled while either runs) and sends it
  with `push_event/3` to the panel's `PdtExport` hook, with the page it was built from
  (its sids). A Copy refused as busy, or an export that crashes, sends `pdt:export`
  with an `error` instead, so the hook settles its clipboard write at once. The hook's
  logic lives in `export_copy.mjs` (node tested). The form carries the
  page it shows (`data-pdt-page`): the hook drops an export, arriving or held, whose page
  is no longer the form's, for example a Copy clicked before the LiveView joined, and
  asks for a new Copy.
- Both exports take their `path` from the page, or from the Store sessions when the page
  has none yet (only the request): the request's path.
- The form's choices are kept by the component, so a re-render does not reset them, and
  the Download link follows them.

## Consequences

- One click explains the exact query the page ran, with its real params, without
  copying SQL anywhere.
- The explain payload makes an Ecto event bigger: at most about 4.5 KB of params on
  top of the stored SQL, so about 2.3 MB per session under the per plugin cap.
- `ecto_sql` stays optional: `Explain` only runs for an attached Ecto plugin, and its
  reference to `Ecto.Adapters.SQL` is compiled without an undefined warning.
- Tests run EXPLAIN on a real SQLite database (`DemoWeb.SQLiteRepo`) and, when
  `PDT_POSTGRES_URL` is set (always in CI, a `postgres:17` service), on Postgres
  (`DemoWeb.PostgresRepo`, tag `:postgres`, one schema per run): typed params, the plan
  lines, the query never run, the local timeout, errors leaving the connection usable.
  `ecto_sqlite3` and `postgrex` are dev and test dependencies. MyXQL is untested.

## Open limits

- Queries with map (json), tuple or other struct params, more than 50 params, or SQL
  over 8 KB cannot be explained.
- `UNION` queries starting with a parenthesis, `VALUES` and `TABLE` are not recognized
  as SELECTs.
- EXPLAIN takes a connection from the host's pool for up to 5 s, and planning takes the
  same locks as the query: it can wait behind a migration. On MySQL the 5 s timeout is
  the client's only: the server may keep waiting on a metadata lock.
- A database error is shown as the database words it, which may quote a param value
  (the export carries it too).
- EXPLAIN plans and params can quote secrets (a session token, an API key in a WHERE
  clause): the redaction covers params by key only, so the tab, the plans and both
  exports may show them. Treat an export like a log before sharing it.
- Copy starts the clipboard write in the click, with the text promised for when the
  export arrives (`ClipboardItem`), so a slow export keeps the click's user activation.
  Outside a secure context (plain http on a LAN IP) there is no Clipboard API: the
  export is copied with `execCommand("copy")` on arrival, which browsers allow only
  within about 5 s of the click; past it the export is held for a minute and the tab
  asks for a second Copy click, which copies it without a new export.
- The busy states (one EXPLAIN at a time, a Copy refused while busy, a crashed export)
  are not covered by an ExUnit test: SQLite answers too fast to observe them. The
  hook's answer to an `error` is covered by `export_copy.test.mjs`.
- The planner may evaluate functions marked IMMUTABLE with constant arguments; MySQL
  before 5.6.3 executes derived tables during EXPLAIN.
- N+1 spans follow LiveView callbacks (ADR 02), so the detector can be wrong both ways:
  - consecutive `handle_info/2` or `handle_async/3` calls that render nothing share one
    span: a poll that runs one query per tick is flagged after 5 ticks;
  - a `start_async`/`assign_async` task that outlives its callback takes the span its
    LiveView is in when it queries: a loop in it can be split across spans, and tasks
    finishing in the same gap can be merged;
  - a render's components run in their own spans.

  Traced messages ([ADR 19](./19-message-tracing.md)) do not change the detector: it
  still counts per span, so messages sharing a gap can add up to one group. `Report`
  then lists each message with its own count in `ran_in` (ADR 13).

  The row tag says "in one callback (or between two callbacks)".
- Queries run by Ecto's own tasks (parallel preloads) get a weak origin (an Enum
  frame).
- Task plumbing (`Task.Supervised`, `:proc_lib`, `Phoenix.LiveView.Async`) is skipped
  like Ecto frames. A `fn -> Repo.all(q) end` in `Task.async` or `start_async` tail
  calls the repo, so no frame of it is left: a caller-sourced query also stores
  `initial_call` (one `:"$initial_call"` read, `Mod.fun/arity`, nil for plumbing
  modules). `Report` derives `origin` as the first stacktrace frame, else
  `initial_call`, else `task in View.callback "event"` of the callback owning the
  query's `{sid, span}`, else `task in View` (a `start_async` often runs after its
  callback ended), else nil. The N+1 key and group origin are the stacktrace frame, else `initial_call`.

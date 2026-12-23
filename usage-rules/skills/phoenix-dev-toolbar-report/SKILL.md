---
name: phoenix-dev-toolbar-report
description: "Use when verifying how a Phoenix page behaves at runtime with phoenix_dev_toolbar: counting queries, finding or confirming the fix of an N+1, counting what one click costs before setting a query budget, timing LiveView callbacks, investigating a deadlock, a lock wait or a transaction held open too long, or checking a page for errors after a code change. Reads PhoenixDevToolbar.Report inside the running dev server, or through the toolbar MCP tools."
---

# Verify a page with PhoenixDevToolbar.Report

Measure a page before and after a change, and report numbers instead of
assumptions. Full API: the `PhoenixDevToolbar.Report` docs.

## When to use

- You changed how a page loads data, a context function it calls, or a LiveView
  callback, and want to confirm the effect.
- The user says a page is slow or runs too many queries.
- A deadlock, a lock timeout, a request that hangs behind another, or a change to
  code that takes locks.
- You are about to add query logging, a telemetry handler or a throwaway test to
  count queries: the running dev server already has the numbers.
- Before claiming "the N+1 is fixed", "fewer queries" or "no errors".

## 1. Reach the running app

The data lives in the dev server's VM (`mix phx.server` or `mix dev`, in dev).

- With the `phoenix-dev-toolbar` MCP server configured: call its tools
  instead of the Elixir below: `page_summary` (`path: "/posts"`) for step 3,
  `page_n_plus_one`, `page_queries` (compact rows, SQL cut to 160 bytes; `verbose: true` for full ones; filters `callback`, `event`, `span`, `seq_from`, `seq_to`; `group_by` `caller`, `origin`, `callback` (keys like `DemoWeb.PageLive handle_event "save"`, `(dead render)` for the request's own render) or `sql` returns counts per group; drill down with `page_summary`, its `callbacks.heaviest`, `page_queries` with `group_by: "caller"` and the `event`, then `verbose: true` rows), `page_callbacks` (`sort: "slowest"`; filters `callback`, `event`) and
  `page_errors` for the details, `page_telemetry` for the host's own
  `:telemetry` spans and events (opt-in Telemetry plugin; filters `name`,
  `kind`), `page_report` for a Markdown page to paste
  (`Report.markdown/2`), `page_assigns_shape` for big lists in assigns that
  should be streams (live read: the page must be open; `live_view_sid`, `note`
  and `warning` say which LiveView was read). `compare_pages` gives each side
  its `panel_url` (`before.panel_url`, `after.panel_url`). The `audit_page`
  prompt (`path`) chains them for one page. Same keys as `Report`. No VM access needed.
- Results are capped: a `truncated` result has `next_offset` and a `hint`. Page
  with `offset: next_offset`, pass `max_bytes` (`0` = no cap), or narrow
  (filters, `group_by`, lower `limit`, no `verbose`). When `limit` ends a result (no `truncated`), more rows remain while `offset + returned < total`. `list_pages` takes `view`
  (newest page of a view: `limit: 1`); `owner` needs `verbose: true`.
- No MCP client (a subagent, a script): the endpoint is plain JSON-RPC. After
  loading the page (step 2), call a tool; also `page_queries` with
  `group_by: "caller"`. A curl capture is a dead render: no connected mount, no
  events. Brief subagents with this recipe.

  ```sh
  curl -s -X POST -H 'content-type: application/json' \
    -d '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"page_summary","arguments":{"path":"/posts"}}}' \
    http://localhost:4000/__pdt/mcp | jq -r '.result.content[0].text // .error.message'
  ```

  Several checkouts run at once? Use the port of your checkout's server, and
  check that `project_root` in the `list_pages` or `page_summary` result is your
  working directory: otherwise you are measuring other code.
- With Tidewave: run the code below through `project_eval`.
- With only a browser tool: skip the Elixir below and read the standalone
  panel, `http://localhost:4000/__pdt/panel?path=/posts`, through its
  `data-pdt-*` attributes (see the package's usage rules).
- Otherwise: a remote shell (`iex --sname probe --remsh app@<host>`), which needs
  the server started with a node name (`iex --sname app -S mix phx.server`), or
  ask the user to run it in the IEx session that started the server.
- Never `mix run` or a fresh `iex -S mix`: another VM, nothing captured.

Check first: for the Elixir paths, `PhoenixDevToolbar.enabled?()` must be `true`. For MCP, a `ping` or a `list_pages` call that works is the check.
A tool or field named here but missing from your MCP tool list means the
client connected before a `phoenix_dev_toolbar` upgrade: ask the user to
reconnect it (`/mcp` in Claude Code).

## 2. Trigger the page

- Dead render: `curl -s -o /dev/null -H "Accept: text/html" http://localhost:4000/posts`.
  Without `Accept: text/html` the request is not recorded. Pages behind login
  need the user's session cookie (`-b "_my_app_key=..."`), or ask the user to
  load the page in their browser.
- A LiveView event (click, form submit) needs a real browser: a browser
  automation tool, or ask the user to do it.
- Screenshots without the bar: `config :phoenix_dev_toolbar, inject: false` keeps
  capturing. `enabled: false` does not: do not use it for that.

## 3. Read the baseline

```elixir
alias PhoenixDevToolbar.Report
page = Report.latest(path: "/posts")
Report.summary(page)
```

Check, in this order:

- `request.status`: a 302 to a login page measured the redirect, not the page.
- `dropped` and `trimmed`: above 0 means events were lost to the caps, so a
  missing query or N+1 proves nothing.
- `errors`, `n_plus_one`, `queries.count`, `queries.total_us`,
  `queries.slowest`, `callbacks.slowest`, `unattributed`: queries of a
  LiveView page no callback owns (`callbacks/2` lists them as `inferred: true`:
  `:handle_info` for queries of the LiveView process, such as PubSub reloads,
  `:async` for task queries, such as `assign_async` or `start_async`; their
  `duration_us` is nil, so sum or sort with a default).
  When the LiveView plugin runs with `trace_messages: true` (OTP 27+), each
  `handle_info` and `handle_async` is an entry of its own, `inferred: false`,
  with its duration, queries and `message` tag. If handle_info time matters and
  the entries are inferred, suggest that option to the user.
  `queries` counts leave out framework noise (`Phoenix.Ecto.CheckRepoStatus`,
  counted in `queries.noise`) and transaction control (`begin`, `commit`,
  `rollback`, counted in `queries.transactions`, with their own `failed`).
  `callbacks.heaviest` is the callback with the most
  queries plus its top callers, and `Report.query_groups(page, :caller, event: "save")`
  counts queries per caller. These items are compact (no SQL,
  params or assigns): use `queries/2` and `callbacks/2`, or `summary(page,
  verbose: true)` (`page_summary` with `verbose: true`), for the detail.

`latest/1` can pick up a page the user opened in another tab. When unsure, use
`Report.sessions(path: "/posts", limit: 5)` (over MCP, `list_pages` with
`path: "/posts"`; several testers on one server: filter by `label`, the actor each page
carries) and keep the session whose
`started_at` follows your trigger. For a before/after check, remember the sid
you measured, then use `Report.compare(sid, after_sid)`, or `Report.sessions(since: sid)` (it lists the request's own connected mount too; over MCP, `list_pages`
with `since`; a `list_pages` row also shows its connected mounts in `live_views`, and the request sid covers them in every page tool). Over MCP the loop is: `page_summary`, note the sid, edit,
reload, `compare_pages(before: sid)`; in Elixir, `Report.compare(before_sid,
after_sid)` returns the same deltas.

### One click, or a query budget

The `event` filter counts the callback alone. For everything the click caused:

1. Load the page in a browser, trigger the event once, wait a second. Keep
   the page open: the read asks its LiveView whether work is still in flight.
2. `page_interaction` with `event: "save"` (`Report.interaction(page, event: "save")`).
3. `usable: false`: do what `reason` says, then read again. "Not settled yet"
   means you read within `quiet_ms` (500) of the last activity.
4. Report `total` with its buckets: `callback` and `tasks` are certain,
   `follow_up` (renders, other callbacks) likely, `inferred` (`handle_info`,
   `handle_async`) a guess that can hold another tab's broadcast or a poll.
   `groups` says which caller runs what. With `trace_messages: true` a group
   names its `message`, and the `handle_async` of the click's tasks is in `tasks`.

For a test budget, run the test and compare: its count can differ because of
seed data, caches, inline jobs, the dead render, or async work it does not wait
for. `transactions` are counted apart: a test counting raw telemetry events sees
`begin` and `commit` too. The toolbar is not installed in the test env: count
there with a plain `:telemetry` handler.

### Locks, waits and deadlocks

1. Reproduce it in the running app, both sides when you can (two tabs, two users).
2. `lock_conflicts` (`Report.lock_conflicts()`): every captured page, worst first. Each
   finding has a sentence (`text`), `certain`, and its `sides`: page, callback,
   transaction and locks in order.
3. `page_transactions` (`Report.transactions(page, sort: :longest)`) for one page.
   Compare the locks by `order`, `mode`, `tables` and `row` (`id = 1`).

| Finding | What to do |
|---|---|
| `deadlock`, `opposite_order` | take the locks in one order everywhere (sort the ids first), and retry on a deadlock |
| `waited` | look at why the other transaction held the lock so long, often a `held_idle` |
| `held_idle` | move slow work (HTTP, mail, computing) out of the transaction |
| `lock_outside_transaction` | the lock is released at once: open a transaction around it and the work it protects |
| `lock_timeout` | expected with `NOWAIT`: check that the code handles it |
| `session_advisory` | prefer `pg_advisory_xact_lock`, released with the transaction |

`certain: false` is inferred from timing or order: say "likely". `UPDATE`, `DELETE` and
upserts lock rows too (`mode: write`, `explicit: false`). Not seen: background jobs and
other nodes, foreign key and unique index locks, triggers. So "no finding" is not "no
contention", and a missing blocker is probably one of those. Locks are read for Postgres
repos only. To check a fix, note a `sid` first, then pass it as `since`.

## 4. Change the code, trigger again, compare

Re-run steps 2 and 3 (code reloading applies the change on the next request)
and compare: `compare_pages(before: sid)` over MCP, `Report.compare(before_sid,
after_sid)` in Elixir (deltas, N+1 and errors fixed or new; mind its
`warning`). Report the delta: "/posts: 23 queries (21 ms) ->
3 queries (4 ms), N+1 on `comments` gone". Also check `recent_errors` (`Report.recent_errors(since: sid)`) after a change (a sid cursor means after that page started and never lists that page's own crashes): it shows crashes in `handle_info` or other tabs that the page does not.

## Going deeper

- `Report.n_plus_one(page)`: repeated SQL with its `origin` (the calling line),
  `ran_in` (the callbacks it repeated in: `view`, `callback`, `event`, `seq`,
  `count`) and `callers` (the distinct `caller` frames with counts). `caller`
  (also on each query) is the LiveView, controller or `on_mount` frame above
  the Repo call: for a check repeated by a shared helper, the callers say
  which pages trigger it, in one call.
  `origin` (also on queries, briefs, inferred callbacks and errors) is the first
  app stack frame, else the function a task was started with, else
  `task in View.callback` or `task in View`. `nil` usually means the repo lacks
  `stacktrace: true` in `config/dev.exs`, but a `start_async` query can still
  have a nil N+1 origin.
- `Report.callbacks(page)`: each LiveView callback with its duration and the
  `queries` and `query_us` it caused; find the expensive `mount` or
  `handle_event`.
- `Report.queries(page)`: every query with SQL, params, rows and timings, the
  `callback` and `event` it ran in (`:request` outside any LiveView callback),
  `caller`, and `noise` (`"check_repo_status"` or `"framework"` for queries
  the framework runs on every dev request; nil for the app's own) and
  `transaction` (`:begin`, `:commit`, `:rollback`, nil for a query).
- `Report.telemetry(page)`: the host's `:telemetry` spans and events when the
  opt-in Telemetry plugin is configured (`name:` substring and `kind:`
  filters), `[]` otherwise; `summary.telemetry.by_name` has the busiest names.
- `Report.errors(page)`: request exceptions, failed callbacks and renders,
  failed queries, spans that raised (`source: :telemetry`). A crash's call arguments (`stack_args`) are absent unless the
  developer enabled `stack_args: [agents: true]`: do not ask for them. The panel, including
  its standalone URL, shows them: do not open it to read them.

## Do not

- Do not dump `queries/2` or `callbacks/2` for a large page into your context:
  start from `summary/2` and filter (`Enum.filter/2`, `Enum.take/2`).
- Do not search for sessions older than about 10 minutes: they expire. Trigger
  the page again.
- Do not run EXPLAIN or touch processes from here: `Report` is read-only.
  Suggest the toolbar's Ecto tab (EXPLAIN button) to the user instead.

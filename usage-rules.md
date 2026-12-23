`phoenix_dev_toolbar` is a dev-only debug toolbar for Phoenix LiveView apps. It
records each page view (the request and its LiveView processes) with its Ecto
queries, LiveView callbacks, renders and errors, and shows them in a panel.

## Installation stays dev-only

- The dependency is declared `only: :dev`.
- The only integration point is `plug PhoenixDevToolbar.Plug` inside the
  endpoint's `if code_reloading? do` block. Never add a router macro, an
  `import`, a layout change or an `app.js` change for it: none is needed, and
  any of them breaks the production build.
- Configuration goes in `config/dev.exs` (`config :phoenix_dev_toolbar, ...`).
- For query origins, set `stacktrace: true` on the repo in `config/dev.exs`.
- To keep the bar out of screenshots, set `inject: false`: pages are still
  captured, and `Report`, MCP and `/__pdt/panel` work. Never use `enabled: false`
  for that: it removes them all.

## Reading what it captured

`PhoenixDevToolbar.Report` reads the captured data without a browser:

```elixir
alias PhoenixDevToolbar.Report

Report.latest(path: "/posts") |> Report.summary()
Report.latest(path: "/posts") |> Report.n_plus_one()
Report.sessions(path: ~r{^/posts}, limit: 5)
```

- It only works inside the running dev server's VM: IEx started with the
  server, a remote shell, or a tool that evaluates code in the running app (for
  example Tidewave's `project_eval`). `mix run` or a new `iex -S mix` starts
  another VM where nothing was captured.
- Use it to check claims about a page ("N+1 fixed", "fewer queries", "no
  errors") with numbers before and after a change.
- Start with `summary/2`: its slowest queries, callbacks and errors are compact
  (no SQL or assigns). Read `queries/2` or `callbacks/2`, or pass `verbose: true`,
  when you need the detail.
- Data expires after 10 minutes by default: trigger the page again rather than
  looking for old sessions.
- It is read-only. EXPLAIN and process actions are in the browser panel only.

## Reading it over MCP

When the project's MCP config has the `phoenix-dev-toolbar` server
(`http://localhost:4000/__pdt/mcp`), prefer its tools to evaluating code:

- Several checkouts, one dev server each: `list_pages` and `page_summary` return
  `project_root`, the directory the server runs from. Compare it with your working
  directory before trusting a number. If it is another checkout, call your own
  server with the `curl` recipe below and its port.
- `list_pages` (filter with `path`, `path_prefix` or `label`, the actor the app or a
  `?pdt_label=name` request tagged the page with, shown on each row; `since` takes a sid or
  ISO 8601 time: note the sid you measured, edit, reload, then list with
  `since` to get only pages that started after it; a request row lists its
  connected LiveViews in `live_views`: pass the request sid, the page tools
  cover them), then `page_summary` with
  the page's `sid` or its `path` (compact; `verbose: true` for full items).
  Without either, tools read the newest page.
- Where do a click's queries go: `page_summary` (`callbacks.heaviest` names the
  callback with the most queries and its callers), then `page_queries` with
  `group_by: "caller"` and its `event`, then `verbose: true` rows of one caller.
- How many queries does one click cause (a query budget, a slow button):
  trigger it alone in a browser, wait a second with the page open, then
  `page_interaction` with its
  `event`. `page_callbacks` and the `event` filter see the callback only; this
  adds the tasks it started, the renders, and `handle_info` and `handle_async`.
  `callback` and `tasks` are certain, `follow_up` likely, `inferred` a guess
  (another tab's broadcast or a poll can be in it). With message tracing (below)
  its groups name the `message`, and the `handle_async` of the click's own tasks
  move to `tasks`. Never pin a count while
  `usable` is false: `reason` says what to do ("Not settled yet" means you read
  too soon). A test can count differently: seed data, caches, inline jobs, the
  dead render, async work the test does not wait for.
- A deadlock, a lock timeout, a page that waits or blocks others: `lock_conflicts`
  first (every captured page: the other side is usually another tab or user), then
  `page_transactions` for one page (`sort: "longest"` or `"idle"`): its locks in the
  order they were taken, `held_us`, and `idle_us` (locks held while no SQL ran). Quote
  `certain: false` findings as likely, never as facts. No finding does not mean no
  contention: background jobs, other nodes, foreign key locks and triggers are not
  seen, and locks are read for Postgres repos only.
- To check a change: `page_summary`, note its `sid`, edit, reload the page,
  then `compare_pages` with `before: sid` (the newest capture of the same path
  after it, or pass `after` or `path`): deltas, N+1 and errors fixed or new
  (`before.panel_url` and `after.panel_url` link both pages).
- `page_report` returns a page as Markdown (tables, SQL in fenced blocks): use it
  to paste a finding into a bug report or answer.
- `page_assigns_shape` weighs the assigns of the page's LiveView (type, length,
  words, `stream?`, no values): look for big lists that should be streams. It
  reads the LiveView live, so the page must be open in a browser. Read
  `live_view_sid`, `note` and `warning` in the result: they say which LiveView
  was read when it is not the one you asked for (older capture, live navigation).
- The `audit_page` prompt (argument `path`) runs the whole audit of one page:
  summary, N+1, slowest queries, errors, assigns shape, then a report.
- `recent_errors` after a change: crashes in `handle_info` or in other tabs that
  the page lookups miss (`since` takes the sid you measured: errors after that page started, never that page's own; or a time; `limit`).
- `page_queries`, `page_callbacks` (`sort: "slowest"`, `limit`, filters `callback`, `event`; `page_queries` also `span`, `seq_from`, `seq_to`, compact rows unless `verbose: true`, and `group_by` `caller`, `origin`, `callback` (keys like `DemoWeb.PageLive handle_event "save"`) or `sql`: counts per group instead of rows),
  `page_n_plus_one`, `page_errors` for the details. `page_telemetry` lists the
  host's own `:telemetry` spans and events (HTTP calls, mailers, custom spans)
  when the opt-in Telemetry plugin is configured: `name` and `kind` filters. Queries carry `callback`,
  `event`, `origin` (the Repo call site), `caller` (the LiveView, controller
  or `on_mount` frame above it), `noise` (framework queries such as
  `Phoenix.Ecto.CheckRepoStatus`, left out of `page_summary` counts) and
  `transaction` (`begin`, `commit`, `rollback`: rows you can read in order, left
  out of counts and N+1, counted in `queries.transactions`, whose `failed` is above 0
  when a `commit` was lost). N+1
  groups carry `ran_in` (the callbacks) and `callers` (frames with counts).
  Inferred `handle_info` callbacks have `duration_us: null`: sum with a default.
  With `{PhoenixDevToolbar.Plugins.LiveView, trace_messages: true}` in the
  `plugins` config (OTP 27+, opt-in, restart to apply), each `handle_info` and
  `handle_async` has its own row with `duration_us` and `message` (`:tick`,
  `{:saved, ...}`, a broadcast's event: a tag, never the content). The time
  leaves out the render that follows. Busy pages lose some (at most 50 a second per
  LiveView): `callbacks.messages_trimmed` in `page_summary`, and `page_interaction`
  is not `usable` when it lost one of the click's own.
- Results are capped (60_000 bytes by default). A `truncated` result has
  `next_offset` and a `hint`: page with `offset: next_offset`, pass `max_bytes`
  (`0` = no cap, for a file), or narrow (filters, `group_by`, lower `limit`, no
  `verbose`). When `limit` ends a result (no `truncated`), more rows remain
  while `offset + returned < total`. `list_pages` takes `view` (newest page of
  a view: `limit: 1`); `owner` needs `verbose: true`.
- No MCP client (a subagent)? The endpoint is plain JSON-RPC: load the page with
  `curl -s -o /dev/null -H 'Accept: text/html' URL` (dead render only), then
  `curl -s -X POST -H 'content-type: application/json' -d '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"page_summary","arguments":{"path":"/posts"}}}' http://localhost:4000/__pdt/mcp | jq -r '.result.content[0].text // .error.message'`.
  Use the port of the server that runs your checkout. Brief subagents with this
  recipe; `page_queries` takes `group_by: "caller"`.
- Tools or fields missing from your tool list after a `phoenix_dev_toolbar`
  upgrade: the client connected before it. Ask the user to reconnect
  (`/mcp` in Claude Code).
- A "No page captured" error means the page was not loaded in the last 10
  minutes, or not as an HTML document: load it again, then retry.
- Results carry `panel_url`: give it to the user to see the page in the panel.
- When a call fails: connection refused means the server is not running, the port
  is wrong (a server bound to a LAN address does not answer on localhost: use
  that address), or the client gave up before the server was up (reconnect it,
  or use `curl`); 403 "MCP is limited to this machine" names the refused
  address, which the user can allow with `mcp: [clients: [...]]`; 403 "MCP
  refused a proxied request" needs `mcp: [clients: :any]`; 403 "Host not
  allowed" means the host must be added to `allowed_hosts:`; a 404 HTML page
  means the plug's `:path` is not `/__pdt` or the toolbar is disabled; 404 "MCP
  is off" means `mcp: false`.
- "No captured page at <path>": `path` is an exact match on the path the page
  started at (a live patch keeps its LiveView's mount path); call `list_pages`.

## Reading it in a browser

When you drive a browser instead of evaluating code in the app:

- Load the page, then open `/__pdt/panel?path=/posts` (the newest `/posts`
  page), `/__pdt/panel` (the newest page) or `/__pdt/panel?sid=<sid>`. `/__pdt`
  is the plug's default `:path`.
- Read the `data-pdt-*` attributes, not the formatted text: for example
  `[data-pdt-row="query"]` rows carry `data-pdt-duration-us`, `data-pdt-source`
  and `data-pdt-n-plus-one`; `#pdt-panel[data-pdt-root]` is the page's sid.
  To count queries as the toolbar does, skip framework and transaction rows:
  `[data-pdt-row="query"]:not([data-pdt-noise]):not([data-pdt-transaction])`.
  Every tab is in the DOM, hidden ones too. The full list is in the plug docs
  (`PhoenixDevToolbar.Plug`, "Standalone panel").
- `?path=` and the newest page answer this machine only (`#pdt-empty` with
  `data-pdt-lookup="gated"` otherwise); `?sid=` works from anywhere the panel
  does. The `#pdt-empty` text says why there is no page.
- Reload the panel after triggering the page again: it shows the page it found
  when it loaded.

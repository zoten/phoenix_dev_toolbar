# Telemetry plugin plan

The toolbar already ties every event fired in a tracked process (or a `$callers`
child) to its page and LiveView callback span (ADR 02). Today only the built-in
plugins use that, for a fixed list of events. This batch adds an opt-in
`PhoenixDevToolbar.Plugins.Telemetry` that records any `:telemetry` event or span
the host names: its own spans, Req/Finch, Swoosh, Oban inserts, Ash actions. It
answers "what did this click do" on one timeline, and gives the same answer to
agents through the Report API and MCP.

`:telemetry` has no wildcard attach, so the hard part is knowing which names to
attach. Three sources feed the list (config, the host's `Telemetry.Metrics`
module, handlers already attached), plus an OTP 27 discovery mode that traces
which events tracked processes actually emit.

One task per commit, tests first, ADRs edited in place, one CHANGELOG line each.
Combined reviewer for T2 (runs in host processes) and T5 (tracing).

## Decisions

- **Opt-in, not in `:defaults`**: `plugins: [:defaults, {PhoenixDevToolbar.Plugins.Telemetry, opts}]`.
- **New ADR 18** "Telemetry Plugin" (area: plugins). ADR 05 gets a short
  paragraph on the collector yielding shared names; ADR 02 a line that the
  plugin follows its attribution rules unchanged.
- **Options** (validated in `init/1`, never raising at boot, ADR 05 rules):

  | Option | Default | Meaning |
  |---|---|---|
  | `events:` | `[]` | exact event names |
  | `prefixes:` | `[]` | match names found by the sources below, e.g. `[:my_app]` |
  | `metrics:` | `nil` | a host module with `metrics/0` (`Telemetry.Metrics`) |
  | `attached:` | `true` | also scan `:telemetry.list_handlers([])` at attach |
  | `exclude:` | `[]` | names or prefixes never attached |
  | `metadata:` | `[]` | per prefix allowlist of metadata keys, `[{[:my_app], [:user_id, :plan]}]` |
  | `max_events:` | `200` | cap on attached names |

- **Never collected twice**: the plugin declares every name it resolves, and
  `Collector.attach/1`, when it groups names into handlers, drops the Telemetry
  plugin from any event another plugin also collects (Ecto queries, LiveView
  and router events). Order independent, no public behaviour change. The tab
  can still show those events on its timeline by reading them from the store.
- **Never attached**: the built-in deny prefixes `[:phoenix]`, `[:vm]`,
  `[:telemetry_poller]`, `[:phoenix_dev_toolbar]`.
- **Spans**: resolution maps any span edge to its `:stop` and `:exception` and
  never attaches `:start` (half the handler calls). `:stop`
  and `:exception` are recorded with `duration` and `started_at = at - duration`.
  Nesting is rebuilt in the panel by time containment per pid, not in the
  handler. Plain `execute` events are points.
- **Event shape**: `Event.new(:telemetry, kind, data, duration: ...)` with
  `kind` in `:span | :exception | :point`, `data`: `name` (the list, atoms
  already exist), `pid`, `measurements` (numbers only, at most 8 keys),
  `metadata` (see Risks), `started_at`. Per plugin store cap from ADR 03 applies.

## Tasks

### T1: name resolution (new `lib/phoenix_dev_toolbar/telemetry_names.ex`)

- Pure module `PhoenixDevToolbar.TelemetryNames` (`@moduledoc false`):
  `resolve(opts, sources)` returns `{names, dropped}`, where
  `sources` is the list of candidate names (metrics module, attached handlers,
  discovery pins). Applies prefixes, `exclude:`, deny prefixes, uniq,
  and `max_events:` (the caller logs the dropped count once).
- `metrics:` read with `try` around `mod.metrics/0`; each metric's `event_name`
  read with `Map.get/2` on the struct (no `Telemetry.Metrics` dependency).
  A `:last_value` on `[:vm, ...]` is filtered by the deny list anyway.
- Tests first: `test/phoenix_dev_toolbar/telemetry_names_test.exs` (prefix
  matching, deny, exclude, cap, a `metrics/0` that raises, a metric
  without `event_name`).

### T2: collection (plugin `collect/3`, combined review)

- The collector yield: in `Collector.attach/1`'s grouping step, an event with
  other plugins drops `Plugins.Telemetry` from its list. Test in
  `collector_test.exs`.

- `telemetry_events/1` returns the resolved names; `collect/3` builds the event.
- Metadata: if an allowlist matches the name, only those keys; else every key
  except the deny keys (`:conn`, `:socket`, `:telemetry_span_context`,
  `:repo`, `:query`, `:params`, `:stacktrace`), at most 12 keys, each value
  through `Truncate.preview/2` capped at 256 bytes (about 4 KB per event at
  most), sensitive keys shown as `"[REDACTED]"`. The host's map is walked
  entry by entry (never copied whole), the longest matching allowlist prefix
  wins, measurements drop `duration` and the time stamps.
  Values are redacted with the existing `redact:` setting.
- `:exception` keeps `Truncate.banner/2` and `Truncate.stacktrace/2` of `kind`,
  `reason`, `stacktrace`.
- Tests: `test/phoenix_dev_toolbar/plugins/telemetry_test.exs`: a span inside a
  tracked process is recorded once with its span id; a `Task.async` child is
  attributed as `:caller`; an untracked process records nothing; a huge
  metadata value is truncated; a `:start` is never attached;
  an ecto query name in `events:` is not recorded twice. Read through the
  public `Store` API, unique handler ids, detach in `on_exit/1`.

### T3: refresh and panel tab

- T3a, `Collector.refresh/1`: re-runs one plugin's `init/1` with its stored
  options. Handlers carry a nil config; the event to plugins map lives in
  persistent_term (read only once a process is tracked), so a refresh swaps
  the map, attaches the gained events and detaches the dropped ones, never
  touching a kept handler (no window where a mount is missed). `attach/1`,
  `refresh/1` and `detach/0` share one `:global.trans/3` lock; the panel's
  Rescan runs it in an unlinked process (`refresh_detached/2`). A quarantined
  plugin stays quarantined; `attach/1` re-arms the after-boot refresh.
  The plug calls `Plugins.Telemetry.after_boot/0` on tracked requests: once
  per boot it spawns a bare process (no `$callers`) that refreshes.
- T3b, `lib/phoenix_dev_toolbar/panels/telemetry.ex`: a flat stream, oldest
  first, each row: dotted name, duration, kind, numeric measurements, the
  error banner, metadata and stacktrace in `<details>`. A name filter
  (substring, refetched from `PageData` up to the delivered seq), the count
  of attached names (title lists them) and a Rescan button
  (`start_async`, `Collector.refresh/1`).
- Badges: `N telemetry` (info) and `N span errors` (error).
- `data-pdt-row="telemetry"` with `data-pdt-kind`, `data-pdt-name`,
  `data-pdt-error` (ADR 14).
- Deferred: grouping by LiveView callback and nesting by time (a timeline
  needs the LiveView plugin's callback events next to ours).

### T4: Report and MCP (ADR 13, 15)

- `Report.telemetry(target, opts)`: name (dotted), kind, duration_us, span,
  measurements, metadata, error, stacktrace; `children:`, `name:` (substring)
  and `kind:` filters. `summary/2` gets `telemetry` (`count`, `errors`,
  `by_name`: top 5 names by time, always present, zero without the plugin);
  a span that raised is an error with `source: :telemetry`.
- MCP `page_telemetry`: `sid`/`path`, `name`, `kind`, `sort`, `limit`,
  `offset`, through the existing cap (ADR 15). `Report.markdown/2` gets a
  Telemetry table when there are events. `usage-rules.md`, the report skill,
  the agent guide and the README list the tool.
- Tests: `report_test.exs`, `mcp/tools_test.exs`, `mcp/protocol_test.exs`.

### T5: discovery mode (OTP 27+, `lib/phoenix_dev_toolbar/telemetry_discovery.ex`, combined review)

- A toolbar child (idle until asked, like `Tracer`, ADR 11). The tab's
  "Discover events" traces the page's LiveView (`@page.owner`, so the tab is
  an internal panel and gets the actions context) with `set_on_spawn`, calls
  to `:telemetry.execute/3` with a local pattern (`:telemetry.span/3` is
  caught), the `arity` flag and a match spec returning only the event name:
  measurements and metadata never reach the tracer.
- Distinct names with counts, at most 500 names or 50 000 calls; stops after
  30 s, on Stop, when the traced process exits or the panel goes away; every
  stop destroys the session, and so does the server's own exit. One discovery
  on the node at a time; `actions:` and the protected set apply (ADR 10). The
  tab polls its status once a second while it runs.
- Result: names other tabs cover (deny prefixes, or collected by another
  plugin) are counted apart, not listed. Each name has an Attach button (a
  span's `:start` counts as attached with its span), plus Attach all and the
  `events:` config line to keep them. Attached names are pins in
  persistent_term (at most 200), added to `events:` by the plugin's `init/1`,
  applied with `Collector.refresh/1`; a restart forgets them.
- On OTP 26 the button is replaced by a note.
- Tests: `telemetry_discovery_test.exs` and the panel discovery test, tagged
  `:trace_sessions` (skipped below OTP 27).

### T6: harness, docs, media

- `dev.exs`: the Events page's checkout runs `:telemetry.span([:demo,
  :checkout], ...)` around a `Task.async` that emits `[:demo, :pricing,
  :quote]`, and fires `[:demo, :cart, :add]`, left out of the harness config
  (`events:` lists the other two) so discovery has a name to attach.
- ADR 18 written, ADR README row, next free number 19; ADR 05, 02 notes; roadmap
  line; CHANGELOG lines; guide section in `guides/writing-a-plugin.md` pointing
  to it as "before writing a plugin, try the Telemetry plugin".
- Screenshot `media/telemetry-tab.png` (1440x900, bottom dock), linked in README.

## Risks

- **Hot path cost**: handlers on the new names run in every emitting process.
  Untracked processes pay the ADR 02 early exit (two `Process.get/1` plus caller
  lookups); no extra work before attribution. High frequency events (Finch
  `:recv`, Broadway) cost one store insert each when tracked: bounded by the
  per plugin cap, and `max_events:` bounds the handler count. Add the plugin to
  the pending hot path benchmark (`bench/`).
- **Never raise**: the plugin's `collect/3` runs inside the collector's
  `try`/`catch`; metadata access uses `Map.get/2` on maps only (metadata may be
  any term from a misbehaving library: guard `is_map/1`).
- **Memory bounds**: metadata capped per key and per event, measurements numbers
  only, store per plugin cap, discovery 500 names and 30 s, pins bounded by
  `max_events:`. Event names are atoms the emitter already created: never build
  atoms from `prefixes:` strings (config is terms, not strings).
- **Production footprint**: nothing new outside `enabled?/0`; the plugin is a
  config entry, discovery a child started only when enabled. The `metrics:`
  module is host code called at attach in dev only, wrapped in `try`.
- **Host conflicts**: discovery uses a trace session, never the global tracer
  (`dbg`, `recon` keep working). Tracing copies nothing but the event name.
  No new JS beyond the panel's own; no host CSS.
- **Boot timing**: `attach/1` runs before the host application starts, so
  `attached: true` misses handlers the host attaches in its own `start/2`
  (reporters, library loggers). Documented in the moduledoc; a one-shot
  re-resolve after boot or a Rescan button is an open question. The host's
  `metrics/0` runs in its own process with a 1 s timeout.
- **Rescan cost**: each refresh does a few `persistent_term.put/2` (a global
  scan each). Guarded per panel, not across tabs: acceptable in dev, ADR 18
  Open limits.
- **Quarantine**: the yield is static: when the plugin that owns a shared
  event is quarantined, the event is not recorded by the Telemetry plugin
  either. ADR 18 Open limits.
- **Attribution limits**: work handed to another process without `$callers`
  (a `GenServer.call` into a cache, an Oban job running later, PubSub
  subscribers) is not shown. The tab's empty and help text says so, ADR 18
  lists it under Open limits.
- **Duplicates**: the collector yields shared names to the other plugin (T2); the deny
  prefixes cover the endpoint events the Request plugin measures by its plug.
- **Public API and docs**: new public plugin module with `@moduledoc`, options
  table, example config; `Report.telemetry/2` with `@doc`/`@spec`; MCP tool
  description and hints. CHANGELOG lines.
- **Tests and CI**: `:otp27` tag for discovery; run `agent-tools/ci-min.sh`
  (OTP 26 row) before pushing T5 and T2.

- **Discovery limits (ADR 18 Open limits, from the T5 review)**:
  - A flood (thousands of events a second from the LiveView and what it
    spawns) queues trace messages until the 50 000 call cap or the 30 s TTL;
    meanwhile status and Stop time out after 1 s and the tab looks idle until
    the cap stops the run.
  - The owner is the panel: after a live navigation the traced LiveView
    exits (`:exited`) and the old page's names stay listed.
  - Pins count against `max_events:` with the explicit `events:`, before
    prefix matches; a pin that `max_events:` or `exclude:` drops shows "not
    attached".

## Open questions

- Should spans also show inside the LiveView tab's callback rows (a count per
  callback), or stay in their own tab only? Start with their own tab.
- Boot timing: re-resolve names once after the host boots (first tracked
  request, in the background), a Rescan button in the tab (T3), or both.
- `:telemetry_registry` (`telemetry_event` attributes) as a fourth source:
  few libraries declare them; deferred.

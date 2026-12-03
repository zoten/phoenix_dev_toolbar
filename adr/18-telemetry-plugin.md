# ADR 18: Telemetry Plugin

**Status:** Implemented (2026-12-03)  
**Area:** plugins  
**Related:** [ADR 02](./02-telemetry-collection-and-correlation.md) (attribution and the hot path rule), [ADR 03](./03-event-storage.md) (caps), [ADR 05](./05-plugin-behaviour.md) (plugin behaviour, collector), [ADR 10](./10-process-addressing-and-actions.md) (actions policy for discovery), [ADR 11](./11-system-tab.md) (trace sessions), [ADR 13](./13-report-read-api.md) and [ADR 15](./15-mcp-endpoint.md) (read API, MCP)

## Context

The built-in plugins cover Ecto, requests and LiveView. A page also runs the
host's own spans, HTTP clients, mailers and job inserts, all of which emit
`:telemetry` events the toolbar ignores. Writing a plugin per library is a lot
to ask, and most of what a developer wants is "what fired while I clicked,
how long it took, did it fail".

`:telemetry` has no wildcard attach: a handler names every event. The names a
host emits are not listed anywhere complete.

## Decision

**Opt-in plugin.** `PhoenixDevToolbar.Plugins.Telemetry` is not part of
`:defaults`:

    plugins: [:defaults, {PhoenixDevToolbar.Plugins.Telemetry, prefixes: [[:my_app]], metrics: MyAppWeb.Telemetry}]

| Option | Default | Meaning |
|---|---|---|
| `events:` | `[]` | exact event names |
| `prefixes:` | `[]` | prefixes matched against the names found (below) |
| `metrics:` | `nil` | a module with `metrics/0` (`Telemetry.Metrics`), its event names are candidates |
| `attached:` | `true` | the names other handlers are attached to are candidates |
| `exclude:` | `[]` | names or prefixes never attached |
| `metadata:` | `[]` | per prefix allowlist of metadata keys, the longest matching prefix wins |
| `max_events:` | `200` | most names attached, a span counting once |

`init/1` validates them (unknown keys, empty names or prefixes and non-atom
names are errors, ADR 05: logged, never raised at boot; `max_events: nil` is
the default). An `events:` entry ending in `:start` logs a warning: it is
attached as a span, so a plain event with that name is not recorded.

**Name resolution** (`TelemetryNames.resolve/2`, at attach and refresh only,
never in a handler):

- `events:` first, in order (discovery pins appended), then candidates from
  `metrics:` and `attached:` that match `prefixes:`.
- Prefix matches never take `[:phoenix]`, `[:vm]`, `[:telemetry_poller]`;
  `[:phoenix_dev_toolbar]` is never attached, even listed.
- A span edge (`:start`, `:stop`, `:exception`) resolves to its `:stop` and
  `:exception`: `:start` is never attached, the span is recorded once.
- The host's `metrics/0` runs in its own process with a 1 s timeout.
- Names past `max_events:` are dropped with a warning.

**Refresh.** Names are resolved when the toolbar attaches, then again once per
boot on the first tracked request (`after_boot/0` from the Plug, in a bare
process: the host application has started by then and attached its own
handlers), and on the tab's Rescan button. `Collector.refresh/1` re-runs one
plugin's `init/1` and reroutes: it attaches new names and detaches dropped
ones, kept handlers are never touched, so no event is lost while it runs.
Attach, refresh and detach share one lock. A failed `init/1` keeps the
previous names.

**Never collected twice.** When another plugin collects a name too, the
collector drops the Telemetry plugin from that name (ADR 05): Ecto queries and
LiveView events stay in their tabs.

**Collection** follows ADR 02 unchanged: the page's processes and their
`$callers` children, stamped with the callback span. The event:

- `Event.new(:telemetry, kind, data, duration:)`, `kind` in `:span` (a
  `:stop`), `:exception`, `:point` (any other name).
- `data`: `name` (the atom list), `pid`, `measurements` (numbers only, at
  most 8, minus `duration`, `monotonic_time`, `system_time`), `metadata` (the
  allowlist's keys, or the first 12 minus heavy ones such as `:conn` and
  `:socket`, each value previewed to 256 bytes, sensitive keys redacted).
- An exception adds `error` (bounded banner) and `stacktrace`.

Badges: "N telemetry" (info), "N span errors" (error).

**The tab** lists the events oldest first under an "Events" heading (a
stream, 500 rows in the DOM), with a name filter (its own empty state and a
Clear filter button) and Rescan ("Rescanned" shows after the button only).
The attached count leaves out names another plugin records ("M shown in
other tabs") and opens to list the names (first 50).

**Discovery (OTP 27+).** "Discover events" traces the page's LiveView
(`@page.owner`) and what it spawns (`set_on_spawn`) with a trace session of
its own (`TelemetryDiscovery`, never the global tracer, ADR 11):

- Calls to `:telemetry.execute/3` with a local pattern (`span/3` is caught),
  the `arity` flag and a match spec returning the event name only:
  measurements and metadata never leave the host process.
- One discovery on the node; it stops after 30 s, 500 names or 50 000 calls,
  on Stop, when the traced process exits or the panel goes away. Every stop
  destroys the session. Names that are not lists of atoms are not listed.
- The actions policy and the protected set apply (ADR 10): the tab is an
  internal panel and gets the actions context.
- Names other tabs cover (deny prefixes, collected by another plugin) are
  set apart in a collapsed list. A span's edges are one row (calls, errors).
  A row's single button toggles Attach and Detach, so focus stays on it; a
  name attached by configuration has none. Attach all attaches the rest; the
  config block (closed) prints only the names configuration does not attach,
  spans as their `:stop`. Clear drops the list.
- Attached names are pins in persistent_term (at most 200), merged into
  `events:` by `init/1` and applied with a refresh; Detach or a restart drops
  them (a name configuration also covers stays attached). A pin that
  `max_events:` or `exclude:` drops says "not attached: max_events or
  exclude".
- On OTP 26 a note replaces the button.

**Read API and MCP.** `Report.telemetry/2` (`name:`, `kind:`, `children:`),
`summary.telemetry` (count, errors, top names by time), span exceptions in
`errors` with source `:telemetry` (ADR 13); MCP tool `page_telemetry` (ADR 15).

**Row attributes** (ADR 14): telemetry rows carry `data-pdt-kind`,
`data-pdt-name` (dotted) and `data-pdt-error`; discovered rows
(`data-pdt-row="discovered"`, no sid or seq, one per span) carry
`data-pdt-name` (a span's dotted base), `data-pdt-span`, `data-pdt-count`,
`data-pdt-errors`, `data-pdt-pinned` and `data-pdt-held`.

## Consequences

- Any library with telemetry shows up without a plugin: a plugin is for a
  dedicated tab or summary.
- Handlers on the new names run in every emitting process; untracked ones pay
  the ADR 02 early exit. `max_events:` bounds the handler count, the ADR 03
  per plugin cap the stored events.
- `attached: true` depends on boot order, hence the refresh on the first
  request and Rescan.

## Open limits

- Attribution follows `$callers` only: work handed to another process (a
  `GenServer.call`, a job running later, PubSub subscribers) is not shown.
- The yield is static: when the plugin that owns a shared name is
  quarantined, that name is recorded by neither.
- Each refresh does a few `persistent_term.put/2` (a global scan each).
- Discovery under a flood (thousands of events a second) queues trace
  messages until the call cap or the TTL; meanwhile status and Stop time out
  after 1 s and the tab looks idle.
- After a live navigation the traced LiveView exits and the old page's
  discovered names stay listed.
- Pins count against `max_events:` with `events:`, before prefix matches.
- Spans are a flat list: nesting by time and grouping by callback are
  deferred. `:telemetry_registry` declarations are not a source.

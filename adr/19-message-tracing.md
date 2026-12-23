# ADR 19: Message Tracing

**Status:** Implemented (2026-12-23)  
**Area:** plugins  
**Related:** [ADR 02](./02-telemetry-collection-and-correlation.md) (attribution, the pids of async tasks), [ADR 03](./03-event-storage.md) (the caps), [ADR 07](./07-live-view-panel.md) (the plugin that takes the option), [ADR 11](./11-system-tab.md) (the other trace session)

## Context

LiveView emits no telemetry for `handle_info/2` and `handle_async/3`. Their time
is invisible, their queries share the span of the gap between two callbacks, and
consecutive messages merge. A page that lives on broadcasts and tasks spends most
of its work there.

`attach_hook/4` is not the answer: it needs host code outside the plug's block
([ADR 01](./01-zero-prod-footprint-and-installation.md)), and it has no "after"
side to measure with.

## Decision

`{PhoenixDevToolbar.Plugins.LiveView, trace_messages: true}` (default `false`; a
non boolean is `false`, with one boot warning) has
`PhoenixDevToolbar.MessageTracer`, a child of the toolbar's supervisor, time each
message with an OTP 27 trace session of its own (never the global tracer). With
the option off there is no session, and a mount sends the tracer nothing. The
collector turns it on and off with the attached plugins (`attach/1`,
`refresh/1`, `detach/0`).

**Functions** (private to LiveView, checked on 1.1.0 to 1.2.18, traced as local
calls):

- `Phoenix.LiveView.Channel.view_handle_info/2`
- `Phoenix.LiveView.Async.handle_async/6`

Both modules are loaded before the patterns are set.

**Match specs** copy a tag and nothing else, so a trace message stays under 50
words whatever the message and the assigns weigh (a large `event` binary is shared, not
copied, and let go when the tracer hibernates). Never the arguments, never
`return_trace`: both carry the socket.

| Message | Tag | Shown as |
|---|---|---|
| atom | the atom | `:tick` |
| tuple starting with an atom | that atom | `{:saved, ...}` |
| map whose `event` is a binary (a broadcast) | the binary, cut to 128 bytes on receipt | `"new_post"` |
| anything else | none | `other` |

A struct's `event` field can hold any term, hence the `is_binary` guard. For
`handle_async` the spec copies the component module, the kind, the ref and the
key (an atom, a tuple's first atom, or the first atom of a list, as
`assign_async` passes).

**Processes.** `Tracker.adopt/2` casts the pid and sid of every tracked LiveView,
nested ones included, with its module, the toolbar's own never, after reading one
`:persistent_term` that is set only while a session is up or paused. At most 20 are traced:
the oldest leaves. Each is monitored.

**Events.** A call and its `return_to` make one event, under the reserved plugin
id `:live_view_message`, `kind: :message`. `at` is its end, `duration` its time,
`span` is nil. Data: `view`, `nested?`, `callback` (`:handle_info` or `:handle_async`), `message`,
`pid`, `component`, `async_ref`, `async_kind`, `crashed?`, `skipped` (this
process's messages not recorded since its last event). The `handle_event` that
started a task stores its ref in `async_refs`
([ADR 02](./02-telemetry-collection-and-correlation.md)).

**Crashes.** `return_to` is also sent when an exception unwinds past a traced
function: it then names `:gen_server`, which catches what a LiveView raises, and
the message is `crashed?`. A killed process sends nothing: on its `:DOWN` the
tracer asks for `:trace.delivered/2`, and what is still open once the answer is
in is `crashed?` too.

**Readers.** `Report` and the MCP tools, the LiveView tab and the profiler show
each message with the queries it ran: the join and its rules are in
[ADR 13](./13-report-read-api.md), the tab in
[ADR 07](./07-live-view-panel.md), the row attributes in
[ADR 14](./14-standalone-panel-and-row-attributes.md). The N+1 detector still
counts per callback span ([ADR 08](./08-query-diagnostics.md)).

**Bounds.**

- 50 events a second per process and 100 per page (sid), over windows of one second that
  start at a message; the rest is counted in `skipped`, as is an event the Store refused.
  They are stored outside the session's 200 events a second
  (`Store.insert_unmetered/2`), so they never cost a page its queries.
- Message events have their own 500 cap per session. Those trimmed past a cap
  count for the plugin, not in the session's `trimmed`, which says queries or
  callbacks may be missing ([ADR 03](./03-event-storage.md)).
- The tracer's mailbox, off heap, is read every 500 trace messages: past 10 000
  (about 5 000 handled messages, one large broadcast over many tabs) the session is
  destroyed, the mailbox drained and one line logged. Tracing resumes after 30 s, on the
  same LiveViews and those mounted meanwhile; the third flood ends it until the server
  restarts. The check runs in the tracer: a suspended tracer is not protected.

**Fallback.** On OTP 26, when a pattern matches no function (a LiveView that
renamed it) or when the session cannot be set up, one line is logged, there is no
session and everything else works as without the option. A test fails on every CI
row when either function is gone.

**Restarts.** The session belongs to the tracer: its exit, killed included,
destroys it. A restarted tracer is off until the plugins attach again (in
practice the next boot), so no mount sends it anything.

## Consequences

Measured on OTP 29 (erts 17.1), Elixir 1.20.4, LiveView 1.2.13, x86-64 with 24
schedulers, time from `send` until the LiveView has handled the message, a
`handle_info` that does nothing, median of 21 runs of 2000 messages, three times:

| | off | on |
|---|---|---|
| one at a time, empty assigns | 1.4 µs | 2.8 to 3.0 µs |
| one at a time, 100 000 items in the assigns | 1.3 to 1.6 µs | 2.8 to 3.3 µs |
| a burst, per message, empty assigns | 0.3 to 0.6 µs | 1.5 to 2.0 µs |
| a burst, per message, 100 000 items | 0.3 to 0.4 µs | 1.4 to 1.6 µs |

So about 1.5 µs more per message, whatever the size of the assigns. Untraced
processes pay nothing.

The message events share the session's 2000 events with everything else, at most 500
of them. A busy page keeps few seconds of messages: at 50 a second, 500 are 10 s. The
queries of a trimmed message read as inferred again, `summary.callbacks.messages_trimmed`
counts them, and an event whose own `handle_async` was lost is not `usable`
([ADR 13](./13-report-read-api.md)).

## Open limits

- A message handled before the tracer took the process in (right after its mount
  started, such as one a `mount` sends to itself) may be missed, and so are those
  of LiveViews mounted while the option was off or before a tracer restart.
- Only what reaches `handle_info/2` or an async result: LiveView's own messages
  (`send_update`, uploads, `live_patch`) are not messages here.
- A `handle_async` whose task was replaced or cancelled is recorded, though no
  callback runs.
- `skipped` shows on the process's next recorded message: a burst that ends the
  traffic is never told.
- Past 20 LiveViews the oldest is no longer traced, which on a page with many nested
  ones is their parent.
- Reloading LiveView's own modules in a running server drops the patterns until the
  plugins attach again.
- A crash in a message shows on its entry and row, not in the errors lists or the
  error badge.

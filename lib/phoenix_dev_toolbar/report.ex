defmodule PhoenixDevToolbar.Report do
  @moduledoc """
  Reads what the toolbar captured, without a browser: from IEx, a remote shell,
  or an agent that evaluates code in the running app (such as Tidewave's
  `project_eval`). See [ADR 13](https://github.com/zoten/phoenix_dev_toolbar/blob/main/adr/13-report-read-api.md).

      alias PhoenixDevToolbar.Report

      Report.latest(path: "/posts") |> Report.summary()
      #=> %{queries: %{count: 23, failed: 0, total_us: 4180, slowest: [...]},
      #     n_plus_one: [%{sql: "SELECT ... WHERE post_id = ?", count: 20, ...}], ...}

  ## Sessions and targets

  A session is one page view: a dead render request (`kind: :request`) or a
  LiveView process (`kind: :live_view`). `sessions/1` lists them newest first,
  `latest/1` returns the newest that matches.

  The reading functions take a *target*: a sid, a session from `sessions/1`, or
  a list of sids. A request's target includes the LiveView sessions that joined
  from it (its connected mount), so the dead render and the connected mount read
  as one page; pass `children: false` to read the request alone. A LiveView
  reached by live navigation is a session of its own.

  ## What you get

  Plain maps with atom keys, described by the types below. Durations are in
  microseconds, `at` is a `DateTime`. Values are already truncated and redacted
  when captured: you read what the panel shows. New keys may be added; renaming
  or removing one is a breaking change noted in the CHANGELOG.

  ## Limits

  Only what the Store still holds is readable: events are capped per session
  and expire after the TTL (10 minutes by default, `limits:` in the config). A
  session whose events were dropped or trimmed says so (`dropped`, `trimmed`).
  While the toolbar is disabled every function returns `[]` or `nil`.

  Every read runs in the caller's process and copies at most a few sessions'
  capped events: nothing runs in the host's request or LiveView processes,
  except that `interaction/2` asks the page's LiveViews whether they have async
  tasks in flight.
  EXPLAIN and the process actions are not part of this API.
  """

  alias PhoenixDevToolbar.Collector
  alias PhoenixDevToolbar.Event
  alias PhoenixDevToolbar.Label
  alias PhoenixDevToolbar.NPlusOne
  alias PhoenixDevToolbar.PageLookup
  alias PhoenixDevToolbar.Plugins
  alias PhoenixDevToolbar.QueryFrames
  alias PhoenixDevToolbar.Report.Compare
  alias PhoenixDevToolbar.Report.Idle
  alias PhoenixDevToolbar.Report.Interaction
  alias PhoenixDevToolbar.Report.Markdown
  alias PhoenixDevToolbar.Report.Messages
  alias PhoenixDevToolbar.Session
  alias PhoenixDevToolbar.Store
  alias PhoenixDevToolbar.Transactions
  alias PhoenixDevToolbar.Truncate

  @slowest 5
  @quiet_ms 500
  @compare_cap Compare.cap()
  @burst_gap_us 100_000
  @unattributed_origins 5
  @heaviest_callers 5
  @sql_preview 160
  @lock_findings 20
  @summary_findings 5
  @summary_locks 10
  @group_keys [:caller, :origin, :callback, :sql]
  @n_plus_one_callers 5
  @query_brief [
    :seq,
    :sid,
    :callback,
    :message,
    :origin,
    :caller,
    :duration_us,
    :rows,
    :source,
    :n_plus_one?,
    :error
  ]
  @callback_brief [
    :seq,
    :sid,
    :view,
    :component,
    :callback,
    :event,
    :message,
    :inferred,
    :origin,
    :duration_us,
    :queries,
    :query_us,
    :error
  ]

  @typedoc "A session id."
  @type sid :: String.t()

  @typedoc """
  One page view. `owner` is the LiveView process (nil for a request), `parent`
  the session it came from (the request for a connected mount, the previous
  LiveView after live navigation). `events` is the number stored now.
  """
  @type session :: %{
          sid: sid(),
          kind: :request | :live_view,
          parent: sid() | nil,
          view: module() | nil,
          path: String.t() | nil,
          label: String.t() | nil,
          owner: pid() | nil,
          started_at: DateTime.t(),
          events: non_neg_integer(),
          dropped: non_neg_integer(),
          trimmed: non_neg_integer()
        }

  @typedoc "A sid, a session from `sessions/1`, or a list of sids."
  @type target :: sid() | session() | [sid()]

  @typedoc """
  One Ecto query. `rows` is set on success, `error` on failure. `times` holds
  Ecto's measurements (`:query_time`, `:queue_time`, `:decode_time`, ...) in
  microseconds. `origin` is the first stacktrace frame outside Ecto (nil unless
  the repo has `stacktrace: true`); when the stacktrace has no frame left (a
  query inside `Task.async` or `start_async`, whose `fn -> Repo.all(q) end`
  tail calls the repo) it is the task's function (`Mod.fun/arity`), else
  `"task in View.callback"` (plus the event name) of the callback that started
  the task, else nil. `caller` is the web-layer frame that led to the query
  (see `t:place/0`), from the same stacktrace.

  `span` is the callback the query ran in (see `callbacks/2`), named by
  `callback` and `event`: a LiveView or LiveComponent callback, `:render`,
  `:handle_info` or `:async` for a LiveView query no callback owns (as the
  inferred entries of `callbacks/2`), `:request` for a request query outside
  any LiveView callback (the plug pipeline, a controller). `message` is the tag
  of the traced message the query ran in, and `callback` is then
  `:handle_info` or `:handle_async` (see `t:callback/0`); nil otherwise. A
  traced message has no `span` of its own: the query keeps the span of the gap
  between two callbacks. `owner` is the
  LiveComponent or LiveView module of that callback (nil outside any LiveView);
  `dead_render?` is true for a callback of the request's own render (the
  disconnected mount), false for the connected LiveView session.

  `noise` tags a framework query: `"check_repo_status"` for
  `Phoenix.Ecto.CheckRepoStatus` (the `schema_migrations` checks of every dev
  request), `"framework"` when no stacktrace frame is outside the framework.
  `summary/2` leaves them out of its counts.

  `transaction` is `:begin`, `:commit` or `:rollback` for that transaction
  control statement (Ecto reports them as queries), nil otherwise, savepoints
  included. `queries/2` keeps them; every query count and time, the N+1
  detector, the inferred callbacks and `query_groups/3` leave them out. A
  failed one is still in `errors/2`. `n_plus_one?` marks the query
  that reached the N+1 threshold and every repetition after it, as the Ecto
  tab does.

  `txn` is the `seq` of the transaction the query ran in (its `begin`, or the
  first statement seen of a partial one, see `t:transaction/0`), nil outside
  any. `lock` is the lock it asked for (the explicit one when it asked for
  several), nil without one.
  """
  @type query :: %{
          sid: sid(),
          seq: pos_integer(),
          span: non_neg_integer() | nil,
          at: DateTime.t(),
          duration_us: non_neg_integer() | nil,
          repo: String.t() | nil,
          sql: String.t() | nil,
          params: String.t() | nil,
          source: String.t() | nil,
          rows: non_neg_integer() | nil,
          error: String.t() | nil,
          times: %{atom() => non_neg_integer()},
          origin: String.t() | nil,
          caller: String.t() | nil,
          callback: atom(),
          message: String.t() | nil,
          event: String.t() | nil,
          owner: String.t() | nil,
          dead_render?: boolean(),
          noise: String.t() | nil,
          transaction: :begin | :commit | :rollback | nil,
          stacktrace: [String.t()],
          n_plus_one?: boolean(),
          txn: pos_integer() | nil,
          lock:
            %{mode: atom(), tables: [String.t()], explicit: boolean(), row: String.t() | nil}
            | nil
        }

  @typedoc """
  Where a query's `caller` is found: the first stacktrace frame (the origin
  included) of a module matching the Ecto plugin's `caller_modules:` (by
  default a `*Web` namespace, a `*Live` or `*Controller` module) or of a
  LiveView callback (`mount/3`, `handle_params/3`, `handle_event/3`,
  `handle_info/2`, `handle_async/3`, `on_mount/4`), outside Phoenix and
  the other framework modules; else the frame after the origin; nil without a
  stacktrace. A frame string, like `origin`.
  """
  @type place :: String.t() | nil

  @typedoc """
  One LiveView or LiveComponent callback (`:mount`, `:handle_params`,
  `:handle_event`, `:handle_info`, `:update`, ...). `queries` and `query_us`
  count the queries run in it, its tasks included, transaction statements not. `changes` is the assigns
  diff it produced (see `t:PhoenixDevToolbar.Truncate.changes/0`).

  LiveView emits no telemetry for `handle_info` and `handle_async`. With
  `trace_messages: true` of the LiveView plugin (OTP 27+, ADR 19), each traced
  message is an entry: `callback: :handle_info` or `:handle_async`, `inferred:
  false`, its `duration_us` (the callback alone, not the render after it), the
  queries it ran (a `Task.async` it awaited included, those of `start_async`
  and `assign_async` tasks never), `message`
  (the tag only: `":tick"`, `"{:saved, ...}"`, a broadcast's event, `"other"`,
  or the `handle_async` key) and `error: "crashed"` when it crashed the
  process. It has no `span`, `event`, `params` or `changes`; entries are then
  ordered by time (`at`, the end of each). `message` is nil on every other
  entry.

  `inferred: true` entries stand for the queries of a LiveView span that
  neither a callback nor a traced message owns, split where two consecutive
  queries are more than 100 ms apart. They are all `handle_info` and
  `handle_async` show up as without tracing (the option off, OTP 26); with it,
  they still appear for the queries of async tasks and of deeper task chains,
  and for messages not recorded (over 50 a second or 20 LiveViews, handled
  before the tracer took the LiveView in, or still running). Queries run by the
  LiveView process are `callback: :handle_info` (also PubSub reloads); queries
  run by a task (`assign_async`, `start_async`, `Task.start`) are `callback:
  :async`. They have no duration, event, params or changes, and `origin` is the
  origin of the first query (see `t:query/0`; nil on real callbacks). Several
  `handle_info` within 100 ms in one span merge into one entry; one that runs no
  query is invisible. Their `duration_us` is nil, never 0: sum or sort with
  `duration_us || 0` (the MCP `sort: "slowest"` puts them last).
  """
  @type callback :: %{
          inferred: boolean(),
          sid: sid(),
          seq: pos_integer(),
          span: non_neg_integer() | nil,
          at: DateTime.t(),
          duration_us: non_neg_integer() | nil,
          callback: atom(),
          view: module() | nil,
          component: module() | nil,
          id: String.t() | nil,
          event: String.t() | nil,
          message: String.t() | nil,
          origin: String.t() | nil,
          params: String.t() | nil,
          changes: PhoenixDevToolbar.Truncate.changes() | nil,
          queries: non_neg_integer(),
          query_us: non_neg_integer(),
          error: String.t() | nil
        }

  @typedoc """
  A repeated query: the same SQL from the same origin run `count` times in one
  callback, in `callbacks` callbacks so far. `ran_in` names those callbacks
  (the last 10, newest first; `callback`, `event` and `message` as on
  `t:query/0`, `seq` the callback's or traced message's own, nil for an inferred
  one, `count` the repetitions in it; repetitions are counted per callback span,
  which several messages can share: each is then listed with its own `count`).
  `callers` are the distinct `caller` frames of its repetitions in those
  callbacks, most frequent first (at most #{@n_plus_one_callers}): the code
  that led to the repeated call, where `origin` is the Repo call site.
  """
  @type n_plus_one :: %{
          sql: String.t() | nil,
          origin: String.t() | nil,
          count: pos_integer(),
          callbacks: pos_integer(),
          sids: [sid()],
          ran_in: [ran_in()],
          callers: [%{frame: String.t(), count: pos_integer()}]
        }

  @typedoc "One callback an N+1 group repeated in: see `t:n_plus_one/0`."
  @type ran_in :: %{
          sid: sid(),
          span: non_neg_integer() | nil,
          seq: pos_integer() | nil,
          view: module() | nil,
          component: module() | nil,
          callback: atom(),
          event: String.t() | nil,
          message: String.t() | nil,
          count: pos_integer()
        }

  @typedoc "A failure: a request exception, a failed callback or render, a failed query, a span that raised (`source: :telemetry`, from the opt-in Telemetry plugin, ADR 18). Request, LiveView and Ecto errors carry a formatted stacktrace in call order (LiveView: cut after the last host frame plus one, ADR 07). `stack_args`, parallel to `stacktrace` (the call arguments of a frame, redacted and bounded), is present only when the developer set `stack_args: [agents: true]` (ADR 03)."
  @type error :: %{
          required(:sid) => sid(),
          required(:seq) => pos_integer(),
          required(:at) => DateTime.t(),
          required(:source) => :request | :live_view | :ecto | :telemetry,
          required(:message) => String.t(),
          required(:origin) => String.t() | nil,
          required(:stacktrace) => [String.t()],
          optional(:stack_args) => [String.t() | nil]
        }

  @typedoc "A `t:query/0` without SQL, params, times and stacktrace: what `summary/2` lists by default."
  @type query_brief :: %{
          seq: pos_integer(),
          sid: sid(),
          callback: atom(),
          message: String.t() | nil,
          origin: String.t() | nil,
          caller: String.t() | nil,
          duration_us: non_neg_integer() | nil,
          rows: non_neg_integer() | nil,
          source: String.t() | nil,
          n_plus_one?: boolean(),
          error: String.t() | nil
        }

  @typedoc "A `t:callback/0` without params, assigns changes and times: what `summary/2` lists by default."
  @type callback_brief :: %{
          seq: pos_integer(),
          sid: sid(),
          view: module() | nil,
          component: module() | nil,
          callback: atom(),
          event: String.t() | nil,
          message: String.t() | nil,
          inferred: boolean(),
          origin: String.t() | nil,
          duration_us: non_neg_integer() | nil,
          queries: non_neg_integer(),
          query_us: non_neg_integer(),
          error: String.t() | nil
        }

  @typedoc "An `t:error/0` with its `origin` (its first host frame, else its first frame; nil when there is none)."
  @type error_brief :: %{
          seq: pos_integer(),
          sid: sid(),
          source: :request | :live_view | :ecto | :telemetry,
          message: String.t(),
          origin: String.t() | nil
        }

  @typedoc "An `t:error_brief/0` with its `at` time and the `path` of its session, from `recent_errors/1`."
  @type recent_error :: %{
          seq: pos_integer(),
          sid: sid(),
          source: :request | :live_view | :ecto | :telemetry,
          message: String.t(),
          origin: String.t() | nil,
          at: DateTime.t(),
          path: String.t() | nil,
          page_sid: sid()
        }

  @typedoc "An option of `recent_errors/1`."
  @type recent_errors_opt ::
          {:since, sid() | DateTime.t()} | {:limit, non_neg_integer() | nil}

  @typedoc "An option of `sessions/1`."
  @type sessions_opt ::
          {:path, String.t() | Regex.t()}
          | {:view, module()}
          | {:kind, :request | :live_view}
          | {:label, String.t()}
          | {:limit, non_neg_integer() | nil}
          | {:since, sid() | DateTime.t()}

  @typedoc """
  An event the opt-in Telemetry plugin recorded (ADR 18). `name` is the event
  name joined with dots; `kind` is `:span` (a `:stop`, with `duration_us`),
  `:exception` (with `error` and `stacktrace`) or `:point` (a plain event).
  `measurements` keeps numbers only; `metadata` values are inspected,
  truncated and redacted strings.
  """
  @type telemetry_event :: %{
          sid: sid(),
          seq: pos_integer(),
          span: non_neg_integer() | nil,
          at: DateTime.t(),
          name: String.t(),
          kind: :span | :exception | :point,
          duration_us: non_neg_integer() | nil,
          measurements: %{atom() => number()},
          metadata: %{(atom() | String.t()) => String.t()},
          error: String.t() | nil,
          stacktrace: [String.t()]
        }

  @typedoc "One event name in `summary/2`'s `telemetry.by_name`."
  @type telemetry_tally :: %{
          name: String.t(),
          count: pos_integer(),
          total_us: non_neg_integer(),
          errors: non_neg_integer()
        }

  @typedoc "An option of `telemetry/2`."
  @type telemetry_opt ::
          {:children, boolean()} | {:name, String.t()} | {:kind, :span | :exception | :point}

  @typedoc "An option of `callbacks/2`."
  @type callbacks_opt ::
          {:children, boolean()}
          | {:callback, atom() | String.t()}
          | {:event, String.t()}

  @typedoc "An option of `queries/2`."
  @type queries_opt ::
          callbacks_opt()
          | {:threshold, pos_integer() | false}
          | {:span, non_neg_integer()}
          | {:seq_from, non_neg_integer()}
          | {:seq_to, non_neg_integer()}

  @typedoc "An option of `query_groups/3`: the `queries/2` options and `noise:`."
  @type query_groups_opt :: queries_opt() | {:noise, boolean()}

  @typedoc "What `query_groups/3` groups by."
  @type group_by :: :caller | :origin | :callback | :sql

  @typedoc """
  Queries sharing a `key` (see `query_groups/3`). `n_plus_one` counts the group's
  queries flagged `n_plus_one?`; `sql` is the first query's SQL cut to
  #{@sql_preview} bytes (nil for `by: :sql`, where `key` is that cut SQL).
  """
  @type query_group :: %{
          key: String.t() | nil,
          count: pos_integer(),
          total_us: non_neg_integer(),
          n_plus_one: non_neg_integer(),
          sql: String.t() | nil
        }

  @typedoc "The callers of the queries of one callback, from `summary/2`."
  @type caller_tally :: %{
          caller: String.t() | nil,
          count: pos_integer(),
          total_us: non_neg_integer()
        }

  @typedoc """
  The callback with the most queries (framework queries not counted): a
  `t:callback_brief/0` (a `t:callback/0` with `verbose: true`) plus `span` (its
  seq group, for `queries/2`'s `span:`) and `by_caller`, the top #{@heaviest_callers} callers of its queries.
  """
  @type heaviest_callback :: %{
          required(:by_caller) => [caller_tally()],
          required(:span) => non_neg_integer() | nil,
          optional(atom()) => term()
        }

  @typedoc "How a transaction ended: see `t:transaction/0`."
  @type transaction_outcome :: :commit | :rollback | :open | :lost

  @typedoc "What a `t:lock_finding/0` is about."
  @type lock_finding_kind ::
          :deadlock
          | :lock_timeout
          | :serialization
          | :waited
          | :opposite_order
          | :session_advisory
          | :lock_outside_transaction
          | :held_idle

  @typedoc """
  One lock a transaction asked for, read from its SQL; `order` is its place in
  the transaction, from 1.

  `mode` is a row lock clause (`:for_update`, `:for_no_key_update`,
  `:for_share`, `:for_key_share`), `:write` for the row lock an `UPDATE`,
  `DELETE` or `ON CONFLICT DO UPDATE` takes without saying so (`explicit:
  false`), a `LOCK TABLE` mode (`:exclusive`, `:access_exclusive`, ...), or
  `:exclusive` / `:shared` for an advisory lock. `scope` is `:row`, `:table`,
  `:advisory_xact` (released with the transaction) or `:advisory_session`
  (released only by an unlock). `tables` is empty when unknown. `row` names the
  rows by id (`id = 1`, `id in (1, 2, +3)`, a UUID as text) when the statement
  surely does: an equality, `= ANY` or `IN` on `id` in its WHERE, ANDed with
  anything; else nil, and `id = [REDACTED]` when `id` is a redacted key. `rows`
  is the query's redacted params preview.

  `released_by` is what ended it: `:transaction_end`, `:error` (Postgres drops a
  transaction's locks at once when a statement fails, unless a savepoint took the
  error), `:rollback_to_savepoint`, `:unlock` (advisory session locks), nil while
  it is held or unknown. `held_certain: false` says the events do not prove when it
  ended: released by an error with no later `in_failed_sql_transaction`, so a
  savepoint the events do not show may have kept it; an error that may not have
  reached the database; or a session that ended or a connection that failed.

  `requested_us` is when the query was sent, from the end of `begin`;
  `duration_us` its whole time, any wait included; `held_us` from the end of the
  query to the transaction's end (for an `:open` or `:lost` one, to the last
  statement seen: at least that long). `result` is `:acquired`, `:none` (no row,
  nothing locked), `:failed`, or `:unknown` (a `pg_try_advisory_*`, whose answer
  is not captured, or a lock below the top level of its statement, of which the
  row count says nothing). Unknown times are nil, never guessed.
  """
  @type lock :: %{
          order: pos_integer(),
          mode: atom(),
          explicit: boolean(),
          scope: :row | :table | :advisory_xact | :advisory_session,
          tables: [String.t()],
          rows: String.t() | nil,
          row: String.t() | nil,
          option: :nowait | :skip_locked | :try | nil,
          seq: pos_integer(),
          origin: String.t() | nil,
          requested_us: non_neg_integer() | nil,
          duration_us: non_neg_integer(),
          held_us: non_neg_integer() | nil,
          held_certain: boolean(),
          released_by: :transaction_end | :error | :rollback_to_savepoint | :unlock | nil,
          result: :acquired | :none | :failed | :unknown,
          sql: String.t() | nil
        }

  @typedoc """
  Something wrong, or risky, with locks. `text` is one sentence with the names
  and numbers, `seqs` the queries it is about, `transactions` the `seq` of their
  transactions, `count` how often it was seen (for `:opposite_order`, the
  transactions that follow one of the two orders). `certain: false` is an
  inference from timing or order, worded "likely".

  `:deadlock`, `:lock_timeout`, `:serialization` (the database said so),
  `:lock_outside_transaction` (released as soon as the query ended),
  `:session_advisory` (commit does not release it), `:opposite_order` (two
  processes take the same two locks the other way round), `:waited` (a lock
  query ended as the transaction holding the same row did) and `:held_idle`
  (locks held for 100 ms or more with no SQL running).
  """
  @type lock_finding :: %{
          kind: lock_finding_kind(),
          certain: boolean(),
          text: String.t(),
          seqs: [pos_integer()],
          transactions: [pos_integer()],
          count: pos_integer()
        }

  @typedoc "One statement of a `t:transaction/0`, with `verbose: true`."
  @type statement :: %{
          seq: pos_integer(),
          at: DateTime.t(),
          sql: String.t() | nil,
          params: String.t() | nil,
          duration_us: non_neg_integer(),
          rows: non_neg_integer() | nil,
          error: String.t() | nil,
          transaction: :begin | :commit | :rollback | nil
        }

  @typedoc """
  One database transaction of a page, grouped from its Ecto queries per process
  and repo. A nested `Repo.transaction` is not a transaction of its own.

  `seq` is its `begin`, `end_seq` its `commit` or `rollback`. `outcome` is
  `:commit`, `:rollback`, `:open` (no end captured yet) or `:lost` (the process
  went on without it: connection lost, or the end dropped). `partial: true` is
  an end whose `begin` was not captured: `seq` is the first statement seen and
  its times are nil.

  `held_us` is from the end of `begin`, when the connection was had, to the end
  of the last statement: the time the connection and the locks were held. That
  of an `:open` one ends at its last statement; `open_for_us` is how long it has
  been open now, nil unless it is `:open` and its process alive. `locks_note`
  says why `locks` is empty for a repo other than Postgres, else nil.
  `sql_us` is the time in statements and `idle_us` the rest, spent in Elixir;
  `longest_gap` is the longest silence and the query before it. `queries` counts
  statements but `begin`, `commit` and `rollback`. `retry_of` is the `seq` of
  the transaction that had just failed with the same origin, process and repo.
  `callback`, `event`, `message`, `view`, `origin` and `caller` are where it ran,
  as on `t:query/0`.
  """
  @type transaction :: %{
          required(:sid) => sid(),
          required(:seq) => pos_integer(),
          required(:end_seq) => pos_integer() | nil,
          required(:repo) => String.t() | nil,
          required(:at) => DateTime.t(),
          required(:outcome) => transaction_outcome(),
          required(:partial) => boolean(),
          required(:error) => String.t() | nil,
          required(:error_kind) =>
            :deadlock | :lock_timeout | :serialization | :statement_timeout | :other | nil,
          required(:held_us) => non_neg_integer() | nil,
          required(:sql_us) => non_neg_integer() | nil,
          required(:idle_us) => non_neg_integer() | nil,
          required(:open_for_us) => non_neg_integer() | nil,
          required(:locks_note) => String.t() | nil,
          required(:longest_gap) => %{us: non_neg_integer(), after_seq: pos_integer()} | nil,
          required(:queries) => non_neg_integer(),
          required(:locks) => [lock()],
          required(:findings) => [lock_finding()],
          required(:retry_of) => pos_integer() | nil,
          required(:callback) => atom(),
          required(:event) => String.t() | nil,
          required(:message) => String.t() | nil,
          required(:view) => module() | nil,
          required(:origin) => String.t() | nil,
          required(:caller) => String.t() | nil,
          optional(:statements) => [statement()]
        }

  @typedoc "A `t:transaction/0` as `summary/2` lists it by default."
  @type transaction_brief :: %{
          sid: sid(),
          seq: pos_integer(),
          outcome: transaction_outcome(),
          partial: boolean(),
          held_us: non_neg_integer() | nil,
          idle_us: non_neg_integer() | nil,
          open_for_us: non_neg_integer() | nil,
          queries: non_neg_integer(),
          locks: [
            %{
              mode: atom(),
              tables: [String.t()],
              row: String.t() | nil,
              held_us: non_neg_integer() | nil,
              result: atom()
            }
          ],
          locks_total: non_neg_integer(),
          callback: atom(),
          event: String.t() | nil,
          origin: String.t() | nil
        }

  @typedoc """
  One side of a `t:lock_conflict/0`: the query `seq` it names, in transaction
  `txn` (nil outside one, and then `outcome` and `held_us` are nil), on page
  `path` (`page_sid` reads it whole).
  """
  @type lock_side :: %{
          sid: sid(),
          page_sid: sid(),
          path: String.t() | nil,
          seq: pos_integer(),
          txn: pos_integer() | nil,
          outcome: transaction_outcome() | nil,
          held_us: non_neg_integer() | nil,
          callback: atom(),
          event: String.t() | nil,
          message: String.t() | nil,
          view: module() | nil,
          origin: String.t() | nil,
          locks: [lock()]
        }

  @typedoc "A `t:lock_finding/0` across pages, with its sides and the time of its newest query."
  @type lock_conflict :: %{
          kind: lock_finding_kind(),
          certain: boolean(),
          text: String.t(),
          seqs: [pos_integer()],
          transactions: [pos_integer()],
          count: pos_integer(),
          at: DateTime.t(),
          sides: [lock_side()]
        }

  @typedoc "An option of `transactions/2`."
  @type transactions_opt ::
          {:children, boolean()}
          | {:sort, :time | :longest | :idle}
          | {:locks_only, boolean()}
          | {:limit, non_neg_integer() | nil}
          | {:verbose, boolean()}

  @typedoc "An option of `summary/2`."
  @type summary_opt ::
          {:verbose, boolean()}
          | {:children, boolean()}
          | {:threshold, pos_integer() | false}

  @typedoc "An option of `compare/3` and `markdown/2`."
  @type compare_opt :: {:children, boolean()} | {:threshold, pos_integer() | false}

  @typedoc "An option of `markdown/2`."
  @type markdown_opt :: compare_opt() | {:panel_url, String.t() | nil}

  @typedoc "The dead render request: its route and response."
  @type request :: %{
          method: String.t() | nil,
          path: String.t() | nil,
          route: String.t() | nil,
          handler: String.t() | nil,
          status: non_neg_integer() | nil,
          duration_us: non_neg_integer() | nil
        }

  @typedoc """
  A page at a glance. `sids` are the sessions read; `session` is the first.
  Each `slowest` list holds at most #{@slowest} items, slowest first. Items are
  briefs unless `summary/2` got `verbose: true`.
  `dropped` and `trimmed` add up the events lost to the caps.
  `queries` leaves out framework noise (see `t:query/0`), counted apart in
  `queries.noise`, and transaction statements, counted apart in
  `queries.transactions` (see `t:query/0`), whose `failed` is not in
  `queries.failed`: a failed `commit` means the write was lost. `callbacks` counts real callbacks and traced messages (`messages` of them, ADR 19), no
  inferred entry. `unattributed` counts the queries of
  LiveView sessions that no callback, render or traced message owns (usually
  `handle_info` or PubSub reloads without tracing), with its top #{@unattributed_origins} `origins` by time.
  `callbacks.heaviest` is the real callback with the most counted (noise free)
  queries (tie: more query time), nil when none ran a query. `telemetry`
  counts the events of the opt-in Telemetry plugin (ADR 18), zero when it is
  not attached, with its top #{@slowest} names by time in `by_name`.
  `transactions` counts the page's transactions (not the statements of
  `queries.transactions`), those that took a lock, lists the #{@slowest} held
  longest and at most #{@summary_findings} of the `findings_total` lock findings
  (see `transactions/2`). No finding does not mean no contention: locks of
  untracked processes (a background job, another node) are not seen.
  """
  @type summary :: %{
          sids: [sid()],
          session: session(),
          request: request() | nil,
          queries: %{
            count: non_neg_integer(),
            failed: non_neg_integer(),
            total_us: non_neg_integer(),
            slowest: [query_brief() | query()],
            noise: tally(),
            transactions: %{
              count: non_neg_integer(),
              failed: non_neg_integer(),
              total_us: non_neg_integer()
            }
          },
          n_plus_one: [n_plus_one()],
          unattributed: %{
            count: non_neg_integer(),
            total_us: non_neg_integer(),
            origins: [
              %{origin: String.t() | nil, count: pos_integer(), total_us: non_neg_integer()}
            ]
          },
          callbacks: %{
            count: non_neg_integer(),
            messages: non_neg_integer(),
            messages_trimmed: non_neg_integer(),
            total_us: non_neg_integer(),
            slowest: [callback_brief() | callback()],
            heaviest: heaviest_callback() | nil
          },
          renders: %{count: non_neg_integer(), total_us: non_neg_integer()},
          transactions: %{
            count: non_neg_integer(),
            with_locks: non_neg_integer(),
            longest: [transaction_brief() | transaction()],
            findings: [lock_finding()],
            findings_total: non_neg_integer()
          },
          telemetry: %{
            count: non_neg_integer(),
            errors: non_neg_integer(),
            by_name: [telemetry_tally()]
          },
          errors: [error_brief() | error()],
          dropped: non_neg_integer(),
          trimmed: non_neg_integer()
        }

  @typedoc "Count and time of one kind of work, on one side of a `t:comparison/0`."
  @type tally :: %{count: non_neg_integer(), total_us: non_neg_integer()}

  @typedoc "The same work on both pages: `delta` is `after` minus `before`, so negative means less."
  @type tally_change :: %{
          before: tally(),
          after: tally(),
          delta: %{count: integer(), total_us: integer()}
        }

  @typedoc """
  Two pages side by side (`compare/3`). Findings are matched by key, not by
  position, so an edit that only moves a line does not change them:
  `n_plus_one` on SQL plus origin, `errors` on source plus origin, both
  without the line number, plus the first line of the message with pids,
  references, ports and numbers normalized. `fixed` ones were only in
  `before`, `new` ones only in `after`, `still` counts the distinct ones in
  both (a count only: a group dropping from 50 repetitions to 10 is still).
  Each list holds distinct keys, at most #{@compare_cap}; `fixed_total` and
  `new_total` count them all. An error carries `count`, its occurrences.
  `before` and `after` say which `kind` and `sids` were read; a `warning`
  is present when the two differ in kind, session count or path, when either
  side lost events (`dropped`, `trimmed`), or when only one has traced
  messages (ADR 19).
  """
  @type comparison :: %{
          required(:before) => compared_side(),
          required(:after) => compared_side(),
          required(:queries) => tally_change(),
          required(:callbacks) => tally_change(),
          required(:renders) => tally_change(),
          required(:unattributed) => tally_change(),
          required(:n_plus_one) => findings(n_plus_one()),
          required(:errors) => findings(error_brief() | error()),
          optional(:warning) => String.t()
        }

  @typedoc "One side of a `t:comparison/0`."
  @type compared_side :: %{
          sid: sid(),
          path: String.t() | nil,
          started_at: DateTime.t(),
          kind: :request | :live_view,
          sids: [sid()],
          dropped: non_neg_integer(),
          trimmed: non_neg_integer()
        }

  @typedoc "Findings fixed, new and kept between two pages."
  @type findings(item) :: %{
          fixed: [item],
          fixed_total: non_neg_integer(),
          new: [item],
          new_total: non_neg_integer(),
          still: non_neg_integer()
        }

  @typedoc "An option of `interaction/2`."
  @type interaction_opt :: {:event, String.t()} | {:quiet_ms, pos_integer()}

  @typedoc """
  One group of `t:interaction/0`'s queries: the same bucket, caller, SQL
  (cut to #{@sql_preview} bytes) and traced `message` (nil for a query of no
  traced message).
  """
  @type interaction_group :: %{
          bucket: :callback | :tasks | :follow_up | :inferred,
          caller: String.t() | nil,
          sql: String.t() | nil,
          message: String.t() | nil,
          count: pos_integer(),
          total_us: non_neg_integer()
        }

  @typedoc """
  The queries one LiveView or LiveComponent event caused (`interaction/2`).
  `sid`, `seq`, `span`, `at`, `event`, `view`, `component`, `duration_us` and
  `error` are the `handle_event`'s own, as on `t:callback/0`. `window_us` runs
  from the callback's start to the last activity read with it.

  `total` is split into four buckets that do not overlap: `callback` (run by
  the callback itself: certain, except for a detached process of an earlier
  event that had not queried yet), `tasks` (run by the async tasks it started,
  `started` of them, and with traced messages in the `handle_async` of those
  tasks: certain), `follow_up` (owned by another callback or render
  of the window: likely) and `inferred` (owned by none, such as `handle_info`,
  and `handle_async` without tracing: a guess, which may hold another tab's
  broadcast or a poll). With `trace_messages: true` (ADR 19) each group names
  its message, the event's own `handle_async` moves from `inferred` to `tasks`,
  and a message without a query keeps the window open. Transaction statements and framework noise are in none of them,
  counted in `transactions` and `noise`. `groups` lists the counted queries,
  most first, at most 50 of `groups_total`.

  `settled` is false while a task of the event runs, a LiveView of the page has
  async tasks in flight or does not answer, or the page has not been quiet for
  `quiet_ms`; `overlapped` is true when another event ran before this one
  settled, or a task that was already running queried during it. Pin a count as
  a budget only when `usable`; otherwise `reason` says what to do. An unusable
  result still has all its numbers.
  """
  @type interaction :: %{
          sid: sid(),
          seq: pos_integer(),
          span: non_neg_integer() | nil,
          at: DateTime.t(),
          event: String.t() | nil,
          view: module() | nil,
          component: module() | nil,
          duration_us: non_neg_integer() | nil,
          error: String.t() | nil,
          window_us: non_neg_integer(),
          total: tally(),
          callback: tally(),
          tasks: %{
            count: non_neg_integer(),
            total_us: non_neg_integer(),
            started: non_neg_integer()
          },
          follow_up: tally(),
          inferred: tally(),
          transactions: %{
            count: non_neg_integer(),
            failed: non_neg_integer(),
            total_us: non_neg_integer()
          },
          noise: tally(),
          groups: [interaction_group()],
          groups_total: non_neg_integer(),
          settled: boolean(),
          overlapped: boolean(),
          usable: boolean(),
          reason: String.t() | nil
        }

  ## Sessions

  @doc """
  Lists the sessions the Store holds, newest first.

  Options: `:path` (exact string or a `Regex`), `:view` (module), `:kind`
  (`:request` or `:live_view`), `:label` (exact actor label, inherited by a
  request's LiveViews), `:limit`, `:since` (a sid: only sessions that
  started after that page, a connected mount reading as its request; the
  request's own mount is listed since it started later, use `compare/3` to
  read a whole page; a `DateTime`: only sessions that started after it; an
  unknown sid or any other value gives `[]`, never a raise).
  """
  @spec sessions([sessions_opt()]) :: [session()]
  def sessions(opts \\ []), do: sessions_in(all_sessions(), opts)

  @doc false
  # `sessions/1` over an already read (and label inherited) session list.
  @spec sessions_in([Session.t()], [sessions_opt()]) :: [session()]
  def sessions_in(all, opts) do
    all
    |> Enum.filter(&matches?(&1, opts))
    |> since(all, opts[:since])
    |> Enum.sort_by(& &1.started_at, :desc)
    |> limit(opts[:limit])
    |> Enum.map(&session/1)
  end

  @doc "The newest session matching `sessions/1` options, or nil."
  @spec latest([sessions_opt()]) :: session() | nil
  def latest(opts \\ []), do: opts |> Keyword.put(:limit, 1) |> sessions() |> List.first()

  ## Reads

  @doc """
  A page at a glance, or nil when no session of `target` is left.
  The slowest queries and callbacks and the errors are compact by default
  (`t:query_brief/0`, `t:callback_brief/0`, `t:error_brief/0`): read the detail
  with `queries/2`, `callbacks/2` and `errors/2`.
  Options: `verbose:` (true returns the full `t:query/0`, `t:callback/0` and
  `t:error/0` items), `children:` (see the module docs), `threshold:` (see `n_plus_one/2`).
  """
  @spec summary(target(), [summary_opt()]) :: summary() | nil
  def summary(target, opts \\ []) do
    case read(target, opts) do
      {[], _events} ->
        nil

      {[first | _] = sessions, events} ->
        owners = owners(events, sessions)
        places = places(events, sessions)
        built = Transactions.build(events, incomplete: incomplete(sessions))

        {control, rows} =
          events |> queries_of(owners, places, threshold(opts), built.queries) |> split_control()

        {noise, queries} = noise(rows)
        joined = places.joined
        callbacks = callbacks_of(events, joined)
        orphans = orphans_of(events, sessions, joined)
        renders = for %Event{plugin: :live_view, kind: :render} = event <- events, do: event
        brief = brief_fun(Keyword.get(opts, :verbose, false))

        %{
          sids: Enum.map(sessions, & &1.sid),
          session: session(first),
          request: request_of(events),
          queries: %{
            count: length(queries),
            failed: failed(queries),
            total_us: total(queries),
            slowest: queries |> slowest() |> Enum.map(&brief.(&1, @query_brief)),
            noise: %{count: length(noise), total_us: total(noise)},
            transactions: %{
              count: length(control),
              failed: failed(control),
              total_us: total(control)
            }
          },
          n_plus_one: n_plus_one_of(events, places, threshold(opts)),
          unattributed: unattributed(orphans, owners),
          callbacks: %{
            count: length(callbacks),
            messages: Enum.count(callbacks, &(&1.message != nil)),
            messages_trimmed: messages_trimmed(sessions),
            total_us: total(callbacks),
            slowest: callbacks |> slowest() |> Enum.map(&brief.(&1, @callback_brief)),
            heaviest: heaviest(callbacks, queries, joined, brief)
          },
          renders: %{count: length(renders), total_us: total(renders)},
          transactions:
            transaction_summary(built, owners, places, Keyword.get(opts, :verbose, false)),
          telemetry: telemetry_summary(events),
          errors: events |> errors_of(owners) |> Enum.map(&error_item(&1, brief)),
          dropped: sessions |> Enum.map(& &1.dropped) |> Enum.sum(),
          trimmed: sessions |> Enum.map(& &1.trimmed) |> Enum.sum()
        }
    end
  end

  @doc """
  A page as Markdown, for an agent or a bug report, or nil when no session of
  `target` is left. Built from `summary/2`, so it holds at most what the summary
  lists: the request line, query and callback totals, the N+1 findings, the
  slowest queries and callbacks, unattributed origins and errors. Empty
  sections are left out, table cells are escaped to one line, SQL that is long
  or multi-line goes in a fenced block. Options: `children:`, `threshold:`,
  `panel_url:` (a link to the page in the panel: the report ends with a footer
  naming the page's sid and the link, so a pasted report leads back to it).
  """
  @spec markdown(target(), [markdown_opt()]) :: String.t() | nil
  def markdown(target, opts \\ []) do
    summary_opts = Keyword.take(opts, [:children, :threshold])

    case summary(target, Keyword.put(summary_opts, :verbose, true)) do
      nil -> nil
      summary -> summary |> Markdown.render() |> footer(summary, opts[:panel_url])
    end
  end

  defp footer(markdown, _summary, nil), do: markdown

  defp footer(markdown, %{sids: [sid | _]}, panel_url) when is_binary(panel_url),
    do: markdown <> "\n---\nsid `#{sid}`, panel: #{panel_url}\n"

  @doc """
  Two pages side by side, for checking a change: what got faster, which N+1
  and errors were fixed, which are new. Built from two `summary/2` calls, so
  `before` and `after` are targets and the options (`threshold:`, `children:`)
  pass through. A connected mount reads as its request. Nil when either page
  is gone. See `t:comparison/0` for the matching rules and the `warning`.
  """
  @spec compare(target(), target(), [compare_opt()]) :: comparison() | nil
  def compare(before_target, after_target, opts \\ []) do
    opts = Keyword.take(opts, [:threshold, :children])

    with %{} = b <- before_target |> root() |> summary(opts),
         %{} = a <- after_target |> root() |> summary(opts) do
      Compare.build(b, a)
    end
  end

  # A connected mount reads as its request (`PageLookup.root/1`).
  defp root(sid) when is_binary(sid), do: PageLookup.root(sid)
  defp root(%{sid: sid}) when is_binary(sid), do: PageLookup.root(sid)
  defp root(target), do: target

  @doc """
  Every query of `target`, oldest first.

  Options: `children:`, `threshold:` (see `n_plus_one/2`), and filters, which
  all must match: `callback:` (an atom or a string, compared as a string:
  `"handle_event"`, `"request"`), `event:` (a LiveView event name), `span:`
  (a callback's seq group, as on `callbacks/2`) and `seq_from:` / `seq_to:`
  (inclusive; seq is global, so they window a page across its sessions).
  Filters apply after the read: `n_plus_one?` still counts every query.
  """
  @spec queries(target(), [queries_opt()]) :: [query()]
  def queries(target, opts \\ []) do
    {sessions, events} = read(target, opts)
    owners = owners(events, sessions)
    places = places(events, sessions)

    events
    |> queries_of(owners, places, threshold(opts), Transactions.index(events))
    |> matching(opts, [:callback, :event, :span, :seq_from, :seq_to])
  end

  @doc """
  The queries of `target` grouped by `by`, most queries first (then most time).

  `by` is `:caller` or `:origin` (the query's frame, nil groups as `nil`),
  `:callback` (the owning LiveView or LiveComponent, the callback name and the
  event or traced message when there is one, such as `"DemoWeb.PageLive handle_event \"withdraw\""`,
  so two clicks, two views and two components stay apart; the request's own
  render adds `(dead render)`, so it stays apart from the connected mount) or `:sql` (the SQL cut
  to #{@sql_preview} bytes). Options are those of `queries/2`, filters
  included, plus `noise:` (default false: framework queries are left out).
  Transaction statements are always left out.
  See `t:query_group/0`.
  """
  @spec query_groups(target(), group_by(), [query_groups_opt()]) :: [query_group()]
  def query_groups(target, by, opts \\ []) when by in @group_keys do
    {_control, rows} = target |> queries(opts) |> split_control()

    rows
    |> maybe_reject_noise(Keyword.get(opts, :noise, false))
    |> Enum.group_by(&group_key(&1, by))
    |> Enum.map(fn {key, group} -> query_group(key, group, by) end)
    |> Enum.sort_by(&{-&1.count, -&1.total_us})
  end

  defp maybe_reject_noise(rows, true), do: rows
  defp maybe_reject_noise(rows, _false), do: Enum.reject(rows, &is_binary(&1.noise))

  defp query_group(key, [first | _] = group, by) do
    %{
      key: key,
      count: length(group),
      total_us: total(group),
      n_plus_one: Enum.count(group, & &1.n_plus_one?),
      sql: if(by == :sql, do: nil, else: sql_preview(first))
    }
  end

  defp group_key(query, :caller), do: query.caller
  defp group_key(query, :origin), do: query.origin
  defp group_key(query, :sql), do: sql_preview(query)

  defp group_key(query, :callback) do
    owner = if query.owner, do: query.owner <> " "
    event = if query.event, do: " " <> inspect(query.event)
    message = if query.message, do: " " <> query.message
    dead = if query.dead_render?, do: " (dead render)"
    "#{owner}#{query.callback}#{event}#{message}#{dead}"
  end

  defp sql_preview(%{sql: nil}), do: nil
  defp sql_preview(%{sql: sql}), do: Truncate.prefix(sql, @sql_preview)

  # The callback or traced message with the most queries (tie: more query
  # time), with the top callers of its queries.
  defp heaviest(callbacks, queries, joined, brief) do
    callbacks
    |> Enum.map(&{&1, noise_free_queries(&1, queries, joined)})
    |> Enum.filter(fn {_callback, own} -> own != [] end)
    |> Enum.max_by(fn {_callback, own} -> {length(own), total(own)} end, fn -> nil end)
    |> heaviest_item(brief)
  end

  # The counted (noise free) queries of a callback's {sid, span}, or of a traced
  # message: the pick and `by_caller` read the same rows.
  defp noise_free_queries(%{message: nil} = callback, queries, _joined),
    do: Enum.filter(queries, &(&1.sid == callback.sid and &1.span == callback.span))

  defp noise_free_queries(%{seq: seq}, queries, joined),
    do: Enum.filter(queries, &match?(%{seq: ^seq}, joined[&1.seq]))

  defp heaviest_item(nil, _brief), do: nil

  defp heaviest_item({callback, own}, brief) do
    by_caller =
      own
      |> Enum.group_by(& &1.caller)
      |> Enum.map(fn {caller, group} ->
        %{caller: caller, count: length(group), total_us: total(group)}
      end)
      |> Enum.sort_by(&{-&1.count, -&1.total_us})
      |> Enum.take(@heaviest_callers)

    callback
    |> brief.(@callback_brief)
    |> Map.merge(%{
      span: callback.span,
      by_caller: by_caller,
      queries: length(own),
      query_us: total(own)
    })
  end

  defp matching(rows, opts, keys) do
    filters = for key <- keys, value = Keyword.get(opts, key), value != nil, do: {key, value}
    Enum.filter(rows, fn row -> Enum.all?(filters, &match_filter?(row, &1)) end)
  end

  defp match_filter?(row, {:callback, value}),
    do: Atom.to_string(row.callback) == to_string(value)

  defp match_filter?(row, {:event, value}), do: row.event == value
  defp match_filter?(row, {:span, value}), do: row.span == value
  defp match_filter?(row, {:seq_from, value}), do: row.seq >= value
  defp match_filter?(row, {:seq_to, value}), do: row.seq <= value

  @doc """
  The database transactions of `target` with the locks each took, in order (see
  `t:transaction/0` and `t:lock/0`), and what was found about them.

  Options: `children:`; `sort:` `:time` (default, oldest first), `:longest`
  (`held_us`) or `:idle` (`idle_us`); `locks_only:` (only those with a lock or a
  finding); `limit:`; `verbose:` (add `statements`). Findings about a query in
  no transaction are in `lock_findings/2`. Locks are read for Postgres repos
  only: other repos have their transactions and times, with `locks: []` and a
  `locks_note`.

  Only what the page's processes ran is read: locks of untracked processes (a
  background job, another node), foreign key locks and those taken in triggers
  or functions are not seen, so no lock here does not mean not blocked.
  """
  @spec transactions(target(), [transactions_opt()]) :: [transaction()]
  def transactions(target, opts \\ []) do
    {sessions, events} = read(target, opts)
    owners = owners(events, sessions)
    places = places(events, sessions)
    verbose? = Keyword.get(opts, :verbose, false)

    events
    |> Transactions.build(incomplete: incomplete(sessions))
    |> Map.fetch!(:transactions)
    |> maybe_locks_only(Keyword.get(opts, :locks_only, false))
    |> sort_transactions(Keyword.get(opts, :sort, :time))
    |> limit(opts[:limit])
    |> Enum.map(&transaction_item(&1, owners, places, verbose?))
  end

  @doc """
  What was found about the locks of `target`, most severe first (see
  `t:lock_finding/0`), those of queries in no transaction included. Options:
  `children:` and `limit:` (default #{@lock_findings}, `nil` for all). `[]` does
  not mean no contention: see `transactions/2` for what is not seen, and
  `lock_conflicts/1` for the other pages. Locks are read for Postgres repos only.
  """
  @spec lock_findings(target(), keyword()) :: [lock_finding()]
  def lock_findings(target, opts \\ []) do
    {sessions, events} = read(target, opts)

    events
    |> Transactions.build(incomplete: incomplete(sessions))
    |> Map.fetch!(:findings)
    |> limit(Keyword.get(opts, :limit, @lock_findings))
    |> Enum.map(&finding_item/1)
  end

  @doc """
  The lock findings across every page the Store holds, most severe first: a
  deadlock, a wait or an opposite order usually involves another tab or user,
  which no page lookup would show. Each side carries its page `path`, `page_sid`
  and where the code ran.

  Options: `:since` (as `recent_errors/1`: a sid, only queries after that page
  started and never its own; or a `DateTime`; anything else gives `[]`) and
  `:limit` (default #{@lock_findings}, `nil` for all). Reads the events of at most
  the capped number of sessions the Store holds. `[]` does not mean no
  contention: locks of untracked processes (a background job, another node) are
  not seen.

      Report.lock_conflicts()
      #=> [%{kind: :deadlock, certain: true, text: "The database reported a deadlock ...",
      #      sides: [%{path: "/transfer", callback: :handle_event, ...}], ...}, ...]
  """
  @spec lock_conflicts([recent_errors_opt()]) :: [lock_conflict()]
  def lock_conflicts(opts \\ []), do: opts |> lock_conflicts_read() |> elem(0)

  @doc false
  # `lock_conflicts/1` and how much was read for it.
  @spec lock_conflicts_read([recent_errors_opt()]) ::
          {[lock_conflict()], %{pages: non_neg_integer(), transactions: non_neg_integer()}}
  def lock_conflicts_read(opts) do
    all = all_sessions()

    case cursor(all, opts[:since]) do
      :none ->
        {[], %{pages: 0, transactions: 0}}

      {after_us, own_page} ->
        all
        |> Enum.reject(&own_page?(&1, own_page))
        |> conflicts_of(after_us, Keyword.get(opts, :limit, @lock_findings))
    end
  end

  @doc """
  The repeated queries of `target`, most recent first.

  Options: `children:`, `threshold:` (repetitions in one callback, at least 2,
  or `false`). The threshold defaults to the Ecto plugin's `n_plus_one:` option.
  """
  @spec n_plus_one(target(), keyword()) :: [n_plus_one()]
  def n_plus_one(target, opts \\ []) do
    {sessions, events} = read(target, opts)
    n_plus_one_of(events, places(events, sessions), threshold(opts))
  end

  @doc """
  Every LiveView and LiveComponent callback of `target`, oldest first, with its
  traced messages and inferred entries (see `t:callback/0`).
  Options: `children:`, and the filters `callback:` and `event:` (as on
  `queries/2`).
  """
  @spec callbacks(target(), [callbacks_opt()]) :: [callback()]
  def callbacks(target, opts \\ []) do
    {sessions, events} = read(target, opts)

    joined = Messages.join(events)

    (callbacks_of(events, joined) ++ inferred_of(events, sessions, joined))
    |> in_order(Messages.messages(events))
    |> matching(opts, [:callback, :event])
  end

  @doc """
  The queries one LiveView event of `target` caused, in its callback, the async
  tasks it started, the callbacks and renders after it and the `handle_info` and
  `handle_async` that follow; nil without such a page or event.

  Trigger the event once, wait a second, then read. When the page is connected,
  its LiveViews are asked whether async tasks are in flight, which takes at
  most 1 s.

  Options: `event:` (the event's name, its newest occurrence; default the newest
  `handle_event`) and `quiet_ms:` (default #{@quiet_ms}). The window opens at
  the callback's start and closes at the page's next `handle_event`, at the
  first silence longer than `quiet_ms` with no later query of the event's own
  tasks, or after 30 s without a pause. Those tasks' queries always count;
  queries of tasks already running, or started by another event, never do. See
  `t:interaction/0`.

      Report.latest(path: "/posts") |> Report.interaction(event: "save")
      #=> %{total: %{count: 5, total_us: 920}, callback: %{count: 2, ...},
      #     usable: true, reason: nil, ...}
  """
  @spec interaction(target(), [interaction_opt()]) :: interaction() | nil
  def interaction(target, opts \\ []) do
    quiet_ms = quiet_ms(Keyword.get(opts, :quiet_ms, @quiet_ms))
    now = System.system_time(:microsecond)
    # Liveness and idleness are read before the events: what ends in between has
    # its queries in the second read, and is not reported as done without them.
    {sessions, events} = read(target, [])
    alive = events |> Interaction.started_tasks() |> Enum.filter(&alive?/1) |> MapSet.new()
    idle? = Idle.idle?(sessions)
    exited = exited(sessions)
    {sessions, events} = read(target, [])

    Interaction.build(events, sessions,
      event: opts[:event],
      quiet_ms: quiet_ms,
      now: now,
      alive?: &MapSet.member?(alive, &1),
      idle?: idle?,
      exited: exited,
      patterns: caller_patterns()
    )
  end

  # Traced messages past their own cap: not in the sessions' `trimmed` (ADR 19).
  defp messages_trimmed(sessions) do
    sessions
    |> Enum.map(fn session ->
      case Store.plugin_counts(session.sid) do
        %{live_view_message: %{trimmed: trimmed}} -> trimmed
        _none -> 0
      end
    end)
    |> Enum.sum()
  end

  defp quiet_ms(quiet_ms) when is_integer(quiet_ms) and quiet_ms > 0, do: quiet_ms

  defp quiet_ms(other),
    do: raise(ArgumentError, "quiet_ms must be a positive integer, got: #{inspect(other)}")

  # The sids whose LiveView process is gone.
  defp exited(sessions) do
    for %Session{kind: :live_view, sid: sid, owner: owner} <- sessions,
        is_pid(owner) and not alive?(owner),
        into: MapSet.new(),
        do: sid
  end

  # A task may run on another node (a remote task supervisor): taken as done.
  defp alive?(pid), do: node(pid) == node() and Process.alive?(pid)

  @doc """
  The events the opt-in Telemetry plugin recorded for `target`, oldest first
  (ADR 18): `[]` when the plugin is not attached. Options: `children:`,
  `name:` (a part of the dotted name, e.g. `"checkout"`) and `kind:`.
  """
  @spec telemetry(target(), [telemetry_opt()]) :: [telemetry_event()]
  def telemetry(target, opts \\ []) do
    {_sessions, events} = read(target, opts)
    name = opts[:name]
    kind = opts[:kind]

    for %Event{plugin: :telemetry} = event <- events,
        item = telemetry_item(event),
        name == nil or String.contains?(item.name, name),
        kind == nil or item.kind == kind,
        do: item
  end

  @doc "Every failure of `target`, oldest first. Option: `children:`."
  @spec errors(target(), keyword()) :: [error()]
  def errors(target, opts \\ []) do
    {sessions, events} = read(target, opts)
    errors_of(events, owners(events, sessions))
  end

  @doc """
  The newest failures across every page the Store holds, newest first, as
  `t:recent_error/0` items: an `t:error_brief/0` plus the session `path`, the
  `page_sid` (its root: a connected mount reads as its request) and
  the error's `at`. It sees LiveView callbacks (a `handle_info` crash, another
  tab) that no page lookup would point at.

  Options: `:since` (a sid: errors after that page started, the page's own
  sessions, its request and connected mount, never listed, so a fix that
  leaves the old crash behind reads as fixed and the old tab's later events
  do not hide other pages; a `DateTime`: errors after it; an unknown sid or
  any other value gives `[]`) and `:limit` (default 20, `nil` for all). Reads
  the events of at most the capped number of sessions the Store holds.
  """
  @spec recent_errors([recent_errors_opt()]) :: [recent_error()]
  def recent_errors(opts \\ []) do
    all = all_sessions()

    case cursor(all, opts[:since]) do
      :none ->
        []

      {after_us, own_page} ->
        all
        |> Enum.reject(&own_page?(&1, own_page))
        |> Enum.flat_map(&session_errors(&1, after_us))
        |> Enum.sort_by(&{DateTime.to_unix(&1.at, :microsecond), &1.seq}, :desc)
        |> limit(Keyword.get(opts, :limit, 20))
        |> Enum.map(&recent_error/1)
    end
  end

  defp cursor(_all, nil), do: {0, nil}
  defp cursor(_all, %DateTime{} = at), do: {DateTime.to_unix(at, :microsecond), nil}

  # The page's root start: its own sessions are excluded, the rest is "after".
  defp cursor(all, sid) when is_binary(sid) do
    root = PageLookup.root(sid)

    case Enum.find(all, &(&1.sid == root)) do
      %Session{started_at: us} = session -> {us, session}
      nil -> :none
    end
  end

  defp cursor(_all, _other), do: :none

  defp own_page?(_session, nil), do: false
  defp own_page?(%Session{sid: sid}, %Session{sid: sid}), do: true

  # Only a request's connected mount belongs to it (like `with_children/3`): a
  # LiveView's navigated child is the next page.
  defp own_page?(%Session{kind: :live_view, parent: sid}, %Session{kind: :request, sid: sid}),
    do: true

  defp own_page?(_session, _root), do: false

  defp session_errors(%Session{} = session, after_us) do
    events = events(session.sid)

    events
    |> errors_of(owners(events, [session]))
    |> Enum.filter(&(DateTime.to_unix(&1.at, :microsecond) > after_us))
    |> Enum.map(&Map.put(&1, :path, session.path))
  end

  defp recent_error(error) do
    error
    |> error_item(&Map.take/2)
    |> Map.merge(Map.take(error, [:at, :path]))
    |> Map.put(:page_sid, PageLookup.root(error.sid))
  end

  # The tracer stores a message after the callbacks that followed it may have
  # been: by time then, by seq without messages.
  defp in_order(entries, []), do: Enum.sort_by(entries, & &1.seq)

  defp in_order(entries, _messages),
    do: Enum.sort_by(entries, &{DateTime.to_unix(&1.at, :microsecond), &1.seq})

  ## Transactions

  # Sessions that lost events: a silence in them may be a dropped query.
  defp incomplete(sessions) do
    for %Session{sid: sid, dropped: dropped, trimmed: trimmed} <- sessions,
        dropped > 0 or trimmed > 0,
        into: MapSet.new(),
        do: sid
  end

  defp lock_tag(nil), do: nil

  defp lock_tag(%{spec: spec} = lock),
    do: %{mode: spec.mode, tables: spec.tables, explicit: spec.explicit, row: lock.row}

  defp maybe_locks_only(transactions, true),
    do: Enum.filter(transactions, &(&1.locks != [] or &1.findings != []))

  defp maybe_locks_only(transactions, _all), do: transactions

  # Unknown times last.
  defp sort_transactions(transactions, :longest), do: by_time(transactions, :held_us)
  defp sort_transactions(transactions, :idle), do: by_time(transactions, :idle_us)
  defp sort_transactions(transactions, _time), do: transactions

  defp by_time(transactions, key),
    do: Enum.sort_by(transactions, &(Map.fetch!(&1, key) || -1), :desc)

  defp transaction_item(txn, owners, places, verbose?) do
    place = place(txn.event, places)
    stacktrace = txn.event.data[:stacktrace] || []

    item = %{
      sid: txn.sid,
      seq: txn.seq,
      end_seq: txn.end_seq,
      repo: module_name(txn.repo),
      at: datetime(txn.at),
      outcome: txn.outcome,
      partial: txn.partial,
      error: txn.error,
      error_kind: txn.error_kind,
      held_us: txn.held_us,
      sql_us: txn.sql_us,
      idle_us: txn.idle_us,
      open_for_us: txn.open_for_us,
      locks_note: txn.locks_note,
      longest_gap: txn.longest_gap && Map.take(txn.longest_gap, [:us, :after_seq]),
      queries: txn.count,
      locks: Enum.map(txn.locks, &lock_item/1),
      findings: Enum.map(txn.findings, &finding_item/1),
      retry_of: txn.retry_of,
      callback: place.callback,
      event: place.event,
      message: place.message,
      view: place.view,
      origin: origin(txn.event, owners),
      caller: QueryFrames.caller(stacktrace, places.patterns)
    }

    maybe_statements(item, txn, verbose?)
  end

  defp maybe_statements(item, txn, true),
    do: Map.put(item, :statements, Enum.map(txn.statements, &statement_item/1))

  defp maybe_statements(item, _txn, _brief), do: item

  defp statement_item(statement) do
    %{
      seq: statement.seq,
      at: datetime(statement.at),
      sql: statement.sql,
      params: statement.params,
      duration_us: statement.duration,
      rows: rows(statement.result),
      error: statement.error,
      transaction: statement.control
    }
  end

  # Never the raw params a lock is matched on.
  defp lock_item(%{spec: spec} = lock) do
    %{
      order: Map.get(lock, :order, 1),
      mode: spec.mode,
      explicit: spec.explicit,
      scope: spec.scope,
      tables: spec.tables,
      rows: lock.rows,
      row: lock.row,
      option: spec.option,
      seq: lock.seq,
      origin: lock.origin,
      requested_us: Map.get(lock, :requested_us),
      duration_us: lock.duration,
      held_us: Map.get(lock, :held_us),
      held_certain: Map.get(lock, :held_certain, true),
      released_by: Map.get(lock, :released_by),
      result: lock.result,
      sql: lock.sql
    }
  end

  defp finding_item(finding),
    do: Map.take(finding, [:kind, :certain, :text, :seqs, :transactions, :count])

  defp transaction_summary(built, owners, places, verbose?) do
    longest =
      built.transactions
      |> sort_transactions(:longest)
      |> Enum.take(@slowest)
      |> Enum.map(&transaction_item(&1, owners, places, false))

    %{
      count: length(built.transactions),
      with_locks: Enum.count(built.transactions, &(&1.locks != [])),
      longest: Enum.map(longest, &transaction_brief(&1, verbose?)),
      findings: built.findings |> Enum.take(@summary_findings) |> Enum.map(&finding_item/1),
      findings_total: length(built.findings)
    }
  end

  defp transaction_brief(transaction, true), do: transaction

  defp transaction_brief(transaction, _brief) do
    transaction
    |> Map.take([:sid, :seq, :outcome, :partial, :held_us, :idle_us, :open_for_us, :queries])
    |> Map.merge(Map.take(transaction, [:callback, :event, :origin]))
    |> Map.merge(%{
      locks:
        transaction.locks
        |> Enum.take(@summary_locks)
        |> Enum.map(&Map.take(&1, [:mode, :tables, :row, :held_us, :result])),
      locks_total: length(transaction.locks)
    })
  end

  # One read of each session, as `recent_errors/1`; places are built only for
  # the pages a shown finding is on.
  defp conflicts_of(sessions, after_us, limit) do
    events = Map.new(sessions, &{&1.sid, events(&1.sid)})

    queries =
      for {_sid, list} <- events,
          %Event{plugin: :ecto, kind: :query, at: at} = event <- list,
          at > after_us,
          do: event

    built = Transactions.build(queries, incomplete: incomplete(sessions))
    shown = limit(built.findings, limit)
    by_seq = Map.new(queries, &{&1.seq, &1})
    by_id = Map.new(built.transactions, &{&1.seq, &1})

    pages =
      for finding <- shown, side <- finding.sides, uniq: true do
        by_seq[side_seq(side)].sid
      end

    pages =
      for %Session{sid: sid} = session <- sessions, sid in pages, into: %{} do
        list = Map.fetch!(events, sid)

        {sid,
         %{
           path: session.path,
           page_sid: PageLookup.root(sid),
           owners: owners(list, [session]),
           places: places(list, [session])
         }}
      end

    conflicts =
      Enum.map(shown, fn finding ->
        sides = Enum.map(finding.sides, &lock_side(&1, by_seq, by_id, built.queries, pages))
        at = finding.seqs |> Enum.map(&by_seq[&1].at) |> Enum.max()

        finding |> finding_item() |> Map.merge(%{at: datetime(at), sides: sides})
      end)

    {conflicts, %{pages: length(sessions), transactions: length(built.transactions)}}
  end

  defp side_seq({:txn, _id, seq}), do: seq
  defp side_seq({:query, seq}), do: seq

  defp lock_side(side, by_seq, by_id, index, pages) do
    seq = side_seq(side)
    event = Map.fetch!(by_seq, seq)
    page = Map.fetch!(pages, event.sid)
    place = place(event, page.places)
    txn = side_transaction(side, by_id)

    %{
      sid: event.sid,
      page_sid: page.page_sid,
      path: page.path,
      seq: seq,
      txn: txn && txn.seq,
      outcome: txn && txn.outcome,
      held_us: txn && txn.held_us,
      callback: place.callback,
      event: place.event,
      message: place.message,
      view: place.view,
      origin: origin(event, page.owners),
      locks: side_locks(txn, Map.fetch!(index, seq))
    }
  end

  defp side_transaction({:txn, id, _seq}, by_id), do: Map.fetch!(by_id, id)
  defp side_transaction({:query, _seq}, _by_id), do: nil

  defp side_locks(nil, %{lock: nil}), do: []
  defp side_locks(nil, %{lock: lock}), do: [lock_item(lock)]
  defp side_locks(txn, _query), do: Enum.map(txn.locks, &lock_item/1)

  ## Reading the Store

  defp all_sessions do
    case PhoenixDevToolbar.enabled?() do
      true -> Label.inherit(Store.sessions())
      false -> []
    end
  rescue
    # The Store is not running (its tables are gone).
    ArgumentError -> []
  end

  # The sessions of a target and their events, ordered by seq (global).
  defp read(target, opts) do
    all = all_sessions()
    by_sid = Map.new(all, &{&1.sid, &1})

    sessions =
      target
      |> sids()
      |> Enum.flat_map(&List.wrap(by_sid[&1]))
      |> with_children(all, Keyword.get(opts, :children, true))
      |> Enum.uniq_by(& &1.sid)

    events =
      sessions
      |> Enum.flat_map(&events(&1.sid))
      |> Enum.sort_by(& &1.seq)

    {sessions, events}
  end

  defp sids(sid) when is_binary(sid), do: [sid]
  defp sids(%{sid: sid}) when is_binary(sid), do: [sid]
  defp sids(sids) when is_list(sids), do: Enum.filter(sids, &is_binary/1)

  defp with_children(sessions, _all, false), do: sessions

  defp with_children(sessions, all, true) do
    Enum.flat_map(sessions, fn
      %Session{kind: :request, sid: sid} = request ->
        children = for %Session{kind: :live_view, parent: ^sid} = child <- all, do: child
        [request | Enum.sort_by(children, & &1.started_at)]

      session ->
        [session]
    end)
  end

  defp events(sid) do
    Store.events(sid)
  rescue
    ArgumentError -> []
  end

  defp matches?(%Session{} = session, opts) do
    Enum.all?(opts, fn
      {:path, %Regex{} = regex} -> is_binary(session.path) and Regex.match?(regex, session.path)
      {:path, path} -> session.path == path
      {:view, view} -> session.view == view
      {:kind, kind} -> session.kind == kind
      {:label, label} -> session.label == label
      _other -> true
    end)
  end

  defp since(sessions, _all, nil), do: sessions

  defp since(sessions, _all, %DateTime{} = cursor),
    do: after_us(sessions, DateTime.to_unix(cursor, :microsecond))

  defp since(sessions, all, sid) when is_binary(sid) do
    root = PageLookup.root(sid)

    case Enum.find(all, &(&1.sid == root)) do
      %Session{started_at: us} -> after_us(sessions, us)
      nil -> []
    end
  end

  defp since(_sessions, _all, _other), do: []

  defp after_us(sessions, us), do: Enum.filter(sessions, &(&1.started_at > us))

  defp limit(sessions, limit) when is_integer(limit) and limit >= 0,
    do: Enum.take(sessions, limit)

  defp limit(sessions, _limit), do: sessions

  defp threshold(opts) do
    Keyword.get_lazy(opts, :threshold, fn ->
      Collector.plugins() |> List.keyfind(Plugins.Ecto, 0) |> ecto_threshold()
    end)
  end

  defp ecto_threshold({Plugins.Ecto, config}), do: Plugins.Ecto.n_plus_one(config)
  defp ecto_threshold(nil), do: Plugins.Ecto.n_plus_one(nil)

  defp caller_patterns do
    case List.keyfind(Collector.plugins(), Plugins.Ecto, 0) do
      {Plugins.Ecto, config} -> Plugins.Ecto.caller_modules(config)
      nil -> Plugins.Ecto.caller_modules(nil)
    end
  end

  ## Shapes

  defp session(%Session{} = session) do
    %{
      sid: session.sid,
      kind: session.kind,
      parent: session.parent,
      view: session.view,
      path: session.path,
      label: session.label,
      owner: session.owner,
      started_at: datetime(session.started_at),
      events: session.count,
      dropped: session.dropped,
      trimmed: session.trimmed
    }
  end

  defp queries_of(events, owners, places, threshold, index) do
    flagged = flagged(events, threshold)

    for %Event{plugin: :ecto, kind: :query, data: data} = event <- events do
      place = place(event, places)
      stacktrace = data[:stacktrace] || []
      in_txn = Map.get(index, event.seq, %{txn: nil, lock: nil})

      %{
        sid: event.sid,
        seq: event.seq,
        span: event.span,
        at: datetime(event.at),
        duration_us: event.duration,
        repo: module_name(data[:repo]),
        sql: data[:sql],
        params: data[:params],
        source: data[:source],
        rows: rows(data[:result]),
        error: query_error(data[:result]),
        times: data[:times] || %{},
        origin: origin(event, owners),
        caller: QueryFrames.caller(stacktrace, places.patterns),
        callback: place.callback,
        message: place.message,
        event: place.event,
        owner: module_name(place.component || place.view),
        dead_render?: dead_render?(places, event.sid, place),
        noise: QueryFrames.noise(data),
        transaction: QueryFrames.transaction(data),
        stacktrace: stacktrace,
        n_plus_one?: MapSet.member?(flagged, event.seq),
        txn: in_txn.txn,
        lock: lock_tag(in_txn.lock)
      }
    end
  end

  defp dead_render?(%{sessions: sessions}, sid, place) do
    match?(%{^sid => {:request, _view}}, sessions) and place.callback != :request
  end

  defp failed(queries), do: Enum.count(queries, &(&1.error != nil))

  # {transaction statements, the rest}: control statements are not queries.
  defp split_control(queries), do: Enum.split_with(queries, &(&1.transaction != nil))

  # The query events counts and times are made of (transaction statements not).
  defp counted_queries(events) do
    for %Event{plugin: :ecto, kind: :query, data: data} = event <- events,
        QueryFrames.transaction(data) == nil,
        do: event
  end

  # {noise, counted}: framework queries are counted apart.
  defp noise(queries), do: Enum.split_with(queries, &is_binary(&1.noise))

  # Where the queries ran: the callback (first) or render owning each
  # {sid, span}, the session kinds and views for the others, and the caller
  # patterns of the Ecto plugin.
  defp places(events, sessions) do
    owned =
      for %Event{plugin: :live_view, kind: kind, data: data} = event <- events,
          kind in [:callback, :render],
          reduce: %{} do
        acc ->
          Map.put_new(acc, {event.sid, event.span}, %{
            seq: event.seq,
            view: data[:view],
            component: data[:component],
            callback: if(kind == :render, do: :render, else: data[:callback]),
            event: data[:event],
            message: nil,
            kind: kind
          })
      end

    # A callback wins over a render of the same span.
    callbacks =
      for {key, %{kind: :callback} = place} <- owned, into: %{}, do: {key, place}

    %{
      spans: Map.merge(owned, callbacks),
      sessions: Map.new(sessions, &{&1.sid, {&1.kind, &1.view}}),
      joined: Messages.join(events),
      patterns: caller_patterns()
    }
  end

  # Where a query ran: its traced message, else its span's owner.
  defp place(%Event{sid: sid, span: span, seq: seq, data: data}, %{joined: joined} = places) do
    case joined do
      %{^seq => message} -> message_place(message)
      _no_message -> place_of(sid, span, data[:caller?] == true, places)
    end
  end

  defp message_place(%Event{seq: seq, data: data}) do
    %{
      seq: seq,
      view: data[:view],
      component: data[:component],
      callback: data.callback,
      event: nil,
      message: data.message
    }
  end

  defp place_of(sid, span, caller?, %{spans: spans, sessions: sessions}) do
    case spans do
      %{{^sid, ^span} => place} -> place
      _unowned -> unowned(Map.get(sessions, sid), caller?)
    end
  end

  defp unowned({:live_view, view}, caller?),
    do: unowned_place(view, inferred_callback(caller?))

  defp unowned(_request, _caller?), do: unowned_place(nil, :request)

  defp unowned_place(view, callback),
    do: %{seq: nil, view: view, component: nil, callback: callback, event: nil, message: nil}

  # The seqs the Ecto tab tags N+1: the same fold, Clear markers included.
  defp flagged(events, threshold) do
    {_state, flagged} =
      events
      |> Enum.filter(&(&1.plugin == :ecto))
      |> Enum.reduce({NPlusOne.new(threshold), MapSet.new()}, fn event, {state, flagged} ->
        case NPlusOne.add(state, event) do
          {state, :ok} -> {state, flagged}
          {state, _detected} -> {state, MapSet.put(flagged, event.seq)}
        end
      end)

    flagged
  end

  defp n_plus_one_of(events, places, threshold) do
    ecto = Enum.filter(events, &(&1.plugin == :ecto))

    groups =
      ecto
      |> Enum.reduce(NPlusOne.new(threshold), fn event, state ->
        {state, _result} = NPlusOne.add(state, event)
        state
      end)
      |> NPlusOne.groups()

    by_key =
      case groups do
        [] ->
          %{}

        _groups ->
          for(%Event{kind: :query} = e <- ecto, do: e) |> Enum.group_by(&NPlusOne.group_key/1)
      end

    Enum.map(groups, fn group ->
      group
      |> Map.take([:sql, :origin, :count, :callbacks, :sids])
      |> Map.put(:ran_in, ran_in(group.spans, Map.get(by_key, group.key, []), places))
      |> Map.put(:callers, callers(group, Map.get(by_key, group.key, []), places.patterns))
    end)
  end

  @ran_in 10

  # One entry per callback span, or per traced message of a span: several
  # messages can share the span the detector counted in.
  defp ran_in(spans, queries, places) do
    by_span = Enum.group_by(queries, &{&1.sid, &1.span})

    spans
    |> Enum.flat_map(fn %{sid: sid, span: span} = entry ->
      ran_in_span(entry, Map.get(by_span, {sid, span}, []), places)
    end)
    |> Enum.take(@ran_in)
  end

  defp ran_in_span(entry, queries, %{joined: joined} = places) do
    {traced, rest} = Enum.split_with(queries, &is_map_key(joined, &1.seq))

    case traced do
      [] -> [ran_in_entry(entry, places)]
      _messages -> ran_in_messages(traced, entry, joined) ++ ran_in_rest(rest, entry, places)
    end
  end

  # Newest message first, as the spans are.
  defp ran_in_messages(queries, %{sid: sid, span: span}, joined) do
    queries
    |> Enum.group_by(&joined[&1.seq])
    |> Enum.sort_by(fn {message, _queries} -> -message.seq end)
    |> Enum.map(fn {message, own} ->
      message
      |> message_place()
      |> Map.merge(%{sid: sid, span: span, count: length(own)})
    end)
  end

  defp ran_in_rest([], _entry, _places), do: []

  defp ran_in_rest(rest, entry, places),
    do: [ran_in_entry(%{entry | count: length(rest)}, places)]

  defp ran_in_entry(%{sid: sid, span: span, caller?: caller?, count: count}, places) do
    sid
    |> place_of(span, caller?, places)
    |> Map.take([:seq, :view, :component, :callback, :event, :message])
    |> Map.merge(%{sid: sid, span: span, count: count})
  end

  # The caller frames of the group's repetitions, in the spans it repeated in.
  defp callers(group, queries, patterns) do
    spans = MapSet.new(group.spans, &{&1.sid, &1.span})

    queries
    |> Enum.filter(&MapSet.member?(spans, {&1.sid, &1.span}))
    |> Enum.map(&QueryFrames.caller(&1.data[:stacktrace] || [], patterns))
    |> Enum.reject(&is_nil/1)
    |> Enum.frequencies()
    |> Enum.sort_by(fn {frame, count} -> {-count, frame} end)
    |> Enum.take(@n_plus_one_callers)
    |> Enum.map(fn {frame, count} -> %{frame: frame, count: count} end)
  end

  # The real callbacks and the traced messages.
  defp callbacks_of(events, joined),
    do: real_callbacks_of(events) ++ messages_of(events, joined)

  defp real_callbacks_of(events) do
    db = query_time_by_span(events)

    for %Event{plugin: :live_view, kind: :callback, data: data} = event <- events do
      {queries, query_us} = Map.get(db, {event.sid, event.span}, {0, 0})

      %{
        sid: event.sid,
        seq: event.seq,
        span: event.span,
        at: datetime(event.at),
        duration_us: event.duration,
        callback: data[:callback],
        view: data[:view],
        component: data[:component],
        id: data[:id],
        inferred: false,
        origin: nil,
        event: data[:event],
        message: nil,
        params: data[:params],
        changes: data[:changes],
        queries: queries,
        query_us: query_us,
        error: data[:error]
      }
    end
  end

  defp messages_of(events, joined) do
    queries =
      events
      |> counted_queries()
      |> Enum.filter(&is_map_key(joined, &1.seq))
      |> Enum.group_by(&joined[&1.seq].seq)

    for %Event{data: data} = event <- Messages.messages(events) do
      own = Map.get(queries, event.seq, [])

      %{
        sid: event.sid,
        seq: event.seq,
        span: nil,
        at: datetime(event.at),
        duration_us: event.duration,
        callback: data.callback,
        view: data[:view],
        component: data[:component],
        id: nil,
        inferred: false,
        origin: nil,
        event: nil,
        message: data.message,
        params: nil,
        changes: nil,
        queries: length(own),
        query_us: total(own),
        error: crash_text(data[:crashed?])
      }
    end
  end

  defp crash_text(true), do: "crashed"
  defp crash_text(_false), do: nil

  # Queries of LiveView sessions that no callback, render or traced message owns.
  defp orphans_of(events, sessions, joined) do
    live = for %Session{kind: :live_view, sid: sid} <- sessions, into: MapSet.new(), do: sid

    owned =
      for %Event{plugin: :live_view, kind: kind} = event <- events,
          kind in [:callback, :render],
          into: MapSet.new(),
          do: {event.sid, event.span}

    for event <- counted_queries(events),
        MapSet.member?(live, event.sid),
        not MapSet.member?(owned, {event.sid, event.span}),
        not is_map_key(joined, event.seq),
        do: event
  end

  defp unattributed(orphans, owners) do
    origins =
      orphans
      |> Enum.group_by(&origin(&1, owners))
      |> Enum.map(fn {origin, queries} ->
        %{origin: origin, count: length(queries), total_us: total(queries)}
      end)
      |> Enum.sort_by(& &1.total_us, :desc)
      |> Enum.take(@unattributed_origins)

    %{count: length(orphans), total_us: total(orphans), origins: origins}
  end

  # First stacktrace frame, else the task's function, else the callback that
  # owns the query's `{sid, span}` (a Task child shares its caller's span), else
  # the session's view for a task query no callback owns (`start_async` runs
  # after its callback ended).
  defp origin(%Event{data: data} = event, owners) do
    List.first(data[:stacktrace] || []) || data[:initial_call] ||
      task_origin(data[:caller?], Map.get(owners, {event.sid, event.span}) || owners[event.sid])
  end

  defp task_origin(false, _owner), do: nil
  defp task_origin(_caller?, nil), do: nil
  defp task_origin(_caller?, view) when is_atom(view), do: "task in #{inspect(view)}"

  defp task_origin(_caller?, %{view: view, callback: callback} = data) do
    base = "task in #{inspect(data[:component] || view)}.#{callback}"

    case data[:event] do
      event when is_binary(event) -> base <> ~s( "#{event}")
      _none -> base
    end
  end

  defp owners(events, sessions) do
    views =
      for %{sid: sid, view: view} <- sessions, view, into: %{}, do: {sid, view}

    for %Event{plugin: :live_view, kind: :callback, data: data} = event <- events,
        into: views,
        do: {{event.sid, event.span}, data}
  end

  # One `handle_info` stand-in per burst of orphan queries (a span, split on gaps).
  defp inferred_of(events, sessions, joined) do
    views = Map.new(sessions, &{&1.sid, &1.view})
    owners = owners(events, sessions)

    events
    |> orphans_of(sessions, joined)
    |> Enum.group_by(&{&1.sid, &1.span, &1.data[:caller?] == true})
    |> Enum.flat_map(fn {{_sid, _span, caller?}, queries} ->
      queries |> bursts() |> Enum.map(&{caller?, &1})
    end)
    |> Enum.map(fn {caller?, [first | _] = burst} ->
      %{
        sid: first.sid,
        seq: first.seq,
        span: first.span,
        at: datetime(first.at),
        duration_us: nil,
        callback: inferred_callback(caller?),
        inferred: true,
        origin: origin(first, owners),
        view: views[first.sid],
        component: nil,
        id: nil,
        event: nil,
        message: nil,
        params: nil,
        changes: nil,
        queries: length(burst),
        query_us: total(burst),
        error: nil
      }
    end)
  end

  # Queries of a task (`start_async`, `assign_async`, `Task.start`) come from
  # the caller's pid, the others from the LiveView process (`handle_info`).
  defp inferred_callback(true), do: :async
  defp inferred_callback(false), do: :handle_info

  defp bursts(queries) do
    queries
    |> Enum.sort_by(& &1.seq)
    |> Enum.chunk_while(
      [],
      fn
        query, [] ->
          {:cont, [query]}

        query, [last | _] = acc ->
          if query.at - last.at > @burst_gap_us do
            {:cont, Enum.reverse(acc), [query]}
          else
            {:cont, [query | acc]}
          end
      end,
      fn
        [] -> {:cont, []}
        acc -> {:cont, Enum.reverse(acc), []}
      end
    )
  end

  defp query_time_by_span(events) do
    for event <- counted_queries(events), reduce: %{} do
      acc ->
        Map.update(acc, {event.sid, event.span}, {1, event.duration || 0}, fn {n, us} ->
          {n + 1, us + (event.duration || 0)}
        end)
    end
  end

  defp request_of(events) do
    dispatch = find(events, :dispatch)
    response = find(events, :response)

    case {dispatch, response} do
      {nil, nil} ->
        nil

      _found ->
        data = Map.merge(data(dispatch), data(response))

        %{
          method: data[:method],
          path: data[:path],
          route: data[:route],
          handler: data[:handler],
          status: data[:status],
          duration_us: duration(response) || duration(dispatch)
        }
    end
  end

  defp find(events, kind), do: Enum.find(events, &(&1.plugin == :request and &1.kind == kind))

  defp data(nil), do: %{}
  defp data(%Event{data: data}), do: data

  defp duration(nil), do: nil
  defp duration(%Event{duration: duration}), do: duration

  defp errors_of(events, owners), do: Enum.flat_map(events, &error(&1, owners))

  defp error(%Event{plugin: :request, kind: :exception, data: data} = event, _owners),
    do: [error(event, :request, data[:error], data[:stacktrace], event.data[:origin])]

  defp error(%Event{plugin: :live_view, kind: kind, data: %{error: message}} = event, _owners)
       when kind in [:callback, :render] and is_binary(message),
       do: [error(event, :live_view, message, event.data[:stacktrace], event.data[:origin])]

  defp error(
         %Event{plugin: :ecto, kind: :query, data: %{result: {:error, message}}} = event,
         owners
       ),
       do: [error(event, :ecto, message, event.data[:stacktrace], origin(event, owners))]

  defp error(%Event{plugin: :telemetry, kind: :exception, data: data} = event, _owners),
    do: [error(event, :telemetry, telemetry_message(data), data[:stacktrace], nil)]

  defp error(_event, _owners), do: []

  defp telemetry_message(%{name: name} = data),
    do: dotted(name) <> ": " <> (data[:error] || "exception")

  defp error(event, source, message, stacktrace, origin) do
    %{
      sid: event.sid,
      seq: event.seq,
      at: datetime(event.at),
      source: source,
      message: to_string(message),
      stacktrace: stacktrace || [],
      origin: origin || List.first(stacktrace || [])
    }
    |> maybe_stack_args(event.data[:stack_args], Collector.stack_args())
  end

  # Call arguments reach agents only when the developer asked (ADR 03).
  defp maybe_stack_args(error, args, %{agents: true}) when is_list(args),
    do: Map.put(error, :stack_args, args)

  defp maybe_stack_args(error, _args, _settings), do: error

  ## Helpers

  defp brief_fun(true), do: fn item, _keys -> item end
  defp brief_fun(_other), do: &Map.take/2

  defp error_item(error, brief) do
    brief.(error, [:seq, :sid, :source, :message])
    |> maybe_origin(error)
  end

  defp maybe_origin(%{stacktrace: _} = full, _error), do: full

  defp maybe_origin(item, error), do: Map.put(item, :origin, error.origin)

  defp slowest(items) do
    items |> Enum.sort_by(&(&1.duration_us || 0), :desc) |> Enum.take(@slowest)
  end

  defp total(items), do: items |> Enum.map(&(duration_us(&1) || 0)) |> Enum.sum()

  defp duration_us(%Event{duration: duration}), do: duration
  defp duration_us(%{duration_us: duration}), do: duration

  defp rows({:ok, rows}), do: rows
  defp rows(_result), do: nil

  defp query_error({:error, message}), do: to_string(message)
  defp query_error(_result), do: nil

  defp module_name(nil), do: nil
  defp module_name(module) when is_atom(module), do: inspect(module)

  defp datetime(us) when is_integer(us), do: DateTime.from_unix!(us, :microsecond)

  defp telemetry_item(%Event{data: data} = event) do
    %{
      sid: event.sid,
      seq: event.seq,
      span: event.span,
      at: datetime(event.at),
      name: dotted(data.name),
      kind: event.kind,
      duration_us: event.duration,
      measurements: data[:measurements] || %{},
      metadata: data[:metadata] || %{},
      error: data[:error],
      stacktrace: data[:stacktrace] || []
    }
  end

  defp telemetry_summary(events) do
    items = for %Event{plugin: :telemetry} = event <- events, do: telemetry_item(event)

    by_name =
      items
      |> Enum.group_by(& &1.name)
      |> Enum.map(fn {name, group} ->
        %{
          name: name,
          count: length(group),
          total_us: total(group),
          errors: Enum.count(group, &(&1.kind == :exception))
        }
      end)
      |> Enum.sort_by(&{-&1.total_us, -&1.count, &1.name})
      |> Enum.take(@slowest)

    %{count: length(items), errors: Enum.count(items, &(&1.kind == :exception)), by_name: by_name}
  end

  defp dotted(name) when is_list(name), do: Enum.map_join(name, ".", &to_string/1)
end

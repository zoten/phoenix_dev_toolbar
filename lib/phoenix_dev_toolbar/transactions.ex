defmodule PhoenixDevToolbar.Transactions do
  @moduledoc false
  # Transactions, their locks and what went wrong with them (ADR 20): a pure
  # fold over stored Ecto query events, run at read time.
  #
  # Ecto inside a transaction has no `queue_time`, `begin` always has one. So
  # per {sid, process, repo}, in seq order, the unqueued statements after a
  # `begin` belong to it until `commit` or `rollback`; a queued one proves the
  # connection was given back.
  #
  # Nothing here claims what was not captured: unknown times are nil, and a
  # finding that is an inference says `certain: false`.

  alias PhoenixDevToolbar.Event
  alias PhoenixDevToolbar.Locks
  alias PhoenixDevToolbar.QueryFrames
  alias PhoenixDevToolbar.Transactions.Findings
  alias PhoenixDevToolbar.Truncate

  @txn_findings 5
  # The ids one lock is matched by; more reads as unknown.
  @lock_ids 50
  @shown_ids 2
  # A gap this long with locks held is reported (see Findings).
  @idle_us 100_000
  @no_locks "Locks are read for Postgres repos only."
  # Only Postgres' own refusal of a later statement proves an aborted transaction.
  @aborted "(in_failed_sql_transaction)"
  # How an error says the session is over, taking its locks with it.
  @session_over ~r/\A(?:FATAL|PANIC) |\((?:admin_shutdown|idle_session_timeout|idle_in_transaction_session_timeout)\)|(?:tcp|ssl) (?:recv|send|connect)|connection (?:is )?(?:closed|not available)|closed the connection/
  # Frames of a process whose query is running now.
  @in_query [Postgrex.Protocol, DBConnection.Holder]
  @cut_marks ["[REDACTED]", "…", "...", "[truncated]"]

  @type kind ::
          :deadlock
          | :lock_timeout
          | :serialization
          | :waited
          | :opposite_order
          | :session_advisory
          | :lock_outside_transaction
          | :held_idle

  @type outcome :: :commit | :rollback | :open | :lost

  @typedoc "One lock of a transaction, with what matching it needs (never output)."
  @type lock :: map()

  @type transaction :: map()

  @typedoc """
  `seqs` are the queries the sentence talks about, `transactions` the `seq` of
  their transactions (the `begin`), `count` how many times the pattern was seen.
  """
  @type finding :: %{
          kind: kind(),
          certain: boolean(),
          text: String.t(),
          seqs: [pos_integer()],
          transactions: [pos_integer()],
          count: pos_integer()
        }

  @type t :: %{
          transactions: [transaction()],
          findings: [finding()],
          queries: %{pos_integer() => %{txn: pos_integer() | nil, lock: lock() | nil}}
        }

  @doc """
  The transactions of the Ecto query events in `events` (others are ignored),
  oldest first, every finding (most severe first) and, per query seq, its
  transaction and first lock.

  `incomplete:` is a `MapSet` of the sids that lost events: a silence there may
  be a dropped query, so `held_idle` is not certain. For transactions still open:
  `now:` (system microseconds), `open?:` (whether a process still lives) and
  `idle?:` (whether it is running no query now).
  """
  @spec build([Event.t()], keyword()) :: t()
  def build(events, opts \\ []) do
    incomplete = Keyword.get_lazy(opts, :incomplete, &MapSet.new/0)
    {transactions, loose} = group(statements(events))
    transactions = still_open(transactions, opts)
    findings = Findings.build(transactions, loose, incomplete)

    %{
      transactions: attach(transactions, findings),
      findings: Enum.map(findings, &Map.drop(&1, [:ids, :weight])),
      queries: index_of(transactions, loose)
    }
  end

  # The transactions and the statements outside any, both oldest first.
  defp group(statements) do
    {transactions, loose} =
      statements
      |> Enum.group_by(&{&1.sid, &1.pid, &1.repo})
      |> Enum.reduce({[], []}, fn {_group, list}, {transactions, loose} ->
        {own, outside} = fold(list)
        {link_retries(own) ++ transactions, outside ++ loose}
      end)

    {Enum.sort_by(transactions, & &1.seq), Enum.sort_by(loose, & &1.seq)}
  end

  @doc """
  Per query seq, its transaction and first lock: the grouping of `build/2`
  without the findings.
  """
  @spec index([Event.t()]) :: %{pos_integer() => %{txn: pos_integer() | nil, lock: lock() | nil}}
  def index(events) do
    {transactions, loose} = group(statements(events))
    index_of(transactions, loose)
  end

  ## Open now

  # How long an open transaction of a live process has been open, and the
  # silence since its last statement when that process runs no query.
  defp still_open(transactions, opts) do
    now = Keyword.get_lazy(opts, :now, fn -> System.system_time(:microsecond) end)
    open? = Keyword.get(opts, :open?, &alive?/1)
    idle? = Keyword.get(opts, :idle?, &idle?/1)

    Enum.map(transactions, fn
      %{outcome: :open, began: began, pid: pid} = txn when is_integer(began) ->
        case open?.(pid) do
          true -> %{txn | open_for_us: max(now - began, 0), so_far: so_far(txn, now, idle?)}
          false -> txn
        end

      txn ->
        txn
    end)
  end

  defp so_far(%{statements: statements, pid: pid}, now, idle?) do
    last = List.last(statements)

    case now - last.at >= @idle_us and idle?.(pid) do
      true -> %{us: now - last.at, after_seq: last.seq, at: last.at, so_far: true}
      false -> nil
    end
  end

  defp alive?(pid) when is_pid(pid), do: node(pid) == node() and Process.alive?(pid)
  defp alive?(_pid), do: false

  # Telemetry tells of a query once it ended: the stack tells of one running.
  defp idle?(pid) when is_pid(pid) do
    case Process.info(pid, :current_stacktrace) do
      {:current_stacktrace, frames} -> not Enum.any?(frames, &(elem(&1, 0) in @in_query))
      nil -> false
    end
  end

  defp idle?(_pid), do: false

  ## Statements

  # Each event with its parsed locks. SQL is parsed once however often it runs.
  defp statements(events) do
    {statements, _cache} =
      events
      |> Enum.filter(&query?/1)
      |> Enum.sort_by(& &1.seq)
      |> Enum.map_reduce(%{}, &statement/2)

    Enum.reject(statements, &is_nil/1)
  end

  defp query?(%Event{plugin: :ecto, kind: :query, data: data}), do: is_map(data)
  defp query?(_event), do: false

  defp statement(%Event{data: data} = event, cache) do
    {{noise, control}, cache} =
      cached(cache, {:kind, data[:sql], data[:stacktrace]}, fn ->
        {QueryFrames.noise(data), QueryFrames.transaction(data)}
      end)

    {setting, cache} = cached(cache, {:setting, data[:sql]}, fn -> setting(data[:sql]) end)

    case noise do
      "check_repo_status" ->
        {nil, cache}

      _counted ->
        {row_locks?, cache} =
          cached(cache, {:repo, data[:repo]}, fn -> row_locks?(data[:repo]) end)

        {parsed, cache} = parsed(cache, row_locks?, data[:sql], data[:sql_tail])
        statement = build_statement(event, control, parsed)
        {Map.merge(statement, %{setting: setting, row_locks?: row_locks?}), cache}
    end
  end

  defp parsed(cache, false, _sql, _tail), do: {Locks.parse(nil), cache}

  defp parsed(cache, true, sql, tail),
    do: cached(cache, {sql, tail}, fn -> Locks.parse(sql, tail) end)

  defp cached(cache, key, compute) do
    case cache do
      %{^key => value} ->
        {value, cache}

      _missing ->
        value = compute.()
        {value, Map.put(cache, key, value)}
    end
  end

  # Locks are read as Postgres takes them, so for its repos only.
  defp row_locks?(repo) when is_atom(repo) do
    Code.ensure_loaded?(repo) and function_exported?(repo, :__adapter__, 0) and
      repo.__adapter__() == Ecto.Adapters.Postgres
  end

  defp row_locks?(_repo), do: false

  # Savepoints and `search_path`, which change what a transaction's locks mean.
  @savepoint_sql ~r/\A\s*savepoint\s+"?([\w$]{1,64})"?\s*;?\s*\z/i
  @rollback_to_sql ~r/\A\s*rollback(?:\s+(?:work|transaction))?\s+to(?:\s+savepoint)?\s+"?([\w$]{1,64})"?\s*;?\s*\z/i
  @release_sql ~r/\A\s*release(?:\s+savepoint)?\s+"?([\w$]{1,64})"?\s*;?\s*\z/i
  @search_path_sql ~r/\A\s*set\s+(?:local\s+|session\s+)?search_path(?:\s+to\s+|\s*=\s*)([^;]{1,200}?)\s*;?\s*\z/i

  @set_config_sql ~r/set_config\s*\(\s*'search_path'\s*,\s*(?:'([^']{0,200})')?/i

  defp setting(sql) when is_binary(sql) and byte_size(sql) <= 300 do
    set_config(Regex.run(@set_config_sql, sql, capture: :all_but_first)) || statement_setting(sql)
  end

  defp setting(_sql), do: nil

  # A path given as a param is not read: nothing after it is matched.
  defp set_config(nil), do: nil
  defp set_config([path]), do: {:search_path, path_text(path)}
  defp set_config([]), do: {:search_path, :unknown}

  defp path_text(path), do: path |> String.downcase() |> String.replace(~r/["'\s]/, "")

  defp statement_setting(sql) do
    Enum.find_value(
      [
        savepoint: @savepoint_sql,
        rollback_to: @rollback_to_sql,
        release: @release_sql,
        search_path: @search_path_sql
      ],
      fn {kind, regex} ->
        case Regex.run(regex, sql, capture: :all_but_first) do
          [value] when kind == :search_path -> {kind, path_text(value)}
          [value] -> {kind, String.downcase(value)}
          nil -> nil
        end
      end
    )
  end

  defp build_statement(%Event{data: data} = event, control, parsed) do
    duration = event.duration || 0
    queue = queue_time(data[:times])
    result = data[:result]
    error = error_text(result)

    %{
      event: event,
      sid: event.sid,
      seq: event.seq,
      pid: pid(data[:pids]),
      repo: data[:repo],
      sql: data[:sql],
      params: data[:params],
      at: event.at,
      duration: duration,
      # The statement itself started here: the pool wait is over.
      started: event.at - max(duration - (queue || 0), 0),
      queued?: queue != nil,
      control: control,
      error: error,
      error_kind: error_kind(error),
      server_error?: server_error?(error),
      result: result,
      writes?: parsed.writes?,
      origin: origin(data),
      locks: locks(parsed.locks, data, event),
      unlocks: parsed.unlocks
    }
  end

  # The database's own words; anything else may not have reached it.
  defp server_error?(nil), do: false
  defp server_error?(message), do: String.starts_with?(message, ["ERROR ", "FATAL ", "PANIC "])

  defp queue_time(%{queue_time: queue}) when is_integer(queue), do: queue
  defp queue_time(_times), do: nil

  defp pid([pid | _]), do: pid
  defp pid(_pids), do: nil

  defp origin(%{stacktrace: [frame | _]}) when is_binary(frame), do: frame
  defp origin(_data), do: nil

  defp error_text({:error, message}) when is_binary(message), do: message
  defp error_text({:error, reason}), do: inspect(reason, limit: 5)
  defp error_text(_result), do: nil

  defp error_kind(nil), do: nil

  defp error_kind(message) do
    cond do
      String.contains?(message, "(deadlock_detected)") -> :deadlock
      String.contains?(message, "(lock_not_available)") -> :lock_timeout
      String.contains?(message, "(serialization_failure)") -> :serialization
      String.contains?(message, "(query_canceled)") -> :statement_timeout
      true -> :other
    end
  end

  ## Locks

  defp locks(specs, data, event) do
    identity = identity(data)

    Enum.map(specs, fn spec ->
      ids = named_ids(spec, data)

      %{
        spec: spec,
        seq: event.seq,
        sql: data[:sql],
        rows: data[:params],
        origin: origin(data),
        duration: event.duration || 0,
        at: event.at,
        result: lock_result(spec, data[:result]),
        identity: identity,
        row_key: row_key(spec, data, identity),
        ids: ids,
        others: others(spec, data),
        row: row(ids),
        path: nil,
        released_by: nil,
        until: nil,
        held_certain: true,
        doubt: nil
      }
    end)
  end

  defp lock_result(_spec, {:error, _}), do: :failed
  defp lock_result(%{option: :try}, _result), do: :unknown
  # LOCK TABLE has no rows to count.
  defp lock_result(%{scope: :table}, _result), do: :acquired
  # The row count is the top level's: it says less of the levels below.
  defp lock_result(%{counted: :all}, {:ok, 0}), do: :none
  defp lock_result(_spec, {:ok, 0}), do: :unknown
  defp lock_result(%{counted: :no}, _result), do: :unknown
  defp lock_result(_spec, _result), do: :acquired

  # What the query's params were, as far as it can be told: the raw ones kept
  # for EXPLAIN, else a preview with nothing cut or redacted.
  defp identity(%{explain: {:ok, raw}}), do: {:raw, raw}

  defp identity(%{params: params}) when is_binary(params) do
    case String.contains?(params, @cut_marks) do
      true -> nil
      false -> {:preview, params}
    end
  end

  defp identity(_data), do: nil

  # Equal keys mean the same rows: the same whole SQL with the same params.
  # SKIP LOCKED takes different rows by design.
  defp row_key(%{scope: scope}, _data, _identity)
       when scope in [:advisory_xact, :advisory_session],
       do: nil

  defp row_key(%{option: :skip_locked}, _data, _identity), do: nil
  defp row_key(_spec, _data, nil), do: nil
  defp row_key(_spec, %{sql_tail: _}, _identity), do: nil

  defp row_key(_spec, %{sql: sql}, identity) when is_binary(sql) do
    case String.ends_with?(sql, " [truncated]") do
      true -> nil
      false -> {sql, identity}
    end
  end

  defp row_key(_spec, _data, _identity), do: nil

  ## The rows, by id

  # The ids the statement surely names, in one form whatever wrote them, or nil.
  # A cut statement's WHERE may go on.
  defp named_ids(%{ids: nil}, _data), do: nil
  defp named_ids(%{ids: values}, data), do: values_of(values, data)

  # The other columns it compares, whose values can tell two rows apart.
  # Only `*_id` columns (a tenant): a version or a status changes over time on
  # one row.
  defp others(%{others: others}, data) do
    for {column, values} <- others,
        String.ends_with?(column, "_id"),
        found = values_of(values, data),
        found != nil,
        into: %{},
        do: {column, MapSet.new(found)}
  end

  defp values_of(_values, %{sql_tail: _}), do: nil

  defp values_of(values, data) do
    with false <- String.ends_with?(data[:sql], " [truncated]"),
         {:ok, found} <- resolve(values, data),
         true <- found != [] and length(found) <= @lock_ids do
      found |> Enum.uniq() |> Enum.sort()
    else
      _unknown -> nil
    end
  end

  defp resolve(values, data) do
    Enum.reduce_while(values, {:ok, []}, fn value, {:ok, acc} ->
      case found(value, data) do
        {:ok, ids} -> {:cont, {:ok, ids ++ acc}}
        :error -> {:halt, :error}
      end
    end)
  end

  defp found({:literal, value}, _data), do: canonical_all([value])

  defp found({:param, position}, data) do
    case param(data, position) do
      {:ok, value} -> canonical_all([value])
      :error -> :error
    end
  end

  defp found({:any, position}, data) do
    case param(data, position) do
      {:ok, list} when is_list(list) -> canonical_all(list)
      _other -> :error
    end
  end

  # A SELECT's params are all kept for EXPLAIN, a write's last ones apart. Both
  # are what the database got (dumped), not what the host's code passed.
  defp param(%{explain: {:ok, raw}}, position), do: Enum.fetch(raw, position - 1)

  defp param(%{where_params: kept}, position) do
    case List.keyfind(kept, position, 0) do
      {_position, value} -> {:ok, value}
      nil -> :error
    end
  end

  defp param(_data, _position), do: :error

  defp canonical_all(values) do
    ids = Enum.map(values, &canonical/1)

    case :error in ids do
      true -> :error
      false -> {:ok, ids}
    end
  end

  # A UUID written in the SQL is the 16 bytes a param carries, and `'5'` is 5.
  defp canonical(
         <<a::binary-8, ?-, b::binary-4, ?-, c::binary-4, ?-, d::binary-4, ?-, e::binary-12>> =
           text
       ) do
    case Base.decode16(a <> b <> c <> d <> e, case: :mixed) do
      {:ok, bytes} -> bytes
      :error -> text
    end
  end

  defp canonical(text) when is_binary(text) do
    case Integer.parse(text) do
      {number, ""} -> same_text(number, text)
      _other -> text
    end
  end

  defp canonical(id) when is_integer(id) or is_struct(id), do: id
  defp canonical(_other), do: :error

  defp same_text(number, text) do
    case Integer.to_string(number) do
      ^text -> number
      _padded -> text
    end
  end

  # For display: `id = 1`, `id in (1, 2, +3)`.
  defp row(nil), do: nil

  defp row(ids) do
    case Truncate.sensitive_key?("id") do
      true -> "id = [REDACTED]"
      false -> row_text(ids)
    end
  end

  defp row_text([id]), do: "id = " <> id_text(id)

  defp row_text(ids) do
    {shown, rest} = Enum.split(ids, @shown_ids)
    more = if rest == [], do: [], else: ["+#{length(rest)}"]

    "id in (" <> Enum.join(Enum.map(shown, &id_text/1) ++ more, ", ") <> ")"
  end

  defp id_text(id) when is_integer(id), do: Integer.to_string(id)

  defp id_text(id) when is_binary(id) do
    case {String.printable?(id), id} do
      {true, _} ->
        Truncate.prefix(id, 40)

      {false, <<_::binary-16>>} ->
        uuid_text(id)

      {false, _} ->
        "0x" <> Base.encode16(binary_part(id, 0, min(byte_size(id), 16)), case: :lower)
    end
  end

  defp id_text(id), do: id |> inspect(limit: 5) |> Truncate.prefix(40)

  defp uuid_text(<<a::binary-4, b::binary-2, c::binary-2, d::binary-2, e::binary-6>>),
    do: Enum.map_join([a, b, c, d, e], "-", &Base.encode16(&1, case: :lower))

  ## The fold, one {sid, process, repo}

  defp fold(statements) do
    {open, orphans, transactions, loose} =
      Enum.reduce(statements, {nil, [], [], []}, &step/2)

    transactions =
      case open do
        nil -> transactions
        _open -> [finish(open, :open, nil) | transactions]
      end

    {Enum.reverse(transactions), loose ++ orphans}
  end

  # `open` is {begin, statements reversed}; `orphans` are unqueued statements
  # outside one (`Repo.checkout`, or a `begin` that was trimmed).
  defp step(%{control: :begin, error: nil} = begin, {open, orphans, transactions, loose}),
    do: {{begin, []}, [], lose(open, transactions), orphans ++ loose}

  defp step(%{control: :begin} = failed, {open, orphans, transactions, loose}),
    do: {nil, [], lose(open, transactions), [failed | orphans] ++ loose}

  defp step(%{control: control} = ending, {nil, orphans, transactions, loose})
       when control != nil,
       do: {nil, [], [partial(Enum.reverse(orphans, [ending]), ending) | transactions], loose}

  defp step(%{control: control} = ending, {{begin, list}, orphans, transactions, loose})
       when control != nil,
       do:
         {nil, orphans,
          [finish({begin, [ending | list]}, outcome(ending), ending) | transactions], loose}

  defp step(%{queued?: true} = statement, {open, orphans, transactions, loose}),
    do: {nil, [], lose(open, transactions), [statement | orphans] ++ loose}

  defp step(statement, {{begin, list}, orphans, transactions, loose}),
    do: {{begin, [statement | list]}, orphans, transactions, loose}

  defp step(statement, {nil, orphans, transactions, loose}),
    do: {nil, [statement | orphans], transactions, loose}

  defp lose(nil, transactions), do: transactions
  defp lose(open, transactions), do: [finish(open, :lost, nil) | transactions]

  defp outcome(%{control: :commit, error: nil}), do: :commit
  defp outcome(_ending), do: :rollback

  defp finish({begin, reversed}, outcome, ending) do
    list = Enum.reverse(reversed)
    held = List.last(list, begin).at - begin.at
    held = max(held, 0)
    sql_us = list |> Enum.map(& &1.duration) |> Enum.sum()

    base(begin, list, outcome)
    |> Map.merge(%{
      seq: begin.seq,
      end_seq: ending && ending.seq,
      at: begin.at,
      partial: false,
      held_us: held,
      sql_us: sql_us,
      idle_us: max(held - sql_us, 0),
      gaps: gaps(begin, list),
      began: begin.at,
      ended: ending && ending.at,
      locks: transaction_locks(list, begin.at, outcome, ending, begin.repo)
    })
    |> longest_gap()
  end

  # An end whose `begin` was not captured: order and outcome, no times.
  defp partial([first | _] = list, ending) do
    base(first, list, outcome(ending))
    |> Map.merge(%{
      seq: first.seq,
      end_seq: ending.seq,
      at: first.at,
      partial: true,
      held_us: nil,
      sql_us: nil,
      idle_us: nil,
      gaps: [],
      longest_gap: nil,
      began: nil,
      ended: ending.at,
      locks: transaction_locks(list, nil, outcome(ending), ending, first.repo)
    })
  end

  defp base(first, list, outcome) do
    body = Enum.filter(list, &(&1.control == nil))
    failed = Enum.find(list, & &1.error)
    everything = if first.control == :begin, do: [first | list], else: list

    %{
      sid: first.sid,
      pid: first.pid,
      repo: first.repo,
      outcome: outcome,
      error: failed && failed.error,
      error_kind: failed && failed.error_kind,
      count: length(body),
      statements: everything,
      event: Enum.find(everything, first, & &1.origin).event,
      origin: Enum.find_value(everything, & &1.origin),
      begin_origin: if(first.control == :begin, do: first.origin),
      retry_of: nil,
      findings: [],
      open_for_us: nil,
      so_far: nil,
      locks_note: locks_note(first)
    }
  end

  defp locks_note(%{row_locks?: true}), do: nil
  defp locks_note(_first), do: @no_locks

  defp gaps(begin, list) do
    {gaps, _previous} =
      Enum.map_reduce(list, begin, fn statement, previous ->
        start = statement.at - statement.duration
        {%{us: max(start - previous.at, 0), after_seq: previous.seq, at: previous.at}, statement}
      end)

    gaps
  end

  defp longest_gap(%{gaps: []} = txn), do: Map.put(txn, :longest_gap, nil)

  defp longest_gap(%{gaps: gaps} = txn),
    do: Map.put(txn, :longest_gap, Enum.max_by(gaps, & &1.us))

  # In the order asked for. A statement repeated with the same rows (a stream's
  # fetches) takes nothing new.
  defp transaction_locks(list, began, outcome, ending, repo) do
    all = list |> released(outcome, ending) |> Enum.flat_map(& &1.locks)
    unlocks = for statement <- list, unlock <- statement.unlocks, do: {statement, unlock}
    last = List.last(list)

    all
    |> dedupe()
    |> Enum.with_index(1)
    |> Enum.map(fn {lock, order} ->
      lock
      |> release(unlocks)
      |> Map.merge(%{
        order: order,
        repo: repo,
        requested_us: began && max(lock.at - lock.duration - began, 0)
      })
      |> held(began, last)
    end)
  end

  # Each statement's locks with what ends them: the transaction's end, unless an
  # error or a ROLLBACK TO SAVEPOINT did first. `search_path` goes with them.
  defp released(list, outcome, ending) do
    default =
      case outcome in [:commit, :rollback] do
        true -> %{released_by: :transaction_end, until: ending.at}
        false -> %{released_by: nil, until: nil}
      end

    indexed = Enum.with_index(list)
    {rolled_back, savepoints} = savepoints(indexed)
    {aborted, unreached} = aborted(indexed, savepoints, ending)
    ends = Map.merge(aborted, rolled_back)
    lost = if session_over?(list, outcome), do: %{held_certain: false, doubt: :session}, else: %{}
    default = Map.merge(default, unreached)

    {statements, _path} =
      Enum.map_reduce(indexed, nil, fn {statement, at}, path ->
        release = ends |> Map.get(at, default) |> Map.merge(lost) |> Map.put(:path, path)
        locks = Enum.map(statement.locks, &Map.merge(&1, release))
        {%{statement | locks: locks}, search_path(statement, path)}
      end)

    statements
  end

  defp search_path(%{setting: {:search_path, :unknown}, error: nil, seq: seq}, _path),
    do: {:unknown, seq}

  defp search_path(%{setting: {:search_path, path}, error: nil}, _path), do: path
  defp search_path(_statement, path), do: path

  # {releases by statement index, the savepoints still open}: [{name, index}],
  # the newest first.
  defp savepoints(indexed) do
    Enum.reduce(indexed, {%{}, []}, fn
      {%{error: nil, setting: {:savepoint, name}}, at}, {ends, open} ->
        {ends, [{name, at} | open]}

      {%{error: nil, setting: {:release, name}}, _at}, {ends, open} ->
        {ends, open |> Enum.drop_while(&(elem(&1, 0) != name)) |> Enum.drop(1)}

      {%{error: nil, setting: {:rollback_to, name}} = statement, at}, {ends, open} ->
        case Enum.drop_while(open, &(elem(&1, 0) != name)) do
          [{_name, from} | _] = kept -> {rolled_back(ends, indexed, from, at, statement), kept}
          [] -> {ends, open}
        end

      _other, acc ->
        acc
    end)
  end

  # An error since the savepoint ended those locks before the ROLLBACK TO did.
  defp rolled_back(ends, indexed, from, to, statement) do
    since = Enum.slice(indexed, (from + 1)..(to - 1)//1)
    failed = Enum.find(since, fn {other, _} -> other.server_error? end)

    release =
      case failed do
        nil -> %{released_by: :rollback_to_savepoint, until: statement.at}
        {other, _} -> Map.merge(by_error(other, since), %{released_by: :rollback_to_savepoint})
      end

    Enum.reduce(since, ends, fn {_, at}, ends -> Map.put_new(ends, at, release) end)
  end

  # Postgres drops a transaction's locks at once when a statement fails, unless
  # a savepoint took the error: a later success, or a commit, proves one. An
  # error that may not have reached the server proves nothing.
  defp aborted(_indexed, _savepoints, %{control: :commit, error: nil}), do: {%{}, %{}}

  defp aborted(indexed, savepoints, _ending) do
    failed =
      indexed
      |> Enum.reject(fn {statement, _} -> statement.control != nil end)
      |> Enum.reverse()
      |> Enum.take_while(fn {statement, _} -> statement.error != nil end)
      |> Enum.reverse()

    case Enum.find(failed, fn {statement, _} -> statement.server_error? end) do
      nil when failed == [] ->
        {%{}, %{}}

      nil ->
        {%{}, %{held_certain: false, doubt: :unreached}}

      {statement, _at} ->
        floor = savepoint_floor(savepoints)
        release = by_error(statement, failed)
        {for({_, at} <- indexed, at > floor, into: %{}, do: {at, release}), %{}}
    end
  end

  # Released at the error, unless a savepoint the events do not show took it.
  defp by_error(statement, indexed) do
    proven? =
      Enum.any?(indexed, fn {later, _} ->
        later.seq > statement.seq and is_binary(later.error) and
          String.contains?(later.error, @aborted)
      end)

    %{
      released_by: :error,
      until: statement.at,
      held_certain: proven?,
      doubt: if(proven?, do: nil, else: :savepoint)
    }
  end

  # The errors the transaction ends on, `commit` and `rollback` included.
  defp session_over?(_list, :lost), do: true

  defp session_over?(list, _outcome) do
    list
    |> Enum.reverse()
    |> Enum.take_while(&(&1.error != nil))
    |> Enum.any?(&Regex.match?(@session_over, &1.error))
  end

  defp savepoint_floor([{_name, at} | _]), do: at
  defp savepoint_floor([]), do: -1

  # A session advisory lock ends only with its unlock, errors or not.
  defp release(%{spec: %{scope: :advisory_session}} = lock, unlocks) do
    lock = %{lock | released_by: nil, until: nil}
    lock = if lock.doubt == :session, do: lock, else: %{lock | held_certain: true, doubt: nil}

    case Enum.find(unlocks, &unlocks?(&1, lock)) do
      {statement, _unlock} -> %{lock | released_by: :unlock, until: statement.at}
      nil -> lock
    end
  end

  defp release(%{result: result} = lock, _unlocks) when result in [:none, :failed],
    do: %{lock | released_by: nil, until: nil}

  defp release(lock, _unlocks), do: lock

  # From the end of the locking query to the release, or to the last statement
  # seen (a lower bound).
  defp held(%{result: result} = lock, _began, _last) when result in [:none, :failed],
    do: Map.put(lock, :held_us, nil)

  defp held(lock, nil, _last), do: Map.put(lock, :held_us, nil)

  defp held(%{spec: %{scope: :advisory_session}, until: nil} = lock, _began, _last),
    do: Map.put(lock, :held_us, nil)

  defp held(%{until: until} = lock, _began, last) do
    until = until || (last && last.at)
    Map.put(lock, :held_us, until && max(until - lock.at, 0))
  end

  defp dedupe(locks) do
    {kept, _seen} =
      Enum.reduce(locks, {[], %{}}, fn lock, {kept, seen} ->
        key = repeat_key(lock)
        repeat? = is_map_key(seen, key) and (lock.row_key != nil or last_same?(kept, lock))

        case repeat? and lock.result != :failed do
          true -> {upgrade(kept, key, lock), seen}
          false -> {[lock | kept], Map.put(seen, key, true)}
        end
      end)

    Enum.reverse(kept)
  end

  # A lock taken again after its release is a new one.
  defp repeat_key(lock),
    do:
      {lock.sql, lock.rows, lock.identity, lock.spec, lock.ids, lock.others, lock.path,
       lock.released_by, lock.until}

  # Without the rows to compare, only a statement right after itself.
  defp last_same?([%{sql: sql, rows: rows} | _], %{sql: sql, rows: rows}), do: true
  defp last_same?(_kept, _lock), do: false

  # A first fetch that locked nothing, then one that did.
  defp upgrade(kept, key, %{result: :acquired} = again) do
    Enum.map(kept, fn
      %{result: :none} = lock ->
        case repeat_key(lock) == key do
          true -> %{again | result: :acquired}
          false -> lock
        end

      lock ->
        lock
    end)
  end

  defp upgrade(kept, _key, _again), do: kept

  @doc "Whether this unlock may release the lock: only a provably different key does not."
  @spec unlocks?({map(), PhoenixDevToolbar.Locks.unlock()}, lock()) :: boolean()
  def unlocks?({%{seq: seq}, _unlock}, %{seq: locked}) when seq < locked, do: false
  def unlocks?({_statement, :all}, _lock), do: true
  def unlocks?({_statement, nil}, _lock), do: true
  def unlocks?({_statement, _key}, %{spec: %{key: nil}}), do: true

  def unlocks?({statement, {text, params?}}, %{spec: %{key: {locked, _}}} = lock) do
    identity = identity(statement.event.data)

    text == locked and
      (not params? or identity == nil or lock.identity == nil or identity == lock.identity)
  end

  ## Retries

  defp link_retries(transactions) do
    {linked, _previous} =
      Enum.map_reduce(transactions, nil, fn txn, previous ->
        {%{txn | retry_of: retry_of(txn, previous)}, txn}
      end)

    linked
  end

  defp retry_of(%{begin_origin: origin}, %{error: error, begin_origin: origin, seq: seq})
       when is_binary(error) and is_binary(origin),
       do: seq

  defp retry_of(%{statements: statements} = txn, %{error: error} = previous)
       when is_binary(error) do
    case {txn.origin, first_sql(statements), first_sql(previous.statements)} do
      {origin, sql, sql} when is_binary(origin) and is_binary(sql) ->
        same_origin(previous, origin)

      _other ->
        nil
    end
  end

  defp retry_of(_txn, _previous), do: nil

  defp same_origin(%{origin: origin, seq: seq}, origin), do: seq
  defp same_origin(_previous, _origin), do: nil

  defp first_sql(statements), do: Enum.find_value(statements, &(&1.control == nil && &1.sql))

  ## Indexes

  defp attach(transactions, findings) do
    by_id =
      Enum.reduce(findings, %{}, fn finding, acc ->
        Enum.reduce(finding.ids, acc, fn id, acc ->
          Map.update(acc, id, [finding], &[finding | &1])
        end)
      end)

    Enum.map(transactions, fn txn ->
      own = by_id |> Map.get(txn.seq, []) |> Enum.reverse() |> Enum.take(@txn_findings)
      %{txn | findings: Enum.map(own, &Map.drop(&1, [:ids, :sides]))}
    end)
  end

  defp index_of(transactions, loose) do
    inside =
      for txn <- transactions, statement <- txn.statements, into: %{} do
        {statement.seq, %{txn: txn.seq, lock: first_lock(statement.locks)}}
      end

    Enum.reduce(loose, inside, fn statement, acc ->
      Map.put(acc, statement.seq, %{txn: nil, lock: first_lock(statement.locks)})
    end)
  end

  # The explicit one says more than the implied write around it.
  defp first_lock(locks), do: Enum.find(locks, List.first(locks), & &1.spec.explicit)
end

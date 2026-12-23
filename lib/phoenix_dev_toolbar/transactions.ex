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
  be a dropped query, so `held_idle` is not certain.
  """
  @spec build([Event.t()], keyword()) :: t()
  def build(events, opts \\ []) do
    incomplete = Keyword.get_lazy(opts, :incomplete, &MapSet.new/0)
    {transactions, loose} = group(statements(events))
    findings = Findings.build(transactions, loose, incomplete)

    %{
      transactions: attach(transactions, findings),
      findings: Enum.map(findings, &Map.delete(&1, :ids)),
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

    case noise do
      "check_repo_status" ->
        {nil, cache}

      _counted ->
        {row_locks?, cache} =
          cached(cache, {:repo, data[:repo]}, fn -> row_locks?(data[:repo]) end)

        {parsed, cache} = parsed(cache, row_locks?, data[:sql], data[:sql_tail])
        {build_statement(event, control, parsed), cache}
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

  # SQLite has no row locks.
  defp row_locks?(repo) when is_atom(repo) do
    not (Code.ensure_loaded?(repo) and function_exported?(repo, :__adapter__, 0) and
           repo.__adapter__() == Ecto.Adapters.SQLite3)
  end

  defp row_locks?(_repo), do: true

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
      result: result,
      origin: origin(data),
      locks: locks(parsed.locks, data, event),
      unlocks: parsed.unlocks
    }
  end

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
      ids = ids(spec, data)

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
        row: row(ids)
      }
    end)
  end

  defp lock_result(_spec, {:error, _}), do: :failed
  defp lock_result(%{option: :try}, _result), do: :unknown
  # LOCK TABLE has no rows to count.
  defp lock_result(%{scope: :table}, _result), do: :acquired
  defp lock_result(_spec, {:ok, 0}), do: :none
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
  defp ids(%{ids: nil}, _data), do: nil
  defp ids(_spec, %{sql_tail: _}), do: nil

  defp ids(%{ids: values}, data) do
    with false <- String.ends_with?(data[:sql], " [truncated]"),
         {:ok, ids} <- resolve(values, data),
         true <- ids != [] and length(ids) <= @lock_ids do
      ids |> Enum.uniq() |> Enum.sort()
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
      findings: []
    }
  end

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
    all = Enum.flat_map(list, & &1.locks)
    unlocks = for statement <- list, unlock <- statement.unlocks, do: {statement, unlock}
    last = List.last(list)
    until = if outcome in [:commit, :rollback], do: ending.at, else: last && last.at

    all
    |> dedupe()
    |> Enum.with_index(1)
    |> Enum.map(fn {lock, order} ->
      Map.merge(lock, %{
        order: order,
        repo: repo,
        requested_us: began && max(lock.at - lock.duration - began, 0),
        held_us: held(lock, began, outcome, until, unlocks)
      })
    end)
  end

  defp dedupe(locks) do
    {kept, _seen} =
      Enum.reduce(locks, {[], %{}}, fn lock, {kept, seen} ->
        key = {lock.sql, lock.rows, lock.identity, lock.spec}
        repeat? = is_map_key(seen, key) and (lock.row_key != nil or last_same?(kept, lock))

        case repeat? and lock.result != :failed do
          true -> {upgrade(kept, key, lock), seen}
          false -> {[lock | kept], Map.put(seen, key, true)}
        end
      end)

    Enum.reverse(kept)
  end

  # Without the rows to compare, only a statement right after itself.
  defp last_same?([%{sql: sql, rows: rows} | _], %{sql: sql, rows: rows}), do: true
  defp last_same?(_kept, _lock), do: false

  # A first fetch that locked nothing, then one that did.
  defp upgrade(kept, key, %{result: :acquired} = again) do
    Enum.map(kept, fn
      %{result: :none} = lock ->
        case {lock.sql, lock.rows, lock.identity, lock.spec} == key do
          true -> %{again | result: :acquired}
          false -> lock
        end

      lock ->
        lock
    end)
  end

  defp upgrade(kept, _key, _again), do: kept

  # From the end of the locking query to the release: the transaction's end, or
  # its last statement seen (a lower bound). A session advisory lock ends only
  # with its unlock.
  defp held(%{result: result}, _began, _outcome, _until, _unlocks)
       when result in [:none, :failed],
       do: nil

  defp held(_lock, nil, _outcome, _until, _unlocks), do: nil

  defp held(%{spec: %{scope: :advisory_session}} = lock, _began, _outcome, _until, unlocks) do
    case Enum.find(unlocks, &unlocks?(&1, lock)) do
      {statement, _unlock} -> max(statement.at - lock.at, 0)
      nil -> nil
    end
  end

  defp held(lock, _began, _outcome, until, _unlocks), do: until && max(until - lock.at, 0)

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

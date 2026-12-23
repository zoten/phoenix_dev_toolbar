defmodule PhoenixDevToolbar.Transactions.Findings do
  @moduledoc false
  # What is wrong or risky in the transactions of `PhoenixDevToolbar.Transactions`
  # (ADR 20), each as a short sentence an agent can quote: what happened and to
  # which row first, one call site per transaction, advice last. An inference from
  # timing or order is `certain: false` and says "Likely". `certain: true` is for
  # what the captured events prove.

  alias PhoenixDevToolbar.Locks
  alias PhoenixDevToolbar.Transactions

  # Locks held with no SQL running this long in one gap are reported.
  @idle_us 100_000
  # A waiter's query ends this close to the holder's end (ADR 20), and the two
  # overlapped at least this long.
  @wait_before_us 1_000
  @wait_after_us 5_000
  @wait_overlap_us 1_000
  # The earlier holders looked through for the longest of a queue.
  @queue 64
  # Less time behind a holder is noise.
  @wait_us 10_000
  # The distinct resources of one transaction compared for opposite order: the
  # pair search costs at most 120 pairs per transaction, never transactions².
  @resources 16
  @variants 8
  # The earlier locks looked at for a common one: a lock can name 50 rows.
  @gates 64

  # Severity: what the database said, what the statements prove, then what
  # timing and order suggest.
  @kind_order %{
    deadlock: 0,
    lock_timeout: 0,
    serialization: 0,
    lock_outside_transaction: 1,
    session_advisory: 2,
    waited: 3,
    held_idle: 4,
    opposite_order: 5
  }

  # Each finder gives occurrences: %{kind, key, certain, text, seqs, ids, sides,
  # weight}. Occurrences of one `key` make one finding.

  @doc """
  Every finding, most severe first, then by time lost, newest first, with the
  ids of its transactions and its sides. The opposite order that explains a
  deadlock comes right after it.
  """
  @spec build([Transactions.transaction()], [map()], MapSet.t(String.t())) :: [map()]
  def build(transactions, loose, incomplete) do
    occurrences =
      errors(transactions, loose) ++
        outside(loose) ++
        sessions(transactions, loose, incomplete) ++
        idle(transactions, loose, incomplete) ++
        waits(transactions, loose) ++
        opposite(transactions)

    occurrences
    |> Enum.group_by(& &1.key)
    |> Enum.map(fn {_key, same} -> merge(same) end)
    |> Enum.sort_by(&{Map.fetch!(@kind_order, &1.kind), -&1.weight, -Enum.max(&1.seqs)})
    |> explained()
  end

  # An opposite order with a deadlock's victim among its transactions goes next
  # to that deadlock.
  defp explained(findings) do
    deadlocks = Enum.filter(findings, &(&1.kind == :deadlock))

    by_deadlock =
      findings
      |> Enum.filter(&(&1.kind == :opposite_order))
      |> Enum.group_by(fn order ->
        Enum.find(deadlocks, &(not MapSet.disjoint?(&1.ids, order.ids)))
      end)
      |> Map.delete(nil)

    moved = by_deadlock |> Map.values() |> Enum.concat() |> MapSet.new()

    findings
    |> Enum.reject(&MapSet.member?(moved, &1))
    |> Enum.flat_map(&[&1 | Map.get(by_deadlock, &1, [])])
  end

  # The sentence of the heaviest occurrence (then the newest), with every
  # transaction of the pattern.
  defp merge(same) do
    best = Enum.max_by(same, &{&1.weight, Enum.max(&1.seqs)})
    ids = Enum.reduce(same, MapSet.new(), &MapSet.union(&2, &1.ids))
    count = count(best.kind, same, ids)

    %{
      kind: best.kind,
      certain: Enum.all?(same, & &1.certain),
      text: best.text.(count),
      seqs: best.seqs,
      transactions: best.sides |> Enum.flat_map(&side_id/1) |> Enum.uniq(),
      count: count,
      sides: best.sides,
      ids: ids,
      weight: best.weight
    }
  end

  # An opposite order counts the transactions of the two orders, the rest the
  # times it happened.
  defp count(:opposite_order, _same, ids), do: MapSet.size(ids)
  defp count(_kind, same, _ids), do: length(same)

  defp side_id({:txn, id, _seq}), do: [id]
  defp side_id({:query, _seq}), do: []

  defp occurrence(kind, key, sides, seqs, text, opts \\ []) do
    %{
      kind: kind,
      key: {kind, key},
      certain: Keyword.get(opts, :certain, true),
      text: text,
      seqs: seqs,
      sides: sides,
      ids: MapSet.new(Enum.flat_map(sides, &side_id/1)),
      weight: Keyword.get(opts, :weight, 0)
    }
  end

  ### What the database said

  defp errors(transactions, loose) do
    in_transactions =
      for txn <- transactions,
          statement <- txn.statements,
          statement.error_kind in [:deadlock, :lock_timeout, :serialization],
          do: db_error(statement, {:txn, txn.seq, statement.seq})

    outside =
      for statement <- loose,
          statement.error_kind in [:deadlock, :lock_timeout, :serialization],
          do: db_error(statement, {:query, statement.seq})

    in_transactions ++ outside
  end

  defp db_error(%{error_kind: kind} = statement, side) do
    lock = List.last(statement.locks)

    occurrence(
      kind,
      {statement.origin, statement.sql},
      [side],
      [statement.seq],
      fn count -> error_sentence(kind, statement, lock, side, times(count)) end,
      weight: statement.duration
    )
  end

  defp error_sentence(:deadlock, statement, lock, side, times) do
    "Deadlock (40P01): #{query(statement)} failed and #{victim(side)}. " <>
      awaited(statement.error, lock) <>
      times <> " Take locks in one order everywhere, and retry."
  end

  defp error_sentence(:lock_timeout, statement, lock, _side, times) do
    nowait? = lock != nil and lock.spec.option == :nowait

    what =
      case nowait? do
        true -> "NOWAIT failed (55P03)"
        false -> "Lock not granted (55P03, lock_timeout or NOWAIT)"
      end

    "#{what}: #{query(statement)} #{refused(statement.error, lock)}." <> times
  end

  defp error_sentence(:serialization, statement, _lock, side, times) do
    "Serialization failure (40001): #{query(statement)} failed and #{victim(side)}." <>
      times <> " Retry the whole transaction."
  end

  # Postgres may have been waiting for a lock the SQL does not show: only the
  # message can tell which.
  @waiting_at ~r/while (?:locking|updating|deleting|inserting)[^\n]{0,80}? in relation "([^"\n]{1,64})"/
  @refused_at ~r/could not obtain lock on (row in )?relation "([^"\n]{1,64})"/

  defp awaited(message, lock) do
    case Regex.run(@waiting_at, message) do
      [_, table] ->
        "It was waiting for a row of #{table}."

      nil ->
        "#{asked(lock)}the lock it waited for may be another (foreign key, unique index, " <>
          "trigger)."
    end
  end

  defp refused(message, lock) do
    case {Regex.run(@refused_at, message), Regex.run(@waiting_at, message)} do
      {[_, "", table], _} ->
        "found table #{table} locked by another transaction"

      {[_, _row, table], _} ->
        "found a row of #{table} locked by another transaction"

      {nil, [_, table]} ->
        "waited for a row of #{table} held by another transaction"

      {nil, nil} ->
        "failed. #{asked(lock)}the lock it found taken may be another (foreign key, unique " <>
          "index, trigger)"
    end
  end

  defp asked(nil), do: "Its SQL names no lock: "

  defp asked(lock),
    do: "It was running a statement that takes #{describe(lock)}; "

  defp victim({:txn, id, _seq}), do: "transaction ##{id} must roll back"
  defp victim({:query, _seq}), do: "was cancelled"

  ### Locks outside a transaction

  # Only a queued statement is surely in no transaction.
  defp outside(loose) do
    # A statement that also writes used its lock itself.
    for %{queued?: true, control: nil, writes?: false} = statement <- loose,
        lock <- statement.locks,
        released_at_once?(lock) do
      occurrence(
        :lock_outside_transaction,
        {statement.origin, statement.sql},
        [{:query, statement.seq}],
        [statement.seq],
        fn count ->
          "#{capital(describe(lock))} was released at once: #{query(statement)} ran outside " <>
            "a transaction." <>
            times(count) <> " Wrap it and the work that depends on it in Repo.transaction."
        end
      )
    end
  end

  defp released_at_once?(%{result: :acquired, spec: %{explicit: true, scope: scope}}),
    do: scope in [:row, :advisory_xact]

  defp released_at_once?(_lock), do: false

  ### Session advisory locks

  # Reported unless a later unlock on the same process and repo may release it.
  defp sessions(transactions, loose, incomplete) do
    statements =
      Enum.flat_map(transactions, fn txn ->
        Enum.map(txn.statements, &{&1, {:txn, txn.seq, &1.seq}})
      end) ++ Enum.map(loose, &{&1, {:query, &1.seq}})

    unlocks =
      for {statement, _side} <- statements, unlock <- statement.unlocks do
        {{statement.sid, statement.pid, statement.repo}, {statement, unlock}}
      end

    unlocks = Enum.group_by(unlocks, &elem(&1, 0), &elem(&1, 1))

    for {statement, side} <- statements,
        lock <- statement.locks,
        lock.spec.scope == :advisory_session,
        lock.result in [:acquired, :unknown],
        later = Map.get(unlocks, {statement.sid, statement.pid, statement.repo}, []),
        not Enum.any?(later, &Transactions.unlocks?(&1, lock)) do
      complete? = not MapSet.member?(incomplete, statement.sid)

      occurrence(
        :session_advisory,
        {statement.origin, statement.sql},
        [side],
        [statement.seq],
        fn count ->
          never_released(lock, statement) <>
            doubt(complete?, "the unlock") <>
            times(count) <> " Use pg_advisory_xact_lock, or unlock on the same connection."
        end,
        certain: complete? and lock.result == :acquired
      )
    end
  end

  defp never_released(%{result: :acquired} = lock, statement) do
    "#{capital(describe(lock))} from #{query(statement)} is not released by commit or " <>
      "rollback, and no unlock was captured: it can stay held."
  end

  defp never_released(lock, statement) do
    "#{capital(query(statement))} asked for #{describe(lock)}: if it was granted, no " <>
      "unlock was captured, so it can stay held."
  end

  ### Locks held while nothing ran

  defp idle(transactions, loose, incomplete) do
    candidates =
      for txn <- transactions,
          first = Enum.find(txn.locks, &(&1.result == :acquired)),
          first != nil,
          gaps = long_gaps(txn, first.seq),
          gaps != [],
          do: {txn, first, gaps}

    elsewhere = elsewhere(candidates, transactions, loose)

    Enum.flat_map(candidates, fn {txn, first, gaps} ->
      others = Map.get(elsewhere, {txn.sid, txn.pid}, [])
      others = Enum.reject(others, &(&1.repo == txn.repo))

      with %{} = gap <- idle_gap(gaps, others),
           [_ | _] = held <- Enum.filter(txn.locks, &held_during?(&1, gap)) do
        [held_idle(txn, first, gap, held, not MapSet.member?(incomplete, txn.sid))]
      else
        _busy -> []
      end
    end)
  end

  defp long_gaps(%{gaps: gaps, so_far: so_far}, locked_seq) do
    Enum.filter(
      gaps ++ List.wrap(so_far),
      &(&1.after_seq >= locked_seq and &1.us >= @idle_us)
    )
  end

  # The statements of the same processes, on any repo: they are not silence.
  defp elsewhere([], _transactions, _loose), do: %{}

  defp elsewhere(_candidates, transactions, loose) do
    transactions
    |> Enum.flat_map(& &1.statements)
    |> Enum.concat(loose)
    |> Enum.group_by(&{&1.sid, &1.pid})
  end

  # The longest silence left once the other repos' queries are taken out.
  defp idle_gap(gaps, others) do
    gaps
    |> Enum.map(fn gap -> %{gap | us: gap.us - busy_us(gap, others)} end)
    |> Enum.filter(&(&1.us >= @idle_us))
    |> Enum.max_by(& &1.us, fn -> nil end)
  end

  defp busy_us(gap, others) do
    until = gap.at + gap.us

    Enum.reduce(others, 0, fn %{at: at, duration: duration}, sum ->
      sum + max(min(at, until) - max(at - duration, gap.at), 0)
    end)
  end

  defp held_idle(txn, first, gap, held, complete?) do
    proven? = Enum.all?(held, & &1.held_certain)
    doubts = held |> Enum.map(& &1.doubt) |> Enum.uniq()
    so_far? = Map.get(gap, :so_far, false)

    occurrence(
      :held_idle,
      {first.origin, tables(held)},
      [{:txn, txn.seq, gap.after_seq}],
      [gap.after_seq],
      fn count ->
        "Locks held #{ms(gap.us)}#{if so_far?, do: " so far"} with no SQL running: " <>
          "#{lock_list(held)}, after query ##{gap.after_seq}#{at(first.origin)} in " <>
          "transaction ##{txn.seq}#{if so_far?, do: ", still open"}." <>
          doubt(complete?, "queries of the silence") <>
          Enum.map_join(doubts, &unproven/1) <>
          times(count) <> " Move slow work outside the transaction."
      end,
      certain: complete? and proven?,
      weight: gap.us
    )
  end

  # Taken before the silence and not released before it.
  defp held_during?(%{result: :acquired, seq: seq} = lock, gap),
    do: seq <= gap.after_seq and (lock.until == nil or lock.until > gap.at or kept?(lock))

  defp held_during?(_lock, _gap), do: false

  # Released by an error, unless a savepoint took it: possibly still held.
  defp kept?(%{released_by: :error, doubt: :savepoint}), do: true
  defp kept?(_lock), do: false

  defp unproven(nil), do: ""

  defp unproven(:savepoint),
    do:
      " Likely only: an error in a plain statement would have released them (a savepoint, " <>
        "such as Ecto's mode: :savepoint, keeps them)."

  defp unproven(:unreached),
    do: " Likely only: an error that may not have reached the database could have ended them."

  defp unproven(:session),
    do:
      " Likely only: the session ended or the connection failed, so they could have been " <>
        "released sooner."

  defp doubt(true, _missing), do: ""

  defp doubt(false, missing),
    do: " Likely only: this page lost events, so #{missing} may not have been captured."

  defp tables(locks), do: locks |> Enum.flat_map(& &1.spec.tables) |> Enum.uniq() |> Enum.sort()

  ### Waits

  # The holder's end indexed by resource, in a tree ordered by time: each waiter
  # looks only at the ends next to its own.
  defp waits(transactions, loose) do
    waiters = waiters(transactions, loose)
    # Every row lock is filed under its table too only for a LOCK TABLE waiter.
    table_waiter? = Enum.any?(waiters, fn {_, _, lock} -> lock.spec.scope == :table end)

    case holders(transactions, table_waiter?) do
      holders when holders == %{} -> []
      holders -> Enum.flat_map(waiters, &waited(&1, holders))
    end
  end

  # By when each lock was released: at the transaction's end, or before it.
  defp holders(transactions, table_waiter?) do
    for %{pid: pid} = txn <- transactions,
        pid != nil,
        lock <- txn.locks,
        lock.result == :acquired,
        lock.until != nil,
        lock.spec.scope != :advisory_session,
        resource <- holder_keys(lock, txn.repo, table_waiter?),
        reduce: %{} do
      acc ->
        tree = Map.get_lazy(acc, resource, &:gb_trees.empty/0)
        entry = {lock.until, txn.seq, lock.order}
        Map.put(acc, resource, :gb_trees.enter(entry, {txn, lock}, tree))
    end
  end

  # A LOCK TABLE waiter also meets the row locks of the table.
  defp holder_keys(%{spec: %{scope: :row, tables: tables}} = lock, repo, true),
    do: exact_resources(lock, repo) ++ Enum.map(tables, &{:any, {repo, lock.path}, &1})

  defp holder_keys(lock, repo, _table_waiter?), do: exact_resources(lock, repo)

  defp waiter_keys(%{spec: %{scope: :row, tables: tables}} = lock, repo),
    do: exact_resources(lock, repo) ++ Enum.map(tables, &{:whole, {repo, lock.path}, &1})

  defp waiter_keys(%{spec: %{scope: :table, tables: tables}} = lock, repo) do
    scope = {repo, lock.path}
    Enum.flat_map(tables, &[{:whole, scope, &1}, {:any, scope, &1}])
  end

  defp waiter_keys(lock, repo), do: exact_resources(lock, repo)

  # A statement outside a transaction is one of its own.
  defp waiters(transactions, loose) do
    inside =
      for txn <- transactions,
          txn.pid != nil,
          statement <- txn.statements,
          do: {statement, {:txn, txn.seq, statement.seq}}

    outside =
      for %{queued?: true, pid: pid} = statement <- loose,
          pid != nil,
          do: {statement, {:query, statement.seq}}

    for {statement, side} <- inside ++ outside,
        lock <- statement.locks,
        lock.spec.option == nil,
        lock.result in [:acquired, :none, :unknown],
        do: {statement, side, lock}
  end

  defp waited({statement, side, lock}, holders) do
    keys = waiter_keys(lock, statement.repo)

    candidates =
      keys
      |> Enum.flat_map(fn resource ->
        case holders do
          %{^resource => tree} -> ends_near(tree, statement.at)
          _none -> []
        end
      end)
      |> Enum.filter(&held_up?(&1, statement, lock))

    case candidates do
      [] ->
        []

      _some ->
        {txn, held} =
          Enum.min_by(candidates, fn {_txn, held} -> abs(statement.at - held.until) end)

        longest = longest(keys, holders, statement, lock, {txn, held})
        behind_us = max(behind(held, statement), longest_us(longest, statement))

        case behind_us >= @wait_us do
          true -> [wait(statement, side, lock, {txn, held}, longest, behind_us)]
          false -> []
        end
    end
  end

  defp ends_near(tree, at) do
    iterator = :gb_trees.iterator_from({at - @wait_after_us, 0, 0}, tree)
    take_near(:gb_trees.next(iterator), at + @wait_before_us)
  end

  defp take_near({{ended, _, _}, value, iterator}, last) when ended <= last,
    do: [value | take_near(:gb_trees.next(iterator), last)]

  defp take_near(_past, _last), do: []

  # The holder may have got the lock during the wait, the next in a queue: what
  # was waited for it counts from then.
  defp held_up?({txn, held}, statement, lock) do
    txn.pid != statement.pid and held.at <= statement.at and
      behind(held, statement) >= @wait_overlap_us and
      Locks.conflict?(held.spec, lock.spec) and not other_rows?(held, lock)
  end

  # The time the statement ran while the holder had the lock: the most it can
  # have waited for it. The rest of its time may be its own.
  defp behind(held, statement),
    do: min(held.until, statement.at) - max(statement.started, held.at)

  # In a queue, the one that had the row longest during the wait, when it is
  # not the last: `{txn, lock}` or nil.
  defp longest(keys, holders, statement, lock, {txn, held}) do
    earlier =
      for resource <- keys,
          held.at > statement.started,
          %{^resource => tree} <- [holders],
          iterator = :gb_trees.iterator_from({statement.started, 0, 0}, tree),
          {other, earlier} <- take_until(:gb_trees.next(iterator), held.until, @queue),
          other.seq != txn.seq,
          held_up?({other, earlier}, statement, lock),
          behind(earlier, statement) > behind(held, statement),
          do: {other, earlier}

    Enum.max_by(earlier, fn {_, found} -> behind(found, statement) end, fn -> nil end)
  end

  defp take_until({{ended, _, _}, value, iterator}, last, left) when ended <= last and left > 0,
    do: [value | take_until(:gb_trees.next(iterator), last, left - 1)]

  defp take_until(_past, _last, _left), do: []

  defp longest_us(nil, _statement), do: 0
  defp longest_us({_txn, held}, statement), do: behind(held, statement)

  defp wait(statement, side, lock, {txn, held}, longest, behind_us) do
    occurrence(
      :waited,
      {statement.origin, held.origin, tables([lock, held])},
      [side, {:txn, txn.seq, held.seq}],
      [statement.seq, held.seq],
      fn count ->
        waited_sentence(statement, lock, txn, held) <>
          before(longest, statement) <> times(count)
      end,
      certain: false,
      weight: behind_us
    )
  end

  defp waited_sentence(statement, lock, txn, held) do
    head =
      "Likely waited for #{target(lock)}: #{query(statement)} took " <>
        "#{ms(statement.at - statement.started)}, up to #{ms(behind(held, statement))} of it " <>
        "behind #{transaction(txn.seq, held)}, which "

    case held.at > statement.started do
      false ->
        head <>
          "had held #{as_held(held, lock)} since query ##{held.seq} and #{let_go(held)} " <>
          "as this query did."

      true ->
        head <> "got the lock during that time and #{let_go(held)} as this query did."
    end
  end

  defp before(nil, _statement), do: ""

  defp before({txn, held}, statement),
    do: " The row was held #{ms(behind(held, statement))} by transaction ##{txn.seq} before."

  defp let_go(%{released_by: :transaction_end}), do: "ended"
  defp let_go(%{released_by: :error}), do: "failed"
  defp let_go(_rolled_back), do: "rolled back to a savepoint"

  defp as_held(held, lock) do
    case held.spec.mode == lock.spec.mode and target(held) == target(lock) do
      true -> "it"
      false -> describe(held)
    end
  end

  ### Opposite order

  # For every transaction, each ordered pair (first, then) of its resources is
  # filed under {first, then}; a pair found both ways round is a risk. Variants
  # that would give the same answer share one entry.
  defp opposite(transactions) do
    exact = order_findings(transactions, :exact)
    covered = MapSet.new(exact, &elem(&1.key, 1))

    table =
      transactions
      |> order_findings(:table)
      |> Enum.reject(&MapSet.member?(covered, elem(&1.key, 1)))

    exact ++ table
  end

  defp order_findings(transactions, level) do
    pairs =
      for %{partial: false, pid: pid} = txn <- transactions, pid != nil, reduce: %{} do
        acc -> file(acc, txn, resources(txn, level), exact_held(txn))
      end

    for {{first, second} = key, variants} <- pairs,
        first < second,
        reversed = Map.get(pairs, {second, first}),
        reversed != nil,
        one <- variants,
        other <- reversed,
        inverted?(one, other),
        witnesses = witnesses(one, other),
        witnesses != nil do
      order_finding(level, key, one, other, witnesses)
    end
  end

  # [{resource, lock}], the first lock of each, in order.
  defp resources(%{locks: locks, repo: repo}, level) do
    # A failed lock is one asked for: it can be the second of an order.
    locks = Enum.filter(locks, &(&1.result == :failed or maybe_held?(&1)))

    locks
    |> Enum.flat_map(level_reader(level, locks, repo))
    |> Enum.uniq_by(&elem(&1, 0))
    |> Enum.take(@resources)
  end

  # Surely taken, or a row count that says nothing of it.
  defp maybe_held?(%{result: :acquired}), do: true
  defp maybe_held?(%{result: :unknown, spec: %{option: option}}), do: option != :try
  defp maybe_held?(_lock), do: false

  defp level_reader(:exact, _locks, repo),
    do: fn lock -> Enum.map(exact_resources(lock, repo), &{&1, lock}) end

  # A table resource stands for every row the transaction locked in it.
  defp level_reader(:table, locks, repo) do
    facts = table_facts(locks)

    fn lock ->
      Enum.map(table_resources(lock, repo), fn resource ->
        {resource, Map.put(lock, :facts, Map.get(facts, resource_table(resource)))}
      end)
    end
  end

  # Per table, what all its row locks say of their rows: the ids (nil when one
  # lock's are unknown) and the other columns every one of them compares.
  defp table_facts(locks) do
    for %{spec: %{scope: scope, tables: tables}} = lock <- locks,
        scope in [:row, :table],
        table <- tables,
        reduce: %{} do
      acc -> Map.update(acc, table, facts(lock), &join_facts(&1, facts(lock)))
    end
  end

  defp facts(%{spec: %{scope: :row, option: option}} = lock) when option != :skip_locked,
    do: %{ids: lock.ids && MapSet.new(lock.ids), others: lock.others}

  defp facts(_lock), do: %{ids: nil, others: %{}}

  defp join_facts(one, other) do
    %{
      ids: one.ids && other.ids && MapSet.union(one.ids, other.ids),
      others: Map.intersect(one.others, other.others, fn _, a, b -> MapSet.union(a, b) end)
    }
  end

  # Surely different rows: no id in common, or another column compared with
  # none in common.
  defp apart?(%{facts: %{} = one}, %{facts: %{} = other}),
    do: disjoint_ids?(one.ids, other.ids) or other_rows?(one, other)

  defp apart?(one, other), do: other_rows?(one, other)

  defp disjoint_ids?(%MapSet{} = one, %MapSet{} = other), do: MapSet.disjoint?(one, other)
  defp disjoint_ids?(_one, _other), do: false

  defp other_rows?(%{others: one}, %{others: other}) do
    Enum.any?(one, fn {column, values} ->
      case other do
        %{^column => more} -> MapSet.disjoint?(values, more)
        _not_compared -> false
      end
    end)
  end

  # The exact resources a transaction surely got, with their order: what can
  # serialise two transactions.
  defp exact_held(%{locks: locks, repo: repo}) do
    held =
      for lock <- locks,
          lock.result == :acquired,
          resource <- exact_resources(lock, repo),
          do: {resource, lock}

    held
    |> Enum.uniq_by(fn {resource, lock} -> {resource, lock.spec, lock.others} end)
    |> Enum.take(@gates)
  end

  defp file(pairs, _txn, [], _exact), do: pairs

  defp file(pairs, txn, [{first, a} | rest], exact) do
    gates = for {resource, lock} <- exact, lock.order < a.order, do: {resource, lock}
    seconds = if maybe_held?(a), do: rest, else: []

    seconds
    |> Enum.reduce(pairs, &pair(&1, &2, txn, {first, a}, gates))
    |> file(txn, rest, exact)
  end

  # The second lock must be one that waits.
  defp pair({second, b}, pairs, txn, {first, a}, gates) do
    # A first lock released before the second is asked for orders nothing.
    case b.spec.option == nil and b.order > a.order and held_at?(a, b) and
           distinct?(first, second) do
      true -> add_variant(pairs, {first, second}, txn, a, b, gates)
      false -> pairs
    end
  end

  defp held_at?(%{released_by: released, until: until}, %{at: at})
       when released in [:error, :rollback_to_savepoint],
       do: until >= at

  defp held_at?(_first, _second), do: true

  # Two table wide resources must be two tables. One id, or two statements on
  # one table with the same params, is likely one row: no order to invert.
  defp distinct?({:table, _, one}, {:table, _, other}), do: one != other

  defp distinct?({:row, repo, table, {_, same}}, {:row, repo, table, {_, same}}),
    do: false

  defp distinct?(_first, _second), do: true

  defp add_variant(pairs, key, txn, a, b, gates) do
    signature =
      {a.spec.mode, a.spec.write, a.spec.option, b.spec.mode, b.spec.write, a.origin, b.origin,
       Enum.map(gates, fn {resource, lock} -> {resource, lock.spec.mode, lock.others} end),
       {a.others, Map.get(a, :facts)}, {b.others, Map.get(b, :facts)}}

    entry = {txn.seq, txn.pid, a, b}

    Map.update(
      pairs,
      key,
      [%{signature: signature, gates: gates, entries: [entry]}],
      fn variants ->
        case Enum.split_with(variants, &(&1.signature == signature)) do
          {[variant], others} ->
            [%{variant | entries: [entry | variant.entries]} | others]

          {[], others} when length(others) < @variants ->
            [%{signature: signature, gates: gates, entries: [entry]} | others]

          {[], others} ->
            others
        end
      end
    )
  end

  defp inverted?(
         %{entries: [{_, _, a1, b1} | _]} = one,
         %{entries: [{_, _, b2, a2} | _]} = other
       ),
       do:
         Locks.conflict?(a1.spec, a2.spec) and Locks.conflict?(b1.spec, b2.spec) and
           not apart?(a1, a2) and not apart?(b1, b2) and not gated?(one.gates, other.gates)

  # A common earlier lock makes the two take turns: no deadlock.
  defp gated?(gates, others) do
    Enum.any?(gates, fn {resource, lock} ->
      Enum.any?(others, fn {other, held} ->
        resource == other and Locks.conflict?(lock.spec, held.spec) and
          not other_rows?(lock, held)
      end)
    end)
  end

  # One entry of each, of two processes.
  defp witnesses(one, other) do
    [{_, pid, _, _} = first | _] = one.entries

    case Enum.find(other.entries, &(elem(&1, 1) != pid)) do
      nil ->
        [{_, second_pid, _, _} = second | _] = other.entries

        case Enum.find(one.entries, &(elem(&1, 1) != second_pid)) do
          nil -> nil
          found -> {found, second}
        end

      found ->
        {first, found}
    end
  end

  defp order_finding(level, {first, second}, one, other, {{id1, _, a1, b1}, {id2, _, b2, a2}}) do
    ids =
      for variant <- [one, other], {id, _, _, _} <- variant.entries, into: MapSet.new(), do: id

    pattern =
      {Enum.sort([resource_table(first), resource_table(second)]),
       Enum.sort([{a1.origin, b1.origin}, {b2.origin, a2.origin}])}

    %{
      kind: :opposite_order,
      key: {:opposite_order, pattern},
      certain: false,
      seqs: [a1.seq, b1.seq, b2.seq, a2.seq],
      sides: [{:txn, id1, b1.seq}, {:txn, id2, a2.seq}],
      ids: ids,
      weight: 0,
      text: fn count ->
        "Likely deadlock risk#{level_note(level)}: #{transaction(id1, a1)} locks " <>
          "#{target(a1)} then #{target(b1)}, #{transaction(id2, b2)} the other way round " <>
          "(queries ##{a1.seq}, ##{b1.seq} and ##{b2.seq}, ##{a2.seq})." <>
          followed(count) <> " Take both locks in one order."
      end
    }
  end

  defp followed(count) when count <= 2, do: ""
  defp followed(count), do: " #{count} transactions follow one of the two orders."

  defp level_note(:exact), do: ""
  defp level_note(:table), do: " (tables only: may touch different rows)"

  defp resource_table({:advisory, _repo, text, _identity}), do: "advisory " <> text
  defp resource_table(resource), do: elem(resource, 2)

  ## Words

  # The rows a lock is on: `accounts id = 1`, `advisory key 7`.
  defp target(%{spec: %{scope: scope}} = lock)
       when scope in [:advisory_xact, :advisory_session] do
    case lock.spec.key do
      nil -> "an advisory lock"
      {text, false} -> "advisory key #{clip(text)}"
      {text, true} -> "advisory key #{clip(text)}#{params_text(lock.rows)}"
    end
  end

  defp target(%{spec: %{scope: :table}} = lock), do: "table #{table_text(lock.spec.tables)}"
  defp target(lock), do: table_text(lock.spec.tables) <> which(lock)

  # A lock in words: `FOR UPDATE on accounts`, `write lock on users`.
  defp describe(%{spec: spec} = lock), do: describe_spec(spec, lock)

  defp describe_spec(%{scope: scope} = spec, lock)
       when scope in [:advisory_xact, :advisory_session] do
    "a #{advisory_kind(scope)} #{spec.mode} advisory lock#{advisory_key(spec.key, lock.rows)}"
  end

  defp describe_spec(%{scope: :table} = spec, _lock),
    do: "a #{words(spec.mode)} table lock on #{table_text(spec.tables)}"

  defp describe_spec(%{mode: :write} = spec, lock),
    do: "a write lock (#{verb(spec.write)}) on #{table_text(spec.tables)}#{which(lock)}"

  defp describe_spec(spec, lock),
    do: "a #{words(spec.mode)} lock on #{table_text(spec.tables)}#{which(lock)}"

  # The rows by id when known, else the params.
  defp which(%{row: row}) when is_binary(row), do: " " <> clip(row)
  defp which(%{rows: rows}), do: params_text(rows)

  defp advisory_kind(:advisory_xact), do: "transaction"
  defp advisory_kind(:advisory_session), do: "session"

  defp advisory_key(nil, _rows), do: ""
  defp advisory_key({text, false}, _rows), do: " (key #{clip(text)})"
  defp advisory_key({text, true}, rows), do: " (key #{clip(text)}#{params_text(rows)})"

  defp words(mode), do: mode |> Atom.to_string() |> String.upcase() |> String.replace("_", " ")

  defp verb(:delete), do: "DELETE"
  defp verb(:upsert), do: "upsert"
  defp verb(_update), do: "UPDATE"

  defp table_text([]), do: "an unknown table"
  defp table_text(tables), do: tables |> Enum.join(", ") |> clip()

  defp params_text(rows) when is_binary(rows) and rows != "[]", do: " with params #{clip(rows)}"
  defp params_text(_rows), do: ""

  defp clip(text) when byte_size(text) <= 60, do: text
  defp clip(text), do: PhoenixDevToolbar.Truncate.prefix(text, 60) <> "…"

  defp lock_list(locks) do
    {shown, rest} = Enum.split(locks, 3)
    list = Enum.map_join(shown, ", ", &describe/1)

    case rest do
      [] -> list
      more -> list <> " and #{length(more)} more"
    end
  end

  # A query or a transaction by its number, with its call site as `file:line`.
  defp query(%{seq: seq, origin: origin}), do: "query ##{seq}#{at(origin)}"

  defp transaction(id, %{origin: origin}), do: "transaction ##{id}#{at(origin)}"

  # A frame reads `(app 1.0.0) lib/shop/bank.ex:27: Shop.Bank.move/4`.
  defp at(nil), do: ""

  defp at(origin) do
    case Regex.run(~r/\A(?:\([^)]*\) )?(.+?:\d+)(?::|\z)/, origin) do
      [_, location] -> " (#{location})"
      nil -> ""
    end
  end

  defp capital(<<first::binary-size(1), rest::binary>>), do: String.upcase(first) <> rest

  defp times(1), do: ""
  defp times(count), do: " Seen #{count} times."

  defp ms(us) when us < 10_000, do: "#{Float.round(us / 1000, 1)} ms"
  defp ms(us), do: "#{div(us + 500, 1000)} ms"

  ## Resources

  # The resources a lock stands for, exact ones only (`:row`, `:advisory`,
  # `:whole` table), or table wide (`:table`).
  # A row lock known by id is that row, whatever the statement. SKIP LOCKED
  # takes different rows by design.
  # A table is named within the `search_path` its statement ran under.
  defp exact_resources(
         %{spec: %{scope: :row, tables: tables, option: option}, ids: ids} = lock,
         repo
       )
       when is_list(ids) and option != :skip_locked,
       do: for(table <- tables, id <- ids, do: {:row, {repo, lock.path}, table, {:id, id}})

  defp exact_resources(%{spec: %{scope: :row, tables: tables}, row_key: key} = lock, repo)
       when key != nil,
       do: for(table <- tables, do: {:row, {repo, lock.path}, table, key})

  defp exact_resources(%{spec: %{scope: :table, tables: tables}} = lock, repo),
    do: for(table <- tables, do: {:whole, {repo, lock.path}, table})

  defp exact_resources(%{spec: %{key: {text, params?}}, identity: identity}, repo) do
    case {params?, identity} do
      {false, _identity} -> [{:advisory, repo, text, nil}]
      {true, nil} -> []
      {true, identity} -> [{:advisory, repo, text, identity}]
    end
  end

  defp exact_resources(_lock, _repo), do: []

  defp table_resources(%{spec: %{scope: scope, tables: tables}} = lock, repo)
       when scope in [:row, :table],
       do: for(table <- tables, do: {:table, {repo, lock.path}, table})

  defp table_resources(lock, repo), do: exact_resources(lock, repo)
end

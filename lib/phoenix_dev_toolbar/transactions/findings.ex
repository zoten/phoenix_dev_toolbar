defmodule PhoenixDevToolbar.Transactions.Findings do
  @moduledoc false
  # What is wrong or risky in the transactions of `PhoenixDevToolbar.Transactions`
  # (ADR 20), each as one sentence an agent can quote. An inference from timing or
  # order is `certain: false` and says "Likely".

  alias PhoenixDevToolbar.Locks
  alias PhoenixDevToolbar.Transactions

  # Locks held with no SQL running this long in one gap are reported.
  @idle_us 100_000
  # A waiter's query ends this close to the holder's end (ADR 20), and the two
  # overlapped at least this long.
  @wait_before_us 1_000
  @wait_after_us 5_000
  @wait_overlap_us 1_000
  # The distinct resources of one transaction compared for opposite order: the
  # pair search costs at most 120 pairs per transaction, never transactions².
  @resources 16
  @variants 8
  # The earlier locks looked at for a common one: a lock can name 50 rows.
  @gates 64

  @kind_order %{
    deadlock: 0,
    lock_timeout: 1,
    serialization: 2,
    waited: 3,
    opposite_order: 4,
    session_advisory: 5,
    lock_outside_transaction: 6,
    held_idle: 7
  }

  # Each finder gives occurrences: %{kind, key, certain, text, seqs, ids, sides,
  # weight}. Occurrences of one `key` make one finding.

  @doc """
  Every finding, most severe first, with the ids of its transactions and its
  sides.
  """
  @spec build([Transactions.transaction()], [map()], MapSet.t(String.t())) :: [map()]
  def build(transactions, loose, incomplete) do
    occurrences =
      errors(transactions, loose) ++
        outside(loose) ++
        sessions(transactions, loose, incomplete) ++
        idle(transactions, incomplete) ++
        waits(transactions, loose) ++
        opposite(transactions)

    occurrences
    |> Enum.group_by(& &1.key)
    |> Enum.map(fn {_key, same} -> merge(same) end)
    |> Enum.sort_by(&{Map.fetch!(@kind_order, &1.kind), -&1.count, -Enum.max(&1.seqs)})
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
      ids: ids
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
      fn count -> error_sentence(kind, statement, lock, side) <> times(count) end
    )
  end

  defp error_sentence(:deadlock, statement, lock, side) do
    "The database reported a deadlock (40P01): #{query(statement)} was waiting for " <>
      "#{wanted(lock)} and was chosen as the victim, so #{victim(side)}. Take the locks in " <>
      "the same order in every transaction, and retry on this error."
  end

  defp error_sentence(:lock_timeout, statement, %{spec: %{option: :nowait}} = lock, _side) do
    "A NOWAIT lock failed (55P03): #{query(statement)} asked for #{wanted(lock)} while " <>
      "another transaction held it."
  end

  defp error_sentence(:lock_timeout, statement, lock, _side) do
    "A lock was not granted (55P03): #{query(statement)} asked for #{wanted(lock)} and " <>
      "lock_timeout (or NOWAIT) cancelled it, so another transaction held it."
  end

  defp error_sentence(:serialization, statement, _lock, side) do
    "The database could not serialize access (40001) on #{query(statement)}: " <>
      "#{victim(side)}. Retry the whole transaction on this error."
  end

  defp victim({:txn, id, _seq}), do: "transaction ##{id} failed and must roll back"
  defp victim({:query, _seq}), do: "the statement was cancelled"

  ### Locks outside a transaction

  # Only a queued statement is surely in no transaction.
  defp outside(loose) do
    for %{queued?: true, control: nil} = statement <- loose,
        lock <- statement.locks,
        released_at_once?(lock) do
      occurrence(
        :lock_outside_transaction,
        {statement.origin, statement.sql},
        [{:query, statement.seq}],
        [statement.seq],
        fn count ->
          "#{capital(describe(lock))} (#{query(statement)}) ran outside a transaction, so " <>
            "the lock was released as soon as the query ended: wrap it and the work that " <>
            "depends on it in Repo.transaction." <> times(count)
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
      certain? = not MapSet.member?(incomplete, statement.sid)

      occurrence(
        :session_advisory,
        {statement.origin, statement.sql},
        [side],
        [statement.seq],
        fn count ->
          "#{capital(describe(lock))} (#{query(statement)}) is not released by commit or " <>
            "rollback, and no unlock was captured after it: on a pooled connection it can " <>
            "stay held. Use pg_advisory_xact_lock, or unlock it on the same connection." <>
            doubt(certain?, "the unlock") <> times(count)
        end,
        certain: certain?
      )
    end
  end

  ### Locks held while nothing ran

  defp idle(transactions, incomplete) do
    for txn <- transactions,
        first = Enum.find(txn.locks, &(&1.result == :acquired)),
        first != nil,
        gap = idle_gap(txn.gaps, first.seq),
        gap != nil,
        held = Enum.filter(txn.locks, &held_during?(&1, gap)),
        held != [] do
      certain? = not MapSet.member?(incomplete, txn.sid)

      occurrence(
        :held_idle,
        {first.origin, tables(held)},
        [{:txn, txn.seq, gap.after_seq}],
        [gap.after_seq],
        fn count ->
          "Locks (#{lock_list(held)}) were held for #{ms(gap.us)} with no SQL running, after " <>
            "query ##{gap.after_seq} in #{transaction(txn.seq, txn)}: move slow " <>
            "work (HTTP calls, sleeps, heavy computation) outside the transaction." <>
            doubt(certain?, "queries of the silence") <> times(count)
        end,
        certain: certain?,
        weight: gap.us
      )
    end
  end

  # Taken before the silence and not unlocked before it.
  defp held_during?(%{result: :acquired, seq: seq, held_us: held, at: at}, gap),
    do: seq <= gap.after_seq and (held == nil or at + held > gap.at)

  defp held_during?(_lock, _gap), do: false

  defp idle_gap(gaps, locked_seq) do
    gaps
    |> Enum.filter(&(&1.after_seq >= locked_seq and &1.us >= @idle_us))
    |> Enum.max_by(& &1.us, fn -> nil end)
  end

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

  defp holders(transactions, table_waiter?) do
    for %{outcome: outcome, pid: pid} = txn <- transactions,
        outcome in [:commit, :rollback],
        pid != nil,
        lock <- txn.locks,
        lock.result == :acquired,
        lock.spec.scope != :advisory_session,
        resource <- holder_keys(lock, txn.repo, table_waiter?),
        reduce: %{} do
      acc ->
        tree = Map.get_lazy(acc, resource, &:gb_trees.empty/0)
        entry = {txn.ended, txn.seq, lock.order}
        Map.put(acc, resource, :gb_trees.enter(entry, {txn, lock}, tree))
    end
  end

  # A LOCK TABLE waiter also meets the row locks of the table.
  defp holder_keys(%{spec: %{scope: :row, tables: tables}} = lock, repo, true),
    do: exact_resources(lock, repo) ++ Enum.map(tables, &{:any, repo, &1})

  defp holder_keys(lock, repo, _table_waiter?), do: exact_resources(lock, repo)

  defp waiter_keys(%{spec: %{scope: :row, tables: tables}} = lock, repo),
    do: exact_resources(lock, repo) ++ Enum.map(tables, &{:whole, repo, &1})

  defp waiter_keys(%{spec: %{scope: :table, tables: tables}}, repo),
    do: Enum.flat_map(tables, &[{:whole, repo, &1}, {:any, repo, &1}])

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
        lock.result in [:acquired, :none],
        do: {statement, side, lock}
  end

  defp waited({statement, side, lock}, holders) do
    candidates =
      lock
      |> waiter_keys(statement.repo)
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
          Enum.min_by(candidates, fn {txn, _lock} -> abs(statement.at - txn.ended) end)

        [wait(statement, side, lock, txn, held)]
    end
  end

  defp ends_near(tree, at) do
    iterator = :gb_trees.iterator_from({at - @wait_after_us, 0, 0}, tree)
    take_near(:gb_trees.next(iterator), at + @wait_before_us)
  end

  defp take_near({{ended, _, _}, value, iterator}, last) when ended <= last,
    do: [value | take_near(:gb_trees.next(iterator), last)]

  defp take_near(_past, _last), do: []

  defp held_up?({txn, held}, statement, lock) do
    txn.pid != statement.pid and held.at <= statement.started and
      txn.ended - statement.started >= @wait_overlap_us and
      Locks.conflict?(held.spec, lock.spec)
  end

  defp wait(statement, side, lock, txn, held) do
    waited_us = txn.ended - statement.started

    occurrence(
      :waited,
      {statement.origin, held.origin, tables([lock, held])},
      [side, {:txn, txn.seq, held.seq}],
      [statement.seq, held.seq],
      fn count ->
        "Likely waited #{ms(waited_us)}: #{query(statement)} asked for #{wanted(lock)} and " <>
          "ended just as #{transaction(txn.seq, held)} ended, which had held " <>
          "#{describe(held)} since query ##{held.seq}." <>
          times(count)
      end,
      certain: false,
      weight: waited_us
    )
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
    locks = Enum.reject(locks, &(&1.result in [:none, :unknown]))

    locks
    |> Enum.flat_map(level_reader(level, locks, repo))
    |> Enum.uniq_by(&elem(&1, 0))
    |> Enum.take(@resources)
  end

  defp level_reader(:exact, _locks, repo),
    do: fn lock -> Enum.map(exact_resources(lock, repo), &{&1, lock}) end

  # A table resource stands for every row the transaction locked in it.
  defp level_reader(:table, locks, repo) do
    ids = table_ids(locks)

    fn lock ->
      Enum.map(table_resources(lock, repo), fn resource ->
        {resource, Map.put(lock, :table_ids, Map.get(ids, resource_table(resource)))}
      end)
    end
  end

  # Per table, the ids of all its row locks, or nil when one lock's are unknown.
  defp table_ids(locks) do
    for %{spec: %{scope: scope, tables: tables}} = lock <- locks,
        scope in [:row, :table],
        table <- tables,
        reduce: %{} do
      acc -> Map.update(acc, table, ids_of(lock), &union(&1, ids_of(lock)))
    end
  end

  defp ids_of(%{spec: %{scope: :row, option: option}, ids: ids})
       when is_list(ids) and option != :skip_locked,
       do: MapSet.new(ids)

  defp ids_of(_lock), do: nil

  defp union(nil, _ids), do: nil
  defp union(_ids, nil), do: nil
  defp union(ids, more), do: MapSet.union(ids, more)

  # Known ids with none in common: surely different rows.
  defp apart?(%{table_ids: %MapSet{} = one}, %{table_ids: %MapSet{} = other}),
    do: MapSet.disjoint?(one, other)

  defp apart?(_lock, _other), do: false

  # The exact resources a transaction got hold of, with their order: what can
  # serialise two transactions.
  defp exact_held(%{locks: locks, repo: repo}) do
    held =
      for lock <- locks,
          lock.result == :acquired,
          resource <- exact_resources(lock, repo),
          do: {resource, lock}

    held |> Enum.uniq_by(fn {resource, lock} -> {resource, lock.spec} end) |> Enum.take(@gates)
  end

  defp file(pairs, _txn, [], _exact), do: pairs

  defp file(pairs, txn, [{first, %{result: :acquired} = a} | rest], exact) do
    gates = for {resource, lock} <- exact, lock.order < a.order, do: {resource, lock}

    rest
    |> Enum.reduce(pairs, &pair(&1, &2, txn, {first, a}, gates))
    |> file(txn, rest, exact)
  end

  defp file(pairs, txn, [_failed | rest], exact), do: file(pairs, txn, rest, exact)

  # The second lock must be one that waits.
  defp pair({second, b}, pairs, txn, {first, a}, gates) do
    case b.spec.option == nil and b.order > a.order and distinct?(first, second) do
      true -> add_variant(pairs, {first, second}, txn, a, b, gates)
      false -> pairs
    end
  end

  # Two table wide resources must be two tables. One id, or two statements on
  # one table with the same params, is likely one row: no order to invert.
  defp distinct?({:table, _, one}, {:table, _, other}), do: one != other

  defp distinct?({:row, repo, table, {_, same}}, {:row, repo, table, {_, same}}),
    do: false

  defp distinct?(_first, _second), do: true

  defp add_variant(pairs, key, txn, a, b, gates) do
    signature =
      {a.spec.mode, a.spec.write, a.spec.option, b.spec.mode, b.spec.write, a.origin, b.origin,
       Enum.map(gates, fn {resource, lock} -> {resource, lock.spec.mode} end),
       Map.get(a, :table_ids), Map.get(b, :table_ids)}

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
        resource == other and Locks.conflict?(lock.spec, held.spec)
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
        "Likely deadlock risk#{level_note(level)}: #{transaction(id1, a1)} takes " <>
          "#{describe(a1)} then #{describe(b1)}, while #{transaction(id2, b2)} " <>
          "takes #{describe(b2)} then #{describe(a2)} (queries ##{a1.seq}, ##{b1.seq} and " <>
          "##{b2.seq}, ##{a2.seq}; #{count} transactions follow one of the two orders). " <>
          "Take both locks in the same order in both."
      end
    }
  end

  defp level_note(:exact), do: ""
  defp level_note(:table), do: " (tables only: may touch different rows)"

  defp resource_table({:advisory, _repo, text, _identity}), do: "advisory " <> text
  defp resource_table(resource), do: elem(resource, 2)

  ## Words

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

  defp wanted(nil), do: "a lock"
  defp wanted(lock), do: describe(lock)

  defp lock_list(locks) do
    {shown, rest} = Enum.split(locks, 3)
    list = Enum.map_join(shown, ", ", &describe/1)

    case rest do
      [] -> list
      more -> list <> " and #{length(more)} more"
    end
  end

  # A query or a transaction by its number, with the Repo call site when known.
  defp query(%{seq: seq, origin: origin}), do: "query ##{seq}#{at(origin)}"

  defp transaction(id, %{origin: origin}), do: "transaction ##{id}#{at(origin)}"

  defp at(nil), do: ""
  defp at(origin), do: " at " <> origin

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
  defp exact_resources(%{spec: %{scope: :row, tables: tables, option: option}, ids: ids}, repo)
       when is_list(ids) and option != :skip_locked,
       do: for(table <- tables, id <- ids, do: {:row, repo, table, {:id, id}})

  defp exact_resources(%{spec: %{scope: :row, tables: tables}, row_key: key}, repo)
       when key != nil,
       do: for(table <- tables, do: {:row, repo, table, key})

  defp exact_resources(%{spec: %{scope: :table, tables: tables}}, repo),
    do: for(table <- tables, do: {:whole, repo, table})

  defp exact_resources(%{spec: %{key: {text, params?}}, identity: identity}, repo) do
    case {params?, identity} do
      {false, _identity} -> [{:advisory, repo, text, nil}]
      {true, nil} -> []
      {true, identity} -> [{:advisory, repo, text, identity}]
    end
  end

  defp exact_resources(_lock, _repo), do: []

  defp table_resources(%{spec: %{scope: scope, tables: tables}}, repo)
       when scope in [:row, :table],
       do: for(table <- tables, do: {:table, repo, table})

  defp table_resources(lock, repo), do: exact_resources(lock, repo)
end

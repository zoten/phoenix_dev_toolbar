defmodule PhoenixDevToolbar.Panels.EctoTimeline do
  @moduledoc false
  # What the Transactions view draws (ADR 08, ADR 20), from
  # PhoenixDevToolbar.Report's transactions and findings: positions in percent of
  # a time axis and every fact in words. Pure, and bounded: at most @cards cards,
  # @lanes (or @lanes_all) lock lanes and @blocks SQL blocks each, @findings
  # findings. Unknown times stay unknown: no bar, never a zero.

  alias PhoenixDevToolbar.Components
  alias PhoenixDevToolbar.Locks
  alias PhoenixDevToolbar.Truncate

  @cards 50
  @findings 20
  @lanes 12
  @lanes_all 50
  @blocks 100
  # A figure shows the locks that conflict, not every lock of its transactions.
  @figure_lanes 8
  @gap_us 100_000
  # Figures drawn without asking for them.
  @open_figures 2
  # A database error's victim and the transactions that may be its other side.
  @partners 3
  # A bar under this share of the axis is about 3 px: too short to tell apart.
  @tiny 0.5
  @cut_marks ["[REDACTED]", "…", "...", "[truncated]"]
  @error_kinds [:deadlock, :lock_timeout, :serialization]

  @type view :: %{
          cards: [map()],
          findings: [map()],
          total: non_neg_integer(),
          matching: non_neg_integer(),
          with_locks: non_neg_integer(),
          no_findings_text: String.t(),
          locks_only?: boolean()
        }

  @doc """
  The view of `transactions` (with their statements) and `findings`.

  Options: `sort:` (`:newest`, `:longest`, `:idle`), `locks_only:` (nil: on when
  any transaction has a lock), `open:` (the seqs showing every lane), `figures:`
  (the figure keys toggled: the first #{@open_figures} are open, the others closed), `pinned:`
  (a seq always among the cards) and `loose:` (a fun from a query seq outside any
  transaction to a transaction-like map, or nil).
  """
  @spec build([map()], [map()], keyword()) :: view()
  def build(transactions, findings, opts \\ []) do
    with_locks = Enum.count(transactions, &(&1.locks != []))
    locks_only? = locks_only(opts[:locks_only], with_locks)
    open = Keyword.get_lazy(opts, :open, &MapSet.new/0)
    pinned = opts[:pinned]

    matching =
      transactions
      |> Enum.filter(&matches?(&1, locks_only?, pinned))
      |> sort(Keyword.get(opts, :sort, :newest))

    {shown, rest} = Enum.split(matching, @cards)
    shown = shown ++ Enum.filter(rest, &(&1.seq == pinned))

    %{
      cards: Enum.map(shown, &card(&1, MapSet.member?(open, &1.seq))),
      findings:
        findings
        |> Enum.take(@findings)
        |> findings(transactions, opts[:loose])
        |> fold_figures(Keyword.get_lazy(opts, :figures, &MapSet.new/0)),
      no_findings_text: no_findings_text(with_locks, transactions),
      total: length(transactions),
      matching: length(matching),
      with_locks: with_locks,
      locks_only?: locks_only?
    }
  end

  # Nothing wrong is only said of locks that were read.
  defp no_findings_text(0, transactions),
    do: Enum.find_value(transactions, &locks_note/1) || "No locks read on this page."

  defp no_findings_text(_some, _transactions), do: "Nothing found wrong with this page's locks."

  defp locks_note(txn), do: cut(Map.get(txn, :locks_note), 200)
  defp open_for_us(txn), do: Map.get(txn, :open_for_us)

  defp locks_only(nil, with_locks), do: with_locks > 0
  defp locks_only(choice, _with_locks), do: choice

  defp matches?(%{seq: seq}, _locks_only?, seq), do: true
  defp matches?(_txn, false, _pinned), do: true
  defp matches?(txn, true, _pinned), do: txn.locks != [] or txn.findings != []

  defp sort(transactions, :longest), do: by(transactions, :held_us)
  defp sort(transactions, :idle), do: by(transactions, :idle_us)
  defp sort(transactions, _newest), do: Enum.sort_by(transactions, &{unix(&1.at), &1.seq}, :desc)

  # Unknown times last, newest first among equals.
  defp by(transactions, key),
    do: Enum.sort_by(transactions, &{Map.fetch!(&1, key) || -1, &1.seq}, :desc)

  ## Cards

  defp card(txn, all_lanes?) do
    statements = Map.get(txn, :statements, [])
    offsets = offsets(txn, statements)
    span = span_us(txn, offsets)
    limit = if_all(all_lanes?)
    {locks, more} = Enum.split(txn.locks, limit)

    blocks = blocks(offsets, span)

    %{
      seq: txn.seq,
      outcome: txn.outcome,
      partial?: txn.partial,
      outcome_text: outcome_text(txn),
      error: cut(txn.error, 200),
      held_us: txn.held_us,
      held_text: held_text(txn),
      locks_note: locks_note(txn),
      crowded?: crowded?(blocks),
      sql_us: txn.sql_us,
      idle_us: txn.idle_us,
      place: place(txn),
      origin: txn.origin || txn.caller,
      retry_of: txn.retry_of,
      span_us: span,
      ticks: ticks(span),
      blocks: blocks,
      blocks_more: max(length(offsets) - @blocks, 0),
      gap: gap(txn, offsets, span),
      ragged?: txn.outcome in [:open, :lost],
      lock_count: length(txn.locks),
      lanes: Enum.map(locks, &lane(&1, txn, span)),
      more: length(more),
      expanded?: all_lanes?,
      expandable?: length(txn.locks) > @lanes
    }
  end

  defp held_text(txn) do
    case {open_for_us(txn), txn.held_us} do
      {nil, nil} -> "held unknown"
      {nil, us} -> "held " <> duration(us)
      {open, _held} -> "open for " <> duration(open)
    end
  end

  defp crowded?(blocks) do
    blocks
    |> Enum.filter(&(&1.width < @tiny))
    |> Enum.map(& &1.left)
    |> Enum.sort()
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.any?(fn [a, b] -> b - a < @tiny end)
  end

  defp if_all(true), do: @lanes_all
  defp if_all(false), do: @lanes

  # Each statement but `begin` with its start on the transaction's own axis
  # (0 is the end of `begin`); nil when the start was not captured.
  defp offsets(%{partial: partial?, at: at}, statements) do
    for statement <- statements, statement.transaction != :begin do
      {statement, start_us(partial?, statement, at)}
    end
  end

  defp start_us(true, _statement, _at), do: nil

  defp start_us(false, statement, at),
    do: max(diff(statement.at, at) - (statement.duration_us || 0), 0)

  defp span_us(%{partial: true}, _offsets), do: nil

  defp span_us(txn, offsets) do
    statements = for {statement, start} <- offsets, do: start + (statement.duration_us || 0)

    locks =
      for %{requested_us: requested} = lock <- txn.locks, requested != nil do
        requested + lock.duration_us + (lock.held_us || 0)
      end

    Enum.max([txn.held_us || 0, open_for_us(txn) || 0, 1] ++ statements ++ locks)
  end

  defp blocks(_offsets, nil), do: []

  defp blocks(offsets, span) do
    for {statement, start} <- Enum.take(offsets, @blocks) do
      duration = statement.duration_us || 0

      %{
        seq: statement.seq,
        left: percent(start, span),
        width: percent(duration, span),
        error?: statement.error != nil,
        control: statement.transaction,
        label: block_label(statement, start)
      }
    end
  end

  defp block_label(statement, start) do
    "Query #{statement.seq}, at #{duration(start)} for #{duration(statement.duration_us)}: " <>
      failed_word(statement.error) <> (cut(statement.sql, 120) || "unknown SQL")
  end

  defp failed_word(nil), do: ""
  defp failed_word(_error), do: "failed: "

  defp gap(%{longest_gap: %{us: us, after_seq: after_seq}}, offsets, span)
       when us >= @gap_us and span != nil do
    start =
      Enum.find_value(offsets, 0, fn {statement, at} ->
        statement.seq == after_seq && at + (statement.duration_us || 0)
      end)

    %{
      left: percent(start, span),
      width: percent(us, span),
      text: "#{duration(us)} no SQL",
      us: us
    }
  end

  defp gap(_txn, _offsets, _span), do: nil

  ## Lanes

  defp lane(lock, txn, span) do
    marks = marks(lock, txn.findings)
    {lock, released} = drawn(lock, txn)

    %{
      order: lock.order,
      seq: lock.seq,
      mode: lock.mode,
      mode_text: mode_text(lock),
      table: table_text(lock),
      row: row_text(lock),
      requested_us: lock.requested_us,
      duration_us: lock.duration_us,
      held_us: lock.held_us,
      result: lock.result,
      implied?: not lock.explicit,
      status: status(lock, txn, released),
      notes: notes(lock),
      marks: marks,
      query_bar: query_bar(lock, span, 0),
      held_bar: held_bar(lock, txn, span, 0),
      arrow?: arrow?(lock, txn, released)
    }
  end

  # The lock as drawn, and why it ended before its transaction did (nil when it
  # did not). One still held by an open transaction is held for as long as that
  # has been open.
  defp drawn(%{requested_us: requested, held_us: held, result: result} = lock, txn)
       when requested != nil and held != nil and result not in [:none, :failed] do
    released_at = requested + lock.duration_us + held
    last = last_end(txn)

    case last != nil and released_at < last do
      true -> {lock, released(txn, released_at)}
      false -> {still_held(lock, open_for_us(txn)), nil}
    end
  end

  defp drawn(lock, _txn), do: {lock, nil}

  defp still_held(lock, nil), do: lock

  defp still_held(lock, open),
    do: %{lock | held_us: max(open - lock.requested_us - lock.duration_us, lock.held_us)}

  # Where the last captured statement ended, on the transaction's own axis.
  defp last_end(%{partial: true}), do: nil

  defp last_end(txn) do
    case for(%{at: %DateTime{} = at} <- Map.get(txn, :statements, []), do: diff(at, txn.at)) do
      [] -> txn.held_us
      ends -> Enum.max(ends)
    end
  end

  defp released(txn, released_at) do
    at_release =
      for %{at: %DateTime{} = at} = statement <- Map.get(txn, :statements, []),
          diff(at, txn.at) == released_at,
          do: statement

    cond do
      Enum.any?(at_release, & &1.error) -> "released by the error"
      Enum.any?(at_release, &savepoint?/1) -> "released by a rollback to a savepoint"
      true -> "released earlier"
    end
  end

  defp savepoint?(%{sql: sql}) when is_binary(sql), do: sql =~ ~r/\A\s*rollback\s+to\b/i
  defp savepoint?(_statement), do: false

  defp query_bar(_lock, nil, _offset), do: nil
  defp query_bar(%{requested_us: nil}, _span, _offset), do: nil

  defp query_bar(lock, span, offset) do
    %{
      left: percent(offset + lock.requested_us, span),
      width: percent(lock.duration_us, span)
    }
  end

  defp held_bar(_lock, _txn, nil, _offset), do: nil
  defp held_bar(%{requested_us: nil}, _txn, _span, _offset), do: nil

  defp held_bar(%{result: result}, _txn, _span, _offset) when result in [:none, :failed], do: nil

  defp held_bar(%{held_us: nil, scope: :advisory_session} = lock, _txn, span, offset) do
    start = offset + lock.requested_us + lock.duration_us
    %{left: percent(start, span), width: percent(span - start, span)}
  end

  defp held_bar(%{held_us: nil}, _txn, _span, _offset), do: nil

  defp held_bar(lock, _txn, span, offset) do
    %{
      left: percent(offset + lock.requested_us + lock.duration_us, span),
      width: percent(lock.held_us, span)
    }
  end

  # Still held where the drawing stops.
  defp arrow?(%{result: result}, _txn, _released) when result in [:none, :failed], do: false
  defp arrow?(_lock, _txn, released) when released != nil, do: false
  defp arrow?(%{scope: :advisory_session, held_us: nil}, _txn, _released), do: true
  defp arrow?(_lock, %{outcome: outcome}, _released), do: outcome in [:open, :lost]

  defp status(lock, txn, nil), do: status(lock, txn)

  defp status(lock, _txn, released),
    do: asked(lock) <> ", then held #{duration(lock.held_us)}, " <> released

  defp status(%{result: :failed} = lock, txn),
    do: "failed after #{duration(lock.duration_us)}" <> failure(txn.error_kind)

  defp status(%{result: :acquired} = lock, %{outcome: :none}),
    do: asked(lock) <> ", released as soon as it ended"

  defp status(%{result: :none} = lock, _txn), do: asked(lock) <> ", no rows: nothing locked"

  defp status(%{result: :unknown, option: :try} = lock, _txn),
    do: asked(lock) <> ", may not have been taken (try lock)"

  defp status(%{result: :unknown} = lock, _txn),
    do: asked(lock) <> ", whether it was taken is unknown"

  defp status(%{held_us: nil, scope: :advisory_session} = lock, _txn),
    do: asked(lock) <> ", not released by the end of the capture"

  defp status(%{held_us: nil} = lock, _txn), do: asked(lock) <> ", held for an unknown time"

  defp status(lock, %{outcome: :open}),
    do: asked(lock) <> ", then held #{duration(lock.held_us)} so far"

  defp status(lock, %{outcome: :lost}),
    do: asked(lock) <> ", then held at least #{duration(lock.held_us)}"

  defp status(lock, _txn), do: asked(lock) <> ", then held #{duration(lock.held_us)}"

  defp failure(:deadlock), do: ": deadlock victim"
  defp failure(:lock_timeout), do: ": lock not granted"
  defp failure(:serialization), do: ": serialization failure"
  defp failure(:statement_timeout), do: ": statement timeout"
  defp failure(_other), do: ""

  defp asked(lock), do: "query #{duration(lock.duration_us)}"

  defp notes(lock) do
    Enum.reject(
      [option_text(lock.option), scope_text(lock.scope)],
      &is_nil/1
    )
  end

  defp option_text(:nowait), do: "nowait"
  defp option_text(:skip_locked), do: "skip locked"
  defp option_text(:try), do: "try"
  defp option_text(_none), do: nil

  defp scope_text(:advisory_session), do: "session scope: outlives the transaction"
  defp scope_text(:advisory_xact), do: "released with the transaction"
  defp scope_text(_scope), do: nil

  # What the findings say about this very lock.
  defp marks(lock, findings) do
    findings
    |> Enum.flat_map(&mark(&1, lock.seq))
    |> Enum.uniq()
  end

  defp mark(%{kind: :waited, seqs: [seq | _]} = finding, seq),
    do: [{:warn, certainty(finding) <> " waited"}]

  defp mark(%{kind: :waited, seqs: [_, seq]} = finding, seq),
    do: [{:warn, certainty(finding) <> " made another wait"}]

  # The database names the statement it failed, the first seq.
  defp mark(%{kind: kind, seqs: [seq | _]}, seq) when kind in @error_kinds,
    do: [{:error, kind_text(kind)}]

  defp mark(%{kind: :opposite_order, seqs: seqs}, seq),
    do: in_seqs(seqs, seq, {:warn, "opposite order"})

  defp mark(_finding, _seq), do: []

  defp in_seqs(seqs, seq, mark) do
    case seq in seqs do
      true -> [mark]
      false -> []
    end
  end

  ## Findings and their figures

  defp findings(findings, transactions, loose) do
    by_seq = Map.new(transactions, &{&1.seq, &1})

    findings
    |> Enum.with_index(1)
    |> Enum.map(fn {finding, n} ->
      named = finding.transactions |> Enum.map(&by_seq[&1]) |> Enum.reject(&is_nil/1)

      %{
        id: n,
        kind: finding.kind,
        kind_text: kind_text(finding.kind),
        severity: severity(finding.kind),
        certain?: finding.certain,
        text: finding.text,
        count: finding.count,
        transactions: finding.transactions,
        queries: loose_seqs(finding, named),
        figure: figure(finding, named, transactions, loose),
        figure_toggle: nil,
        same_as: nil
      }
    end)
    |> Enum.map_reduce(%{}, &once/2)
    |> elem(0)
  end

  # Findings about the same transactions share one figure.
  defp once(%{figure: nil} = finding, drawn), do: {finding, drawn}

  defp once(finding, drawn) do
    key = figure_key(finding.figure)

    case drawn do
      %{^key => id} -> {%{finding | figure: nil, same_as: id}, drawn}
      _first -> {finding, Map.put(drawn, key, finding.id)}
    end
  end

  defp figure_key(figure),
    do: figure.sides |> Enum.map(& &1.seq) |> Enum.sort() |> Enum.join("-")

  # The first figures are open and the others closed, until toggled. A closed
  # one is not rendered.
  defp fold_figures(findings, toggled) do
    findings
    |> Enum.map_reduce(0, fn
      %{figure: nil} = finding, index ->
        {finding, index}

      finding, index ->
        key = figure_key(finding.figure)
        open? = index < @open_figures != MapSet.member?(toggled, key)
        toggle = %{key: key, open?: open?, sides: length(finding.figure.sides)}
        figure = if_open(finding.figure, open?)
        {%{finding | figure: figure, figure_toggle: toggle}, index + 1}
    end)
    |> elem(0)
  end

  defp if_open(figure, true), do: figure
  defp if_open(_figure, false), do: nil

  # The queries it names that belong to none of its transactions.
  defp loose_seqs(finding, named) do
    inside = for txn <- named, statement <- Map.get(txn, :statements, []), do: statement.seq
    finding.seqs -- inside
  end

  defp severity(kind) when kind in @error_kinds, do: :error
  defp severity(_kind), do: :warn

  defp figure(%{kind: :waited} = finding, named, _transactions, loose) do
    case {named, loose_side(finding, named, loose)} do
      {[one, two], _} -> draw(finding, order_waiter(finding, one, two), nil)
      {[holder], %{} = waiter} -> draw(finding, [waiter, holder], nil)
      _one_side -> nil
    end
  end

  defp figure(finding, [one, two | _], _transactions, _loose),
    do: draw(finding, [one, two], nil)

  # A database error names the victim only.
  defp figure(%{kind: kind} = finding, [victim], transactions, _loose)
       when kind in @error_kinds do
    {partners, seqs} = transactions |> partners(finding, victim) |> Enum.unzip()

    draw(
      %{finding | seqs: finding.seqs ++ Enum.concat(seqs)},
      [victim | partners],
      partners_note(partners)
    )
  end

  defp figure(_finding, _named, _transactions, _loose), do: nil

  # The captured transactions that were running while the victim's query failed
  # and held, or asked for, a conflicting lock on a row or table of its own:
  # those on a row provably the same, else those where it cannot be told. Each
  # with the queries of those locks.
  defp partners(transactions, %{seqs: [failed | _]}, victim) do
    with %{at: %DateTime{} = at} = statement <-
           Enum.find(Map.get(victim, :statements, []), &(&1.seq == failed)),
         wanted when wanted != [] <-
           victim.locks |> Enum.reject(&(&1.result == :none)) |> Enum.take(@lanes_all) do
      window = {unix(at) - (statement.duration_us || 0), unix(at)}

      found =
        for %{partial: false, held_us: held} = txn <- transactions,
            held != nil,
            txn.seq != victim.seq,
            locks = alive(txn, window),
            match = best_match(wanted, locks),
            match != nil,
            do: {match, txn}

      found
      |> prefer_same()
      |> Enum.take(@partners)
      |> Enum.map(fn {{_level, seqs}, txn} -> {txn, seqs} end)
    else
      _none -> []
    end
  end

  defp prefer_same(found) do
    case Enum.filter(found, &match?({{:same, _}, _}, &1)) do
      [] -> found
      same -> same
    end
  end

  # The locks a transaction had asked for, and not yet given up, in the window.
  defp alive(txn, {from, to}) do
    start = unix(txn.at)

    for %{requested_us: requested} = lock <- txn.locks,
        requested != nil,
        lock.result != :none,
        start + requested <= to,
        until(txn, lock, start + requested) >= from,
        do: lock
  end

  defp until(txn, lock, asked) do
    case {txn.outcome, lock.result} do
      {:open, result} when result != :failed -> :infinity
      _ended -> asked + lock.duration_us + (lock.held_us || 0)
    end
  end

  # nil, or {:same | :unknown, the seqs of the conflicting locks}.
  defp best_match(wanted, locks) do
    matches =
      for lock <- locks,
          mine <- wanted,
          level = level(mine, lock),
          level != :different,
          Locks.conflict?(spec(mine), spec(lock)),
          do: {level, lock.seq}

    case matches do
      [] ->
        nil

      _some ->
        best = if_same(Enum.any?(matches, &match?({:same, _}, &1)))
        {best, for({^best, seq} <- matches, uniq: true, do: seq)}
    end
  end

  defp if_same(true), do: :same
  defp if_same(false), do: :unknown

  defp spec(lock),
    do: %{mode: lock.mode, scope: lock.scope, write: write(lock.mode, lock[:sql])}

  defp write(:write, "DELETE" <> _), do: :delete
  defp write(_mode, _sql), do: :update

  defp partners_note([]),
    do: "The database names only the victim, and the other side was not captured on this page."

  defp partners_note([partner]),
    do: "The database names only the victim: ##{partner.seq} is likely the other side."

  defp partners_note(partners),
    do:
      "The database names only the victim: one of " <>
        Enum.map_join(partners, ", ", &"##{&1.seq}") <> " is likely the other side."

  # The waiter (its query is the first the finding names) goes on top.
  defp order_waiter(%{seqs: [waiter | _]}, one, two) do
    case Enum.any?(Map.get(two, :statements, []), &(&1.seq == waiter)) do
      true -> [two, one]
      false -> [one, two]
    end
  end

  defp loose_side(%{seqs: [waiter | _]} = finding, named, loose) when is_function(loose, 1) do
    case waiter in loose_seqs(finding, named) do
      true -> loose.(waiter)
      false -> nil
    end
  end

  defp loose_side(_finding, _named, _loose), do: nil

  # All sides on one axis when they ran near each other, else each from its
  # own start. nil when a start or a length is unknown.
  defp draw(finding, sides, note) do
    case Enum.all?(sides, &(&1.held_us != nil)) do
      true -> draw_known(finding, sides, note)
      false -> nil
    end
  end

  defp draw_known(finding, sides, note) do
    starts = Enum.map(sides, &unix(&1.at))
    first = Enum.min(starts)
    lengths = Enum.map(sides, &length_us/1)
    shared? = shared?(starts, lengths)
    offsets = offsets_on(shared?, starts, first)

    span =
      offsets |> Enum.zip(lengths) |> Enum.map(fn {o, l} -> o + l end) |> Enum.max() |> max(1)

    conflicting = conflicting(finding, sides)
    letters = letters(conflicting)

    %{
      shared?: shared?,
      note: join_notes([note, apart_note(shared?, starts)]),
      span_us: span,
      ticks: ticks(span),
      release: release(finding, sides, offsets, span, shared?),
      sides:
        [sides, offsets, lengths, conflicting, letters]
        |> Enum.zip()
        |> Enum.map(fn {txn, offset, length, locks, lettered} ->
          side(txn, offset, length, Enum.zip(locks, lettered), span, finding)
        end)
    }
  end

  defp length_us(txn) do
    ends =
      for %{requested_us: requested} = lock <- txn.locks, requested != nil do
        requested + lock.duration_us + (lock.held_us || 0)
      end

    Enum.max([txn.held_us, open_for_us(txn) || 0] ++ ends)
  end

  # Near enough that one axis still shows each of them next to the first.
  defp shared?([start | starts], [length | lengths]) do
    starts
    |> Enum.zip(lengths)
    |> Enum.all?(fn other ->
      [{start_a, length_a}, {start_b, length_b}] = Enum.sort([{start, length}, other])
      start_b - (start_a + length_a) <= Enum.max([length_a, length_b, @gap_us])
    end)
  end

  defp offsets_on(true, starts, first), do: Enum.map(starts, &(&1 - first))
  defp offsets_on(false, starts, _first), do: Enum.map(starts, fn _start -> 0 end)

  defp apart_note(true, _starts), do: nil

  defp apart_note(false, starts),
    do:
      "These did not run at the same time (started " <>
        "#{duration(Enum.max(starts) - Enum.min(starts))} apart): each is drawn from its own start."

  defp join_notes(notes) do
    case Enum.reject(notes, &is_nil/1) do
      [] -> nil
      kept -> Enum.join(kept, " ")
    end
  end

  # Per side, the locks on a resource the other side locks too (the first side
  # against all the others); failing that, on a table it locks, else the ones
  # the finding names.
  defp conflicting(finding, [first | others]) do
    theirs = %{locks: Enum.flat_map(others, & &1.locks)}

    [
      pick(finding, first, theirs)
      | Enum.map(others, &pick(finding, &1, first))
    ]
  end

  defp pick(finding, txn, other) do
    locks =
      first_found([
        fn -> shared_by(txn, other, &keys/1) end,
        fn -> shared_by(txn, other, & &1.tables) end,
        fn -> Enum.filter(txn.locks, &(&1.seq in finding.seqs)) end,
        fn -> txn.locks end
      ])

    locks |> prefer(finding.seqs) |> Enum.take(@figure_lanes) |> Enum.sort_by(& &1.order)
  end

  defp first_found([last]), do: last.()

  defp first_found([find | rest]) do
    case find.() do
      [] -> first_found(rest)
      found -> found
    end
  end

  defp shared_by(txn, other, key) do
    theirs = other.locks |> Enum.flat_map(&List.wrap(key.(&1))) |> MapSet.new()

    Enum.filter(txn.locks, fn lock ->
      lock.tables != [] and Enum.any?(List.wrap(key.(lock)), &MapSet.member?(theirs, &1))
    end)
  end

  defp prefer(locks, seqs), do: Enum.sort_by(locks, &(&1.seq not in seqs))

  # What surely identifies what a lock is on: the table of a table lock; else
  # the table and row, and the query with its params. Empty when neither is known.
  defp keys(%{scope: :table, tables: tables}), do: [{:table, tables}]
  defp keys(%{option: :skip_locked}), do: []
  defp keys(lock), do: row_key(lock) ++ query_key(lock)

  defp row_key(lock) do
    case Map.get(lock, :row) do
      row when is_binary(row) -> [{:row, lock.tables, row}]
      _unknown -> []
    end
  end

  # Cut or redacted text says nothing about being equal.
  defp query_key(%{sql: sql, rows: rows}) when is_binary(sql) and is_binary(rows) do
    case String.ends_with?(sql, " [truncated]") or String.contains?(rows, @cut_marks) do
      true -> []
      false -> [{:query, sql, rows}]
    end
  end

  defp query_key(_lock), do: []

  # Whether two locks are on the same thing, provably not, or it cannot be told.
  defp level(a, b) do
    cond do
      advisory?(a) != advisory?(b) -> :different
      not advisory?(a) and disjoint?(a.tables, b.tables) -> :different
      :table in [a.scope, b.scope] -> :same
      Enum.any?(keys(a), &(&1 in keys(b))) -> :same
      other_row?(a, b) -> :different
      true -> :unknown
    end
  end

  defp advisory?(%{scope: scope}), do: scope in [:advisory_xact, :advisory_session]

  defp disjoint?(a, b), do: a -- b == a

  defp other_row?(a, b) do
    case {row_key(a), row_key(b), query_key(a), query_key(b)} do
      {[one], [two], _, _} -> one != two
      {_, _, [{:query, sql, one}], [{:query, sql, two}]} -> one != two
      _cannot_tell -> false
    end
  end

  # Per side and lock, a letter: the same one is the same row or table. nil
  # when what a lock is on is not known.
  defp letters(sides) do
    {letters, _seen} =
      Enum.map_reduce(sides, %{}, fn locks, seen ->
        Enum.map_reduce(locks, seen, &letter/2)
      end)

    letters
  end

  defp letter(lock, seen) do
    case keys(lock) do
      [] ->
        {nil, seen}

      keys ->
        letter = Enum.find_value(keys, &seen[&1]) || next_letter(seen)
        {letter, Enum.reduce(keys, seen, &Map.put(&2, &1, letter))}
    end
  end

  defp next_letter(seen) do
    used = seen |> Map.values() |> Enum.uniq() |> length()
    <<?A + rem(used, 26)>>
  end

  defp side(txn, offset, length, locks, span, finding) do
    %{
      seq: txn.seq,
      loose?: Map.get(txn, :loose?, false),
      place: place(txn),
      outcome_text: outcome_text(txn),
      life: %{left: percent(offset, span), width: percent(length, span)},
      lanes:
        Enum.map(locks, fn {lock, letter} ->
          {drawn, released} = drawn(lock, txn)

          %{
            order: lock.order,
            seq: lock.seq,
            letter: letter,
            mode: lock.mode,
            mode_text: mode_text(lock),
            table: table_text(lock),
            row: row_text(lock),
            implied?: not lock.explicit,
            result: lock.result,
            status: status(drawn, txn, released),
            at_text: at_text(lock, offset),
            marks: marks(lock, [finding]),
            named?: lock.seq in finding.seqs,
            query_bar: query_bar(drawn, span, offset),
            held_bar: held_bar(drawn, txn, span, offset),
            arrow?: arrow?(drawn, txn, released)
          }
        end)
    }
  end

  defp at_text(%{requested_us: nil}, _offset), do: "asked at an unknown time"
  defp at_text(%{requested_us: at}, offset), do: "asked at #{duration(offset + at)} on this axis"

  # Where the holder of a wait ended: the line the waiter's query ends on.
  defp release(%{kind: :waited, seqs: [_waiter, held]}, sides, offsets, span, true) do
    sides
    |> Enum.zip(offsets)
    |> Enum.find_value(fn {txn, offset} ->
      Enum.any?(txn.locks, &(&1.seq == held)) &&
        %{left: percent(offset + txn.held_us, span), text: "##{txn.seq} ends"}
    end)
  end

  defp release(_finding, _sides, _offsets, _span, _shared?), do: nil

  ## Words

  @spec kind_text(atom()) :: String.t()
  def kind_text(:deadlock), do: "deadlock"
  def kind_text(:lock_timeout), do: "lock timeout"
  def kind_text(:serialization), do: "serialization failure"
  def kind_text(:waited), do: "lock wait"
  def kind_text(:opposite_order), do: "opposite order"
  def kind_text(:session_advisory), do: "session advisory lock"
  def kind_text(:lock_outside_transaction), do: "lock outside a transaction"
  def kind_text(:held_idle), do: "locks held while idle"
  def kind_text(other), do: to_string(other)

  defp certainty(%{certain: true}), do: "certainly"
  defp certainty(_finding), do: "likely"

  defp outcome_text(%{outcome: :commit} = txn), do: "committed" <> trimmed(txn)

  defp outcome_text(%{outcome: :rollback} = txn),
    do: "rolled back" <> rollback_why(txn[:error_kind]) <> trimmed(txn)

  defp outcome_text(%{outcome: :open}), do: "still open"
  defp outcome_text(%{outcome: :lost}), do: "connection lost: no commit or rollback"
  defp outcome_text(_txn), do: "not in a transaction"

  defp rollback_why(nil), do: ""
  defp rollback_why(:other), do: " after an error"
  defp rollback_why(kind), do: failure(kind)

  defp trimmed(%{partial: true}), do: " (start trimmed: times unknown)"
  defp trimmed(_txn), do: ""

  @doc "Where a transaction ran, as `handle_event \"save\"`."
  @spec place(map()) :: String.t()
  def place(%{loose?: true} = txn), do: txn[:origin] || "outside a transaction"

  def place(txn) do
    name = txn[:event] || txn[:message]

    case {txn[:callback], name} do
      {nil, _name} -> "unknown callback"
      {callback, nil} -> to_string(callback)
      {callback, name} -> "#{callback} #{inspect(name)}"
    end
  end

  @doc "A lock's mode in words."
  @spec mode_text(map()) :: String.t()
  def mode_text(%{scope: scope, mode: mode}) when scope in [:advisory_xact, :advisory_session],
    do: "advisory lock (#{mode})"

  def mode_text(%{scope: :table, mode: mode}), do: "#{words(mode)} table lock"
  def mode_text(%{mode: :write} = lock), do: "write lock (#{verb(lock[:sql])})"
  def mode_text(%{mode: mode}), do: words(mode)

  defp words(mode), do: mode |> to_string() |> String.upcase() |> String.replace("_", " ")

  defp verb(sql) when is_binary(sql) do
    cond do
      String.starts_with?(sql, "DELETE") -> "DELETE"
      String.starts_with?(sql, "INSERT") -> "upsert"
      true -> "UPDATE"
    end
  end

  defp verb(_sql), do: "UPDATE"

  defp table_text(%{scope: scope}) when scope in [:advisory_xact, :advisory_session], do: "key"
  defp table_text(%{tables: []}), do: "unknown table"
  defp table_text(%{tables: tables}), do: Enum.join(tables, ", ")

  # Which rows: what the lock says, else the query's params.
  defp row_text(lock) do
    case lock[:row] do
      row when is_binary(row) -> cut(row, 80)
      _unknown -> params_text(lock.rows)
    end
  end

  defp params_text(rows) when is_binary(rows) and rows != "[]", do: "params " <> cut(rows, 40)
  defp params_text(_rows), do: ""

  defp cut(nil, _bytes), do: nil
  defp cut(text, bytes) when byte_size(text) <= bytes, do: text
  defp cut(text, bytes), do: Truncate.prefix(text, bytes) <> "…"

  ## Time

  # Round steps (1, 2 or 5 times a power of ten), at most five ticks.
  defp ticks(nil), do: []

  defp ticks(span) do
    step = step(span / 4, 1)

    for i <- 0..div(span, step) do
      %{left: percent(i * step, span), label: tick_label(i * step)}
    end
  end

  defp step(target, magnitude) do
    cond do
      magnitude >= target -> magnitude
      magnitude * 2 >= target -> magnitude * 2
      magnitude * 5 >= target -> magnitude * 5
      true -> step(target, magnitude * 10)
    end
  end

  defp tick_label(0), do: "0"

  defp tick_label(us) when us >= 1_000_000 and rem(us, 1_000_000) == 0,
    do: "#{div(us, 1_000_000)} s"

  defp tick_label(us) when rem(us, 1000) == 0, do: "#{div(us, 1000)} ms"
  defp tick_label(us), do: "#{us / 1000} ms"

  @spec duration(non_neg_integer() | nil) :: String.t()
  defp duration(us), do: Components.duration(us)

  defp percent(_value, span) when span <= 0, do: 0.0
  defp percent(value, span), do: Float.round(min(max(value / span, 0), 1) * 100.0, 2)

  defp unix(%DateTime{} = at), do: DateTime.to_unix(at, :microsecond)
  defp unix(_unknown), do: 0

  defp diff(%DateTime{} = a, %DateTime{} = b), do: DateTime.diff(a, b, :microsecond)
  defp diff(_a, _b), do: 0
end

defmodule PhoenixDevToolbar.Locks do
  @moduledoc false
  # Which database locks a statement asks for (ADR 20), read from its stored SQL
  # at read time, never in a telemetry handler. A hand written tokenizer, one
  # pass with no backtracking: string literals, comments and quoted identifiers
  # never read as clauses. What it cannot tell stays unknown (empty `tables`,
  # nil advisory `key`), never guessed.

  @typedoc """
  A row lock clause (`:for_*`), an implied row lock (`:write`), a `LOCK TABLE`
  mode, or an advisory lock mode.
  """
  @type mode ::
          :for_update
          | :for_no_key_update
          | :for_share
          | :for_key_share
          | :write
          | :access_share
          | :row_share
          | :row_exclusive
          | :share_update_exclusive
          | :share
          | :share_row_exclusive
          | :exclusive
          | :access_exclusive
          | :shared

  @type scope :: :row | :table | :advisory_xact | :advisory_session

  @typedoc "`:try` is a `pg_try_advisory_*`: whether it got the lock is not visible."
  @type option :: :nowait | :skip_locked | :try | nil

  @type lock :: %{
          mode: mode(),
          explicit: boolean(),
          scope: scope(),
          tables: [String.t()],
          option: option(),
          write: :update | :delete | :upsert | nil,
          key: {String.t(), boolean()} | nil,
          ids: [value()] | nil,
          others: [{String.t(), [value()]}],
          counted: :all | :positive | :no
        }

  @typedoc """
  One value the WHERE compares a column with: a literal, a param, or an array
  param (`= ANY($1)`). `ids` (of the `id` column) is nil when the statement does
  not surely name its rows that way; `others` are the other columns compared.
  `counted` says what the statement's row count proves of this lock: both ways
  (`:all`), only that it was taken (`:positive`), or nothing (`:no`).
  """
  @type value ::
          {:literal, integer() | String.t()} | {:param, pos_integer()} | {:any, pos_integer()}

  @typedoc "`key` of an advisory lock: its arguments as text, and whether they hold params."
  @type unlock :: :all | {String.t(), boolean()} | nil

  @type result :: %{locks: [lock()], unlocks: [unlock()], writes?: boolean()}

  @none %{locks: [], unlocks: [], writes?: false}
  # Only these words make tokenizing worth it (matched on the downcased SQL).
  @hints ["update", "delete", "for", "lock", "advisory", "insert", "merge", "truncate"]
  @truncated " [truncated]"

  @row_modes [:for_update, :for_no_key_update, :for_share, :for_key_share]

  # The words that cannot be a table alias.
  @reserved ~w(where on join inner left right full cross outer group order limit offset for
               using natural union intersect except having window returning set values
               lateral fetch lock as select from and or not)

  # Words of an advisory key that do not make it depend on a row.
  @key_words ~w(hashtext hashtextextended int int4 int8 integer bigint)

  @advisory %{
    "pg_advisory_lock" => {:advisory_session, :exclusive, nil},
    "pg_advisory_lock_shared" => {:advisory_session, :shared, nil},
    "pg_advisory_xact_lock" => {:advisory_xact, :exclusive, nil},
    "pg_advisory_xact_lock_shared" => {:advisory_xact, :shared, nil},
    "pg_try_advisory_lock" => {:advisory_session, :exclusive, :try},
    "pg_try_advisory_lock_shared" => {:advisory_session, :shared, :try},
    "pg_try_advisory_xact_lock" => {:advisory_xact, :exclusive, :try},
    "pg_try_advisory_xact_lock_shared" => {:advisory_xact, :shared, :try}
  }
  @unlocks ~w(pg_advisory_unlock pg_advisory_unlock_shared)

  # The words that end a WHERE, and those that make it name more than it says.
  @after_where ~w(order group limit offset for returning window having union intersect
                  except lock fetch)
  @opaque_words ~w(or select case)
  @write_verbs ~w(insert update delete merge)
  # The tables read of one statement: a hostile one names thousands.
  @max_tables 20

  @table_modes %{
    "access share" => :access_share,
    "row share" => :row_share,
    "row exclusive" => :row_exclusive,
    "share update exclusive" => :share_update_exclusive,
    "share" => :share,
    "share row exclusive" => :share_row_exclusive,
    "exclusive" => :exclusive,
    "access exclusive" => :access_exclusive
  }

  # Postgres' table level conflict matrix.
  @table_conflicts %{
    access_share: [:access_exclusive],
    row_share: [:exclusive, :access_exclusive],
    row_exclusive: [:share, :share_row_exclusive, :exclusive, :access_exclusive],
    share_update_exclusive: [
      :share_update_exclusive,
      :share,
      :share_row_exclusive,
      :exclusive,
      :access_exclusive
    ],
    share: [
      :row_exclusive,
      :share_update_exclusive,
      :share_row_exclusive,
      :exclusive,
      :access_exclusive
    ],
    share_row_exclusive: [
      :row_exclusive,
      :share_update_exclusive,
      :share,
      :share_row_exclusive,
      :exclusive,
      :access_exclusive
    ],
    exclusive: [
      :row_share,
      :row_exclusive,
      :share_update_exclusive,
      :share,
      :share_row_exclusive,
      :exclusive,
      :access_exclusive
    ],
    access_exclusive: [
      :access_share,
      :row_share,
      :row_exclusive,
      :share_update_exclusive,
      :share,
      :share_row_exclusive,
      :exclusive,
      :access_exclusive
    ]
  }

  # Postgres' row level conflict matrix.
  @row_conflicts %{
    for_key_share: [:for_update],
    for_share: [:for_no_key_update, :for_update],
    for_no_key_update: [:for_share, :for_no_key_update, :for_update],
    for_update: [:for_key_share, :for_share, :for_no_key_update, :for_update]
  }

  @doc """
  The locks `sql` asks for. `tail` is the end of a statement whose stored `sql`
  was cut (`sql_tail`). Anything that is not a binary asks for nothing.
  """
  @spec parse(term(), term()) :: result()
  def parse(sql, tail \\ nil)

  def parse(sql, tail) when is_binary(sql) do
    lower = String.downcase(sql, :ascii)
    tail = if is_binary(tail), do: tail

    case hinted?(lower) or (tail != nil and hinted?(String.downcase(tail, :ascii))) do
      true -> parse_hinted(sql, tail)
      false -> @none
    end
  end

  def parse(_sql, _tail), do: @none

  @doc """
  Whether two locks on the same resource conflict, as Postgres' tables say. An
  `UPDATE` or upsert counts as `FOR NO KEY UPDATE`, a `DELETE` as `FOR UPDATE`.
  A table lock meets a row lock through its implied table mode.
  """
  @spec conflict?(map(), map()) :: boolean()
  def conflict?(%{scope: :row} = a, %{scope: :row} = b),
    do: strength(b) in Map.fetch!(@row_conflicts, strength(a))

  def conflict?(%{scope: scope_a} = a, %{scope: scope_b} = b)
      when scope_a in [:row, :table] and scope_b in [:row, :table],
      do: table_mode(b) in Map.fetch!(@table_conflicts, table_mode(a))

  def conflict?(%{mode: a}, %{mode: b}), do: a != :shared or b != :shared

  defp strength(%{mode: :write, write: :delete}), do: :for_update
  defp strength(%{mode: :write}), do: :for_no_key_update
  defp strength(%{mode: mode}), do: mode

  defp table_mode(%{scope: :table, mode: mode}), do: mode
  defp table_mode(%{mode: mode}) when mode in @row_modes, do: :row_share
  defp table_mode(%{mode: :write}), do: :row_exclusive

  defp hinted?(lower), do: :binary.match(lower, @hints) != :nomatch

  defp parse_hinted(sql, tail) do
    body = String.replace_suffix(sql, @truncated, "")
    tree = body |> tokens() |> tree()

    case explained(tree) do
      :plan -> @none
      # Its rows are the plan's: they say nothing of the locks.
      {:run, statement} -> parse_tree(statement, sql, tail, fn _ -> {:no, :no} end)
      :no -> parse_tree(tree, sql, tail, &counting/1)
    end
  end

  # EXPLAIN plans its statement, locking no row, unless ANALYZE runs it.
  defp explained([{:w, "explain"}, {:g, options} | rest]) do
    case Enum.any?(split(options, :comma), &analyze_on?/1) do
      true -> {:run, rest}
      false -> :plan
    end
  end

  defp explained([{:w, "explain"}, {:w, analyze} | rest]) when analyze in ["analyze", "analyse"],
    do: {:run, skip_words(rest, ["verbose"])}

  defp explained([{:w, "explain"} | _rest]), do: :plan
  defp explained(_tree), do: :no

  defp analyze_on?([{:w, analyze} | value]) when analyze in ["analyze", "analyse"],
    do: value not in [[{:w, "false"}], [{:w, "off"}], [{:n, "0"}], [{:s, "false"}], [{:s, "off"}]]

  defp analyze_on?(_option), do: false

  defp parse_tree(tree, sql, tail, counting) do
    {locks, unlocks} =
      tree
      |> split(:semi)
      |> Enum.reduce({[], []}, &statement(&1, &2, counting.(&1)))

    locks = locks |> Enum.reverse() |> with_tail(tree, sql, tail) |> capped()
    %{locks: locks, unlocks: Enum.reverse(unlocks), writes?: writes?(tree)}
  end

  # The locks of the first tables named; those of the rest are not read.
  defp capped(locks) do
    {kept, _tables} =
      Enum.reduce(locks, {[], MapSet.new()}, fn
        %{tables: []} = lock, {kept, seen} ->
          {[lock | kept], seen}

        %{tables: tables} = lock, {kept, seen} ->
          {tables, seen} = tables |> Enum.reduce({[], seen}, &cap/2)

          case tables do
            [] -> {kept, seen}
            _some -> {[%{lock | tables: Enum.reverse(tables)} | kept], seen}
          end
      end)

    Enum.reverse(kept)
  end

  defp cap(table, {tables, seen}) do
    case MapSet.member?(seen, table) or MapSet.size(seen) < @max_tables do
      true -> {[table | tables], MapSet.put(seen, table)}
      false -> {tables, seen}
    end
  end

  # What the row count of this statement proves of its own locks and of those of
  # its subqueries. Under a write, rows written were locked rows read.
  defp counting([{:w, verb} | _]) when verb in ["update", "delete"], do: {:all, :positive}
  # ON CONFLICT DO NOTHING inserts no row yet may have locked some.
  defp counting([{:w, "insert"} | _]), do: {:positive, :positive}

  defp counting(_tokens), do: {:all, :no}

  defp writes?(tokens), do: writes?(tokens, nil)

  defp writes?([], _previous), do: false

  defp writes?([{:g, inner} = group | rest], _previous),
    do: writes?(inner, nil) or writes?(rest, group)

  defp writes?([{:w, word} = token | rest], previous) when word in @write_verbs,
    do: statement_start?(previous) or writes?(rest, token)

  defp writes?([token | rest], _previous), do: writes?(rest, token)

  ## Statements. Accumulators are reversed.

  # One query level: its subqueries first (they run first), then itself.
  # `{own, below}` is what the row count proves here and in the levels below.
  defp statement(tokens, acc, {own_count, below}) do
    {locks, unlocks} = advisory(tokens, children(tokens, acc, below))

    own =
      [&for_clauses/1, &share_of_tables/1, &writes/1]
      |> Enum.flat_map(& &1.(tokens))
      |> inherit(locks)
      |> named_rows(tokens)
      |> Enum.map(&%{&1 | counted: own_count})

    {Enum.reverse(own, locks), unlocks}
  end

  defp children(tokens, acc, below) do
    Enum.reduce(tokens, acc, fn
      {:g, inner}, acc ->
        inner |> split(:semi) |> Enum.reduce(acc, &statement(&1, &2, {below, below}))

      _token, acc ->
        acc
    end)
  end

  # A write of rows a subquery already locked with SKIP LOCKED or NOWAIT never
  # waits for them. The subqueries' locks are looked up once by their tables.
  defp inherit([], _inner), do: []

  defp inherit(own, inner) do
    spared =
      for %{option: option, tables: tables} <- inner,
          option in [:skip_locked, :nowait],
          into: %{},
          do: {tables, option}

    Enum.map(own, fn
      %{mode: :write, tables: tables} = lock ->
        %{lock | option: Map.get(spared, tables, lock.option)}

      lock ->
        lock
    end)
  end

  # FOR UPDATE and friends: only of a SELECT (CREATE POLICY and triggers have
  # their own `for update`).
  defp for_clauses(tokens) do
    case Enum.any?(tokens, &(&1 == {:w, "select"})) do
      true -> scan_for(tokens, level_tables(tokens), [])
      false -> []
    end
  end

  defp scan_for([], _tables, acc), do: Enum.reverse(acc)

  defp scan_for([{:w, "for"} | rest], tables, acc) do
    case clause(rest, tables) do
      {lock, rest} -> scan_for(rest, tables, [lock | acc])
      nil -> scan_for(rest, tables, acc)
    end
  end

  defp scan_for([_token | rest], tables, acc), do: scan_for(rest, tables, acc)

  # The words after `for`: {lock, rest}, or nil when it is not a lock clause.
  defp clause(tokens, tables) do
    case clause_mode(tokens) do
      {mode, rest} ->
        {of, rest} = clause_of(rest)
        {option, rest} = clause_option(rest)
        {row_lock(mode, locked_tables(of, tables), option), rest}

      nil ->
        nil
    end
  end

  defp clause_mode([{:w, "no"}, {:w, "key"}, {:w, "update"} | rest]),
    do: {:for_no_key_update, rest}

  defp clause_mode([{:w, "key"}, {:w, "share"} | rest]), do: {:for_key_share, rest}
  defp clause_mode([{:w, "update"} | rest]), do: {:for_update, rest}
  defp clause_mode([{:w, "share"} | rest]), do: {:for_share, rest}
  defp clause_mode(_tokens), do: nil

  defp clause_of([{:w, "of"} | rest]), do: names(rest)
  defp clause_of(rest), do: {nil, rest}

  defp clause_option([{:w, "nowait"} | rest]), do: {:nowait, rest}
  defp clause_option([{:w, "skip"}, {:w, "locked"} | rest]), do: {:skip_locked, rest}
  defp clause_option(rest), do: {nil, rest}

  # `OF` names aliases (or tables); one that resolves to nothing stays unknown.
  defp locked_tables(nil, tables), do: tables |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

  defp locked_tables(of, tables) do
    named = MapSet.new(of)

    for({table, alias_name} <- tables, alias_name in named or table in named, do: table)
    |> Enum.uniq()
  end

  defp row_lock(mode, tables, option),
    do: %{
      mode: mode,
      explicit: true,
      scope: :row,
      tables: tables,
      option: option,
      write: nil,
      key: nil,
      ids: nil,
      others: [],
      counted: :all
    }

  # `LOCK` and `TRUNCATE`, the statements that name their tables to lock them.
  defp share_of_tables(tokens), do: lock_table(tokens) ++ truncate(tokens)

  defp truncate([{:w, "truncate"} | rest]) do
    case rest |> skip_words(["table", "only"]) |> names() do
      {[_ | _] = names, _rest} -> [%{row_lock(:access_exclusive, names, nil) | scope: :table}]
      _unknown -> []
    end
  end

  defp truncate(_tokens), do: []

  # LOCK [TABLE] [ONLY] a, b [IN x MODE] [NOWAIT], the whole statement.
  defp lock_table([{:w, "lock"} | rest]) do
    rest = skip_words(rest, ["table", "only"])
    {names, rest} = names(rest)
    {mode, rest} = lock_table_mode(rest)
    {option, _rest} = clause_option(rest)

    case {names, mode} do
      {[_ | _], mode} when mode != nil ->
        [%{row_lock(mode, names, option) | scope: :table}]

      _unknown ->
        []
    end
  end

  defp lock_table(_tokens), do: []

  defp lock_table_mode([{:w, "in"} | rest]) do
    {words, rest} = Enum.split_while(rest, &(&1 != {:w, "mode"}))
    name = for({:w, word} <- words, do: word) |> Enum.join(" ")
    {Map.get(@table_modes, name), Enum.drop(rest, 1)}
  end

  defp lock_table_mode(rest), do: {:access_exclusive, rest}

  defp skip_words([{:w, word} | rest] = tokens, words) do
    case word in words do
      true -> skip_words(rest, words)
      false -> tokens
    end
  end

  defp skip_words(tokens, _words), do: tokens

  # UPDATE, DELETE and INSERT ... ON CONFLICT DO UPDATE lock the rows they write.
  # A verb starts its statement: first, or right after a CTE's parens.
  defp writes(tokens), do: writes(tokens, nil, nil, [])

  defp writes([], _previous, _insert, acc), do: Enum.reverse(acc)

  defp writes([{:w, "update"} = token | rest], previous, insert, acc) do
    cond do
      statement_start?(previous) ->
        writes(rest, token, insert, target(rest, :update) ++ acc)

      insert != nil and previous == {:w, "do"} ->
        writes(rest, token, nil, [write_lock(:upsert, [insert]) | acc])

      true ->
        writes(rest, token, insert, acc)
    end
  end

  defp writes([{:w, "delete"} = token, {:w, "from"} | rest], previous, insert, acc) do
    case statement_start?(previous) do
      true -> writes(rest, token, insert, target(rest, :delete) ++ acc)
      false -> writes(rest, token, insert, acc)
    end
  end

  defp writes([{:w, "insert"} = token, {:w, "into"} | rest], previous, insert, acc) do
    case {statement_start?(previous), name(rest)} do
      {true, {table, rest}} -> writes(rest, token, table, acc)
      _not_an_insert -> writes(rest, token, insert, acc)
    end
  end

  defp writes([token | rest], _previous, insert, acc), do: writes(rest, token, insert, acc)

  defp statement_start?(nil), do: true
  defp statement_start?({:g, _inner}), do: true
  defp statement_start?(_token), do: false

  defp target(tokens, verb) do
    case tokens |> skip_words(["only"]) |> name() do
      {table, _rest} -> [write_lock(verb, [table])]
      nil -> []
    end
  end

  defp write_lock(verb, tables),
    do: %{row_lock(:write, tables, nil) | explicit: false, write: verb}

  # pg_advisory_*(...) calls of this level, and its unlocks.
  defp advisory([{:w, "pg_" <> _ = function}, {:g, args} = group | rest], {locks, unlocks}) do
    acc =
      cond do
        is_map_key(@advisory, function) ->
          {scope, mode, option} = Map.fetch!(@advisory, function)
          lock = %{row_lock(mode, [], option) | scope: scope, key: key(args)}
          {[lock | locks], unlocks}

        function in @unlocks ->
          {locks, [key(args) | unlocks]}

        function == "pg_advisory_unlock_all" ->
          {locks, [:all | unlocks]}

        true ->
          {locks, unlocks}
      end

    advisory([group | rest], acc)
  end

  defp advisory([_token | rest], acc), do: advisory(rest, acc)
  defp advisory([], acc), do: acc

  # The key as text, when it is made of constants and params only.
  defp key([]), do: nil

  defp key(args) do
    case constant?(args) do
      true -> {render(args), params?(args)}
      false -> nil
    end
  end

  defp constant?(tokens) do
    Enum.all?(tokens, fn
      {:w, word} -> word in @key_words
      {:q, _name} -> false
      {:g, inner} -> constant?(inner)
      _literal -> true
    end)
  end

  defp params?(tokens) do
    Enum.any?(tokens, fn
      {:p, _param} -> true
      {:g, inner} -> params?(inner)
      _token -> false
    end)
  end

  defp render(tokens), do: Enum.map_join(tokens, " ", &render_token/1)

  defp render_token({:g, inner}), do: "(" <> render(inner) <> ")"
  defp render_token({:s, text}), do: "'" <> text <> "'"
  defp render_token({_kind, text}), do: text
  defp render_token(:comma), do: ","
  defp render_token(:dot), do: "."
  defp render_token(:semi), do: ";"

  ## The rows a level names

  # The equalities its WHERE ANDs on its only table. The level is read once,
  # however many locks it has.
  defp named_rows([], _tokens), do: []

  defp named_rows(locks, tokens) do
    where =
      with {:ok, where} <- where(tokens),
           false <- opaque?(where) do
        conjuncts(where)
      else
        _unknown -> []
      end

    name_rows(locks, where, tokens)
  end

  defp name_rows(locks, [], _tokens), do: locks

  # One look at the level per table and verb, however many locks share them: a
  # hostile statement has a thousand.
  defp name_rows(locks, where, tokens) do
    {locks, _seen} =
      Enum.map_reduce(locks, %{}, fn
        %{scope: :row, tables: [table], write: write} = lock, seen when write != :upsert ->
          {named, seen} = named(seen, {table, write}, where, tokens)
          {Map.merge(lock, named), seen}

        lock, seen ->
          {lock, seen}
      end)

    locks
  end

  defp named(seen, {table, write} = key, where, tokens) do
    case seen do
      %{^key => named} ->
        {named, seen}

      _full when map_size(seen) >= @max_tables ->
        {%{}, seen}

      _new ->
        named =
          case sole_table(tokens, table, write) do
            {:ok, alias_name} -> equalities(where, {table, alias_name})
            :error -> %{}
          end

        {named, Map.put(seen, key, named)}
    end
  end

  defp equalities(where, table) do
    found = Enum.flat_map(where, &equality(&1, table))

    ids =
      Enum.find_value(found, fn
        {"id", values} -> values
        _other -> nil
      end)

    %{ids: ids, others: Enum.reject(found, &match?({"id", _}, &1))}
  end

  defp sole_table(tokens, table, write) do
    joined? = Enum.any?(tokens, &(&1 in [{:w, "join"}, {:w, "using"}]))

    case {joined?, write, from_tables(tokens, nil, [])} do
      {false, :update, []} -> {:ok, target_alias(tokens, table)}
      {false, write, [{^table, alias_name}]} when write != :update -> {:ok, alias_name}
      _other -> :error
    end
  end

  defp target_alias([{:w, "update"} | rest], table) do
    case rest |> skip_words(["only"]) |> name() do
      {^table, rest} -> rest |> table_alias() |> elem(0) |> not_set()
      _other -> target_alias(rest, table)
    end
  end

  defp target_alias([_token | rest], table), do: target_alias(rest, table)
  defp target_alias([], _table), do: nil

  defp not_set("set"), do: nil
  defp not_set(alias_name), do: alias_name

  defp where(tokens) do
    with [_where | rest] <- Enum.drop_while(tokens, &(&1 != {:w, "where"})),
         false <- {:w, "where"} in rest do
      {:ok, Enum.take_while(rest, &(not ends_where?(&1)))}
    else
      _none_or_two -> :error
    end
  end

  defp ends_where?({:w, word}), do: word in @after_where
  defp ends_where?(_token), do: false

  defp opaque?(tokens) do
    Enum.any?(tokens, fn
      {:w, word} -> word in @opaque_words
      {:g, inner} -> opaque?(inner)
      _token -> false
    end)
  end

  defp conjuncts(tokens) do
    tokens
    |> split({:w, "and"})
    |> Enum.flat_map(fn
      [{:g, inner}] -> conjuncts(inner)
      condition -> [condition]
    end)
  end

  # `column = v`, `v = column`, `column = ANY($1)` or `column IN (v, ...)`:
  # `[{column, values}]`, else `[]`.
  defp equality(tokens, table) do
    case column(tokens, table) do
      {:ok, name, rest} -> found(name, compared(rest))
      :error -> reversed_equality(tokens, table)
    end
  end

  defp reversed_equality([value, {:o, "="} | rest], table) do
    case column(rest, table) do
      {:ok, name, []} -> found(name, values([[value]]))
      _other -> []
    end
  end

  defp reversed_equality(_tokens, _table), do: []

  defp found(_name, nil), do: []
  defp found(name, values), do: [{name, values}]

  defp compared([{:o, "="}, {:w, "any"}, {:g, [{:p, "$" <> position} | casts]}]) do
    case casts?(casts) do
      true -> [{:any, String.to_integer(position)}]
      false -> nil
    end
  end

  defp compared([{:o, "="} | value]), do: values([value])
  defp compared([{:w, "in"}, {:g, list}]), do: list |> split(:comma) |> values()
  defp compared(_tokens), do: nil

  # `column`, `alias.column`, `table.column` or `schema.table.column`:
  # {:ok, name, what follows}.
  defp column([{kind, schema}, :dot, {other, name}, :dot, {last, column} | rest], {table, _})
       when kind in [:w, :q] and other in [:w, :q] and last in [:w, :q] do
    case schema <> "." <> name == table do
      true -> {:ok, column, rest}
      false -> :error
    end
  end

  defp column([{kind, qualifier}, :dot, {last, column} | rest], {table, alias_name})
       when kind in [:w, :q] and last in [:w, :q] do
    case qualifier in [table, alias_name] do
      true -> {:ok, column, rest}
      false -> :error
    end
  end

  defp column([{kind, column} | rest], _table) when kind in [:w, :q], do: {:ok, column, rest}
  defp column(_tokens, _table), do: :error

  # Every value must be read: a part of the set would prove rows differ.
  defp values(lists) do
    found = Enum.map(lists, &value/1)

    case Enum.all?(found) do
      true -> found
      false -> nil
    end
  end

  defp value([{:o, "-"}, {:n, digits} | casts]), do: number("-" <> digits, casts)
  defp value([{:n, digits} | casts]), do: number(digits, casts)

  defp value([{:p, "$" <> position} | casts]),
    do: cast({:param, String.to_integer(position)}, casts)

  defp value([{:s, text} | casts]), do: cast({:literal, text}, casts)
  defp value(_tokens), do: nil

  defp number(digits, casts) when byte_size(digits) <= 20 do
    case Integer.parse(digits) do
      {number, ""} -> cast({:literal, number}, casts)
      _other -> nil
    end
  end

  defp number(_digits, _casts), do: nil

  defp cast(value, casts) do
    case casts?(casts) do
      true -> value
      false -> nil
    end
  end

  # What may follow a value: `::uuid`, `::bigint[]`.
  defp casts?([]), do: true
  defp casts?([{:o, ":"}, {:o, ":"}, {kind, _} | rest]) when kind in [:w, :q], do: casts?(rest)
  defp casts?([{:o, "["}, {:o, "]"} | rest]), do: casts?(rest)
  defp casts?(_tokens), do: false

  ## Tables of a level

  # [{table, alias | nil}] of the level's FROM and JOINs. A `FROM (subquery)`
  # alone takes the subquery's tables.
  defp level_tables(tokens) do
    case from_tables(tokens, nil, []) do
      [] -> nested_tables(tokens)
      tables -> tables
    end
  end

  defp nested_tables([{:w, word}, {:g, inner} | rest]) when word in ["from", "join"],
    do: level_tables(inner) ++ nested_tables(rest)

  defp nested_tables([_token | rest]), do: nested_tables(rest)
  defp nested_tables([]), do: []

  defp from_tables([], _previous, acc), do: Enum.reverse(acc)

  # `is distinct from` compares, it names no table.
  defp from_tables([{:w, "from"} = token | rest], previous, acc)
       when previous != {:w, "distinct"} do
    {rest, acc} = table_list(rest, acc)
    from_tables(rest, token, acc)
  end

  defp from_tables([{:w, "join"} = token | rest], _previous, acc) do
    {rest, acc} = table_list(rest, acc)
    from_tables(rest, token, acc)
  end

  defp from_tables([token | rest], _previous, acc), do: from_tables(rest, token, acc)

  # A name followed by parens is a function (`from generate_series(...)`).
  defp table_list(tokens, acc) do
    case tokens |> skip_words(["only", "lateral"]) |> name() do
      {_function, [{:g, _args} | _] = rest} ->
        {rest, acc}

      {table, rest} ->
        {alias_name, rest} = table_alias(rest)
        more_tables(rest, [{table, alias_name} | acc])

      nil ->
        {tokens, acc}
    end
  end

  defp more_tables([:comma | rest], acc), do: table_list(rest, acc)
  defp more_tables(rest, acc), do: {rest, acc}

  defp table_alias([{:w, "as"} | rest]), do: table_alias(rest)
  defp table_alias([{:q, alias_name} | rest]), do: {alias_name, rest}
  defp table_alias([{:w, word} | rest]) when word not in @reserved, do: {word, rest}
  defp table_alias(rest), do: {nil, rest}

  # `name` or `schema.name`: {name, rest} or nil.
  defp name([{kind, schema}, :dot, {other, table} | rest])
       when kind in [:w, :q] and other in [:w, :q],
       do: {schema <> "." <> table, rest}

  defp name([{:q, table} | rest]), do: {table, rest}
  defp name([{:w, word} | rest]) when word not in @reserved, do: {word, rest}
  defp name(_tokens), do: nil

  # Comma separated names: {names, rest}.
  defp names(tokens, acc \\ []) do
    case name(tokens) do
      {found, rest} -> more_names(descendants(rest), [found | acc])
      nil -> {Enum.reverse(acc), tokens}
    end
  end

  defp more_names([:comma | rest], acc), do: rest |> skip_words(["only"]) |> names(acc)
  defp more_names(rest, acc), do: {Enum.reverse(acc), rest}

  # `a *`: the table and its descendants.
  defp descendants([{:o, "*"} | rest]), do: rest
  defp descendants(rest), do: rest

  ## The tail of a cut statement

  defp with_tail(locks, _tree, _sql, nil), do: locks

  # Only a clause that ends the statement is read from the tail, and only from
  # a place that is surely outside a literal or a comment.
  defp with_tail(locks, tree, _sql, tail) do
    tables = level_tables(tree)
    lower = String.downcase(tail, :ascii)

    found =
      lower
      |> :binary.matches(["for", "do"])
      |> Enum.filter(fn {at, length} -> word_at?(lower, at, length) and code_at?(tail, at) end)
      |> Enum.flat_map(fn {at, _length} ->
        tail |> binary_part(at, byte_size(tail) - at) |> tokens() |> tail_lock(tables, tree)
      end)

    Enum.uniq(locks ++ found)
  end

  defp tail_lock([{:w, "for"} | rest], tables, _tree) do
    # Unmatched parens after it: the clause belongs to a subquery whose tables
    # were cut away.
    tables =
      case unmatched_close?(rest) do
        true -> []
        false -> tables
      end

    case clause(rest, tables) do
      {lock, _rest} -> [lock]
      nil -> []
    end
  end

  defp tail_lock([{:w, "do"}, {:w, "update"}, {:w, "set"} | _rest], _tables, tree) do
    case insert_target(tree) do
      nil -> []
      table -> [write_lock(:upsert, [table])]
    end
  end

  defp tail_lock(_tokens, _tables, _tree), do: []

  defp insert_target([{:w, "insert"}, {:w, "into"} | rest]) do
    case name(rest) do
      {table, _rest} -> table
      nil -> nil
    end
  end

  defp insert_target(_tree), do: nil

  defp unmatched_close?(tokens) do
    tokens
    |> Enum.reduce_while(0, fn
      :open, depth -> {:cont, depth + 1}
      :close, 0 -> {:halt, :unmatched}
      :close, depth -> {:cont, depth - 1}
      _token, depth -> {:cont, depth}
    end)
    |> Kernel.==(:unmatched)
  end

  defp word_at?(text, at, length),
    do: boundary?(text, at - 1) and boundary?(text, at + length)

  defp boundary?(text, at) when at < 0 or at >= byte_size(text), do: true
  defp boundary?(text, at), do: not word_byte?(:binary.at(text, at))

  # A statement ends outside literals, so a place with an odd number of quotes
  # after it is inside one. An unopened `*/` after it, or `--` before it on its
  # line, puts it in a comment.
  defp code_at?(tail, at) do
    before = binary_part(tail, 0, at)
    rest = binary_part(tail, at, byte_size(tail) - at)

    rem(length(:binary.matches(rest, "'")), 2) == 0 and not closes_comment?(rest) and
      not String.contains?(last_line(before), "--")
  end

  defp closes_comment?(text) do
    case {:binary.match(text, "*/"), :binary.match(text, "/*")} do
      {:nomatch, _open} -> false
      {_close, :nomatch} -> true
      {{close, _}, {open, _}} -> close < open
    end
  end

  defp last_line(text), do: text |> :binary.split("\n", [:global]) |> List.last()

  ## Tokens

  # Words are downcased (Postgres folds them); quoted names keep their case.
  # Parens stay flat here: `tree/1` groups them.
  defp tokens(sql), do: scan(sql, [])

  defp scan(<<>>, acc), do: Enum.reverse(acc)
  defp scan(<<c, rest::binary>>, acc) when c in [?\s, ?\n, ?\t, ?\r, ?\f], do: scan(rest, acc)
  defp scan(<<"--", rest::binary>>, acc), do: scan(line_end(rest), acc)
  defp scan(<<"/*", rest::binary>>, acc), do: scan(comment_end(rest, 1), acc)

  defp scan(<<c, rest::binary>>, acc) when c in [?e, ?E] and binary_part(rest, 0, 1) == "'" do
    <<?', literal::binary>> = rest
    {text, rest} = escaped(literal, [])
    scan(rest, [{:s, text} | acc])
  end

  defp scan(<<?', rest::binary>>, acc) do
    {text, rest} = quoted(rest, ?', [])
    scan(rest, [{:s, text} | acc])
  end

  defp scan(<<?", rest::binary>>, acc) do
    {text, rest} = quoted(rest, ?", [])
    scan(rest, [{:q, text} | acc])
  end

  defp scan(<<?$, c, _::binary>> = sql, acc) when c in ?0..?9 do
    <<?$, rest::binary>> = sql
    {digits, rest} = take(rest, &(&1 in ?0..?9))
    scan(rest, [{:p, "$" <> digits} | acc])
  end

  defp scan(<<?$, rest::binary>>, acc) do
    {tag, after_tag} = take(rest, &(word_byte?(&1) and &1 != ?$))

    case after_tag do
      <<?$, body::binary>> ->
        {text, rest} = dollar(body, "$" <> tag <> "$")
        scan(rest, [{:s, text} | acc])

      _not_a_quote ->
        scan(rest, [{:o, "$"} | acc])
    end
  end

  defp scan(<<?(, rest::binary>>, acc), do: scan(rest, [:open | acc])
  defp scan(<<?), rest::binary>>, acc), do: scan(rest, [:close | acc])
  defp scan(<<?,, rest::binary>>, acc), do: scan(rest, [:comma | acc])
  defp scan(<<?., rest::binary>>, acc), do: scan(rest, [:dot | acc])
  defp scan(<<?;, rest::binary>>, acc), do: scan(rest, [:semi | acc])

  defp scan(<<c, _::binary>> = sql, acc) when c in ?0..?9 do
    {digits, rest} = take(sql, &word_byte?/1)
    scan(rest, [{:n, digits} | acc])
  end

  defp scan(<<c, rest::binary>> = sql, acc) do
    case word_byte?(c) do
      true ->
        {word, rest} = take(sql, &word_byte?/1)
        scan(rest, [{:w, String.downcase(word, :ascii)} | acc])

      false ->
        scan(rest, [{:o, <<c>>} | acc])
    end
  end

  defp word_byte?(c), do: c in ?a..?z or c in ?A..?Z or c in ?0..?9 or c in [?_, ?$] or c >= 128

  # The longest prefix of bytes `keep?` accepts: {prefix, rest}.
  defp take(binary, keep?), do: take(binary, binary, keep?, 0)

  defp take(<<c, rest::binary>>, binary, keep?, size) do
    case keep?.(c) do
      true -> take(rest, binary, keep?, size + 1)
      false -> split_at(binary, size)
    end
  end

  defp take(<<>>, binary, _keep?, size), do: split_at(binary, size)

  defp split_at(binary, size),
    do: {binary_part(binary, 0, size), binary_part(binary, size, byte_size(binary) - size)}

  defp line_end(binary) do
    case :binary.split(binary, "\n") do
      [_comment, rest] -> rest
      [_comment] -> ""
    end
  end

  # Postgres block comments nest.
  defp comment_end(<<"*/", rest::binary>>, 1), do: rest
  defp comment_end(<<"*/", rest::binary>>, depth), do: comment_end(rest, depth - 1)
  defp comment_end(<<"/*", rest::binary>>, depth), do: comment_end(rest, depth + 1)
  defp comment_end(<<_, rest::binary>>, depth), do: comment_end(rest, depth)
  defp comment_end(<<>>, _depth), do: ""

  # A doubled quote is a quote; an unterminated one takes the rest.
  defp quoted(<<q, q, rest::binary>>, q, acc), do: quoted(rest, q, [q | acc])
  defp quoted(<<q, rest::binary>>, q, acc), do: {bytes(acc), rest}
  defp quoted(<<c, rest::binary>>, q, acc), do: quoted(rest, q, [c | acc])
  defp quoted(<<>>, _q, acc), do: {bytes(acc), ""}

  defp escaped(<<?\\, c, rest::binary>>, acc), do: escaped(rest, [c | acc])
  defp escaped(<<"''", rest::binary>>, acc), do: escaped(rest, [?' | acc])
  defp escaped(<<?', rest::binary>>, acc), do: {bytes(acc), rest}
  defp escaped(<<c, rest::binary>>, acc), do: escaped(rest, [c | acc])
  defp escaped(<<>>, acc), do: {bytes(acc), ""}

  defp bytes(reversed), do: reversed |> Enum.reverse() |> :erlang.list_to_binary()

  defp dollar(body, delimiter) do
    case :binary.split(body, delimiter) do
      [text, rest] -> {text, rest}
      [text] -> {text, ""}
    end
  end

  # Parens as `{:g, tokens}`; a stray `)` is dropped, an open one closed at the end.
  defp tree(tokens) do
    {current, stack} =
      Enum.reduce(tokens, {[], []}, fn
        :open, {current, stack} -> {[], [current | stack]}
        :close, {current, [parent | stack]} -> {[group(current) | parent], stack}
        :close, acc -> acc
        token, {current, stack} -> {[token | current], stack}
      end)

    close(current, stack)
  end

  defp close(current, []), do: Enum.reverse(current)
  defp close(current, [parent | stack]), do: close([group(current) | parent], stack)

  defp group(reversed), do: {:g, Enum.reverse(reversed)}

  defp split(tokens, separator) do
    tokens
    |> Enum.chunk_by(&(&1 == separator))
    |> Enum.reject(&match?([^separator | _], &1))
  end
end

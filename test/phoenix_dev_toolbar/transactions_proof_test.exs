defmodule PhoenixDevToolbar.TransactionsProofTest do
  # Only what the captured events prove (ADR 20).
  use ExUnit.Case, async: true

  import PhoenixDevToolbar.TxnEvents

  alias PhoenixDevToolbar.Locks
  alias PhoenixDevToolbar.Transactions

  defp build(events, opts \\ []), do: Transactions.build(events, opts)
  defp of(built, kind), do: Enum.filter(built.findings, &(&1.kind == kind))
  defp locks(built), do: Enum.flat_map(built.transactions, & &1.locks)
  defp sql(seq, who, ms, sql, opts \\ []), do: query(seq, who, ms, sql, opts)

  defp lock(seq, who, ms, id, opts \\ []),
    do: query(seq, who, ms, for_update("accounts"), [params: [id]] ++ opts)

  defp failed(seq, who, ms, message \\ "ERROR 23505 (unique_violation) duplicate"),
    do: query(seq, who, ms, ~s|INSERT INTO "t" VALUES (1)|, result: {:error, message})

  describe "1: an error ends the transaction's locks" do
    test "at the error, when nothing succeeds after it" do
      built =
        build([begin(1, :a, 0), lock(2, :a, 10, 1), failed(3, :a, 20), rollback(4, :a, 300)])

      assert [%{held_us: 10_000, released_by: :error, held_certain: false}] = locks(built)
      # Under an unseen savepoint the row would still be held during the silence.
      assert [%{kind: :held_idle, certain: false, text: text}] = built.findings
      assert text =~ "an error in a plain statement would have released them"
    end

    test "not when a later statement succeeds, or the commit does" do
      for rest <- [
            [sql(4, :a, 250, "SELECT 1"), rollback(5, :a, 260)],
            [commit(4, :a, 260)]
          ] do
        built = build([begin(1, :a, 0), lock(2, :a, 10, 1), failed(3, :a, 20)] ++ rest)
        assert [%{released_by: :transaction_end, held_us: 250_000}] = locks(built)
      end
    end

    test "not as a certainty when the error never reached the server" do
      built =
        build([
          begin(1, :a, 0),
          lock(2, :a, 10, 1),
          failed(3, :a, 20, "Postgrex expected an integer"),
          rollback(4, :a, 300)
        ])

      assert [%{released_by: :transaction_end, held_certain: false}] = locks(built)
      assert [%{certain: false, text: text}] = of(built, :held_idle)
      assert text =~ "Likely"
    end

    test "a session advisory lock survives it" do
      built =
        build([
          begin(1, :a, 0),
          sql(2, :a, 10, "SELECT pg_advisory_lock(7)"),
          failed(3, :a, 20),
          rollback(4, :a, 300)
        ])

      assert [%{released_by: nil, held_us: nil}] = locks(built)
    end
  end

  test "2: a locking subquery of a write is not a lock released at once" do
    claim =
      ~s|UPDATE jobs SET s = 1 WHERE id = (SELECT id FROM jobs FOR UPDATE SKIP LOCKED LIMIT 1) RETURNING id|

    cte = ~s|WITH j AS (SELECT id FROM jobs FOR UPDATE) INSERT INTO log SELECT id FROM j|

    for statement <- [claim, cte] do
      assert build([sql(1, :a, 0, statement, queued: true)]).findings == []
    end
  end

  test "3: a try lock may not have been granted" do
    built = build([sql(1, :a, 0, "SELECT pg_try_advisory_lock(43)", queued: true)])

    assert [%{certain: false, text: text}] = of(built, :session_advisory)
    assert text =~ "if it was granted"
  end

  describe "4: what a failed statement waited for" do
    defp error(message) do
      events = [
        begin(1, :a, 0),
        sql(2, :a, 10, ~s|UPDATE "child" SET "a" = 1 WHERE "id" = 1|, result: {:error, message}),
        rollback(3, :a, 20)
      ]

      hd(build(events).findings).text
    end

    test "is not known to be the statement's own lock" do
      text = error("ERROR 40P01 (deadlock_detected) deadlock detected")
      assert text =~ "may be another (foreign key, unique index, trigger)"
      assert text =~ "running a statement that takes a write lock (UPDATE) on child id = 1"
      refute text =~ "waiting for a write lock"
    end

    test "unless the message names it" do
      text =
        error(
          ~s|ERROR 40P01 (deadlock_detected) deadlock detected\n\nwhile locking tuple (0,1) in relation "parent"|
        )

      assert text =~ "waiting for a row of parent"
      refute text =~ "may be another"

      assert error(
               ~s|ERROR 55P03 (lock_not_available) could not obtain lock on row in relation "parent"|
             ) =~ "found a row of parent locked"
    end
  end

  describe "5: savepoints" do
    defp savepoints(statements) do
      inside = for {text, i} <- Enum.with_index(statements, 2), do: sql(i, :a, i * 10, text)
      build(Enum.concat([[begin(1, :a, 0)], inside, [commit(20, :a, 200)]]))
    end

    defp released(built), do: Enum.map(locks(built), &{&1.row, &1.released_by})
    defp take(id), do: ~s|SELECT 1 FROM "a" AS x WHERE x."id" = #{id} FOR UPDATE|

    test "ROLLBACK TO releases what was taken after, nested names and RELEASE included" do
      built =
        savepoints([
          take(1),
          "SAVEPOINT one",
          take(2),
          "SAVEPOINT two",
          take(3),
          "RELEASE SAVEPOINT two",
          "ROLLBACK TO SAVEPOINT one",
          take(2),
          ~s|SAVEPOINT "three"|,
          take(4),
          "ROLLBACK TO three"
        ])

      assert released(built) == [
               {"id = 1", :transaction_end},
               {"id = 2", :rollback_to_savepoint},
               {"id = 3", :rollback_to_savepoint},
               {"id = 2", :transaction_end},
               {"id = 4", :rollback_to_savepoint}
             ]

      assert [%{held_us: 180_000}, %{held_us: 40_000} | _] = locks(built)
    end
  end

  test "6: queries on another repo are not silence" do
    other = [repo: DemoWeb.OtherRepo, queued: true]

    events = fn took ->
      [
        begin(1, :a, 0),
        lock(2, :a, 10, 1),
        sql(3, :a, 250, "SELECT 1", [took: took] ++ other),
        sql(4, :a, 260, "SELECT 2"),
        commit(5, :a, 261)
      ]
    end

    assert of(build(events.(200)), :held_idle) == []
    assert [%{}] = of(build(events.(10)), :held_idle)
  end

  test "7: the row count speaks for the top level lock only" do
    subquery = ~s|SELECT count(*) FROM (SELECT 1 FROM "a" FOR UPDATE) AS s|
    cte = ~s|WITH u AS (UPDATE "a" SET x = 1) SELECT 1|
    claim = ~s|UPDATE "b" SET x = 1 WHERE y IN (SELECT y FROM "a" FOR UPDATE)|
    top = ~s|SELECT 1 FROM "a" FOR UPDATE|

    result = fn statement, rows ->
      built =
        build([begin(1, :a, 0), sql(2, :a, 1, statement, result: {:ok, rows}), commit(3, :a, 2)])

      Enum.map(locks(built), & &1.result)
    end

    assert result.(top, 0) == [:none]
    assert result.(top, 1) == [:acquired]
    assert result.(subquery, 0) == [:unknown]
    assert result.(subquery, 1) == [:unknown]
    assert result.(cte, 1) == [:unknown]
    assert result.(claim, 1) == [:acquired, :acquired]
    assert result.(claim, 0) == [:unknown, :none]
  end

  describe "8: rows apart" do
    defp by_tenant(seq, who, tenant, id) do
      sql(seq, who, seq, ~s|UPDATE "a" SET x = 1 WHERE "tenant_id" = $1 AND "id" = $2|,
        where: [{1, tenant}, {2, id}]
      )
    end

    defp crossed(t1, t2) do
      build([
        begin(10, :a, 10),
        by_tenant(11, :a, t1, 1),
        by_tenant(12, :a, t1, 2),
        commit(13, :a, 13),
        begin(30, :b, 30),
        by_tenant(31, :b, t2, 2),
        by_tenant(32, :b, t2, 1),
        commit(33, :b, 33)
      ])
    end

    test "by another column with a different value" do
      assert [%{}] = of(crossed(7, 7), :opposite_order)
      assert crossed(7, 8).findings == []
    end

    test "by another search_path" do
      take = fn seq, who, id -> lock(seq, who, seq, id) end

      crossed = fn one, other ->
        build([
          begin(10, :a, 10),
          sql(11, :a, 11, "SET LOCAL search_path TO #{one}"),
          take.(12, :a, 1),
          take.(13, :a, 2),
          commit(14, :a, 14),
          begin(30, :b, 30),
          sql(31, :b, 31, "SET search_path = #{other}"),
          take.(32, :b, 2),
          take.(33, :b, 1),
          commit(34, :b, 34)
        ])
      end

      assert [%{}] = of(crossed.("t1", "t1"), :opposite_order)
      assert crossed.("t1", "t2").findings == []
    end
  end

  describe "9: a queue of waiters" do
    test "the one ahead, which got the lock during the wait" do
      events = [
        begin(1, :a, 0),
        lock(2, :a, 1, 1, at: 1),
        commit(3, :a, 200),
        begin(4, :b, 10),
        lock(5, :b, 201, 1, took: 180, at: 2),
        commit(6, :b, 251),
        begin(7, :c, 20),
        lock(8, :c, 252, 1, took: 222, at: 3),
        commit(9, :c, 253)
      ]

      assert [b, c] = build(events) |> of(:waited) |> Enum.sort_by(&hd(&1.seqs))
      assert b.seqs == [5, 2]
      assert c.seqs == [8, 5]
      assert c.text =~ "query #8 (lib/app.ex:3) took 222 ms, up to 50 ms of it behind"
      assert c.text =~ "behind transaction #4 (lib/app.ex:2)"
      assert c.text =~ "The row was held 170 ms by transaction #1 before."
    end

    test "not under 10 ms" do
      events = [
        begin(1, :a, 0),
        lock(2, :a, 1, 1),
        commit(3, :a, 30),
        lock(4, :b, 31, 1, took: 9, queued: true)
      ]

      assert of(build(events), :waited) == []
    end
  end

  test "10: locks of Postgres repos only, and why" do
    for repo <- [DemoWeb.SQLiteRepo, DemoWeb.FakeRepo, No.Such.Repo] do
      built =
        build([
          begin(1, :a, 0, repo: repo),
          lock(2, :a, 1, 1, repo: repo),
          commit(3, :a, 2, repo: repo)
        ])

      assert [%{locks: [], locks_note: note, held_us: 2_000}] = built.transactions
      assert note =~ "Postgres repos only"
    end
  end

  describe "12: a transaction open now" do
    setup do
      %{events: [begin(1, :a, 0), lock(2, :a, 10, 1)], now: 1_800_000_000_000_000 + 500_000}
    end

    test "how long, and held_idle so far while its process does nothing", ctx do
      built = build(ctx.events, now: ctx.now, open?: fn _ -> true end, idle?: fn _ -> true end)

      assert [%{outcome: :open, open_for_us: 500_000}] = built.transactions
      assert [%{certain: true, text: text}] = of(built, :held_idle)
      assert text =~ "490 ms so far"
    end

    test "nothing while it runs a query, or once it is gone", ctx do
      busy = build(ctx.events, now: ctx.now, open?: fn _ -> true end, idle?: fn _ -> false end)
      assert [%{open_for_us: 500_000}] = busy.transactions
      assert busy.findings == []

      gone = build(ctx.events, now: ctx.now, open?: fn _ -> false end)
      assert [%{open_for_us: nil}] = gone.transactions
      assert gone.findings == []
    end

    test "a live process by default" do
      me = self()
      events = [begin(1, me, 0), lock(2, me, 10, 1)]
      assert [%{open_for_us: us}] = build(events).transactions
      assert is_integer(us)
    end
  end

  describe "order and words" do
    test "severity, then time lost, the order behind a deadlock next to it" do
      events = [
        begin(10, :a, 0),
        lock(11, :a, 1, 1),
        lock(12, :a, 2, 2),
        commit(13, :a, 400),
        begin(20, :b, 500),
        lock(21, :b, 501, 2),
        lock(22, :b, 502, 1, result: {:error, "ERROR 40P01 (deadlock_detected) x"}),
        rollback(23, :b, 503),
        sql(30, :c, 600, for_update("z"), params: [1], queued: true),
        begin(40, :d, 700),
        lock(41, :d, 701, 9),
        commit(42, :d, 1_000)
      ]

      assert [:deadlock, :opposite_order, :lock_outside_transaction | rest] =
               Enum.map(build(events).findings, & &1.kind)

      assert rest == [:held_idle]
    end

    test "one call site each, as file and line, advice last" do
      events = [
        begin(1, :a, 0),
        lock(2, :a, 1, 1, at: 11),
        commit(3, :a, 253, at: 12),
        lock(4, :b, 254, 1, took: 252, queued: true, at: 13)
      ]

      assert [%{text: text}] = of(build(events), :waited)

      assert text ==
               "Likely waited for accounts id = 1: query #4 (lib/app.ex:13) took 252 ms, up to " <>
                 "251 ms of it behind transaction #1 (lib/app.ex:11), which had held it since " <>
                 "query #2 and ended as this query did."
    end
  end

  test "nits: LOCK forms, no upsert from INSERT SELECT, EXPLAIN, TRUNCATE" do
    tables = fn text -> Enum.map(Locks.parse(text).locks, &{&1.mode, &1.tables}) end

    assert tables.("LOCK TABLE a * IN SHARE MODE") == [{:share, ["a"]}]
    assert tables.("LOCK a, ONLY b IN ROW SHARE MODE") == [{:row_share, ["a", "b"]}]

    assert tables.("INSERT INTO t SELECT * FROM a FOR NO KEY UPDATE") ==
             [{:for_no_key_update, ["a"]}]

    assert tables.("EXPLAIN SELECT * FROM a FOR UPDATE") == []
    assert tables.("EXPLAIN ANALYZE SELECT * FROM a FOR UPDATE") == [{:for_update, ["a"]}]
    assert tables.("TRUNCATE TABLE a, b CASCADE") == [{:access_exclusive, ["a", "b"]}]
  end
end

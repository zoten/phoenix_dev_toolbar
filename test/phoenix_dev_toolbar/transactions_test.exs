defmodule PhoenixDevToolbar.TransactionsTest do
  use ExUnit.Case, async: true

  import PhoenixDevToolbar.TxnEvents

  alias PhoenixDevToolbar.Transactions

  defp build(events, opts \\ []), do: Transactions.build(events, opts)
  defp kinds(%{findings: findings}), do: Enum.map(findings, & &1.kind)
  defp only(events), do: hd(build(events).transactions)

  describe "grouping" do
    test "the unqueued statements between begin and commit, with their times" do
      events = [
        begin(1, :a, 0),
        query(2, :a, 10, for_update("users"), params: [1], took: 2),
        query(3, :a, 250, ~s|UPDATE "users" SET "a" = $1|, took: 5),
        commit(4, :a, 260, took: 1)
      ]

      assert %{transactions: [txn], findings: findings, queries: queries} = build(events)

      assert %{
               seq: 1,
               end_seq: 4,
               outcome: :commit,
               partial: false,
               count: 2,
               held_us: 260_000,
               sql_us: 8_000,
               idle_us: 252_000,
               longest_gap: %{us: 235_000, after_seq: 2},
               error: nil,
               retry_of: nil
             } = txn

      assert [
               %{order: 1, seq: 2, requested_us: 8_000, held_us: 250_000, result: :acquired},
               %{order: 2, seq: 3, requested_us: 245_000, held_us: 10_000}
             ] = txn.locks

      assert [%{spec: %{mode: :for_update}}, %{spec: %{mode: :write}}] = txn.locks
      assert [%{kind: :held_idle, certain: true}] = findings

      assert hd(findings).text =~
               "Locks held 235 ms with no SQL running: a FOR UPDATE lock on users id = 1, after query #2 in transaction #1."

      assert %{1 => %{txn: 1, lock: nil}, 2 => %{txn: 1, lock: %{}}, 4 => %{txn: 1}} = queries
    end

    test "a queued query proves the transaction was lost, and is outside it" do
      events = [
        begin(1, :a, 0),
        query(2, :a, 5, "SELECT 1"),
        query(3, :a, 900, "SELECT 2", queued: true)
      ]

      assert %{
               transactions: [%{outcome: :lost, end_seq: nil, held_us: 5_000, count: 1}],
               queries: queries
             } = build(events)

      assert queries[3].txn == nil
    end

    test "another begin loses the one before; the last one stays open" do
      events = [begin(1, :a, 0), begin(2, :a, 10), query(3, :a, 20, "SELECT 1")]

      assert [%{seq: 1, outcome: :lost}, %{seq: 2, outcome: :open, held_us: 10_000}] =
               build(events).transactions
    end

    test "an end whose begin was trimmed is partial, its times unknown" do
      events = [query(5, :a, 20, for_update("users")), commit(6, :a, 30)]

      assert %{
               partial: true,
               seq: 5,
               end_seq: 6,
               outcome: :commit,
               held_us: nil,
               sql_us: nil,
               idle_us: nil,
               longest_gap: nil,
               locks: [lock]
             } = only(events)

      assert %{requested_us: nil, held_us: nil, result: :acquired} = lock
    end

    test "processes and repos never share a transaction" do
      events = [
        begin(1, :a, 0),
        begin(2, :b, 1),
        query(3, :a, 2, "SELECT 1"),
        query(4, :b, 3, "SELECT 2"),
        query(5, :a, 4, "SELECT 3", repo: Other.Repo),
        commit(6, :b, 5),
        commit(7, :a, 6)
      ]

      result = build(events)

      assert [%{seq: 1, count: 1, outcome: :commit}, %{seq: 2, count: 1, outcome: :commit}] =
               result.transactions

      assert result.queries[5].txn == nil
    end

    test "a failed statement, a rollback and the retry that follows" do
      events = [
        begin(1, :a, 0, at: 10),
        query(2, :a, 5, ~s|UPDATE "t" SET "a" = 1|,
          result: error("40001", "serialization_failure"),
          at: 11
        ),
        rollback(3, :a, 6),
        begin(4, :a, 8, at: 10),
        commit(5, :a, 9),
        begin(6, :a, 20, at: 10),
        commit(7, :a, 21)
      ]

      assert [first, second, third] = build(events).transactions
      assert %{outcome: :rollback, error_kind: :serialization, retry_of: nil} = first
      assert %{outcome: :commit, retry_of: 1, error: nil} = second
      assert third.retry_of == nil
      assert hd(build(events).findings).kind == :serialization
    end

    test "a streamed query is one lock, two different rows are two" do
      sql = for_update("users")

      events = [
        begin(1, :a, 0),
        query(2, :a, 1, sql, params: [1]),
        query(3, :a, 2, "SELECT 1"),
        query(4, :a, 3, sql, params: [1], result: {:ok, 0}),
        query(5, :a, 4, sql, params: [2]),
        commit(6, :a, 5)
      ]

      assert [%{order: 1, seq: 2}, %{order: 2, seq: 5}] = only(events).locks
    end

    test "SQLite takes no row locks" do
      events = [
        begin(1, :a, 0, repo: DemoWeb.SQLiteRepo),
        query(2, :a, 1, "UPDATE t SET a = 1", repo: DemoWeb.SQLiteRepo),
        commit(3, :a, 2, repo: DemoWeb.SQLiteRepo)
      ]

      assert %{count: 1, locks: []} = only(events)
    end

    test "odd data raises nothing" do
      odd = [
        query(1, :a, 0, nil, repo: nil),
        query(2, :a, 1, 42, result: nil, explain: :nope),
        %{query(3, :a, 2, "begin") | data: %{}},
        %{query(4, :a, 3, "commit") | data: %{sql: "commit", times: nil, pids: nil}},
        %{query(5, :a, 4, "x") | duration: nil},
        %PhoenixDevToolbar.Event{plugin: :request, kind: :dispatch, at: 0, data: %{}}
      ]

      assert %{transactions: _, findings: _, queries: _} = build(odd)
      assert %{transactions: []} = build([])
    end

    test "CheckRepoStatus queries are left out" do
      events = [query(1, :a, 0, "SELECT * FROM schema_migrations", queued: true)]
      assert build(events).queries == %{}
    end
  end

  describe "what the database said" do
    test "deadlock, lock_timeout and NOWAIT, with the lock asked for" do
      events = [
        begin(1, :a, 0),
        query(2, :a, 1, ~s|UPDATE "accounts" SET "a" = 1|,
          result: error("40P01", "deadlock_detected"),
          at: 7
        ),
        rollback(3, :a, 2),
        query(4, :b, 3, "SELECT 1 FROM users FOR UPDATE NOWAIT",
          queued: true,
          result: error("55P03", "lock_not_available")
        ),
        query(5, :c, 4, "SELECT 1", queued: true, result: error("57014", "query_canceled"))
      ]

      assert [timeout, deadlock] = build(events).findings
      assert %{kind: :deadlock, certain: true, seqs: [2], transactions: [1]} = deadlock

      assert deadlock.text =~
               "Deadlock (40P01): query #2 (lib/app.ex:7) failed and transaction #1 must roll back"

      assert deadlock.text =~ "running a statement that takes a write lock (UPDATE) on accounts"
      assert %{kind: :lock_timeout, transactions: [], seqs: [4]} = timeout
      assert timeout.text =~ "NOWAIT failed (55P03)"
      assert timeout.text =~ "FOR UPDATE lock on users"
    end

    test "a message that only holds the digits is not one" do
      events = [query(1, :a, 0, "SELECT 1", queued: true, result: {:error, "id 40001 40P01"})]
      assert build(events).findings == []
    end
  end

  describe "lock_outside_transaction" do
    test "an explicit lock on a queued query" do
      events = [query(1, :a, 0, for_update("users"), params: [1], queued: true, at: 3)]

      assert [%{kind: :lock_outside_transaction, certain: true, transactions: []} = finding] =
               build(events).findings

      assert finding.text =~
               "A FOR UPDATE lock on users id = 1 was released at once: query #1 (lib/app.ex:3)"

      assert finding.text =~ "was released at once"
    end

    test "not for an implied write, a failed query, or one that may be in a checkout" do
      for event <- [
            query(1, :a, 0, "UPDATE t SET a = 1", queued: true),
            query(1, :a, 0, for_update("t"), queued: true, result: {:error, "x"}),
            query(1, :a, 0, for_update("t"), queued: false),
            query(1, :a, 0, "SELECT pg_advisory_lock(1)", queued: true)
          ] do
        refute :lock_outside_transaction in kinds(build([event]))
      end

      assert :lock_outside_transaction in kinds(
               build([query(1, :a, 0, "SELECT pg_advisory_xact_lock(1)", queued: true)])
             )
    end
  end

  describe "session_advisory" do
    defp session_lock(seq, ms, opts \\ []),
      do:
        query(
          seq,
          :a,
          ms,
          "SELECT pg_advisory_lock($1)",
          Keyword.merge([params: [7], queued: true], opts)
        )

    test "a session lock never unlocked" do
      assert [%{kind: :session_advisory, certain: true} = finding] =
               build([session_lock(1, 0)]).findings

      assert finding.text =~ "A session exclusive advisory lock (key $1 with params [7])"
      assert finding.text =~ "no unlock was captured"
    end

    test "not when a later unlock may release it, and its hold ends there" do
      unlock = query(3, :a, 30, "SELECT pg_advisory_unlock($1)", params: [7])
      events = [begin(1, :a, 0), session_lock(2, 10, queued: false), unlock, commit(4, :a, 40)]

      assert %{findings: [], transactions: [%{locks: [%{held_us: 20_000}]}]} = build(events)
    end

    test "still when the unlock is of another key, or by another process" do
      for unlock <- [
            query(2, :a, 1, "SELECT pg_advisory_unlock($1)", params: [8], queued: true),
            query(2, :b, 1, "SELECT pg_advisory_unlock($1)", params: [7], queued: true)
          ] do
        assert :session_advisory in kinds(build([session_lock(1, 0), unlock]))
      end
    end
  end

  describe "held_idle" do
    test "not under 100 ms, without a lock, or before the lock was taken" do
      quiet = [begin(1, :a, 0), query(2, :a, 500, "SELECT 1"), commit(3, :a, 501)]
      assert build(quiet).findings == []

      before = [begin(1, :a, 0), query(2, :a, 500, for_update("t")), commit(3, :a, 501)]
      assert build(before).findings == []

      short = [begin(1, :a, 0), query(2, :a, 1, for_update("t")), commit(3, :a, 99)]
      assert build(short).findings == []
    end

    test "only likely when the page lost events" do
      events = [begin(1, :a, 0), query(2, :a, 1, for_update("t")), commit(3, :a, 301)]

      assert [%{certain: false, text: text}] =
               build(events, incomplete: MapSet.new([":a"])).findings

      assert text =~ "this page lost events"

      lock = query(1, :a, 0, "SELECT pg_advisory_lock(1)", queued: true)

      assert [%{kind: :session_advisory, certain: false}] =
               build([lock], incomplete: MapSet.new([":a"])).findings
    end
  end

  describe "waited" do
    # :a holds the row from 1 ms to its commit at 200 ms; :b asks at 20 ms.
    defp holder(opts \\ []) do
      [
        begin(1, :a, 0),
        query(2, :a, 1, Keyword.get(opts, :sql, for_update("users")), params: [1], at: 1),
        commit(5, :a, 200)
      ]
    end

    defp waiter(ended, opts \\ []) do
      who = Keyword.get(opts, :who, :b)
      sql = Keyword.get(opts, :sql, for_update("users"))
      asked = Keyword.get(opts, :asked, 20)

      [
        begin(3, who, 10),
        query(4, who, ended, sql,
          params: Keyword.get(opts, :params, [1]),
          took: ended - asked,
          at: 2
        ),
        commit(6, who, ended + 1)
      ]
    end

    test "a lock query that ended as the holder of the same row did" do
      assert [%{kind: :waited, certain: false, count: 1} = finding, %{kind: :held_idle}] =
               build(holder() ++ waiter(200.5)).findings

      assert finding.text =~
               "Likely waited for users id = 1: query #4 (lib/app.ex:2) took 181 ms, up to 180 ms of it behind"

      assert finding.text =~ "since query #2 and ended as this query did."
      assert finding.seqs == [4, 2]
      assert finding.transactions == [3, 1]
    end

    test "also for a statement outside a transaction" do
      update = query(4, :b, 200.4, for_update("users"), params: [1], took: 150, queued: true)
      findings = build(Enum.concat(holder(), [update])).findings
      assert %{transactions: [1], seqs: [4, 2]} = Enum.find(findings, &(&1.kind == :waited))
    end

    test "not for another row, unknown rows, the same process or compatible modes" do
      refute :waited in kinds(build(holder() ++ waiter(200.5, params: [2])))

      refute :waited in kinds(
               build(
                 holder() ++
                   waiter(200.5, params: ["[REDACTED]"], sql: ~s|UPDATE "users" SET "a" = $1|)
               )
             )

      refute :waited in kinds(build(holder() ++ waiter(200.5, who: :a)))

      share = ~s|SELECT x."id" FROM "users" AS x WHERE (x."id" = $1) FOR SHARE|
      refute :waited in kinds(build(holder(sql: share) ++ waiter(200.5, sql: share)))
    end

    test "not for NOWAIT or SKIP LOCKED, which never wait" do
      for option <- [" NOWAIT", " SKIP LOCKED"] do
        refute :waited in kinds(
                 build(holder() ++ waiter(200.5, sql: for_update("users") <> option))
               )
      end
    end

    test "not when the query ended too early or too late, or asked just before the end" do
      refute :waited in kinds(build(holder() ++ waiter(198)))
      refute :waited in kinds(build(holder() ++ waiter(206)))
      # Asked a moment before the end: no time to have waited.
      refute :waited in kinds(build(holder() ++ waiter(200.5, asked: 199.6)))
    end

    test "not while the holder's end was not captured" do
      open = Enum.take(holder(), 2)
      refute :waited in kinds(build(open ++ waiter(200.5)))
    end

    test "the same advisory key" do
      sql = "SELECT pg_advisory_xact_lock($1)"

      assert [%{kind: :waited, text: text} | _] =
               build(holder(sql: sql) ++ waiter(200.5, sql: sql)).findings

      assert text =~ "for advisory key $1 with params [1]"
      refute :waited in kinds(build(holder(sql: sql) ++ waiter(200.5, sql: sql, params: [2])))
    end

    test "a LOCK TABLE covers every row" do
      table = "LOCK TABLE users IN EXCLUSIVE MODE"
      assert :waited in kinds(build(holder(sql: table) ++ waiter(200.5)))
      assert :waited in kinds(build(holder() ++ waiter(200.5, sql: table)))
    end
  end

  describe "opposite_order" do
    # A transaction of `who` locking `[{table, id}]` in order.
    defp takes(base, who, rows, opts \\ []) do
      locks =
        rows
        |> Enum.with_index(1)
        |> Enum.map(fn {{table, id}, i} ->
          query(base + i, who, base + i, Keyword.get(opts, :sql, for_update(table)),
            params: [id],
            at: opts[:at] && opts[:at] + i
          )
        end)

      Enum.concat([[begin(base, who, base)], locks, [commit(base + 9, who, base + 9)]])
    end

    test "the same two rows the other way round" do
      events =
        takes(10, :a, [{"accounts", 1}, {"accounts", 2}], at: 10) ++
          takes(30, :b, [{"accounts", 2}, {"accounts", 1}], at: 20)

      assert [%{kind: :opposite_order, certain: false, count: 2} = finding] =
               build(events).findings

      assert finding.transactions == [10, 30]
      assert finding.seqs == [11, 12, 31, 32]
      assert finding.text =~ "Likely deadlock risk: transaction #10 (lib/app.ex:11)"
      refute finding.text =~ "tables only"
      assert finding.text =~ "Take both locks in one order."
    end

    test "tables only when the rows are unknown" do
      by_owner = fn table ->
        ~s|SELECT x."id" FROM "#{table}" AS x WHERE x."name" = $1 FOR UPDATE|
      end

      takes_by_owner = fn base, who, [{one, a}, {other, b}] ->
        [
          begin(base, who, base),
          query(base + 1, who, base + 1, by_owner.(one), params: [a]),
          query(base + 2, who, base + 2, by_owner.(other), params: [b]),
          commit(base + 3, who, base + 3)
        ]
      end

      events =
        takes_by_owner.(10, :a, [{"users", 1}, {"accounts", 2}]) ++
          takes_by_owner.(30, :b, [{"accounts", 3}, {"users", 4}])

      assert [%{kind: :opposite_order, text: text}] = build(events).findings
      assert text =~ "(tables only: may touch different rows)"
    end

    test "nothing when the ids prove the rows differ" do
      events =
        takes(10, :a, [{"users", 1}, {"accounts", 2}]) ++
          takes(30, :b, [{"accounts", 3}, {"users", 4}])

      assert build(events).findings == []
    end

    test "nothing for one table's rows apart, with the other table shared" do
      events =
        takes(10, :a, [{"users", 1}, {"accounts", 2}]) ++
          takes(30, :b, [{"accounts", 2}, {"users", 4}])

      assert build(events).findings == []
    end

    test "implied writes are enough" do
      writes = fn base, who, tables ->
        locks =
          for {table, i} <- Enum.with_index(tables, 1),
              do: query(base + i, who, base + i, ~s|UPDATE "#{table}" SET "a" = 1|)

        Enum.concat([[begin(base, who, base)], locks, [commit(base + 9, who, base + 9)]])
      end

      events = writes.(10, :a, ["users", "accounts"]) ++ writes.(30, :b, ["accounts", "users"])
      assert [:opposite_order] = kinds(build(events))
    end

    test "one finding per pair of patterns, however many transactions" do
      events =
        Enum.flat_map(1..20, fn i ->
          order = if rem(i, 2) == 0, do: [1, 2], else: [2, 1]
          at = if rem(i, 2) == 0, do: 10, else: 20
          takes(i * 100, :"p#{i}", Enum.map(order, &{"accounts", &1}), at: at)
        end)

      assert [%{kind: :opposite_order, count: 20}] = build(events).findings
    end

    test "not for one row reached by two statements" do
      read = for_update("users")
      again = ~s|SELECT x."name" FROM "users" AS x WHERE (x."id" = $1) FOR UPDATE|

      events =
        takes(10, :a, [{"users", 1}]) ++
          [
            begin(30, :b, 30),
            query(31, :b, 31, again, params: [1]),
            query(32, :b, 32, read, params: [1]),
            commit(33, :b, 33),
            begin(40, :c, 40),
            query(41, :c, 41, read, params: [1]),
            query(42, :c, 42, again, params: [1]),
            commit(43, :c, 43)
          ]

      assert build(events).findings == []
    end

    test "not under the same first lock" do
      events =
        takes(10, :a, [{"locks", 0}, {"users", 1}, {"accounts", 1}]) ++
          takes(30, :b, [{"locks", 0}, {"accounts", 1}, {"users", 1}])

      assert build(events).findings == []
    end

    test "still when the first locks are compatible" do
      share = fn id -> ~s|SELECT x."id" FROM "locks" AS x WHERE (x."id" = #{id}) FOR SHARE| end

      events =
        Enum.flat_map([{10, :a, ["users", "accounts"]}, {30, :b, ["accounts", "users"]}], fn
          {base, who, [one, two]} ->
            [
              begin(base, who, base),
              query(base + 1, who, base + 1, share.(0)),
              query(base + 2, who, base + 2, for_update(one), params: [1]),
              query(base + 3, who, base + 3, for_update(two), params: [1]),
              commit(base + 4, who, base + 4)
            ]
        end)

      assert [:opposite_order] = kinds(build(events))
    end

    test "not in one process, the same order, SHARE with SHARE, or a second lock that never waits" do
      one = takes(10, :a, [{"users", 1}, {"accounts", 1}])

      assert build(one ++ takes(30, :a, [{"accounts", 1}, {"users", 1}])).findings == []
      assert build(one ++ takes(30, :b, [{"users", 1}, {"accounts", 1}])).findings == []

      for option <- [" NOWAIT", " SKIP LOCKED"] do
        other =
          [
            begin(30, :b, 30),
            query(31, :b, 31, for_update("accounts"), params: [1]),
            query(32, :b, 32, for_update("users") <> option, params: [1]),
            commit(33, :b, 33)
          ]

        assert build(one ++ other).findings == [], option
      end

      share = fn base, who, tables ->
        [begin(base, who, base)] ++
          for {table, i} <- Enum.with_index(tables, 1),
              do: query(base + i, who, base + i, ~s|SELECT 1 FROM "#{table}" FOR SHARE|)
      end

      assert build(share.(10, :a, ["x", "y"]) ++ share.(30, :b, ["y", "x"])).findings == []
    end

    test "SKIP LOCKED first locks never hold the same rows" do
      worker = fn base, who, tables ->
        [begin(base, who, base)] ++
          for {table, i} <- Enum.with_index(tables, 1),
              do:
                query(
                  base + i,
                  who,
                  base + i,
                  ~s|SELECT 1 FROM "#{table}" FOR UPDATE SKIP LOCKED|
                )
      end

      assert build(worker.(10, :a, ["x", "y"]) ++ worker.(30, :b, ["y", "x"])).findings == []
    end

    test "the victim of a deadlock explains itself" do
      events =
        takes(10, :a, [{"users", 1}, {"accounts", 1}], at: 10) ++
          [
            begin(30, :b, 30),
            query(31, :b, 31, for_update("accounts"), params: [1], at: 21),
            query(32, :b, 32, for_update("users"),
              params: [1],
              at: 22,
              result: error("40P01", "deadlock_detected")
            ),
            rollback(33, :b, 33)
          ]

      assert [:deadlock, :opposite_order] = kinds(build(events))
      assert [_, victim] = build(events).transactions
      assert Enum.map(victim.findings, & &1.kind) == [:deadlock, :opposite_order]
    end
  end

  test "500 queries fold quickly" do
    events =
      Enum.flat_map(0..99, fn i ->
        base = i * 10 + 1
        who = :"p#{rem(i, 7)}"

        [
          begin(base, who, base),
          query(base + 1, who, base + 1, for_update("accounts"), params: [rem(i, 13)]),
          query(base + 2, who, base + 2, for_update("accounts"), params: [rem(i * 5, 11) + 20]),
          query(base + 3, who, base + 3, ~s|UPDATE "users" SET "a" = 1|),
          commit(base + 4, who, base + 4)
        ]
      end)

    {us, result} = :timer.tc(fn -> build(events) end)
    assert length(result.transactions) == 100
    assert length(events) == 500
    assert us < 1_000_000
  end
end

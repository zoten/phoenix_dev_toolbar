defmodule PhoenixDevToolbar.LocksTest do
  use ExUnit.Case, async: true

  alias PhoenixDevToolbar.Locks

  defp locks(sql, tail \\ nil) do
    for lock <- Locks.parse(sql, tail).locks,
        do: {lock.mode, lock.scope, lock.tables, lock.option}
  end

  describe "row lock clauses" do
    test "every mode, with NOWAIT and SKIP LOCKED" do
      for {clause, mode, option} <- [
            {"FOR UPDATE", :for_update, nil},
            {"FOR NO KEY UPDATE", :for_no_key_update, nil},
            {"FOR SHARE", :for_share, nil},
            {"FOR KEY SHARE", :for_key_share, nil},
            {"for update nowait", :for_update, :nowait},
            {"FOR SHARE SKIP LOCKED", :for_share, :skip_locked}
          ] do
        assert locks(~s|SELECT u0."id" FROM "users" AS u0 #{clause}|) ==
                 [{mode, :row, ["users"], option}],
               clause
      end
    end

    test "joins lock every table, OF only the named ones" do
      from =
        ~s|SELECT a0."id" FROM "a" AS a0 INNER JOIN "public"."b" AS b1 ON b1."id" = a0."b_id" | <>
          ~s|LEFT OUTER JOIN "c" AS c2 ON TRUE WHERE (a0."id" = $1) |

      assert [{:for_update, :row, ["a", "public.b", "c"], nil}] = locks(from <> "FOR UPDATE")

      assert [{:for_update, :row, ["a"], :skip_locked}] =
               locks(from <> "FOR UPDATE OF a0 SKIP LOCKED")

      assert [{:for_share, :row, ["a", "c"], nil}] = locks(from <> "FOR SHARE OF a0, c2")
      assert [{:for_update, :row, [], nil}] = locks(from <> "FOR UPDATE OF nothing")
    end

    test "in a subquery, and the write around it inherits SKIP LOCKED" do
      sql =
        ~s|UPDATE "jobs" AS o0 SET "state" = $1 WHERE o0."id" IN (SELECT s0."id" FROM "jobs" AS s0 | <>
          ~s|WHERE s0."state" = 'ready' LIMIT $2 FOR UPDATE SKIP LOCKED) RETURNING o0."id"|

      assert locks(sql) == [
               {:for_update, :row, ["jobs"], :skip_locked},
               {:write, :row, ["jobs"], :skip_locked}
             ]
    end

    test "literals, comments, dollar quotes and identifiers never match" do
      for sql <- [
            "SELECT 'for update' FROM users",
            "SELECT 'it''s for update' FROM users",
            "SELECT E'\\' for update' FROM users",
            "SELECT $tag$ for update $tag$ FROM users",
            "SELECT * FROM users -- for update",
            "SELECT * FROM users /* for /* nested */ update */",
            ~s|SELECT "for update" FROM users|,
            ~s|SELECT * FROM "for update"|,
            ~s|SELECT * FROM users WHERE note = $1 AND a IS DISTINCT FROM b|,
            "CREATE POLICY p ON users FOR UPDATE USING (true)",
            "EXPLAIN UPDATE users SET a = 1",
            "ALTER TABLE a ADD FOREIGN KEY (b) REFERENCES c (id) ON UPDATE CASCADE ON DELETE CASCADE"
          ] do
        assert locks(sql) == [], sql
      end
    end
  end

  describe "implied writes" do
    test "UPDATE, DELETE and upsert lock their target only" do
      assert [%{mode: :write, explicit: false, write: :update, tables: ["users"]}] =
               Locks.parse(~s|UPDATE "users" AS u0 SET "a" = $1 FROM "b" AS b1 WHERE b1.id = 1|).locks

      assert [%{write: :delete, tables: ["users"]}] =
               Locks.parse(~s|DELETE FROM "users" AS u0 USING "b" AS b1 WHERE b1.id = 1|).locks

      assert [%{write: :upsert, tables: ["users"]}] =
               Locks.parse(
                 ~s|INSERT INTO "users" ("a") VALUES ($1) ON CONFLICT ("a") DO UPDATE SET "a" = $2|
               ).locks

      assert locks(~s|INSERT INTO "users" ("a") VALUES ($1) ON CONFLICT DO NOTHING|) == []
      assert locks(~s|INSERT INTO "users" ("a") VALUES ($1)|) == []
    end

    test "in a CTE and after it" do
      sql = "WITH gone AS (DELETE FROM t WHERE id = 1 RETURNING *) UPDATE u SET a = 1"
      assert locks(sql) == [{:write, :row, ["t"], nil}, {:write, :row, ["u"], nil}]
    end
  end

  describe "table and advisory locks" do
    test "LOCK TABLE with its mode" do
      assert locks("LOCK TABLE a, b IN SHARE ROW EXCLUSIVE MODE NOWAIT") ==
               [{:share_row_exclusive, :table, ["a", "b"], :nowait}]

      assert locks(~s|lock "a"|) == [{:access_exclusive, :table, ["a"], nil}]
      assert locks("LOCK TABLE a IN NONSENSE MODE") == []
    end

    test "advisory locks: scope, shared, try and the key" do
      for {function, mode, scope, option} <- [
            {"pg_advisory_lock", :exclusive, :advisory_session, nil},
            {"pg_advisory_lock_shared", :shared, :advisory_session, nil},
            {"pg_advisory_xact_lock", :exclusive, :advisory_xact, nil},
            {"pg_advisory_xact_lock_shared", :shared, :advisory_xact, nil},
            {"pg_try_advisory_lock", :exclusive, :advisory_session, :try},
            {"pg_try_advisory_xact_lock", :exclusive, :advisory_xact, :try}
          ] do
        assert [%{mode: ^mode, scope: ^scope, option: ^option, key: {"$1", true}}] =
                 Locks.parse("SELECT #{function}($1)").locks,
               function
      end

      assert [%{key: {"hashtext ('billing')", false}}] =
               Locks.parse("SELECT pg_catalog.pg_advisory_xact_lock(hashtext('billing'))").locks

      # A key that depends on a column is not known.
      assert [%{key: nil}] = Locks.parse("SELECT pg_advisory_xact_lock(id) FROM jobs").locks
      assert Locks.parse("SELECT pg_advisory_unlock($1)").unlocks == [{"$1", true}]
      assert Locks.parse("SELECT pg_advisory_unlock_all()").unlocks == [:all]
    end
  end

  describe "cut SQL" do
    test "the clause at the end is read from the tail" do
      head = ~s|SELECT u0."id" FROM "users" AS u0 WHERE u0."id" IN ($1, $2| <> " [truncated]"

      assert locks(head, ", $900) FOR UPDATE OF u0 NOWAIT") ==
               [{:for_update, :row, ["users"], :nowait}]

      assert locks(head, "$9) FOR NO KEY UPDATE") ==
               [{:for_no_key_update, :row, ["users"], nil}]
    end

    test "a tail never reads a literal or a comment as a clause" do
      head = "SELECT * FROM users WHERE a = 'x [truncated]"

      assert locks(head, "tail' AND b = 'see for update'") == []
      assert locks(head, "literal for update' AND b = 1") == []
      assert locks(head, "AND b = 1 -- for update") == []
      assert locks(head, "for update */ AND b = 1") == []
    end

    test "a clause of a cut subquery has unknown tables" do
      head = ~s|SELECT * FROM "orders" AS o WHERE o.id IN (SELECT i.id [truncated]|

      assert locks(head, "FROM items AS i FOR UPDATE) ORDER BY o.id") ==
               [{:for_update, :row, [], nil}]
    end

    test "a cut upsert" do
      head = ~s|INSERT INTO "users" ("a") VALUES ($1),($2 [truncated]|

      assert locks(head, ~s|($9) ON CONFLICT ("a") DO UPDATE SET "a" = EXCLUDED."a"|) ==
               [{:write, :row, ["users"], nil}]
    end
  end

  describe "conflicts" do
    defp lock(sql), do: hd(Locks.parse(sql).locks)

    test "follow Postgres' row lock table" do
      modes = [
        key_share: lock("SELECT 1 FROM t FOR KEY SHARE"),
        share: lock("SELECT 1 FROM t FOR SHARE"),
        no_key: lock("SELECT 1 FROM t FOR NO KEY UPDATE"),
        update: lock("SELECT 1 FROM t FOR UPDATE")
      ]

      conflicts =
        for {a, one} <- modes, {b, other} <- modes, Locks.conflict?(one, other), do: {a, b}

      assert conflicts == [
               key_share: :update,
               share: :no_key,
               share: :update,
               no_key: :share,
               no_key: :no_key,
               no_key: :update,
               update: :key_share,
               update: :share,
               update: :no_key,
               update: :update
             ]
    end

    test "an UPDATE is no key update, a DELETE is update; advisory and table locks" do
      key_share = lock("SELECT 1 FROM t FOR KEY SHARE")
      refute Locks.conflict?(lock("UPDATE t SET a = 1"), key_share)
      assert Locks.conflict?(lock("DELETE FROM t"), key_share)

      shared = lock("SELECT pg_advisory_xact_lock_shared(1)")
      refute Locks.conflict?(shared, shared)
      assert Locks.conflict?(shared, lock("SELECT pg_advisory_lock(1)"))

      exclusive = lock("LOCK TABLE t IN EXCLUSIVE MODE")
      assert Locks.conflict?(exclusive, key_share)

      refute Locks.conflict?(
               lock("LOCK TABLE t IN SHARE MODE"),
               lock("SELECT 1 FROM t FOR UPDATE")
             )

      assert Locks.conflict?(lock("LOCK TABLE t IN SHARE MODE"), lock("UPDATE t SET a = 1"))
    end
  end

  describe "odd input" do
    test "never raises" do
      for sql <- [
            nil,
            12,
            :atom,
            "",
            <<255, 254, ?', 0>>,
            "for update",
            ")))(((",
            "$",
            "e'",
            "/*"
          ] do
        assert %{locks: _, unlocks: _} = Locks.parse(sql)
        assert %{locks: _} = Locks.parse(sql, sql)
      end
    end

    test "costs a pass over 16 KB of hostile SQL" do
      inputs = [
        String.duplicate("'", 16_384),
        String.duplicate("(", 16_384) <> "for update",
        String.duplicate("/*", 8_192) <> "for",
        "select " <> String.duplicate("for ", 4_096),
        "select 1 from " <> String.duplicate("a,", 8_000) <> "b for update of a"
      ]

      for sql <- inputs do
        {us, _result} = :timer.tc(fn -> Locks.parse(sql, binary_part(sql, 0, 200)) end)
        # Some 10 ms here; a backtracking reader would take seconds.
        assert us < 500_000
      end
    end
  end

  test "EXPLAIN that runs, and at most 20 tables of a statement" do
    modes = fn sql -> Enum.map(Locks.parse(sql).locks, & &1.mode) end

    assert modes.("EXPLAIN (ANALYZE) DELETE FROM a WHERE id = 1") == [:write]
    assert modes.("EXPLAIN (ANALYZE true, VERBOSE) SELECT 1 FROM a FOR UPDATE") == [:for_update]
    assert modes.("EXPLAIN ANALYZE VERBOSE UPDATE a SET x = 1") == [:write]
    assert modes.("EXPLAIN (ANALYZE false) UPDATE a SET x = 1") == []
    assert modes.("EXPLAIN (ANALYZE off, BUFFERS) UPDATE a SET x = 1") == []
    assert modes.("EXPLAIN (VERBOSE) UPDATE a SET x = 1") == []

    names = Enum.map_join(1..50, ", ", &"t#{&1}")
    assert [%{tables: tables}] = Locks.parse("LOCK TABLE " <> names).locks
    assert length(tables) == 20

    writes = Enum.map_join(1..50, " ", &"() update t#{&1}")
    assert length(Locks.parse(writes).locks) == 20
  end
end

defmodule PhoenixDevToolbar.TransactionsRowsTest do
  # The same row across statements (ADR 20): the ids a WHERE names, their
  # values, and what the findings make of them.
  use ExUnit.Case, async: true

  import PhoenixDevToolbar.TxnEvents

  alias PhoenixDevToolbar.Locks
  alias PhoenixDevToolbar.Transactions

  @uuid <<127, 156, 0, 1, 2, 3, 74, 5, 134, 7, 8, 9, 10, 11, 12, 13>>
  @uuid_text "7f9c0001-0203-4a05-8607-08090a0b0c0d"

  @update ~s|UPDATE "accounts" SET "balance" = $1, "updated_at" = $2 WHERE "id" = $3|

  defp ids(sql) do
    assert %{locks: locks} = Locks.parse(sql)
    List.last(locks).ids
  end

  defp locked(where), do: ids(~s|SELECT a0."id" FROM "accounts" AS a0 WHERE #{where} FOR UPDATE|)

  describe "the ids a WHERE names" do
    test "by equality, ANDed with anything" do
      assert ids(@update) == [{:param, 3}]

      assert ids(~s|UPDATE "a" SET "x" = $1 WHERE "id" = $2 AND "lock_version" = $3|) == [
               param: 2
             ]

      assert ids(~s|DELETE FROM "public"."a" WHERE ("public"."a"."id" = $1)|) == [param: 1]
      assert ids(~s|UPDATE "a" AS a0 SET "x" = 1 WHERE (a0."id" = 5)|) == [literal: 5]
      assert locked(~s|(a0."id" = $1)|) == [param: 1]
      assert locked(~s|((a0."tenant" = $1) AND (a0."id" = $2))|) == [param: 2]
      assert locked(~s|(5 = a0.id)|) == [literal: 5]
      assert locked(~s|a0."id" = -5|) == [literal: -5]
      assert locked(~s|a0."id" = '#{@uuid_text}'::uuid|) == [literal: @uuid_text]
      assert locked(~s|a0."id" = ANY($1)|) == [any: 1]
      assert locked(~s|a0."id" = ANY($1::uuid[])|) == [any: 1]
      assert locked(~s|a0."id" IN ($1,$2)|) == [param: 1, param: 2]
      assert locked(~s|(NOT (a0."x" IS NULL)) AND (a0."id" = $1)|) == [param: 1]
    end

    test "nil when it may name other rows" do
      for where <- [
            ~s|a0."id" = $1 OR a0."x" = $2|,
            ~s|a0."id" = $1 AND (a0."x" = $2 OR a0."y" = $3)|,
            ~s|a0."id" IN (SELECT id FROM "b")|,
            ~s|a0."id" = (SELECT max(id) FROM "b")|,
            ~s|CASE WHEN a0."x" AND a0."id" = 1 AND true THEN true END|,
            ~s|a0."account_id" = $1|,
            ~s|a0."id" > $1|,
            ~s|a0."id" >= $1|,
            ~s|a0."id" != $1|,
            ~s|NOT (a0."id" = $1)|,
            ~s|a0."id" = $1 + 1|,
            ~s|a0."id" IN ($1, a0."x")|,
            ~s|other."id" = $1|,
            ~s|a0."ID" = $1|
          ] do
        assert locked(where) == nil, where
      end
    end

    test "nil with a second table, no WHERE, or no single row lock" do
      assert ids(~s|SELECT 1 FROM "a" AS a0 JOIN "b" AS b1 ON true WHERE a0.id = 1 FOR UPDATE|) ==
               nil

      assert ids(~s|SELECT 1 FROM "a", "b" WHERE "a".id = 1 FOR UPDATE|) == nil
      assert ids(~s|UPDATE "a" SET "x" = 1 FROM "b" WHERE "a".id = 1|) == nil
      assert ids(~s|DELETE FROM "a" USING "b" WHERE "a".id = 1|) == nil
      assert ids(~s|UPDATE "a" SET "x" = (SELECT 1 FROM "b" WHERE id = 2)|) == nil
      assert ids(~s|LOCK TABLE "a"|) == nil

      assert ids(~s|INSERT INTO "a" ("id") VALUES ($1) ON CONFLICT ("id") DO UPDATE SET x = 1|) ==
               nil
    end

    test "of the level that names them" do
      sql =
        ~s|UPDATE "a" SET "x" = 1 WHERE "id" IN (SELECT s."id" FROM "a" AS s WHERE s."id" = $1 FOR UPDATE SKIP LOCKED)|

      assert [%{ids: [param: 1]}, %{ids: nil}] = Locks.parse(sql).locks
    end
  end

  # One transaction of `who` running `statements` ({sql, query opts}).
  defp txn(base, who, statements) do
    inside =
      for {{sql, opts}, i} <- Enum.with_index(statements, 1),
          do: query(base + i, who, base + i, sql, opts)

    Enum.concat([[begin(base, who, base)], inside, [commit(base + 9, who, base + 9)]])
  end

  # As `Repo.update` writes it: every run has other params.
  defp update(id, now \\ 1),
    do: {@update, params: [now, now, id], where: [{1, now}, {2, now}, {3, id}]}

  defp lock(id), do: {for_update("accounts"), params: [id]}

  defp locks(events), do: Enum.flat_map(Transactions.build(events).transactions, & &1.locks)
  defp findings(events), do: Transactions.build(events).findings

  test "two updates of two rows in opposite order, before any deadlock" do
    events =
      txn(10, :a, [update(1, 5), update(2, 6)]) ++ txn(30, :b, [update(2, 7), update(1, 8)])

    assert [%{kind: :opposite_order, text: text, seqs: [11, 12, 31, 32]}] = findings(events)
    refute text =~ "tables only"

    assert text =~
             "takes a write lock (UPDATE) on accounts id = 1 then a write lock (UPDATE) " <>
               "on accounts id = 2"
  end

  test "none for other rows" do
    events = txn(10, :a, [update(1), update(2)]) ++ txn(30, :b, [update(4), update(3)])
    assert findings(events) == []
  end

  test "a FOR UPDATE and an UPDATE of one id are one row" do
    events = txn(10, :a, [lock(1), update(2)]) ++ txn(30, :b, [lock(2), update(1)])
    assert [%{kind: :opposite_order, text: text}] = findings(events)
    refute text =~ "tables only"
  end

  test "lists share a row when they intersect" do
    any = ~s|SELECT x."id" FROM "accounts" AS x WHERE x."id" = ANY($1) FOR UPDATE|
    many = fn ids -> {any, params: [ids]} end

    events =
      txn(10, :a, [many.([1, 2]), update(5)]) ++ txn(30, :b, [update(5), many.([2, 3])])

    assert [%{kind: :opposite_order, text: text}] = findings(events)
    assert text =~ "accounts id in (1, 2)"

    apart = txn(10, :a, [many.([1, 2]), update(5)]) ++ txn(30, :b, [update(5), many.([3, 4])])
    assert findings(apart) == []
  end

  test "a wait of an update behind a lock of the same row" do
    holder = [
      begin(1, :a, 0),
      query(2, :a, 10, for_update("accounts"), params: [1]),
      commit(5, :a, 300)
    ]

    waiter = [query(3, :b, 301, @update, took: 250, queued: true, where: [{3, 1}])]

    assert [%{kind: :waited, text: text}] =
             Enum.filter(findings(holder ++ waiter), &(&1.kind == :waited))

    assert text =~ "asked for a write lock (UPDATE) on accounts id = 1"
    assert text =~ "had held a FOR UPDATE lock on accounts id = 1"

    other = [query(3, :b, 301, @update, took: 250, queued: true, where: [{3, 2}])]
    assert Enum.filter(findings(holder ++ other), &(&1.kind == :waited)) == []
  end

  test "a UUID is one value as 16 bytes and as text" do
    literal = ~s|SELECT 1 FROM "w" AS x WHERE x."id" = '#{String.upcase(@uuid_text)}' FOR UPDATE|
    param = {~s|DELETE FROM "w" WHERE "id" = $1|, where: [{1, @uuid}]}

    assert [%{ids: [@uuid], row: row}, %{ids: [@uuid], row: row}] =
             locks(txn(10, :a, [{literal, []}, param]))

    assert row == "id = " <> @uuid_text
  end

  test "digits are the integer, a padded string is not" do
    at = fn value -> ~s|SELECT 1 FROM "w" AS x WHERE x."id" = #{value} FOR UPDATE| end

    assert [%{ids: [5]}, %{ids: ["05"]}] =
             locks(txn(10, :a, [{at.("'5'"), []}, {at.("'05'"), []}]))
  end

  test "two tables or prefixes never match" do
    sql = fn table -> ~s|UPDATE #{table} SET "x" = 1 WHERE "id" = 1| end

    events =
      txn(10, :a, [{sql.(~s|"one"."a"|), []}, {sql.(~s|"two"."a"|), []}]) ++
        txn(30, :b, [{sql.(~s|"three"."a"|), []}, {sql.(~s|"one"."b"|), []}])

    assert findings(events) == []
  end

  test "how the rows read" do
    at = fn where -> ~s|SELECT 1 FROM "a" AS x WHERE #{where} FOR UPDATE| end
    row = fn where, params -> hd(locks(txn(10, :a, [{at.(where), params: params}]))).row end

    assert row.(~s|x.id = $1|, [7]) == "id = 7"
    assert row.(~s|x.id = $1|, ["ada"]) == "id = ada"
    assert row.(~s|x.id = ANY($1)|, [[5, 4, 3, 2, 1]]) == "id in (1, 2, +3)"
    assert row.(~s|x.id IN (2,1)|, []) == "id in (1, 2)"
    assert row.(~s|x.id = ANY($1)|, [[]]) == nil
    assert row.(~s|x.id = ANY($1)|, [Enum.to_list(1..51)]) == nil
    assert row.(~s|x.id = $1|, [nil]) == nil
    assert row.(~s|x.owner_id = $1|, [7]) == nil
  end

  test "a value that was not captured leaves the rows unknown" do
    assert [%{ids: nil, row: nil}] = locks(txn(10, :a, [{@update, where: [{2, 1}]}]))

    assert [%{ids: nil}] =
             locks(
               txn(10, :a, [{~s|UPDATE "a" SET x = 1 WHERE id IN ($1, $2)|, where: [{2, 1}]}])
             )

    assert [%{ids: nil}] = locks(txn(10, :a, [{@update, params: [1, 2, 3]}]))
  end

  test "a cut statement names no row" do
    sql = ~s|UPDATE "a" SET "x" = 1 WHERE "id" = 1 [truncated]|
    assert [%{ids: nil}] = locks(txn(10, :a, [{sql, []}]))
  end
end

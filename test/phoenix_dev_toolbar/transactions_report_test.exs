defmodule PhoenixDevToolbar.TransactionsReportTest do
  # Transactions and locks as agents read them (ADR 13, 15, 20). The Store owns
  # named ETS tables shared by the whole node.
  use ExUnit.Case, async: false

  import PhoenixDevToolbar.ReportFixtures, only: [session: 2]
  import PhoenixDevToolbar.EnvHelpers, only: [put_app_env: 2]
  import PhoenixDevToolbar.TxnEvents

  alias PhoenixDevToolbar.Mcp.Json
  alias PhoenixDevToolbar.Mcp.Tools
  alias PhoenixDevToolbar.Report
  alias PhoenixDevToolbar.Store

  @opts [base_url: "http://localhost:4000/__pdt"]

  setup do
    Store.reset()
    on_exit(&Store.reset/0)

    a = session(:request, path: "/transfer")
    b = session(:request, path: "/refund")
    %{a: a, b: b}
  end

  # The Store numbers events itself: they are inserted in the order given.
  defp store(session, events) do
    Enum.each(events, fn event -> :ok = Store.insert(session.sid, %{event | sid: nil}) end)
  end

  # Two pages taking the same two accounts the other way round.
  defp opposite(a, b) do
    for {session, who, ids, t} <- [{a, :a, [1, 2], 0}, {b, :b, [2, 1], 1_000}] do
      [first, second] = ids

      store(session, [
        begin(1, who, t),
        query(2, who, t + 1, for_update("accounts"), params: [first], at: 5),
        query(3, who, t + 300, for_update("accounts"), params: [second], at: 6),
        commit(4, who, t + 301)
      ])
    end
  end

  defp call!(name, args) do
    assert {:ok, result} = Tools.call(name, args, @opts)
    assert byte_size(Json.encode!(result)) > 0
    result
  end

  test "transactions/2: the locks in order, sorted, filtered and limited", %{a: a} do
    store(a, [
      begin(1, :a, 0),
      query(2, :a, 1, "SELECT 1"),
      commit(3, :a, 2),
      begin(4, :a, 3),
      query(5, :a, 4, for_update("accounts"), params: [1], at: 5),
      query(6, :a, 200, ~s|UPDATE "users" SET "a" = 1|, at: 6),
      commit(7, :a, 201)
    ])

    assert [plain, locked] = Report.transactions(a.sid)
    assert plain.locks == []
    assert %DateTime{} = locked.at
    assert locked.repo == "DemoWeb.PostgresRepo"
    assert locked.origin == "lib/app.ex:5: App.run/0"
    assert locked.held_us == 198_000
    refute Map.has_key?(locked, :statements)

    assert [
             %{
               order: 1,
               mode: :for_update,
               explicit: true,
               scope: :row,
               tables: ["accounts"],
               rows: "[1]",
               result: :acquired,
               held_us: 197_000
             },
             %{order: 2, mode: :write, explicit: false, tables: ["users"]}
           ] = locked.locks

    assert [%{kind: :held_idle}] = locked.findings
    assert [^locked] = Report.transactions(a.sid, locks_only: true)
    assert [^locked, ^plain] = Report.transactions(a.sid, sort: :longest)
    assert [^locked] = Report.transactions(a.sid, sort: :idle, limit: 1)

    assert [%{statements: [%{transaction: :begin}, %{sql: "SELECT 1"}, _]}, _] =
             Report.transactions(a.sid, verbose: true)

    assert [%{txn: nil}, _, _ | _] = [%{txn: nil} | Report.queries(a.sid)] |> Enum.take(3)

    assert [_, _, _, begin_row, lock_row | _] = Report.queries(a.sid)
    assert lock_row.txn == begin_row.seq

    assert lock_row.lock == %{
             mode: :for_update,
             tables: ["accounts"],
             explicit: true,
             row: "id = 1"
           }

    assert begin_row.lock == nil

    # The raw params rows are matched on are nowhere in what is read.
    refute inspect(Report.transactions(a.sid, verbose: true)) =~ "explain"
  end

  test "the rows are hidden when `id` is a redacted key", %{a: a, b: b} do
    put_app_env(:redact, ["id"])
    opposite(a, b)

    assert [%{locks: [%{row: "id = [REDACTED]"} | _]}] = Report.transactions(a.sid)
    assert [%{text: text}] = Enum.filter(Report.lock_conflicts(), &(&1.kind == :opposite_order))
    assert text =~ "accounts id = [REDACTED]"
    refute text =~ "id = 1"
  end

  test "summary/2 and markdown/2 name the longest transactions and the findings", %{a: a} do
    store(a, [
      begin(1, :a, 0),
      query(2, :a, 1, for_update("accounts"), params: [1], at: 5),
      commit(3, :a, 301)
    ])

    summary = Report.summary(a.sid)
    assert %{count: 2, failed: 0} = summary.queries.transactions

    assert %{
             count: 1,
             with_locks: 1,
             findings_total: 1,
             findings: [%{kind: :held_idle}],
             longest: [brief]
           } = summary.transactions

    assert %{held_us: 301_000, locks: [%{mode: :for_update, tables: ["accounts"]}]} = brief

    markdown = Report.markdown(a.sid)
    assert markdown =~ "## Transactions"
    assert markdown =~ "1. `for_update accounts id = 1`"
    assert markdown =~ "- held_idle: Locks"
  end

  test "markdown/2 has no section without a lock or a finding", %{a: a} do
    store(a, [begin(1, :a, 0), query(2, :a, 1, "SELECT 1"), commit(3, :a, 2)])
    refute Report.markdown(a.sid) =~ "## Transactions"
    assert %{count: 1, with_locks: 0, findings: []} = Report.summary(a.sid).transactions
  end

  test "lock_conflicts/1 joins pages, with each side's place", %{a: a, b: b} do
    opposite(a, b)

    assert [%{certain: false, sides: [one, other]} = conflict] =
             Enum.filter(Report.lock_conflicts(), &(&1.kind == :opposite_order))

    assert %DateTime{} = conflict.at
    assert Enum.sort([one.path, other.path]) == ["/refund", "/transfer"]
    assert %{outcome: :commit, held_us: 301_000, locks: [_, _], txn: txn} = one
    assert is_integer(txn) and one.page_sid == one.sid
    refute inspect(conflict) =~ "explain"

    assert length(Report.lock_conflicts(limit: 1)) == 1
    assert Report.lock_conflicts(since: "nope") == []
    # Since the first page: only the second is read, and alone it crosses nothing.
    assert Enum.all?(Report.lock_conflicts(since: a.sid), &(&1.kind == :held_idle))
    assert Report.lock_conflicts(since: DateTime.utc_now() |> DateTime.add(1_000, :day)) == []

    assert Report.lock_findings(a.sid) |> Enum.map(& &1.kind) == [:held_idle]
  end

  test "lock_conflicts/1 on a full Store stays quick" do
    Store.reset()

    for i <- 1..50 do
      session = session(:request, path: "/p#{i}")
      who = :"p#{i}"

      events =
        Enum.flat_map(1..80, fn j ->
          [
            begin(1, who, j * 10),
            query(2, who, j * 10 + 1, for_update("accounts"), params: [rem(i * j, 17)]),
            query(3, who, j * 10 + 2, for_update("accounts"), params: [rem(i + j, 23) + 20]),
            query(4, who, j * 10 + 3, ~s|UPDATE "users" SET "a" = 1|),
            commit(5, who, j * 10 + 4)
          ]
        end)

      Enum.each(events, &(:ok = Store.insert_unmetered(session.sid, %{&1 | sid: nil})))
    end

    {us, conflicts} = :timer.tc(fn -> Report.lock_conflicts() end)
    # Under 1 s here; a search quadratic in the transactions would take minutes.
    assert us < 10_000_000
    assert length(conflicts) <= 20
  end

  test "MCP: every locks answer says what was read and what is not seen", %{a: a} do
    assert %{"total" => 0, "note" => empty} = call!("lock_conflicts", %{})
    assert empty =~ "Read 2 page(s) and 0 transaction(s)."
    assert empty =~ "An empty answer does not mean no contention."

    opposite(a, a)

    assert %{"note" => "Read 2 page(s) and 2 transaction(s)." <> _} = call!("lock_conflicts", %{})

    assert %{"note" => "Read 1 page(s) and 2 transaction(s)." <> _, "findings_total" => total} =
             call!("page_transactions", %{"sid" => a.sid, "locks_only" => true})

    assert total >= 1
  end

  test "MCP page_transactions: compact by default, verbose adds statements", %{a: a, b: b} do
    opposite(a, b)

    result = call!("page_transactions", %{"sid" => a.sid})
    assert %{"total" => 1, "returned" => 1, "panel_url" => "http://" <> _} = result
    assert [%{"kind" => "held_idle", "text" => _}] = result["findings"]
    assert [transaction] = result["transactions"]
    refute Map.has_key?(transaction, "statements")
    assert [%{"kind" => "held_idle", "certain" => true}] = transaction["findings"]

    assert [%{"order" => 1, "mode" => "for_update", "sql_truncated" => false}, _] =
             transaction["locks"]

    assert %{"transactions" => [%{"statements" => [_, _, _, _]}]} =
             call!("page_transactions", %{"sid" => a.sid, "verbose" => true, "sort" => "idle"})

    assert {:error, "sort: one of" <> _} =
             Tools.call("page_transactions", %{"sort" => "x"}, @opts)

    assert %{"truncated" => true, "next_offset" => _, "transactions" => []} =
             call!("page_transactions", %{"sid" => a.sid, "max_bytes" => 1_500})
  end

  test "MCP lock_conflicts: sides with their panel_url", %{a: a, b: b} do
    opposite(a, b)

    assert %{"total" => total, "conflicts" => conflicts} = call!("lock_conflicts", %{})
    assert total >= 1
    conflict = Enum.find(conflicts, &(&1["kind"] == "opposite_order"))
    assert %{"kind" => "opposite_order", "certain" => false, "sides" => [side, _]} = conflict
    assert %{"panel_url" => "http://" <> _, "locks_total" => 2, "path" => _} = side

    assert %{"returned" => 0} = call!("lock_conflicts", %{"offset" => 9})
    assert {:error, "limit: " <> _} = Tools.call("lock_conflicts", %{"limit" => 51}, @opts)
  end
end

defmodule PhoenixDevToolbar.TransactionsPostgresTest do
  # Transactions and locks on a real Postgres (ADR 20): real waits, a real
  # deadlock, the telemetry Ecto really emits. Runs when PDT_POSTGRES_URL is set
  # (test_helper.exs), as CI does. Attaches global handlers.
  use ExUnit.Case, async: false

  import Ecto.Query
  import PhoenixDevToolbar.PageHelpers, only: [with_plugins: 1]
  import PhoenixDevToolbar.ProcessHelpers, only: [wait_until: 2]

  alias DemoWeb.Bank
  alias DemoWeb.PostgresRepo, as: Repo
  alias PhoenixDevToolbar.Attribution
  alias PhoenixDevToolbar.Mcp.Json
  alias PhoenixDevToolbar.Mcp.Tools
  alias PhoenixDevToolbar.Report
  alias PhoenixDevToolbar.Session
  alias PhoenixDevToolbar.Store

  @moduletag :postgres

  setup_all do
    Repo.query!("CREATE TABLE txn_accounts (id int PRIMARY KEY, balance int, owner_id int)")
    Repo.query!("CREATE TABLE txn_owners (id int PRIMARY KEY, name text)")
    Repo.query!("INSERT INTO txn_owners VALUES (1, 'Ada'), (2, 'Grace')")
    Repo.query!("INSERT INTO txn_accounts VALUES (1, 100, 1), (2, 100, 2)")

    Repo.query!("""
    CREATE TABLE txn_wallets (id uuid PRIMARY KEY, balance int, lock_version int,
      inserted_at timestamp, updated_at timestamp)
    """)

    :ok
  end

  setup do
    with_plugins([{PhoenixDevToolbar.Plugins.Ecto, repos: [Repo]}])
    %{a: page("/transfer"), b: page("/refund")}
  end

  defp page(path),
    do: Store.new_session(Session.new(:request, path: path)).sid

  # Runs `fun` in a process of the page `sid`, as a request would.
  defp on_page(sid, fun) do
    Task.async(fn ->
      Attribution.track(sid)
      fun.()
    end)
  end

  defp run(sid, fun), do: sid |> on_page(fun) |> Task.await(15_000)

  defp account(id),
    do: from(a in "txn_accounts", where: a.id == ^id, select: a.balance)

  # Waits to be told to go on, so the order of the locks is chosen, not raced.
  defp step(tag) do
    receive do
      ^tag -> :ok
    after
      10_000 -> raise "no #{tag}"
    end
  end

  defp blocked?(backend),
    do: Repo.query!("SELECT cardinality(pg_blocking_pids($1))", [backend]).rows != [[0]]

  defp hold(ms) do
    receive do
    after
      ms -> :ok
    end
  end

  # Holds account 1 until told to release.
  defp holder(sid) do
    test = self()

    task =
      on_page(sid, fn ->
        Repo.transaction(fn ->
          Bank.lock(1)
          send(test, :held)
          step(:release)
        end)
      end)

    assert_receive :held, 5_000
    task
  end

  defp release(task) do
    send(task.pid, :release)
    Task.await(task, 15_000)
  end

  defp kinds(findings), do: Enum.map(findings, & &1.kind)

  test "every lock mode, in the order taken", %{a: sid} do
    run(sid, fn ->
      Repo.transaction(fn ->
        Repo.all(lock(account(1), "FOR KEY SHARE"))
        Repo.all(lock(account(1), "FOR SHARE"))
        Repo.all(lock(account(1), "FOR NO KEY UPDATE"))
        Repo.all(lock(account(1), "FOR UPDATE SKIP LOCKED"))
        Repo.all(lock(account(2), "FOR UPDATE NOWAIT"))

        Repo.all(
          from(a in "txn_accounts",
            join: o in "txn_owners",
            on: o.id == a.owner_id,
            where: a.id == ^2,
            select: a.id,
            lock: fragment("FOR UPDATE OF ?", o)
          )
        )

        Repo.update_all(from(a in "txn_accounts", where: a.id == ^1), inc: [balance: 1])

        Repo.insert_all("txn_owners", [%{id: 1, name: "Ada"}],
          on_conflict: [set: [name: "Ada"]],
          conflict_target: [:id]
        )

        Repo.delete_all(from(o in "txn_owners", where: o.id == ^99))
        Repo.query!("LOCK TABLE txn_owners IN SHARE ROW EXCLUSIVE MODE")
        Repo.query!("SELECT pg_advisory_xact_lock($1)", [42])
        Repo.query!("SELECT pg_advisory_xact_lock_shared(1, 2)")
        Repo.query!("SELECT pg_try_advisory_xact_lock($1)", [43])
      end)
    end)

    assert [%{outcome: :commit, queries: 13, error: nil, locks: locks}] = Report.transactions(sid)

    assert Enum.map(locks, &{&1.mode, &1.scope, &1.tables, &1.option, &1.result}) == [
             {:for_key_share, :row, ["txn_accounts"], nil, :acquired},
             {:for_share, :row, ["txn_accounts"], nil, :acquired},
             {:for_no_key_update, :row, ["txn_accounts"], nil, :acquired},
             {:for_update, :row, ["txn_accounts"], :skip_locked, :acquired},
             {:for_update, :row, ["txn_accounts"], :nowait, :acquired},
             {:for_update, :row, ["txn_owners"], nil, :acquired},
             {:write, :row, ["txn_accounts"], nil, :acquired},
             {:write, :row, ["txn_owners"], nil, :acquired},
             {:write, :row, ["txn_owners"], nil, :none},
             {:share_row_exclusive, :table, ["txn_owners"], nil, :acquired},
             {:exclusive, :advisory_xact, [], nil, :acquired},
             {:shared, :advisory_xact, [], nil, :acquired},
             {:exclusive, :advisory_xact, [], :try, :unknown}
           ]

    assert Enum.map(locks, & &1.order) == Enum.to_list(1..13)
    assert Enum.all?(locks, &is_integer(&1.requested_us))
    assert hd(locks).origin == nil
    assert Report.lock_findings(sid) == []
  end

  test "a real wait between two pages is reported as likely", %{a: a, b: b} do
    held = holder(a)
    test = self()

    waiter =
      on_page(b, fn ->
        Repo.transaction(fn ->
          [[backend]] = Repo.query!("SELECT pg_backend_pid()").rows
          send(test, {:backend, backend})
          Bank.lock(1)
        end)
      end)

    assert_receive {:backend, backend}, 5_000
    wait_until(fn -> blocked?(backend) end, 5_000)
    # The one deliberate hold: the wait to be reported.
    hold(200)
    release(held)
    assert {:ok, [1]} = Task.await(waiter, 15_000)

    assert [waited] = Enum.filter(Report.lock_conflicts(), &(&1.kind == :waited))
    assert %{certain: false, sides: [waiting, holding]} = waited
    assert %{path: "/refund", outcome: :commit} = waiting
    assert %{path: "/transfer", outcome: :commit} = holding
    assert waited.text =~ "Likely waited"
    assert [_, ms] = Regex.run(~r/Likely waited (\d+) ms/, waited.text)
    assert String.to_integer(ms) >= 200

    assert [%{duration_us: waiting_us}] = waiting.locks
    assert waiting_us >= 200_000

    assert [%{kind: :held_idle}] = Report.lock_findings(a)
    print("wait", "lock_conflicts", %{})
  end

  test "a NOWAIT failure is the database's word", %{a: a, b: b} do
    held = holder(a)

    run(b, fn ->
      assert_raise Postgrex.Error, fn ->
        Repo.transaction(fn -> Bank.lock_nowait(1) end)
      end
    end)

    release(held)

    assert [%{outcome: :rollback, error_kind: :lock_timeout, locks: [lock]}] =
             Report.transactions(b)

    assert %{option: :nowait, result: :failed, held_us: nil} = lock
    assert [%{kind: :lock_timeout, certain: true, text: text}] = Report.lock_findings(b)
    assert text =~ "A NOWAIT lock failed (55P03)"
    refute :waited in kinds(Report.lock_conflicts())
  end

  test "a real deadlock, its opposite order and its retry", %{a: a, b: b} do
    test = self()

    cross = fn
      1 ->
        send(test, {:locked, self()})
        step(:cross)

      _retry ->
        :ok
    end

    transfer = fn sid, from, to -> on_page(sid, fn -> Bank.move(from, to, cross) end) end

    one = transfer.(a, 1, 2)
    other = transfer.(b, 2, 1)

    assert_receive {:locked, first}, 5_000
    assert_receive {:locked, second}, 5_000
    send(first, :cross)
    send(second, :cross)

    assert [{:ok, _}, {:ok, _}] = Task.await_many([one, other], 15_000)

    transactions = Report.transactions(a) ++ Report.transactions(b)
    assert [victim] = Enum.filter(transactions, &(&1.error_kind == :deadlock))
    assert victim.outcome == :rollback
    assert [retry] = Enum.filter(transactions, & &1.retry_of)
    assert retry.retry_of == victim.seq
    assert retry.outcome == :commit

    conflicts = Report.lock_conflicts()
    assert [%{kind: :deadlock, certain: true} = deadlock] = Enum.take(conflicts, 1)
    assert deadlock.text =~ "chosen as the victim"
    assert deadlock.text =~ ~r/query #\d+ at .*DemoWeb.Bank.move\/4/

    assert [%{certain: false, text: text, sides: [_, _]}] =
             Enum.filter(conflicts, &(&1.kind == :opposite_order))

    refute text =~ "tables only"
    print("deadlock", "lock_conflicts", %{})
  end

  test "a lock outside a transaction is released at once", %{a: sid} do
    run(sid, fn -> Bank.lock(1) end)

    assert Report.transactions(sid) == []

    assert [%{kind: :lock_outside_transaction, certain: true, text: text}] =
             Report.lock_findings(sid)

    assert text =~ "FOR UPDATE lock on txn_accounts id = 1"
  end

  test "advisory locks: a session one outlives its transaction", %{a: sid} do
    run(sid, fn ->
      Repo.checkout(fn ->
        Repo.transaction(fn -> Repo.query!("SELECT pg_advisory_lock($1)", [7]) end)
        Repo.query!("SELECT pg_advisory_unlock($1)", [7])
      end)

      Repo.transaction(fn -> Repo.query!("SELECT pg_advisory_lock($1)", [8]) end)
    end)

    assert [%{kind: :session_advisory, text: text}] = Report.lock_findings(sid)
    assert text =~ "key $1 with params [8]"

    # Release what the pooled connections still hold.
    Repo.checkout(fn -> Repo.query!("SELECT pg_advisory_unlock_all()") end)
  end

  test "a transaction idle while holding its lock", %{a: sid} do
    run(sid, fn ->
      Repo.transaction(fn ->
        Bank.lock(1)
        hold(150)
      end)
    end)

    assert [%{held_us: held, idle_us: idle, longest_gap: %{us: gap}, locks: [lock]}] =
             Report.transactions(sid)

    assert held >= 150_000 and idle >= 150_000 and gap >= 150_000
    assert lock.held_us >= 150_000
    assert [%{kind: :held_idle, certain: true}] = Report.lock_findings(sid)
  end

  test "a failed commit of an aborted transaction reads as a rollback", %{a: sid} do
    run(sid, fn ->
      Repo.transaction(fn ->
        {:error, _} = Repo.query("SELECT 1 / 0")
      end)
    end)

    assert [%{outcome: :rollback, error_kind: :other}] = Report.transactions(sid)
  end

  defp print(label, tool, arguments) do
    case System.get_env("PDT_PRINT_MCP") do
      nil ->
        :ok

      _set ->
        {:ok, result} = Tools.call(tool, arguments, base_url: "http://localhost:4000/__pdt")
        IO.puts("#{label}: #{Json.encode!(result)}")
    end
  end

  # `fun` in a transaction of another page while `holding` is held by the first:
  # the one real wait, and what was found of it.
  defp waited_behind(a, b, holding, fun) do
    test = self()

    holder =
      on_page(a, fn ->
        Repo.transaction(fn ->
          holding.()
          send(test, :held)
          step(:release)
        end)
      end)

    assert_receive :held, 5_000

    waiter =
      on_page(b, fn ->
        Repo.transaction(fn ->
          [[backend]] = Repo.query!("SELECT pg_backend_pid()").rows
          send(test, {:backend, backend})
          fun.()
        end)
      end)

    assert_receive {:backend, backend}, 5_000
    wait_until(fn -> blocked?(backend) end, 5_000)
    hold(50)
    release(holder)
    Task.await(waiter, 15_000)

    Enum.filter(Report.lock_conflicts(), &(&1.kind == :waited))
  end

  defp wallet, do: Repo.insert!(%DemoWeb.Wallet{balance: 100})

  defp locked(schema, id), do: Repo.get(from(r in schema, lock: "FOR UPDATE"), id)

  defp rows(sid), do: for(txn <- Report.transactions(sid), lock <- txn.locks, do: lock.row)

  test "Repo.update of two rows in opposite order, with no deadlock", %{a: a, b: b} do
    [one, two] = Enum.map([1, 2], &Repo.get!(DemoWeb.Account, &1))

    for {sid, accounts} <- [{a, [one, two]}, {b, [two, one]}] do
      run(sid, fn ->
        Repo.transaction(fn -> Enum.each(accounts, &Bank.deposit(&1, 1)) end)
      end)
    end

    assert [%{kind: :opposite_order, text: text}] = Report.lock_conflicts()
    refute text =~ "tables only"

    assert text =~
             "takes a write lock (UPDATE) on txn_accounts id = 1 then a write lock (UPDATE) " <>
               "on txn_accounts id = 2"

    print("repo_update_opposite", "lock_conflicts", %{})
  end

  test "Repo.update of different rows finds nothing", %{a: a, b: b} do
    [one, two, three, four] = [wallet(), wallet(), wallet(), wallet()]

    for {sid, wallets} <- [{a, [one, two]}, {b, [four, three]}] do
      run(sid, fn ->
        Repo.transaction(fn -> Enum.each(wallets, &Bank.deposit(&1, 1)) end)
      end)
    end

    assert Report.lock_conflicts() == []
  end

  test "a Repo.update behind a FOR UPDATE of the same row", %{a: a, b: b} do
    account = Repo.get!(DemoWeb.Account, 2)

    assert [%{text: text}] =
             waited_behind(a, b, fn -> locked(DemoWeb.Account, 2) end, fn ->
               Bank.deposit(account, 1)
             end)

    assert text =~ "asked for a write lock (UPDATE) on txn_accounts id = 2"
    assert text =~ "had held a FOR UPDATE lock on txn_accounts id = 2"
    print("repo_update_wait", "lock_conflicts", %{})
  end

  test "binary_id: Repo.get with a lock, Repo.update and Repo.delete are one row",
       %{a: a, b: b} do
    %{id: id} = wallet = wallet()
    row = "id = " <> id

    assert [%{text: text}] =
             waited_behind(a, b, fn -> locked(DemoWeb.Wallet, id) end, fn ->
               Bank.deposit(wallet, 1)
             end)

    assert text =~ "on txn_wallets " <> row

    run(a, fn -> Repo.delete!(Repo.get!(DemoWeb.Wallet, id)) end)

    assert Enum.uniq(rows(a)) == [row]
    assert rows(b) == [row]
  end

  test "Ecto.Multi with an optimistic lock names its row", %{a: sid} do
    wallet = wallet()

    run(sid, fn ->
      change =
        wallet
        |> Ecto.Changeset.change(balance: 1)
        |> Ecto.Changeset.optimistic_lock(:lock_version)

      Ecto.Multi.new()
      |> Ecto.Multi.update(:wallet, change)
      |> Ecto.Multi.delete(:gone, fn %{wallet: updated} -> updated end)
      |> Repo.transaction()
    end)

    assert rows(sid) == ["id = " <> wallet.id, "id = " <> wallet.id]
  end

  test "update_all by one id and by a list of ids name their rows", %{a: sid} do
    id = 1
    ids = [1, 2]
    %{id: uuid} = wallet()
    uuids = [uuid]

    run(sid, fn ->
      Repo.transaction(fn ->
        Repo.update_all(from(a in DemoWeb.Account, where: a.id == ^id), inc: [balance: 1])
        Repo.update_all(from(a in DemoWeb.Account, where: a.id in ^ids), inc: [balance: 1])
        Repo.update_all(from(a in DemoWeb.Account, where: a.id == 2), inc: [balance: 1])
        Repo.update_all(from(w in DemoWeb.Wallet, where: w.id in ^uuids), inc: [balance: 1])
        Repo.all(from(a in DemoWeb.Account, where: a.id in [1, 2], lock: "FOR UPDATE"))
      end)
    end)

    assert rows(sid) == [
             "id = 1",
             "id in (1, 2)",
             "id = 2",
             "id = " <> uuid,
             "id in (1, 2)"
           ]
  end
end

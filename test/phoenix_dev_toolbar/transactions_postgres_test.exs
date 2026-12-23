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

    Repo.query!("CREATE TABLE txn_jobs (id int PRIMARY KEY, state int)")
    Repo.query!("INSERT INTO txn_jobs VALUES (1, 0)")
    Repo.query!("CREATE TABLE txn_parents (id int PRIMARY KEY, n int)")
    Repo.query!("INSERT INTO txn_parents VALUES (1, 0), (2, 0)")

    Repo.query!(
      "CREATE TABLE txn_children (id int PRIMARY KEY, parent int REFERENCES txn_parents)"
    )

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
    assert [_, ms] = Regex.run(~r/up to (\d+) ms of it behind/, waited.text)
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
    assert text =~ "NOWAIT failed (55P03)"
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
    assert deadlock.text =~ "may be another (foreign key"
    assert deadlock.text =~ ~r/query #\d+ \(test\/support\/demo_bank.ex:\d+\)/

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
  # the one real wait, and what was found of it. On a busy machine the two can be
  # seen to end too far apart to be told a wait (ADR 20): then it is done again.
  defp waited_behind(a, b, holding, fun, attempts \\ 3) do
    case {wait_behind(a, b, holding, fun), attempts} do
      {[], attempts} when attempts > 1 -> waited_behind(a, b, holding, fun, attempts - 1)
      {found, _attempts} -> found
    end
  end

  defp wait_behind(a, b, holding, fun) do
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

  defp sleeping?(backend) do
    %{rows: rows} =
      Repo.query!("SELECT wait_event FROM pg_stat_activity WHERE pid = $1", [backend])

    rows == [["PgSleep"]]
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

    assert text =~ "locks txn_accounts id = 1 then txn_accounts id = 2"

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

    assert text =~ "for txn_accounts id = 2: query"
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
    assert Enum.uniq(rows(b)) == [row]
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

  # Whether another connection can lock the account's row now.
  defp free?(id) do
    fn ->
      try do
        Bank.lock_nowait(id) == [id]
      rescue
        Postgrex.Error -> false
      end
    end
    |> Task.async()
    |> Task.await(5_000)
  end

  defp findings(sid, kind), do: Enum.filter(Report.lock_findings(sid), &(&1.kind == kind))
  defp released(sid), do: for(t <- Report.transactions(sid), l <- t.locks, do: l.released_by)

  test "an error drops the transaction's locks at once", %{a: sid} do
    test = self()

    task =
      on_page(sid, fn ->
        Repo.transaction(fn ->
          Bank.lock(1)
          {:error, _} = Repo.query("SELECT 1/0")
          send(test, :failed)
          step(:release)
        end)
      end)

    assert_receive :failed, 5_000
    # What the database says while the transaction is still open.
    assert free?(1)
    hold(150)
    release(task)

    assert [%{locks: [%{released_by: :error, held_us: held}]}] = Report.transactions(sid)
    assert held < 100_000
    # No later statement says the transaction was aborted: possible, not certain.
    assert [%{certain: false, text: text}] = findings(sid, :held_idle)
    assert text =~ "an error in a plain statement would have released them"
  end

  test "claiming a job with SKIP LOCKED in a write is no finding", %{a: sid} do
    run(sid, fn ->
      Repo.query!(
        "UPDATE txn_jobs SET state = 1 WHERE id = " <>
          "(SELECT id FROM txn_jobs FOR UPDATE SKIP LOCKED LIMIT 1) RETURNING id"
      )
    end)

    assert Report.lock_findings(sid) == []
  end

  test "a try lock that was refused is not said to be held", %{a: a, b: b} do
    test = self()

    holder =
      on_page(a, fn ->
        Repo.checkout(fn ->
          Repo.query!("SELECT pg_advisory_lock(99)")
          send(test, :held)
          step(:release)
          Repo.query!("SELECT pg_advisory_unlock(99)")
        end)
      end)

    assert_receive :held, 5_000

    assert [[false]] =
             run(b, fn -> Repo.query!("SELECT pg_try_advisory_lock(99)").rows end)

    release(holder)
    assert [%{certain: false, text: text}] = findings(b, :session_advisory)
    assert text =~ "if it was granted"
  end

  test "a foreign key deadlock is not said to wait for the statement's lock", %{a: a, b: b} do
    test = self()

    work = fn parent, other, child ->
      fn ->
        try do
          Repo.transaction(fn ->
            Repo.query!("SELECT 1 FROM txn_parents WHERE id = $1 FOR UPDATE", [parent])
            send(test, :locked)
            step(:go)
            Repo.query!("INSERT INTO txn_children VALUES ($1, $2)", [child, other])
          end)
        rescue
          Postgrex.Error -> :deadlock
        end
      end
    end

    one = on_page(a, work.(1, 2, 1))
    two = on_page(b, work.(2, 1, 2))
    assert_receive :locked, 5_000
    assert_receive :locked, 5_000
    send(one.pid, :go)
    send(two.pid, :go)
    Task.await_many([one, two], 15_000)

    assert [%{text: text}] = Enum.filter(Report.lock_conflicts(), &(&1.kind == :deadlock))
    assert text =~ "may be another (foreign key"
    refute text =~ "waiting for a"
  end

  test "ROLLBACK TO SAVEPOINT releases what the database released", %{a: sid} do
    test = self()

    task =
      on_page(sid, fn ->
        Repo.transaction(fn ->
          Bank.lock(2)
          Repo.query!("SAVEPOINT sp")
          Bank.lock(1)
          Repo.query!("ROLLBACK TO SAVEPOINT sp")
          send(test, :back)
          step(:release)
        end)
      end)

    assert_receive :back, 5_000
    assert free?(1)
    refute free?(2)
    release(task)

    assert released(sid) == [:transaction_end, :rollback_to_savepoint]
  end

  test "a failure inside Ecto's own savepoint keeps the earlier locks", %{a: sid} do
    test = self()

    task =
      on_page(sid, fn ->
        Repo.transaction(fn ->
          Bank.lock(1)
          {:error, _} = Repo.query("SELECT 1/0", [], mode: :savepoint)
          Repo.query!("SELECT 1")
          send(test, :back)
          step(:release)
        end)
      end)

    assert_receive :back, 5_000
    refute free?(1)
    release(task)
    assert released(sid) == [:transaction_end]
  end

  test "a locking subquery under an aggregate says nothing of its rows", %{a: sid} do
    run(sid, fn ->
      Repo.transaction(fn ->
        Repo.query!(
          "SELECT count(*) FROM (SELECT 1 FROM txn_accounts WHERE id = 404 FOR UPDATE) AS s"
        )

        Repo.query!("WITH u AS (UPDATE txn_accounts SET balance = 0 WHERE id = 404) SELECT 1")
      end)
    end)

    assert [%{locks: locks}] = Report.transactions(sid)
    assert Enum.map(locks, & &1.result) == [:unknown, :unknown]
  end

  test "one id in two tenants is two rows, as is another search_path", %{a: a, b: b} do
    Repo.query!(
      "CREATE TABLE txn_tenant (tenant_id int, id int, n int, PRIMARY KEY (tenant_id, id))"
    )

    Repo.query!("INSERT INTO txn_tenant VALUES (1,1,0),(1,2,0),(2,1,0),(2,2,0)")

    for {sid, tenant, ids} <- [{a, 1, [1, 2]}, {b, 2, [2, 1]}] do
      run(sid, fn ->
        Repo.transaction(fn ->
          for id <- ids do
            Repo.query!("SELECT 1 FROM txn_tenant WHERE tenant_id = $1 AND id = $2 FOR UPDATE", [
              tenant,
              id
            ])
          end
        end)
      end)
    end

    assert Report.lock_conflicts() == []
  end

  test "the next in a queue waited for the one ahead", %{a: a, b: b} do
    c = page("/third")
    test = self()
    held = holder(a)

    waiter = fn sid, take ->
      on_page(sid, fn ->
        Repo.transaction(fn ->
          [[backend]] = Repo.query!("SELECT pg_backend_pid()").rows
          send(test, {:backend, self(), backend})
          take.()
          send(test, {:got, self()})
          step(:release)
        end)
      end)
    end

    second = waiter.(b, fn -> Bank.lock(1) end)
    assert_receive {:backend, _, second_backend}, 5_000
    wait_until(fn -> blocked?(second_backend) end, 5_000)

    third = waiter.(c, fn -> Bank.deposit(Repo.get!(DemoWeb.Account, 1), 1) end)
    assert_receive {:backend, _, third_backend}, 5_000
    wait_until(fn -> blocked?(third_backend) end, 5_000)

    hold(40)
    release(held)
    assert_receive {:got, first_in_line}, 5_000
    assert first_in_line == second.pid

    # The database: the third waits for the second.
    assert Repo.query!("SELECT pg_blocking_pids($1)", [third_backend]).rows == [
             [[second_backend]]
           ]

    hold(40)
    release(second)
    assert_receive {:got, _}, 5_000
    release(third)

    assert [%{seq: ahead}] = Report.transactions(b)

    assert [queued] =
             Enum.filter(Report.lock_conflicts(), fn finding ->
               finding.kind == :waited and
                 hd(finding.transactions) == hd(Report.transactions(c)).seq
             end)

    assert queued.transactions == [hd(Report.transactions(c)).seq, ahead]
    assert queued.text =~ "got the lock during that time"
    print("queue", "lock_conflicts", %{})
  end

  test "a transaction open now, its process doing nothing", %{a: sid} do
    held = holder(sid)
    hold(150)

    assert [%{outcome: :open, open_for_us: open_for}] = Report.transactions(sid)
    assert open_for >= 150_000
    assert [%{certain: true, text: text}] = findings(sid, :held_idle)
    assert text =~ "so far"
    print("open", "lock_conflicts", %{})

    release(held)
    assert [%{open_for_us: nil}] = Report.transactions(sid)
  end

  test "nothing is said idle while the query runs", %{a: sid} do
    test = self()

    task =
      on_page(sid, fn ->
        Repo.transaction(fn ->
          [[backend]] = Repo.query!("SELECT pg_backend_pid()").rows
          Bank.lock(1)
          send(test, {:backend, backend})
          Repo.query!("SELECT pg_sleep(0.6)")
        end)
      end)

    assert_receive {:backend, backend}, 5_000

    wait_until(
      fn ->
        Repo.query!("SELECT query FROM pg_stat_activity WHERE pid = $1", [backend]).rows
        |> hd()
        |> hd() =~ "pg_sleep"
      end,
      5_000
    )

    hold(150)
    assert findings(sid, :held_idle) == []
    Task.await(task, 15_000)
  end

  test "an error under an unseen savepoint: the release is possible, not certain", %{a: sid} do
    test = self()

    task =
      on_page(sid, fn ->
        Repo.transaction(fn ->
          Repo.update_all(account(1), inc: [balance: 1])

          {:error, _} =
            Repo.query("INSERT INTO txn_owners VALUES (1, 'x')", [], mode: :savepoint)

          send(test, :failed)
          step(:release)
          Repo.rollback(:done)
        end)
      end)

    assert_receive :failed, 5_000
    refute free?(1)
    hold(150)

    assert [%{locks: [%{released_by: :error, held_certain: false}]}] = Report.transactions(sid)
    assert [%{certain: false, text: text}] = findings(sid, :held_idle)
    assert text =~ "an error in a plain statement would have released them"
    print("savepoint", "lock_conflicts", %{})
    release(task)
  end

  test "a later 25P02 proves the abort", %{a: sid} do
    run(sid, fn ->
      Repo.transaction(fn ->
        Bank.lock(1)
        {:error, _} = Repo.query("SELECT 1/0")
        {:error, _} = Repo.query("SELECT 1")
      end)
    end)

    assert [%{locks: [%{released_by: :error, held_certain: true}]}] = Report.transactions(sid)
  end

  test "a wait is the time behind the holder, not the statement's", %{a: a, b: b} do
    Repo.query!("""
    CREATE FUNCTION txn_slow() RETURNS trigger LANGUAGE plpgsql AS
    'BEGIN PERFORM pg_sleep(0.4); RETURN NULL; END'
    """)

    Repo.query!("CREATE TABLE txn_slowed (id int PRIMARY KEY, n int)")
    Repo.query!("INSERT INTO txn_slowed VALUES (1, 0)")

    Repo.query!(
      "CREATE TRIGGER slow BEFORE UPDATE ON txn_slowed FOR EACH STATEMENT EXECUTE FUNCTION txn_slow()"
    )

    test = self()

    # The statement sleeps first; the row is taken while it does.
    waiter =
      on_page(b, fn ->
        Repo.transaction(fn ->
          [[backend]] = Repo.query!("SELECT pg_backend_pid()").rows
          send(test, {:backend, backend})
          Repo.query!("UPDATE txn_slowed SET n = 1 WHERE id = 1")
        end)
      end)

    assert_receive {:backend, backend}, 5_000
    wait_until(fn -> sleeping?(backend) end, 5_000)
    hold(300)

    holder =
      on_page(a, fn ->
        Repo.transaction(fn ->
          Repo.query!("SELECT n FROM txn_slowed WHERE id = 1 FOR UPDATE")
          send(test, :held)
          step(:release)
        end)
      end)

    assert_receive :held, 5_000
    wait_until(fn -> blocked?(backend) end, 5_000)
    hold(30)
    release(holder)
    Task.await(waiter, 15_000)

    assert [%{text: text}] = Enum.filter(Report.lock_conflicts(), &(&1.kind == :waited))
    assert [_, took, behind] = Regex.run(~r/took (\d+) ms, up to (\d+) ms of it behind/, text)
    assert String.to_integer(took) >= 400
    # It ran 300 ms before the row was taken: never counted, however slow the machine.
    assert String.to_integer(took) - String.to_integer(behind) >= 290
    print("trigger", "lock_conflicts", %{})
  end

  test "a session the server ended: the silence before is not certain", %{a: sid} do
    test = self()

    task =
      on_page(sid, fn ->
        try do
          Repo.transaction(fn ->
            [[backend]] = Repo.query!("SELECT pg_backend_pid()").rows
            Bank.lock(1)
            send(test, {:backend, backend})
            step(:go)
            Repo.query!("SELECT 1")
          end)
        rescue
          error -> error
        end
      end)

    assert_receive {:backend, backend}, 5_000
    Repo.query!("SELECT pg_terminate_backend($1)", [backend])
    hold(150)
    assert free?(1)
    send(task.pid, :go)
    Task.await(task, 15_000)

    assert [%{locks: [%{held_certain: false}]}] = Report.transactions(sid)
    assert [%{certain: false, text: text}] = findings(sid, :held_idle)
    assert text =~ "the session ended or the connection failed"
    print("terminated", "lock_conflicts", %{})
  end

  test "set_config of search_path, by literal or by param", %{a: a, b: b} do
    crossed = fn one, other ->
      for {sid, set, ids} <- [{a, one, [1, 2]}, {b, other, [2, 1]}] do
        run(sid, fn ->
          Repo.transaction(fn ->
            set.()
            Enum.each(ids, &Bank.lock/1)
          end)
        end)
      end

      Report.lock_conflicts()
    end

    [[path]] = Repo.query!("SHOW search_path").rows

    literal = fn ->
      Repo.query!("SELECT set_config('search_path', '#{path}', true)")
    end

    param = fn -> Repo.query!("SELECT set_config('search_path', $1, true)", [path]) end

    assert [%{kind: :opposite_order}] = crossed.(literal, literal)
    Store.reset()
    a = page("/transfer")
    b = page("/refund")

    for {sid, ids} <- [{a, [1, 2]}, {b, [2, 1]}] do
      run(sid, fn ->
        Repo.transaction(fn ->
          param.()
          Enum.each(ids, &Bank.lock/1)
        end)
      end)
    end

    assert Report.lock_conflicts() == []
  end

  test "EXPLAIN ANALYZE of a write runs it: its locks are read", %{a: sid} do
    run(sid, fn ->
      Repo.transaction(fn ->
        Repo.query!("EXPLAIN (ANALYZE, BUFFERS) UPDATE txn_accounts SET balance = 0 WHERE id = 1")
        Repo.query!("EXPLAIN ANALYZE SELECT 1 FROM txn_accounts WHERE id = 2 FOR UPDATE")
        Repo.query!("EXPLAIN (ANALYZE off) UPDATE txn_accounts SET balance = 0 WHERE id = 1")
      end)
    end)

    assert [%{locks: locks}] = Report.transactions(sid)

    assert Enum.map(locks, &{&1.mode, &1.row, &1.result}) == [
             {:write, "id = 1", :unknown},
             {:for_update, "id = 2", :unknown}
           ]
  end

  test "a queue names the one that held the row longest", %{a: a, b: b} do
    c = page("/third")
    test = self()
    held = holder(a)

    waiter = fn sid, take ->
      on_page(sid, fn ->
        Repo.transaction(fn ->
          [[backend]] = Repo.query!("SELECT pg_backend_pid()").rows
          send(test, {:backend, self(), backend})
          take.()
          send(test, {:got, self()})
          step(:release)
        end)
      end)
    end

    second = waiter.(b, fn -> Bank.lock(1) end)
    assert_receive {:backend, _, second_backend}, 5_000
    wait_until(fn -> blocked?(second_backend) end, 5_000)
    third = waiter.(c, fn -> Bank.deposit(Repo.get!(DemoWeb.Account, 1), 1) end)
    assert_receive {:backend, _, third_backend}, 5_000
    wait_until(fn -> blocked?(third_backend) end, 5_000)

    hold(300)
    release(held)
    assert_receive {:got, _}, 5_000
    hold(30)
    release(second)
    assert_receive {:got, _}, 5_000
    release(third)

    assert [%{seq: longest}] = Report.transactions(a)
    assert [%{seq: last}] = Report.transactions(b)
    assert [%{seq: mine}] = Report.transactions(c)

    assert [%{text: text}] =
             Enum.filter(Report.lock_conflicts(), fn finding ->
               finding.kind == :waited and hd(finding.transactions) == mine
             end)

    assert text =~ "behind transaction ##{last}"

    assert [_, ms] =
             Regex.run(~r/The row was held (\d+) ms by transaction ##{longest} before/, text)

    assert String.to_integer(ms) >= 300
    print("longest", "lock_conflicts", %{})
  end
end

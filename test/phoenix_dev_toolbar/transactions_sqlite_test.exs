defmodule PhoenixDevToolbar.TransactionsSqliteTest do
  # The grouping on the telemetry a real repo emits (ADR 20): attaches global
  # handlers.
  use ExUnit.Case, async: false

  import PhoenixDevToolbar.PageHelpers, only: [with_plugins: 1]
  import PhoenixDevToolbar.ProcessHelpers

  alias DemoWeb.SQLiteRepo, as: Repo
  alias PhoenixDevToolbar.Report
  alias PhoenixDevToolbar.Session
  alias PhoenixDevToolbar.Store

  setup do
    with_plugins([{PhoenixDevToolbar.Plugins.Ecto, repos: [Repo]}])
    %Session{sid: sid} = Store.new_session(Session.new(:request))
    %{sid: sid}
  end

  defp run(sid, fun) do
    {_pid, result} = tracked(sid, fun)
    {result, Report.transactions(sid, verbose: true)}
  end

  defp select, do: Repo.query!("SELECT name FROM users")
  defp kinds(transaction), do: Enum.map(transaction.statements, & &1.transaction)

  test "commit: the statements between begin and commit, no row locks on SQLite", %{sid: sid} do
    {_result, [transaction]} =
      run(sid, fn ->
        select()

        Repo.transaction(fn ->
          select()
          Repo.query!("UPDATE users SET name = name")
        end)

        select()
      end)

    assert %{outcome: :commit, partial: false, queries: 2, locks: [], findings: []} = transaction
    assert kinds(transaction) == [:begin, nil, nil, :commit]
    assert transaction.held_us >= transaction.sql_us
    assert transaction.idle_us == transaction.held_us - transaction.sql_us
    assert transaction.repo == "DemoWeb.SQLiteRepo"

    assert [nil, begin, begin, begin, begin, nil] = Enum.map(Report.queries(sid), & &1.txn)
    assert begin == transaction.seq
  end

  test "rollback, and a nested transaction that emits nothing of its own", %{sid: sid} do
    {_result, [rolled, nested]} =
      run(sid, fn ->
        Repo.transaction(fn ->
          select()
          Repo.rollback(:no)
        end)

        Repo.transaction(fn ->
          select()
          Repo.transaction(fn -> select() end)
          select()
        end)
      end)

    assert %{outcome: :rollback, queries: 1, error: nil} = rolled
    assert kinds(rolled) == [:begin, nil, :rollback]
    assert %{outcome: :commit, queries: 3} = nested
    assert kinds(nested) == [:begin, nil, nil, nil, :commit]
  end

  test "a raise rolls back", %{sid: sid} do
    {_result, [transaction]} =
      run(sid, fn ->
        try do
          Repo.transaction(fn ->
            select()
            raise "boom"
          end)
        rescue
          RuntimeError -> :rescued
        end
      end)

    assert %{outcome: :rollback, queries: 1} = transaction
  end

  test "a rolled back inner transaction fails the next query", %{sid: sid} do
    {_result, [transaction]} =
      run(sid, fn ->
        Repo.transaction(fn ->
          Repo.transaction(fn -> Repo.rollback(:inner) end)

          try do
            select()
          rescue
            _exception -> :aborted
          end
        end)
      end)

    assert transaction.outcome == :rollback
  end

  test "parallel tasks keep their own transactions", %{sid: sid} do
    {_result, transactions} =
      run(sid, fn ->
        1..3
        |> Task.async_stream(fn _i ->
          Repo.transaction(fn ->
            select()
            select()
          end)
        end)
        |> Stream.run()
      end)

    assert [_, _, _] = transactions

    for transaction <- transactions do
      assert %{outcome: :commit, queries: 2} = transaction
      assert kinds(transaction) == [:begin, nil, nil, :commit]
    end
  end
end

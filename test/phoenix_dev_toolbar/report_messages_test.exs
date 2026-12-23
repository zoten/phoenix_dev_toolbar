defmodule PhoenixDevToolbar.Report.MessagesTest do
  @moduledoc false
  # Which traced message a query ran in (ADR 13), on built events. Times are
  # microseconds.
  use ExUnit.Case, async: true

  alias PhoenixDevToolbar.Event
  alias PhoenixDevToolbar.Report.Messages

  @sid "live"
  # Pids are only compared: atoms stand for them.
  @lv :lv
  @child :child
  @task :task
  @grandchild :grandchild

  @tolerance Messages.tolerance_us()

  defp message(seq, from, to, opts \\ []) do
    %Event{
      sid: @sid,
      seq: seq,
      plugin: :live_view_message,
      kind: :message,
      at: to,
      duration: to - from,
      data: %{callback: :handle_info, message: ":tick", pid: Keyword.get(opts, :pid, @lv)}
    }
  end

  defp query(seq, from, to, opts \\ []) do
    %Event{
      sid: @sid,
      seq: seq,
      span: Keyword.get(opts, :span, 99),
      plugin: :ecto,
      kind: :query,
      at: to,
      duration: to - from,
      data: %{
        pids: Keyword.get(opts, :pids, [@lv]),
        live_async?: Keyword.get(opts, :live_async?, false)
      }
    }
  end

  defp callback(seq, span) do
    %Event{sid: @sid, seq: seq, span: span, plugin: :live_view, kind: :callback, at: 0}
  end

  defp joined(events),
    do: events |> Messages.join() |> Map.new(fn {query, message} -> {query, message.seq} end)

  test "each query goes to the message that holds it" do
    events = [
      query(1, 110, 120),
      query(2, 130, 140),
      query(3, 1_010, 1_020),
      message(4, 100, 200),
      message(5, 1_000, 1_100),
      query(6, 5_000, 5_010)
    ]

    assert joined(events) == %{1 => 4, 2 => 4, 3 => 5}
  end

  test "the interval is the message's, with the tolerance at both ends" do
    from = 10_000
    to = 20_000

    for {query, expected} <- [
          {{from, to}, 2},
          {{from - @tolerance, to + @tolerance}, 2},
          {{from - @tolerance - 1, from + 10}, nil},
          {{to - 10, to + @tolerance + 1}, nil}
        ] do
      {q_from, q_to} = query
      events = [query(1, q_from, q_to), message(2, from, to)]

      assert Map.get(joined(events), 1) == expected, "query #{inspect(query)}"
    end
  end

  test "at a boundary a query goes to one message only" do
    events = [query(1, 195, 199), message(2, 100, 200), message(3, 200, 300)]
    assert joined(events) == %{1 => 2}

    events = [query(1, 201, 205), message(2, 100, 200), message(3, 200, 300)]
    assert joined(events) == %{1 => 3}
  end

  test "a burst of short messages after it does not take a query" do
    burst = for n <- 1..8, do: message(10 + n, 200 + 2 * n, 201 + 2 * n)
    assert joined([query(1, 190, 197), message(2, 100, 200) | burst]) == %{1 => 2}
    # Its message was not recorded: nobody's.
    assert joined([query(1, 180, 190) | burst]) == %{}
    # Not the next task's either, though that one queries too.
    next = message(30, 220, 300)
    events = [query(1, 190, 197), query(3, 240, 250), message(2, 100, 200), next | burst]
    assert joined(events) == %{1 => 2, 3 => 30}
  end

  test "a query a callback or render owns is no message's" do
    events = [callback(1, 7), query(2, 110, 120, span: 7), message(3, 100, 200)]
    assert joined(events) == %{}
  end

  test "another process's query is not the message's" do
    events = [query(1, 110, 120, pids: [:other]), message(2, 100, 200)]
    assert joined(events) == %{}
  end

  test "a direct child started during the message is its own" do
    events = [query(1, 110, 120, pids: [@task, @lv]), message(2, 100, 200)]
    assert joined(events) == %{1 => 2}
  end

  test "an async task's query is not, though it lies in the message" do
    events = [query(1, 110, 120, pids: [@task, @lv], live_async?: true), message(2, 100, 200)]
    assert joined(events) == %{}
  end

  test "a child that queried before the message is not" do
    events = [
      query(1, 10, 20, pids: [@task, @lv]),
      query(2, 110, 120, pids: [@task, @lv]),
      message(3, 100, 200)
    ]

    assert joined(events) == %{}
  end

  test "a deeper chain cannot be told: left out" do
    events = [query(1, 110, 120, pids: [@grandchild, @task, @lv]), message(2, 100, 200)]
    assert joined(events) == %{}
  end

  test "a nested LiveView's query goes to its own message" do
    events = [
      query(1, 110, 120, pids: [@child, :transport]),
      message(2, 100, 200),
      message(3, 105, 150, pid: @child)
    ]

    assert joined(events) == %{1 => 3}
  end

  test "without messages nothing is joined" do
    assert joined([query(1, 110, 120)]) == %{}
  end

  test "500 messages and 500 queries" do
    messages = for n <- 1..500, do: message(1_000 + n, n * 1_000, n * 1_000 + 500)
    queries = for n <- 1..500, do: query(n, n * 1_000 + 10, n * 1_000 + 20)

    assert joined(queries ++ messages) == Map.new(1..500, &{&1, 1_000 + &1})
  end
end
